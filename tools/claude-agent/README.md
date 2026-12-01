<p align="center">
  <img src="assets/badge.png" alt="The Viserion Claude Agent badge" width="120">
</p>

# claude-agent

Runs git and gh as the GitHub App `viserion-claude-agent`, so work done by an
agent shows as the App and not as an engineer. This is a tool for the pilot of
the Agent Identity and Human Approval proposal. It is not a standard, and
nothing here binds anyone until that proposal is adopted.

## Quick start

For an engineer who has finished [Setup](#setup) and whose project has the App
installed:

```
cd path/to/your-project
claude-agent launch -- claude
```

Work with Claude as you normally would. Anything it commits, pushes or opens
shows as `viserion-claude-agent[bot]`. When it opens a pull request, review it
in the browser.

During the pilot, the engineer who directed the agent approves its work as
themselves. GitHub sees a different author, so the approval counts. Approving
means taking ownership of code you may not have written: you are accountable for
it as if you had. Read it before you approve. This is the pilot's working
expectation, and it overrides the CI/CD §14.10 rule that the approver must be
someone who did not drive the agent, until the proposal settles the standard.

The agent should never approve or merge. A person does the merge, and the
repository ruleset is what enforces it.

## Using it on your project

**Before you start**

- Run `claude-agent check`. It lists the repositories the App is installed on.
  If your project is not in the list, ask an organisation owner to install the
  App on it (see [For an organisation owner](#for-an-organisation-owner-once)).
- Start the session from your project's directory.

**Rules that matter**

- **Start the session with `launch`.** Commits, pushes and pull requests made
  from an ordinary terminal are yours, and GitHub will not let you approve your
  own.
- **Do not commit or push from another terminal while the session runs.** Same
  reason. If you need a change, ask the agent for it.
- **Sessions renew their own token.** The token lasts an hour, and git and `gh`
  fetch a new one when less than five minutes remain, so a session can run as
  long as you like. This needs your key (or `CLAUDE_AGENT_APP_KEY_CMD`) to stay
  reachable for the whole session. If renewal fails, the error says to exit and
  run `launch` again; your commits and branches are in git.
- **Narrow what a session uses with `--repo`.** The repository name is the
  bare name, without the organisation:
  `claude-agent launch --repo your-project -- claude`. Without `--repo` the
  token covers every repository the App is installed on. This limits what a
  well-behaved session does. It is not a security boundary: a compromised
  session can read the key and mint an unscoped token (see
  [Limits](#limits)).
- **If the latest commit came out as you,** you made it outside `launch`. Run
  `claude-agent launch -- git commit --amend --reset-author --no-edit` on that
  branch. If the branch was already pushed, push again from inside `launch`
  with `git push --force-with-lease`. For older commits, redo them inside
  `launch`.

**What you do as the human**

- Read the pull request and approve it in the browser. The approval is the
  attributable sign-off, and you own the result. During the pilot you may approve
  work the agent did under your direction (see [Quick start](#quick-start)).
- Merge it yourself. Human-only merging is a repository ruleset policy, not a
  limit on the App: its contents and pull request write permissions would let
  it approve or merge if the ruleset allowed it. Never add the App to a
  ruleset's bypass list or a reviewer team, and tell the agent not to approve
  or merge.

## Troubleshooting

| What you see | What it means | What to do |
| --- | --- | --- |
| `no private key at …` or `… must have mode 600` | The key file is missing or too open. Read the first line. The lines after it (`401`, then `is not installed on westernmilling`) are noise from the failed key read, and the last one is misleading. | Put the key at `~/.config/claude-agent/app-key.pem` and run `chmod 600` on it. |
| `curl: (22) … 401` followed by `is not installed on westernmilling`, with no line before it about the key | The key is readable but GitHub rejects it: it belongs to a different App, or it was deleted. The "not installed" line is misleading here too. | Check with an organisation owner that the key was generated for `viserion-claude-agent` and still exists. |
| `curl: (22) … 422` from `check`, `token` or `launch` | A `--repo` name was refused: it is misspelled, or the App is not installed on it. | Run `claude-agent check` to see the valid names. |
| `Repository not found` from git, or `Could not resolve to a Repository` from `gh`, inside a session | Either the App is not installed on that repository, or the session's token was scoped with `--repo` and left it out. | Outside the session, run `claude-agent check` with no `--repo`. If the repository is listed, relaunch with it included in `--repo` (or without `--repo`). If it is not listed, ask an organisation owner to install the App on it. |
| `could not renew the GitHub token` in a session | The session tried to get a new token and could not: the key is gone or unreadable, the key command needs an unlock, GitHub is unreachable, or the App was uninstalled. The lines above the message say which. | Fix the cause, or exit and run `launch` again. |
| `401` or `Bad credentials` from `gh` run by its full path (for example `/usr/bin/gh`) | Only `gh` found through `PATH` renews its token; a full path skips the shim and has no token. | Call it as `gh`. |
| `claude-agent: command not found` | The script is not on your `PATH`. | Redo step 3 of the engineer setup, and check `~/.local/bin` is on your `PATH`. |

## What `launch` does

```
claude-agent check                         # list the repositories the App can reach
claude-agent token [--repo NAME ...]       # print a one-hour installation token
claude-agent launch [--repo NAME ...] -- CMD...
```

`launch` runs `CMD` (usually `claude`) with:

- a `gh` shim first on `PATH`, so `gh` acts as the App. It asks for a current
  token on each call and passes it to the real `gh` in `GH_TOKEN` for that call
  only; `GH_TOKEN` is not set in the session's environment;
- git commits authored as `viserion-claude-agent[bot]`;
- SSH remotes rewritten to HTTPS, and git's credential helpers replaced by one
  that offers the App token to github.com only, so a push uses the App and not
  your SSH key or a helper configured in the repository;
- the token itself in a private file in the scratch directory, with its expiry.
  The helper and the shim renew it when it has less than five minutes left
  (`CLAUDE_AGENT_REFRESH_SKEW` changes that). Renewal keeps the `--repo` scope
  the session started with, and runs from the directory the session launched in,
  so a relative key path or key command still works after the session changes
  directory;
- your SSH agent, your global git config (credential helpers, signing keys) and
  your `gh` login hidden from the session.

Your own shell is unchanged, and your repository's remote and config are not
edited. The scratch directory `launch` creates for `gh` is deleted when the
command exits.

## Setup

### For an organisation owner (once)

1. Install the App on the repositories that should use it, choosing "Only
   select repositories". Start with `engineering_practices`. The App already has
   the permissions the proposal asks for: contents and pull requests (write),
   checks, statuses and metadata (read). Do not add it to a ruleset's bypass
   list, and do not put it on a reviewer team.
2. For each engineer, generate a private key under the App's settings, Private
   keys. Every engineer has a separate key, and a key is never copied to anyone
   else (see [Keys](#keys)).
3. Pass the key to that engineer through an approved secret store (see
   [Configuration & Secrets](../../standards/08-configuration-secrets.md)),
   never chat or email.

### For an engineer (once)

1. Get **your own** key from an organisation owner. It is a secret: never
   commit it, and never paste it into a chat or an agent session.
2. Store it at `~/.config/claude-agent/app-key.pem` with mode 600, or set
   `CLAUDE_AGENT_APP_KEY_CMD` to a command that prints the key from a secret
   manager.
3. Put the script on your `PATH`:

   ```
   ln -s "$PWD/tools/claude-agent/scripts/claude-agent" ~/.local/bin/claude-agent
   ```

4. Check it: `claude-agent check` should list the installed repositories.

It needs `bash`, `openssl`, `curl`, `jq` and `git`. `gh` is needed only if the
session uses it.

## Keys

- **One key per engineer, never shared.** A key stays valid until it is
  deleted. It does not expire, and the one-hour limit applies only to the
  tokens made from it. Separate keys mean a lost laptop or someone leaving is
  handled by deleting one key without affecting anyone else, and no key has to
  be sent between people. GitHub allows several keys per App (up to 25,
  according to its documentation).
- **Revoke by deleting the key.** An owner deletes it under the App's settings,
  Private keys. Tokens already minted last at most an hour.
- **Rotate** by generating a new key, running `claude-agent check` with it, and
  then deleting the old one.
- **Fallback: one shared key in a secret manager.** If generating keys turns
  out to need an organisation owner every time, hold a single key in AWS
  Secrets Manager (see §8) and read it with `CLAUDE_AGENT_APP_KEY_CMD`. Nobody
  keeps a copy, access is controlled and audited through IAM, and removing
  someone's access plus rotating the key revokes them. This is not the default.
- **Not yet confirmed:** whether anyone other than an organisation owner can
  generate keys. Check the App's settings.

## Limits

- **Renewal needs the key all session.** Tokens last one hour, and a session
  renews them by running the same minting code as `launch`. The key file, or
  the command in `CLAUDE_AGENT_APP_KEY_CMD`, must work without a prompt at any
  point in the session. A secret manager that asks for an unlock or MFA will
  fail at the hour mark, not at launch. The shim only covers `gh` called by
  name.
- **The key is as safe as where it is stored.** A key file is readable by any
  process running as you, and an agent session runs as you. Because a session
  now renews its own token, a compromised session can keep minting tokens for as
  long as it runs instead of for one hour. `--repo` does not contain it: the
  session can change the scope it renews with, or read the key and run
  `claude-agent token` with no `--repo`, which covers every repository the App
  is installed on. Keeping the key in a secret manager that needs an unlock, or running agents as a separate user,
  would close that. Which to use is an open decision on the proposal.
- **This does not stop the App approving or merging.** That is the ruleset's
  job: see the proposal's ruleset settings.
- **The installation is found by organisation.** The script asks GitHub which
  installation of the App belongs to `westernmilling`. Set
  `CLAUDE_AGENT_INSTALLATION_ID` to skip that call.

## Settings

Only the key location needs setting:

| Variable | Default |
| --- | --- |
| `CLAUDE_AGENT_APP_KEY_FILE` | `~/.config/claude-agent/app-key.pem` |
| `CLAUDE_AGENT_APP_KEY_CMD` | none (a command that prints the key) |
| `CLAUDE_AGENT_REFRESH_SKEW` | `300` (seconds before expiry at which a session renews) |

The other settings have defaults and are described at the top of the script.

## Tests

```
bash tools/claude-agent/tests/test_claude_agent.sh
```

The tests use a throwaway key and a fake token. They need no network and touch
no real credentials.
