#!/usr/bin/env bash
# Contract test for ../read-locked-nix-pin.sh.
#
# Real: the script, python3 reading real flake.lock files (scratch ones, and
# this repository's own), and curl over file:// from a scratch mirror laid
# out as raw.githubusercontent.com is. Stubbed: `sleep`, which records the
# backoff. Each failure case is paired with one that must succeed.

# `A && check .. ok || check .. bad` is intended: check always returns 0, so
# the `bad` branch runs exactly when A fails.
# shellcheck disable=SC2015

set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../read-locked-nix-pin.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT
fail=0
check() { if [ "$2" = ok ]; then echo "ok   - $1"; else echo "FAIL - $1"; fail=1; fi; }

mkdir -p "$tmp/bin"
{ printf '#!%s\n' "$BASH"; echo 'echo "$1" >>"$STUB_DIR/sleeps"'; } >"$tmp/bin/sleep"
chmod +x "$tmp/bin/sleep"

rev=0123456789abcdef0123456789abcdef01234567
mkdir -p "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins"
printf '{"schema": 1, "tool": "nix", "version": "9.9.9"}\n' \
  >"$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json"

# lock <file> <the root input's value as JSON> [locked type] [owner] [repo] [rev]
lock() {
  cat >"$1" <<EOF
{
  "nodes": {
    "mga": {
      "locked": {"lastModified": 1, "narHash": "sha256-x", "owner": "${4:-metacraft-labs}",
                 "repo": "${5:-metacraft-github-actions}", "rev": "${6:-$rev}", "type": "${3:-github}"},
      "original": {"owner": "metacraft-labs", "repo": "metacraft-github-actions", "type": "github"}
    },
    "root": {"inputs": {"metacraft-github-actions": $2, "other": "mga"}}
  },
  "root": "root",
  "version": 7
}
EOF
}
lock "$tmp/direct.lock" '"mga"'
lock "$tmp/follows.lock" '["other"]'
lock "$tmp/path.lock" '"mga"' path
lock "$tmp/absent.lock" '["nowhere"]'
lock "$tmp/owner.lock" '"mga"' github someone-else
lock "$tmp/repo.lock" '"mga"' github metacraft-labs metacraft-github-actions-fork
lock "$tmp/case.lock" '"mga"' github Metacraft-Labs
lock "$tmp/upper-rev.lock" '"mga"' github metacraft-labs metacraft-github-actions "$(tr a-f A-F <<<"$rev")"
lock "$tmp/short-rev.lock" '"mga"' github metacraft-labs metacraft-github-actions "${rev:0:12}"
# Each lock above that names another repository has a pin waiting in the
# mirror, so only the owner and repo check can make it fail.
for other in someone-else/metacraft-github-actions metacraft-labs/metacraft-github-actions-fork Metacraft-Labs/metacraft-github-actions; do
  mkdir -p "$tmp/mirror/$other/$rev/pins"
  cp "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/mirror/$other/$rev/pins/"
done

# run <lock> [optional]: exit status in $rc, output in $tmp/out.
run() {
  rm -rf "$tmp/runner"
  mkdir -p "$tmp/runner"
  : >"$tmp/runner/output"
  : >"$tmp/sleeps"
  rc=0
  env PATH="$tmp/bin:$PATH" STUB_DIR="$tmp" RUNNER_TEMP="$tmp/runner" \
    GITHUB_OUTPUT="$tmp/runner/output" SETUP_NIX_FLAKE_LOCK="$1" \
    SETUP_NIX_PIN_BASE_URL="file://$tmp/mirror" SETUP_NIX_PIN_OPTIONAL="${2:-false}" \
    SETUP_NIX_PIN_ATTEMPTS=2 SETUP_NIX_PIN_DELAY=1 \
    bash "$script" >"$tmp/out" 2>&1 || rc=$?
}
output() { sed -n "s/^$1=//p" "$tmp/runner/output"; }

# 1. The pin at the locked revision is downloaded and handed on.
run "$tmp/direct.lock"
[ "$rc" -eq 0 ] && [ "$(output rev)" = "$rev" ] && check "the locked revision is read" ok || { check "the locked revision is read" bad; cat "$tmp/out"; }
cmp -s "$(output file)" "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" && check "the pin at that revision is downloaded" ok || check "the pin at that revision is downloaded" bad

# 2. A `follows` input resolves to the node it follows.
run "$tmp/follows.lock"
[ "$rc" -eq 0 ] && [ "$(output rev)" = "$rev" ] && check "a follows input is resolved" ok || check "a follows input is resolved" bad

# 3. Negative controls: no locked github input, or no pin at that revision.
run "$tmp/path.lock"
[ "$rc" -ne 0 ] && grep -q 'is not a locked github input' "$tmp/out" && [ -z "$(output file)" ] && check "a non-github input fails" ok || check "a non-github input fails" bad
run "$tmp/absent.lock"
[ "$rc" -ne 0 ] && check "an input that resolves to nothing fails" ok || check "an input that resolves to nothing fails" bad
# A lock naming another repository fails, even when that repository has a pin.
for case in "owner:another owner" "repo:another repository" "case:an owner differing only in case"; do
  run "$tmp/${case%%:*}.lock"
  [ "$rc" -ne 0 ] && grep -q '::error::.*the Nix pin is read only from metacraft-labs/metacraft-github-actions' "$tmp/out" && [ -z "$(output file)" ] && check "${case#*:} fails" ok || { check "${case#*:} fails" bad; cat "$tmp/out"; }
done
for case in "upper-rev:an upper-case revision" "short-rev:a short revision"; do
  run "$tmp/${case%%:*}.lock"
  [ "$rc" -ne 0 ] && grep -q 'is not a locked github input' "$tmp/out" && [ -z "$(output file)" ] && check "${case#*:} fails" ok || check "${case#*:} fails" bad
done
mv "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/moved.json"
run "$tmp/direct.lock"
[ "$rc" -ne 0 ] && grep -q 'cannot download the Nix pin' "$tmp/out" && [ -z "$(output file)" ] && check "a revision without the pin fails" ok || check "a revision without the pin fails" bad
[ "$(tr '\n' ' ' <"$tmp/sleeps")" = "1 " ] && check "the download is retried" ok || check "the download is retried" bad

# 4. When the runner already has Nix, a failure only warns.
run "$tmp/direct.lock" true
[ "$rc" -eq 0 ] && grep -q '::warning::' "$tmp/out" && [ -z "$(output file)" ] && check "optional: a failure warns and succeeds" ok || check "optional: a failure warns and succeeds" bad
run "$tmp/owner.lock" true
[ "$rc" -eq 0 ] && grep -q '::warning::.*the Nix pin is read only from' "$tmp/out" && [ -z "$(output file)" ] && check "optional: another owner warns and hands on no pin" ok || check "optional: another owner warns and hands on no pin" bad
mv "$tmp/moved.json" "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json"
run "$tmp/direct.lock" true
[ "$rc" -eq 0 ] && [ -n "$(output file)" ] && ! grep -q '::warning::' "$tmp/out" && check "optional: a success is the same as required" ok || check "optional: a success is the same as required" bad

# 5. This repository's own flake.lock locks metacraft-github-actions so.
repo_lock="$here/../../../flake.lock"
if [ -r "$repo_lock" ]; then
  want="$(python3 -I -c 'import json, sys; l = json.load(open(sys.argv[1])); print(l["nodes"][l["nodes"]["root"]["inputs"]["metacraft-github-actions"]]["locked"]["rev"])' "$repo_lock")"
  mkdir -p "$tmp/mirror/metacraft-labs/metacraft-github-actions/$want/pins"
  cp "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/mirror/metacraft-labs/metacraft-github-actions/$want/pins/"
  run "$repo_lock"
  [ "$rc" -eq 0 ] && [ "$(output rev)" = "$want" ] && check "this repository's flake.lock names metacraft-github-actions $want" ok || { check "this repository's flake.lock names metacraft-github-actions" bad; cat "$tmp/out"; }
fi

exit "$fail"
