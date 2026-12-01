#!/usr/bin/env bash
# Tests for scripts/claude-agent. No network and no real credentials: a throwaway
# key signs the JWT, and `launch` runs with a fake token and bot id.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$here/../scripts/claude-agent
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Start clean: an engineer's own settings, such as a key command for a secret
# manager, must not reach the tests or sign anything.
for name in $(compgen -v CLAUDE_AGENT_); do unset "$name"; done
failures=0

pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected [$3], got [$2])"; fi; }

dec() {
  local x
  x=$(printf '%s' "$1" | tr '_-' '/+')
  while [ $(( ${#x} % 4 )) -ne 0 ]; do x="$x="; done
  printf '%s' "$x" | base64 -d
}

openssl genrsa -out "$tmp/key.pem" 2048 2>/dev/null
chmod 600 "$tmp/key.pem"
openssl rsa -in "$tmp/key.pem" -pubout -out "$tmp/pub.pem" 2>/dev/null
export CLAUDE_AGENT_APP_KEY_FILE=$tmp/key.pem

# JWT
jwt=$("$script" jwt)
IFS=. read -r header payload signature <<<"$jwt"
check "jwt header" "$(dec "$header")" '{"alg":"RS256","typ":"JWT"}'
check "jwt issuer is the app id" "$(dec "$payload" | jq -r .iss)" 5240375
lifetime=$(dec "$payload" | jq -r '.exp - .iat')
if [ "$lifetime" -le 600 ]; then pass "jwt lifetime is at most 10 minutes"; else fail "jwt lifetime is $lifetime seconds"; fi
dec "$signature" > "$tmp/sig.bin"
if printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -verify "$tmp/pub.pem" -signature "$tmp/sig.bin" >/dev/null; then
  pass "jwt signature verifies"
else
  fail "jwt signature does not verify"
fi

# Key handling
chmod 644 "$tmp/key.pem"
if "$script" jwt >/dev/null 2>&1; then fail "a key that is not mode 600 is refused"; else pass "a key that is not mode 600 is refused"; fi
chmod 600 "$tmp/key.pem"
if CLAUDE_AGENT_APP_KEY_FILE=$tmp/missing.pem "$script" jwt >/dev/null 2>&1; then fail "a missing key is refused"; else pass "a missing key is refused"; fi
check "a key can come from a command" "$(CLAUDE_AGENT_APP_KEY_FILE=$tmp/missing.pem CLAUDE_AGENT_APP_KEY_CMD="cat $tmp/key.pem" "$script" jwt | cut -d. -f1)" "$header"

# launch: a repository whose remote is SSH, and a global git config with an identity
git init -q "$tmp/repo"
git -C "$tmp/repo" remote add origin git@github.com:westernmilling/example.git
printf '[user]\n\tname = Some Engineer\n\temail = engineer@example.com\n' > "$tmp/gitconfig"
export GIT_CONFIG_GLOBAL=$tmp/gitconfig CLAUDE_AGENT_TEST_TOKEN=ghs_TEST CLAUDE_AGENT_BOT_ID=123
export SSH_AUTH_SOCK=$tmp/agent.sock

run() { (cd "$tmp/repo" && "$script" launch -- "$@"); }

check "launch keeps the token out of the environment" "$(run bash -c 'echo "[${GH_TOKEN:-}]"')" "[]"
check "launch keeps the token in a private file" "$(run bash -c 'stat -c %a "$CLAUDE_AGENT_TOKEN_FILE"')" 600
check "launch drops the ssh agent" "$(run bash -c 'echo "[${SSH_AUTH_SOCK:-}]"')" "[]"
check "launch authors commits as the app" \
  "$(run bash -c 'git var GIT_AUTHOR_IDENT' | cut -d' ' -f1-2)" "viserion-claude-agent[bot] <123+viserion-claude-agent[bot]@users.noreply.github.com>"
check "launch ignores the engineer's git identity" "$(run bash -c 'git config user.name || true')" ""
check "launch sends ssh remotes over https" "$(run git ls-remote --get-url origin)" https://github.com/westernmilling/example.git
check "git gets the app token as its password" \
  "$(run bash -c 'printf "protocol=https\nhost=github.com\n\n" | git credential fill' | grep '^password=')" password=ghs_TEST
check "gh has no stored login of its own" "$(run bash -c 'ls "$GH_CONFIG_DIR" 2>/dev/null | wc -l | tr -d " "')" 0
check "launch passes the exit status through" "$(run bash -c 'exit 7'; echo $?)" 7
check "the App helper answers only for github.com" \
  "$(run bash -c 'printf "protocol=https\nhost=example.org\n\n" | git credential fill 2>/dev/null | grep -c "^password="')" 0
git -C "$tmp/repo" config --local credential.helper '!f() { echo username=engineer; echo password=ENGINEER_SECRET; }; f'
check "a repo-local credential helper cannot answer for the engineer" \
  "$(run bash -c 'printf "protocol=https\nhost=github.com\n\n" | git credential fill' | grep '^password=')" password=ghs_TEST
git -C "$tmp/repo" config --local --unset credential.helper
check "the caller's environment is untouched" "$(git config --global user.name)" "Some Engineer"

# Renewal: the real minting path against a stand-in curl that hands out ghs_1, ghs_2,
# ... and records how often it was asked and with what body. STUB_TTL is how many
# seconds the first token lasts (STUB_TTL_AFTER, if set, is the life of later ones);
# the default skew is 300, so a 60-second token is already due for renewal when the
# session starts.
mkdir -p "$tmp/bin2"
cat > "$tmp/bin2/curl" <<'STUB'
#!/usr/bin/env bash
[ ! -e "$STUB_DIR/fail" ] || exit 22
while [ $# -gt 0 ]; do
  case $1 in
    -d) body=$2; shift ;;
    Authorization:*) jwt=${1#*Bearer } ;;
    */access_tokens) url=$1 ;;
    */installation) lookup=1 ;;
  esac
  shift
done
# GitHub rejects a JWT that has no signature, which is what a failed key read gives.
[ -n "${jwt##*.}" ] || exit 22
[ -z "${lookup:-}" ] || { echo '{"id": 1}'; exit 0; }
[ -n "${url:-}" ] || exit 22
# The counter is serialised so concurrent mints still count correctly, and a delay
# keeps overlapping callers overlapping, so a missing lock cannot go unnoticed.
exec 8>"$STUB_DIR/counter.lock"; flock 8
n=$(( $(cat "$STUB_DIR/mints" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$STUB_DIR/mints"
exec 8>&-
[ "$n" -eq 1 ] || sleep "${STUB_DELAY:-0}"
echo "$body" > "$STUB_DIR/body"
ttl=$STUB_TTL; [ "$n" -eq 1 ] || ttl=${STUB_TTL_AFTER:-$STUB_TTL}
jq -nc --arg t "ghs_$n" --arg e "$(date -u -d "+${ttl} seconds" +%Y-%m-%dT%H:%M:%SZ)" '{token: $t, expires_at: $e}'
STUB
cat > "$tmp/bin2/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh sees ${GH_TOKEN:-nothing}"
STUB
chmod +x "$tmp/bin2/curl" "$tmp/bin2/gh"

renew() {  # renew TTL [launch args] -- command...: run launch with the stand-in curl
  local ttl=$1; shift
  rm -rf "$tmp/stub"; mkdir "$tmp/stub"
  (cd "${RENEW_DIR:-$tmp/repo}" && env -u CLAUDE_AGENT_TEST_TOKEN PATH="${RENEW_PATH:-$tmp/bin2}:$PATH" STUB_DIR="$tmp/stub" STUB_TTL="$ttl" STUB_TTL_AFTER="${STUB_TTL_AFTER:-}" STUB_DELAY="${STUB_DELAY:-0}" \
    CLAUDE_AGENT_APP_KEY_FILE="${RENEW_KEY:-$CLAUDE_AGENT_APP_KEY_FILE}" \
    CLAUDE_AGENT_INSTALLATION_ID="${RENEW_INSTALL_ID-1}" "$script" launch "$@")
}
cred='printf "protocol=https\nhost=github.com\n\n" | git credential fill | grep ^password='
mints() { cat "$tmp/stub/mints"; }

renew 3600 -- bash -c "$cred; $cred" >"$tmp/out"
check "a token with time left is reused" "$(cat "$tmp/out" | sort -u)" password=ghs_1
check "a token with time left is minted once" "$(mints)" 1

renew 60 -- bash -c "$cred" >"$tmp/out"
check "git gets a new token when the old one is nearly expired" "$(cat "$tmp/out")" password=ghs_2
check "a nearly expired token is renewed once" "$(mints)" 2

renew 60 -- bash -c "umask 022; $cred >/dev/null; stat -c %a \$CLAUDE_AGENT_TOKEN_FILE" >"$tmp/out"
check "a renewed token file is still private" "$(cat "$tmp/out")" 600

renew 60 -- gh pr list >"$tmp/out"
check "the gh shim passes a renewed token to gh" "$(cat "$tmp/out")" "gh sees ghs_2"

mkdir -p "$tmp/relgh/bin"; cp "$tmp/bin2/gh" "$tmp/bin2/curl" "$tmp/relgh/bin/"
RENEW_DIR=$tmp/relgh RENEW_PATH=./bin renew 3600 -- bash -c 'cd /; gh' >"$tmp/out" 2>&1
check "the gh shim still finds gh after a relative PATH entry and a cd" "$(cat "$tmp/out")" "gh sees ghs_1"

STUB_DELAY=0.3 STUB_TTL_AFTER=3600 renew 60 -- bash -c 'for i in 1 2 3 4 5 6; do gh x & done; wait' >"$tmp/out"
check "parallel calls on an expired token renew it once" "$(mints)" 2
check "parallel calls all get the renewed token" "$(sort -u "$tmp/out")" "gh sees ghs_2"

renew 60 --repo example -- bash -c "$cred" >/dev/null
check "a renewed token keeps the --repo scope" "$(cat "$tmp/stub/body")" '{"repositories":["example"]}'

renew 60 -- bash -c "touch \$STUB_DIR/fail; $cred; echo status=\$?" >"$tmp/out" 2>"$tmp/err"
check "git gets no password when renewal fails" "$(grep -c '^password=' "$tmp/out")" 0
check "a failed renewal says to relaunch" "$(grep -c 'run launch again' "$tmp/err")" 1

RENEW_INSTALL_ID= renew 60 -- bash -c "touch \$STUB_DIR/fail; $cred; echo status=\$?" >"$tmp/out" 2>"$tmp/err"
check "a failed installation lookup also says to relaunch" "$(grep -c 'run launch again' "$tmp/err")" 1
check "a failed installation lookup gives git no password" "$(grep -c '^password=' "$tmp/out")" 0

mkdir -p "$tmp/rel/sub"; cp "$tmp/key.pem" "$tmp/rel/app-key.pem"
RENEW_DIR=$tmp/rel RENEW_KEY=./app-key.pem renew 60 -- bash -c "cd sub; $cred" >"$tmp/out"
check "renewal finds a relative key path after the session changes directory" "$(cat "$tmp/out")" password=ghs_2

# check: follows pages. A stand-in curl serves a full first page, a short second page
# and then an empty one.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  case $arg in
    *"&page=1") jq -nc '{repositories: [range(100) | {full_name: "org/repo\(.)"}]}'; exit 0 ;;
    *"&page=2") jq -nc '{repositories: [range(3) | {full_name: "org/extra\(.)"}]}'; exit 0 ;;
    *"&page=3") jq -nc '{repositories: []}'; exit 0 ;;
  esac
done
exit 22
STUB
chmod +x "$tmp/bin/curl"
check "check lists every page of repositories" "$(PATH=$tmp/bin:$PATH timeout 10 "$script" check | head -n 1000 | wc -l | tr -d ' ')" 103

if [ "$failures" -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo "all passed"
