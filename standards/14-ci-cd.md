# 14. CI/CD

> Mirrored from Confluence: [14. CI/CD](https://westernmilling.atlassian.net/wiki/spaces/SD/pages/4919623683/14.+CI+CD)
> Space `SD` · page `4919623683` · last modified in Confluence Nov 10, 2026.
> Confluence is the source of truth; this copy is for reading in-repo and by tooling.

All projects use GitHub Actions. Workflows are modular and reusable.

---

## Baseline

**[GitHub — Security hardening for GitHub Actions](https://docs.github.com/en/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions)**

What we take, and do not restate: **OIDC instead of long-lived cloud credentials** · **least
privilege on `GITHUB_TOKEN`** · **untrusted input never interpolated into a shell script** ·
self-hosted runners carry risks we avoid by not using them.

**We deviate on action pinning** — see §14.7.

---

## 14.1 Workflow architecture

**Reusable workflows do the work; composition workflows trigger them.**

| File | Trigger | Purpose |
| --- | --- | --- |
| `lint.yml` | `workflow_call` | Linter |
| `test.yml` | `workflow_call` | Test suite, with database services |
| `deploy.yml` | `workflow_call`, `workflow_dispatch` | Build, push to ECR, deploy to ECS |
| `pull_request.yml` | `pull_request` | Calls lint + test |
| `main.yml` | `push` to `main` | Calls lint + test + deploy to staging |

- **Repository events trigger a composition workflow, which calls the reusable ones.** The
  reusable workflows do not respond to `push` or `pull_request` themselves, only to
  `workflow_call`. The one addition is `deploy.yml`, which also accepts `workflow_dispatch` for
  manual production deploys.
- **`deploy` declares `needs: [lint, test]`** and runs only if both pass.
- **Merges to main auto-deploy to staging.**
- **Production receives the image that passed staging; it is promoted, not rebuilt.** A successful staging deploy is what makes the production deploy available ([Deployment §15.3](15-deployment.md)). **This is the standard for new projects.**
- **Existing projects deploy to production by manual `workflow_dispatch`** until they have feature flags and keystones in place, and adopt promotion as they get them.
- **Every production deploy, promoted or manual, runs against a protected `production` environment:** required reviewers, deployment limited to `main`, and the OIDC trust for the production role pinned to that environment ([Configuration §8.2](08-configuration-secrets.md)).
- **Migrations are their own job**, between build and deploy, with the service deployments
depending on it — see [Deployment §15.6](15-deployment.md).
- **Deploys are serialized per project and environment** by a `concurrency` group with
`cancel-in-progress: false`, so a second deploy waits for a running migration instead of
cancelling it (§15.6).

```yaml
# pull_request.yml
name: Pull Request checks
on: [pull_request]
jobs:
  lint:
    uses: ./.github/workflows/lint.yml
  test:
    uses: ./.github/workflows/test.yml
```

> **The table above is the older shape.** Newer repositories use a combined **`quality.yml`** with
jobs for lint, test and security scanning — the required status checks in §14.10 are
`quality / lint`, `quality / test`, `quality / scan_ruby`, `quality / scan_js` — plus a
separate `terraform-ci.yml` where the repo carries infrastructure.
> 
> **That is the newer convention, not drift**, and this table should be rewritten around it.
Flagged rather than done, because it needs someone to confirm which shape new projects should
start from.

## 14.2 Lint

```yaml
name: Linting
on: [workflow_call]
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - run: bundle exec rubocop
```

TypeScript equivalent runs `yarn format-check` and `yarn lint` after a frozen-lockfile install.

## 14.3 Test

The test workflow runs the full suite against **real database services** — consistent with
[Testing §3.7](03-testing.md), which prohibits mocking the database.

- **Service containers carry health checks.** Without them, tests race the database starting and
fail intermittently, which is worse than failing consistently.
- **PostgreSQL uses `tmpfs` for its data directory** — RAM-backed, meaningfully faster, and the
data is disposable by definition.
- **The image matches the major version production runs on RDS** (`{major}` below), so CI tests
against the engine that ships.
- **No hardcoded values.** The suite's environment comes from GitHub Actions variables, using the
names listed in `.env.example`. `.env.test` is local and is not committed ([Testing §3.7](03-testing.md)).
The address of a service container, set in the workflow beside the service, is part of the
workflow and not hardcoded configuration.
- Install SQL client tools only where the project integrates with MSSQL.

```yaml
services:
  postgres:
    image: postgres:{major}
    options: >-
      --mount type=tmpfs,destination=/var/lib/postgresql/data
      --health-cmd pg_isready
      --health-interval 10s
      --health-timeout 5s
      --health-retries 5
```

## 14.4 Security scanning

**Scanners run as required status checks. A finding blocks the merge.**

| Scanner | Job | Covers |
| --- | --- | --- |
| **`bin/brakeman`** | `scan_ruby` | Static analysis for Rails vulnerabilities — SQL injection, XSS, mass assignment, unsafe redirects |
| **`bin/bundler-audit`** | `scan_ruby` | Known CVEs in gems, against the ruby-advisory-db |
| **`bin/importmap audit`** | `scan_js` | Known vulnerabilities in pinned JavaScript dependencies |
| **Dependabot** | — | Weekly PRs for `bundler` and `github-actions` |

These are the scanners Rails 8 generates, kept rather than removed. **That is the standard: a new
Rails project keeps its generated security jobs and wires them into the required checks.**

**Rules**

- **A finding is fixed, or explicitly ignored with a reason.** A Brakeman ignore entry carries a
note saying why it is not exploitable here. An unexplained ignore is indistinguishable from
someone silencing a real finding to get a merge through.
- **Dependabot PRs get merged, not accumulated.** An unmerged dependency PR is exactly the
staleness that major-version pinning (§14.7) exists to avoid — leaving them open forfeits the
reason for that choice.
- **Dependabot covers `github-actions` as well as the language ecosystem**, which is what keeps
version tags current without anyone tracking releases.

## 14.5 Deploy

1. Checkout.
2. **Authenticate to AWS with OIDC.**
3. Log in to ECR.
4. Build and push the image once, tagged with its version and its commit.
5. Run migrations as a separate job ([Deployment §15.6](15-deployment.md)).
6. Download the current task definition, render it with the new image, deploy.
7. Wait for service stability.

**Rules**

- **Each image has a version tag, `YYYY.MM.DD.<commit_count>`, and a `sha-<commit>` tag.** The
date is the commit's committer date in UTC, and the count is `git rev-list --count HEAD`. The
version is what people name to promote, roll back or release. The `sha-` tag traces it to its
commit.
- **The version comes only from the commit**, so every workflow and every re-run gives a commit the
same version. Do not use `github.run_number`: it counts per workflow, and a reusable workflow gets
its caller's number, so two commits can get the same version.
- **Only commits on `main` get a version**, because commits on two branches can have the same count.
Check out the full history (`fetch-depth: 0`), or the count is wrong.
- **Build once per commit.** A re-run reuses the image already tagged `sha-<commit>` and adds the
version tag to that same manifest, rather than building a second image.
- **Deploy by digest** (`repository@sha256:…`), never by tag. **Never deploy `latest`.** A tag
names an image for people. The digest is what runs, and it cannot be repointed.
- **Promotion copies the image and its version tag to the production repository with the digest
unchanged**, and fails rather than change it. The `sha-` tag stays in the staging repository.
- **The git SHA alone is not enough.** It names a commit but says nothing about order or date, so
it is a poor handle for choosing which release to roll back to. The SHA stays, as the `sha-` tag.
- Reference implementation: `build.yml`, `promote.yml` and `deploy.yml` in `barge_logistics_rails`.
Its `build.yml` still numbers versions with `github.run_number`, and needs to move to the commit
count.
- **AWS authentication is OIDC** — `role-to-assume` with `AWS_GITHUB_ACTIONS_ROLE_ARN` as a
GitHub *variable*. No `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` secrets.
- **Secrets reach the container through the task definition's `secrets` block**, from AWS. Never
as a `--build-arg`, never in the workflow's `env`.
- **Nothing the application reads is injected by the workflow.** Not secrets, and not
configuration either — see [Configuration & Secrets §8.2](08-configuration-secrets.md).
- Each service type (web, worker) gets its own download, render and deploy steps.
- **`wait-for-service-stability: true`**, so the workflow fails when the deployment does rather
than reporting success and leaving a broken service.

> **Two corrections to the superseded page.** Its reference workflow authenticated with
`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` — long-lived credentials, which the baseline
advises against and which current repositories no longer use. And it injected non-secret
configuration through `environment-variables` on the render step, which §8.2 now places in AWS
with everything else the application reads.

## 14.6 Path filtering for monorepos

Where a repository holds both application and infrastructure code, filter paths so application CI
does not run on Terraform-only changes.

```yaml
- uses: dorny/paths-filter@v3
  id: path
  with:
    predicate-quantifier: 'every'
    filters: |
      non_terraform:
        - '**'
        - '!infrastructure/terraform/**'
```

Downstream jobs gate on the filter output. **`predicate-quantifier: 'every'` is required**: the
default, `some`, matches a file if any pattern does, and `**` matches everything, so a
Terraform-only change would still count as application code.

## 14.7 Action pinning

**Pin to major versions** — `actions/checkout@v4`. Never `@main`, never `@latest`.

|  | Ours | The baseline |
| --- | --- | --- |
| Action references | Major version tag | **Full-length commit SHA** — "the only way to use an action as an immutable release" |

**The baseline's concern is real.** A tag can be repointed. A compromised maintainer account can
move `@v4` and every workflow picks it up on the next run; a SHA cannot be moved.

**We use tags anyway, for two reasons.**

**Patches arrive without a merge.** A security fix inside `v4` reaches us on the next run. Under
SHA pinning it waits for a Dependabot PR and someone to merge it — and an unmerged dependency PR
is a realistic failure mode on a small team, which turns an immutability win into a staleness
loss.

**Our risk surface is small.** Every action in the list below is published by GitHub, AWS or the
Ruby org. The compromises that make SHA pinning compelling — `tj-actions/changed-files` in March
2025 being the clearest — have been individual-maintainer actions, and we use almost none.

> **The risk we accept.** A tag can be repointed, so any action pinned by version can change under
us without a commit in our repository. That matters most for an action maintained by an
individual or a small project, and `dorny/paths-filter` in §14.6 is the one we use today.

> **⚠ Open: should we switch to SHA pinning?**
>
> A full-length commit SHA cannot be repointed, so it closes the risk above. The cost is that
patches stop arriving on their own: each bump needs a PR, usually from Dependabot, and someone to
merge it. Options: keep version tags everywhere (today); SHA-pin third-party actions only; or
SHA-pin everything with a trailing version comment. **Decide, and record the reasoning here,
before the next third-party action enters a workflow.**

Minimum versions: `actions/checkout@v4` · `ruby/setup-ruby@v1` · `actions/setup-node@v4` ·
`aws-actions/configure-aws-credentials@v4` · `aws-actions/amazon-ecr-login@v2` ·
`aws-actions/amazon-ecs-render-task-definition@v1` ·
`aws-actions/amazon-ecs-deploy-task-definition@v2`.

## 14.8 Permissions

**Least privilege on `GITHUB_TOKEN`.** Declare permissions explicitly per workflow rather than
inheriting a broad default:

```yaml
permissions:
  id-token: write      # only where OIDC is used
  contents: read
```

`id-token: write` belongs only in workflows that authenticate to AWS.

## 14.9 Untrusted input

**Never interpolate untrusted values directly into a shell script.** A PR title, branch name or
issue body is attacker-controlled on a public contribution, and `${{ }}` interpolation happens
before the shell sees it.

Pass them as arguments to an action, or assign them to an intermediate environment variable first.

## 14.10 The ruleset

**Every repository has the same ruleset on its default branch.** The rules are identical
everywhere; only the list of required checks varies by project, below.

| Rule | Setting |
| --- | --- |
| **Required approvals** | **1** |
| Dismiss stale approvals on push | yes |
| **Approval of the most recent reviewable push** | **yes** |
| Require a pull request | yes |
| Required status checks | lint · test · security scans |
| Restrict who can merge | maintainers of the repository, no bots |
| Auto-merge | **disabled** |
| Block deletion | yes |
| Block non-fast-forward | yes |
| **Bypass actors** | **none** |

**No bypass actors.** A rule that admins skip is not a rule, and the people who merge most often
are admins.

**One approval, for now.** It may move to 2 as the team grows or to 0 if review moves elsewhere —
but it is one number across every repository, changed deliberately in one place, not drifted into
per repo.

> **This is what makes attributable sign-off real.** A named human must approve a change before
it merges, and the ruleset is the only thing that enforces it.

**Agent-authored work is approved by someone who did not drive the agent.** An agent pushing under an engineer's identity is indistinguishable from that engineer to the ruleset, so the rule is procedural: the approver is a different human, and the author never approves their own agent's output. Dependency-bot PRs still need a named human to merge.

**The required checks differ by project** because the workflows differ — `quality / lint`,
`quality / test`, `quality / scan_ruby`, `quality / scan_js` on the Rails apps. The *rule* does
not differ. Add every check the project runs.

> **This is what makes the mechanical tier real.** Commit format, branch format and lint belong
to CI so they stop consuming review attention. The mechanism exists and blocks merges
today. Commit and branch format are required additions for every repository; existing projects adopt them as able ([Version Control §5.7](05-version-control.md)).

**Security scanning is part of the required set** — see §14.4.

## 14.11 Anti-patterns

| Anti-pattern | Problem |
| --- | --- |
| Secrets as Docker `--build-arg` | Baked into image layers, recoverable from the registry |
| Hardcoded secrets in a workflow `env` block | Not rotatable, and visible in logs |
| Long-lived AWS access keys | Use OIDC |
| Service containers without health checks | Flaky tests from races against database startup |
| `bundler-cache: false` | Slow builds for no benefit |
| Different language versions across projects | The superseded page recorded Ruby 2.5, 3.1.2 and 3.2.1 in use simultaneously |
