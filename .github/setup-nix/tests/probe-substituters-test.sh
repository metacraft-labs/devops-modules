#!/usr/bin/env bash
# probe-substituters-test.sh — contract suite for ../probe-substituters.sh.
#
# No mocks of the unit under test: the real script runs against a real HTTP
# origin (a throwaway Python server on 127.0.0.1) through the real curl, and the
# credential comes from a real netrc file, exactly as on a runner. The origin
# plays the four cache shapes seen in production:
#
#   /ok/          200 + a nix-cache-info body          (a healthy cache)
#   /private/     401 unless Basic credentials arrive  (Attic, no/bad token)
#   /acl/         403 nginx page                       (Attic behind an ACL
#                                                        that excludes us)
#   /portal/      200 + HTML                           (captive portal)
#   /missing/     404                                  (wrong cache name)
#   /flaky/       502 twice, then 200                  (a transient blip)
#
# plus a closed port for "unreachable".
#
# Every probe run gets a PATH holding ONLY bash, curl and the coreutils the
# script declares (mktemp head tr sleep) — the macOS self-hosted runners have
# no grep/sed/awk, and an earlier revision died there on `grep: command not
# found`, misreading cache.nixos.org as unusable.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
probe="$here/../probe-substituters.sh"
work="$(mktemp -d)"
server_pid=""
cleanup() {
  [[ -n "$server_pid" ]] && kill "$server_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

cat >"$work/origin.py" <<'PY'
import base64, sys
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

GOOD = "good-token"

class H(BaseHTTPRequestHandler):
    flaky = 0
    def reply(self, code, body, ctype="text/plain"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        cache_info = "StoreDir: /nix/store\nWantMassQuery: 1\nPriority: 40\n"
        if self.path == "/ok/nix-cache-info":
            return self.reply(200, cache_info)
        if self.path == "/private/nix-cache-info":
            auth = self.headers.get("Authorization", "")
            if auth.startswith("Basic "):
                _, _, password = base64.b64decode(auth[6:]).decode().partition(":")
                if password == GOOD:
                    return self.reply(200, cache_info)
            return self.reply(401, '{"code":401,"error":"Unauthorized"}')
        if self.path == "/acl/nix-cache-info":
            return self.reply(403, "<html><head><title>403 Forbidden</title></head><body><center>nginx</center></body></html>", "text/html")
        if self.path == "/flaky/nix-cache-info":
            H.flaky += 1
            if H.flaky <= 2:
                return self.reply(502, "<html>502 Bad Gateway</html>", "text/html")
            return self.reply(200, cache_info)
        if self.path == "/portal/nix-cache-info":
            return self.reply(200, "<html>Please log in to the Wi-Fi</html>", "text/html")
        return self.reply(404, "not found")

    def log_message(self, *a):
        pass

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PY

python3 "$work/origin.py" >"$work/port" &
server_pid=$!
for _ in $(seq 1 50); do [[ -s "$work/port" ]] && break; sleep 0.1; done
port="$(cat "$work/port")"
base="http://127.0.0.1:$port"

# A port nothing listens on: bind, record, release.
closed_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

# The minimal runner PATH (see header).
minbin="$work/minbin"
mkdir -p "$minbin"
for tool in bash curl mktemp head tr sleep; do
  ln -s "$(command -v "$tool")" "$minbin/$tool"
done
nocurlbin="$work/nocurlbin"
mkdir -p "$nocurlbin"
for tool in bash mktemp head tr sleep; do
  ln -s "$(command -v "$tool")" "$nocurlbin/$tool"
done

pass=0
fail=0

# run <name> <expected-exit> <env...> -- stores output in $out
run() {
  local name="$1" expect="$2"
  shift 2
  local rc=0
  out="$(env -i PATH="$minbin" HOME="$work" \
    SETUP_NIX_PROBE_UPSTREAM="$base/ok" \
    SETUP_NIX_PROBE_ATTEMPTS=2 \
    SETUP_NIX_PROBE_BACKOFF=0 \
    SETUP_NIX_PROBE_CONNECT_TIMEOUT=2 \
    SETUP_NIX_PROBE_MAX_TIME=5 \
    "$@" bash "$probe" 2>&1)" || rc=$?
  if [[ "$rc" != "$expect" ]]; then
    echo "FAIL [$name]: exit $rc, expected $expect"
    printf '%s\n' "$out" | sed 's/^/    /'
    fail=$((fail + 1))
    return 1
  fi
  return 0
}

expect_in() {
  local name="$1" needle="$2"
  if [[ "$out" != *"$needle"* ]]; then
    echo "FAIL [$name]: output lacks: $needle"
    printf '%s\n' "$out" | sed 's/^/    /'
    fail=$((fail + 1))
    # Recorded, not returned: a non-zero last command of an && chain would
    # trip errexit and skip the tally below.
    return 0
  fi
  pass=$((pass + 1))
}

expect_not_in() {
  local name="$1" needle="$2"
  if [[ "$out" == *"$needle"* ]]; then
    echo "FAIL [$name]: output unexpectedly contains: $needle"
    printf '%s\n' "$out" | sed 's/^/    /'
    fail=$((fail + 1))
    # Recorded, not returned: a non-zero last command of an && chain would
    # trip errexit and skip the tally below.
    return 0
  fi
  pass=$((pass + 1))
}

good_netrc="$work/netrc-good"
printf 'machine 127.0.0.1\nlogin attic\npassword good-token\n' >"$good_netrc"
bad_netrc="$work/netrc-bad"
printf 'machine 127.0.0.1\nlogin attic\npassword revoked-token\n' >"$bad_netrc"
github_only_netrc="$work/netrc-github"
printf 'machine github.com\nlogin x-access-token\npassword gh*token\n' >"$github_only_netrc"
chmod 600 "$good_netrc" "$bad_netrc" "$github_only_netrc"

# 1. All healthy (trailing slash tolerated).
run healthy 0 SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok/ $base/private" \
  SETUP_NIX_PROBE_NETRC="$good_netrc" &&
  expect_in healthy "OK  $base/ok" && expect_in healthy "OK  $base/private" &&
  expect_not_in healthy "::warning" && expect_not_in healthy "::error"

# 2. The production shape: ACL 403 on the private cache, default warn mode.
run acl-warn 0 SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl" &&
  expect_in acl-warn "::warning title=Binary cache unusable::$base/acl" &&
  expect_in acl-warn "SOURCE ADDRESS is not in the allow-list" &&
  expect_in acl-warn "BUILT FROM SOURCE"

# 3. Same, fail mode: the job must stop here.
run acl-fail 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl" &&
  expect_in acl-fail "::error title=Binary cache unusable::$base/acl" &&
  expect_in acl-fail "failing now rather than letting Nix build"

# 4. Private cache, no token passed: diagnosis names the missing input —
#    both with no netrc at all and with a netrc that only covers github.com
#    (the real shape: write-netrc always files the github credential).
run no-token 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/private" &&
  expect_in no-token "no attic-token was passed"
run no-token-gh-netrc 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/private" \
  SETUP_NIX_PROBE_NETRC="$github_only_netrc" &&
  expect_in no-token-gh-netrc "has no entry for 127.0.0.1"

# 5. Private cache, token passed but refused.
run bad-token 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/private" \
  SETUP_NIX_PROBE_NETRC="$bad_netrc" &&
  expect_in bad-token "rejected the credential"

# 6. The upstream cache failing is fatal even in warn mode.
run upstream-down 1 SETUP_NIX_PROBE_UPSTREAM="http://127.0.0.1:$closed_port" \
  SETUP_NIX_PROBE_SUBSTITUTERS="http://127.0.0.1:$closed_port $base/ok" &&
  expect_in upstream-down "::error title=Binary cache unusable::http://127.0.0.1:$closed_port" &&
  expect_in upstream-down "unreachable after 2 attempt(s)" &&
  expect_in upstream-down "attempt 1/2" # transport errors ARE retried

# 7. 401/403 are NOT retried.
run no-retry-on-403 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/acl" &&
  expect_not_in no-retry-on-403 "retrying"

# 8. A 200 that is not a cache (captive portal) is not "OK".
run portal 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/portal" &&
  expect_in portal "not a nix-cache-info document"

# 9. Wrong cache name.
run missing 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_SUBSTITUTERS="$base/nope" &&
  expect_in missing "HTTP 404"

# 10. Non-HTTP substituters are skipped, not failed.
run non-http 0 SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok s3://bucket file:///tmp/cache" &&
  expect_in non-http "skipping non-HTTP substituter s3://bucket"

# 11. off / invalid mode.
run off 0 SETUP_NIX_PROBE_MODE=off SETUP_NIX_PROBE_SUBSTITUTERS="$base/acl" &&
  expect_in off "disabled (mode=off)"
run bad-mode 1 SETUP_NIX_PROBE_MODE=sometimes SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok" &&
  expect_in bad-mode "must be one of fail, warn, off"

# 12. A transient 5xx is retried with backoff and then succeeds.
run flaky 0 SETUP_NIX_PROBE_ATTEMPTS=5 SETUP_NIX_PROBE_MODE=fail \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/flaky" &&
  expect_in flaky "attempt 1/5: HTTP 502" && expect_in flaky "attempt 2/5: HTTP 502" &&
  expect_in flaky "OK  $base/flaky"

# 13. Warn mode prunes unusable caches from nix.conf (and only them, only on
#     the substituters line); fail mode leaves it alone.
conf="$work/nix.conf"
write_conf() {
  printf '%s\n' "  fallback = true" \
    "  substituters = $base/ok $base/acl/ $base/private" \
    "  trusted-public-keys = a:1 b:2" \
    "  netrc-file = /x" >"$conf"
}
write_conf
run prune 0 SETUP_NIX_PROBE_NIX_CONF="$conf" SETUP_NIX_PROBE_NETRC="$good_netrc" \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl/ $base/private" &&
  expect_in prune "removed from $conf: $base/acl" &&
  out="$(<"$conf")" &&
  expect_in prune "  substituters = $base/ok $base/private"$'\n' &&
  expect_not_in prune "$base/acl" &&
  expect_in prune "  trusted-public-keys = a:1 b:2" &&
  expect_in prune "  fallback = true"
# The same prune on the `extra-substituters` line setup-nix now writes, and
# never on a line that merely ends in "substituters" (trusted-substituters).
printf '%s\n' "  extra-substituters = $base/ok $base/acl/" \
  "  trusted-substituters = $base/acl/" >"$conf"
run prune-extra 0 SETUP_NIX_PROBE_NIX_CONF="$conf" SETUP_NIX_PROBE_NETRC="$good_netrc" \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl/" &&
  out="$(<"$conf")" &&
  expect_in prune-extra "  extra-substituters = $base/ok"$'\n' &&
  expect_in prune-extra "  trusted-substituters = $base/acl/"
write_conf
run no-prune-in-fail 1 SETUP_NIX_PROBE_MODE=fail SETUP_NIX_PROBE_NIX_CONF="$conf" \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl/" &&
  out="$(<"$conf")" && expect_in no-prune-in-fail "$base/acl/"

# 14. Missing curl is reported, not misread as an unusable cache.
rc=0
out="$(env -i PATH="$nocurlbin" HOME="$work" SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok" \
  "$nocurlbin/bash" "$probe" 2>&1)" || rc=$?
if [[ "$rc" == 1 ]]; then
  expect_in no-curl "curl is not on this runner's PATH"
else
  echo "FAIL [no-curl]: exit $rc"
  fail=$((fail + 1))
fi

# 15. Step summary gets a table row per cache.
summary_file="$work/summary.md"
run summary 0 GITHUB_STEP_SUMMARY="$summary_file" SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl" &&
  out="$(cat "$summary_file")" &&
  expect_in summary "| \`$base/ok\` | OK |" &&
  expect_in summary "| \`$base/acl\` | WARN (removed from substituters) — HTTP 403"

# 16. On a GitHub-hosted runner a private cache is probed ONCE: no retry, no
#     backoff (hosted runners never reach the NetBird-gated cache, and five
#     attempts cost 1 min 10 s). Self-hosted runners, and a caller that names
#     no environment, keep every attempt. The upstream cache keeps its retries
#     everywhere.
dead="http://127.0.0.1:$closed_port/private-cache"
run hosted-once 0 SETUP_NIX_PROBE_RUNNER_ENVIRONMENT=github-hosted SETUP_NIX_PROBE_ATTEMPTS=3 \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $dead" &&
  expect_in hosted-once "$dead is probed once" &&
  expect_in hosted-once "unreachable after 1 attempt(s)" &&
  expect_not_in hosted-once "retrying" &&
  expect_in hosted-once "::warning title=Binary cache unusable::$dead"
for environment in self-hosted ""; do
  name="all-attempts-${environment:-unset}"
  run "$name" 0 SETUP_NIX_PROBE_RUNNER_ENVIRONMENT="$environment" SETUP_NIX_PROBE_ATTEMPTS=3 \
    SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $dead" &&
    expect_in "$name" "attempt 1/3" && expect_in "$name" "attempt 2/3" &&
    expect_in "$name" "unreachable after 3 attempt(s)" &&
    expect_not_in "$name" "probed once"
done
run hosted-upstream-retried 1 SETUP_NIX_PROBE_RUNNER_ENVIRONMENT=github-hosted \
  SETUP_NIX_PROBE_UPSTREAM="http://127.0.0.1:$closed_port" \
  SETUP_NIX_PROBE_SUBSTITUTERS="http://127.0.0.1:$closed_port" &&
  expect_in hosted-upstream-retried "attempt 1/2" &&
  expect_in hosted-upstream-retried "unreachable after 2 attempt(s)" &&
  expect_not_in hosted-upstream-retried "probed once"

# 17. Outputs for setup-reprobuild: what was removed, and the substituters Nix
#     reports afterwards. `nix` is a stand-in that answers `config show
#     substituters`; without nix on PATH the remaining list is empty
#     (unknown), and a probe that removed nothing says so with an empty value.
nixbin="$work/nixbin"
mkdir -p "$nixbin"
for tool in bash curl mktemp head tr sleep; do
  ln -s "$(command -v "$tool")" "$nixbin/$tool"
done
printf '#!%s\ncase "$*" in *"config show substituters") printf "%%s\\n" "$STUB_SUBSTITUTERS" ;; *) exit 1 ;; esac\n' \
  "$(command -v bash)" >"$nixbin/nix"
chmod +x "$nixbin/nix"
output_file="$work/github-output"
write_conf
: >"$output_file"
rc=0
out="$(env -i PATH="$nixbin" HOME="$work" SETUP_NIX_PROBE_UPSTREAM="$base/ok" \
  SETUP_NIX_PROBE_ATTEMPTS=1 SETUP_NIX_PROBE_BACKOFF=0 SETUP_NIX_PROBE_CONNECT_TIMEOUT=2 \
  SETUP_NIX_PROBE_MAX_TIME=5 GITHUB_OUTPUT="$output_file" SETUP_NIX_PROBE_NIX_CONF="$conf" \
  SETUP_NIX_PROBE_NETRC="$good_netrc" STUB_SUBSTITUTERS="$base/ok $base/private" \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl/ $base/private" bash "$probe" 2>&1)" || rc=$?
if [[ "$rc" == 0 ]]; then
  out="$(<"$output_file")"$'\n'
  expect_in outputs "removed-substituters=$base/acl"$'\n'
  expect_in outputs "remaining-substituters=$base/ok $base/private"$'\n'
else
  echo "FAIL [outputs]: exit $rc"
  printf '%s\n' "$out" | sed 's/^/    /'
  fail=$((fail + 1))
fi
write_conf
: >"$output_file"
run outputs-no-nix 0 GITHUB_OUTPUT="$output_file" SETUP_NIX_PROBE_NIX_CONF="$conf" \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok $base/acl/" &&
  out="$(<"$output_file")"$'\n' &&
  expect_in outputs-no-nix "removed-substituters=$base/acl"$'\n' &&
  expect_in outputs-no-nix $'\n'"remaining-substituters="$'\n'
: >"$output_file"
run outputs-none-removed 0 GITHUB_OUTPUT="$output_file" SETUP_NIX_PROBE_NIX_CONF="$conf" \
  SETUP_NIX_PROBE_SUBSTITUTERS="$base/ok" &&
  out="$(<"$output_file")"$'\n' &&
  expect_in outputs-none-removed "removed-substituters="$'\n'

echo "probe-substituters-test: $pass assertion(s) passed, $fail failed"
[[ "$fail" -eq 0 ]]
