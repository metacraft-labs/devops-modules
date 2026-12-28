#!/usr/bin/env bash
# Contract test for ../read-locked-nix-pin.sh.
#
# Real: the script, both of its lock readers (python3, and nix-instantiate for
# a runner that has Nix but no python3) reading real flake.lock files (scratch
# ones, and this repository's own), and curl over file:// from a scratch
# mirror laid out as raw.githubusercontent.com is. Stubbed: `sleep`, which
# records the backoff. Wrapped: `curl`, which records each URL and then runs
# the real curl, so a refusal can be shown to come before any download. Each
# failure case is paired with one that must succeed.
# A reader whose tool is not on PATH is reported as skipped, never as passed.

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
real_curl="$(command -v curl)"
{ printf '#!%s\n' "$BASH"; printf '%s\n' 'printf "%s\n" "$*" >>"$STUB_DIR/curls"'; printf 'exec %q "$@"\n' "$real_curl"; } >"$tmp/bin/curl"
chmod +x "$tmp/bin/curl"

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
# Values that a reader could print as more or fewer than three fields, each
# built to move `../..` segments into the rev the URL is made from. The `?`
# turns the rest of the URL into a query, which a file:// URL ignores. JSON
# escapes, so `\n` below is a newline in the parsed value.
evil='../../evil/fork/main/pins/nix.json?'
lock "$tmp/repo-space-newline.lock" '"mga"' github metacraft-labs "metacraft-github-actions $evil\\n"
lock "$tmp/repo-space.lock" '"mga"' github metacraft-labs "metacraft-github-actions $evil"
lock "$tmp/owner-newline.lock" '"mga"' github "metacraft-labs metacraft-github-actions $evil\\nx"
lock "$tmp/rev-junk.lock" '"mga"' github metacraft-labs metacraft-github-actions "$rev/../../../evil/fork/main/pins/nix.json?"
# Each lock above that names another repository has a pin waiting in the
# mirror, so only the owner and repo check can make it fail. On a
# case-insensitive file system (macOS) Metacraft-Labs is the same directory as
# metacraft-labs, which already holds the pin.
for other in someone-else/metacraft-github-actions metacraft-labs/metacraft-github-actions-fork Metacraft-Labs/metacraft-github-actions; do
  mkdir -p "$tmp/mirror/$other/$rev/pins"
  [ -e "$tmp/mirror/$other/$rev/pins/nix.json" ] ||
    cp "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/mirror/$other/$rev/pins/"
done
# And a valid pin where those crafted values would lead the download, so a
# missing file cannot explain their refusal. Control: the mirror serves it at
# the URL the rev-junk lock would build.
mkdir -p "$tmp/mirror/evil/fork/main/pins"
cp "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/mirror/evil/fork/main/pins/"
"$real_curl" -fsS -o "$tmp/evil.json" "file://$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/../../../evil/fork/main/pins/nix.json?/pins/nix.json" &&
  cmp -s "$tmp/evil.json" "$tmp/mirror/evil/fork/main/pins/nix.json" && check "control: the mirror serves a pin at the crafted path" ok || check "control: the mirror serves a pin at the crafted path" bad

# run <lock> [optional]: exit status in $rc, output in $tmp/out. The reader
# is $parser (python3 or nix); RUN_PATH replaces the stub directory's PATH.
parser=""
run() {
  rm -rf "$tmp/runner"
  mkdir -p "$tmp/runner"
  : >"$tmp/runner/output"
  : >"$tmp/sleeps"
  : >"$tmp/curls"
  rc=0
  env PATH="$tmp/bin:${RUN_PATH:-$PATH}" STUB_DIR="$tmp" RUNNER_TEMP="$tmp/runner" \
    GITHUB_OUTPUT="$tmp/runner/output" SETUP_NIX_FLAKE_LOCK="$1" \
    SETUP_NIX_PIN_BASE_URL="file://$tmp/mirror" SETUP_NIX_PIN_OPTIONAL="${2:-false}" \
    SETUP_NIX_PIN_ATTEMPTS=2 SETUP_NIX_PIN_DELAY=1 SETUP_NIX_LOCK_PARSER="$parser" \
    "$BASH" "$script" >"$tmp/out" 2>&1 || rc=$?
}
output() { sed -n "s/^$1=//p" "$tmp/runner/output"; }

# The lock cases, once per reader.
lock_cases() {
  # 1. The pin at the locked revision is downloaded and handed on.
  run "$tmp/direct.lock"
  [ "$rc" -eq 0 ] && [ "$(output rev)" = "$rev" ] && check "$parser: the locked revision is read" ok || { check "$parser: the locked revision is read" bad; cat "$tmp/out"; }
  cmp -s "$(output file)" "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" && check "$parser: the pin at that revision is downloaded" ok || check "$parser: the pin at that revision is downloaded" bad

  # 2. A `follows` input resolves to the node it follows.
  run "$tmp/follows.lock"
  [ "$rc" -eq 0 ] && [ "$(output rev)" = "$rev" ] && check "$parser: a follows input is resolved" ok || check "$parser: a follows input is resolved" bad

  # 3. Negative controls: no locked github input, or no pin at that revision.
  run "$tmp/path.lock"
  [ "$rc" -ne 0 ] && grep -q 'is not a locked github input' "$tmp/out" && [ -z "$(output file)" ] && check "$parser: a non-github input fails" ok || check "$parser: a non-github input fails" bad
  run "$tmp/absent.lock"
  [ "$rc" -ne 0 ] && check "$parser: an input that resolves to nothing fails" ok || check "$parser: an input that resolves to nothing fails" bad
  # A lock naming another repository fails, even when that repository has a pin.
  for case in "owner:another owner" "repo:another repository" "case:an owner differing only in case"; do
    run "$tmp/${case%%:*}.lock"
    [ "$rc" -ne 0 ] && grep -q '::error::.*the Nix pin is read only from metacraft-labs/metacraft-github-actions' "$tmp/out" && [ -z "$(output file)" ] && check "$parser: ${case#*:} fails" ok || { check "$parser: ${case#*:} fails" bad; cat "$tmp/out"; }
  done
  for case in "upper-rev:an upper-case revision" "short-rev:a short revision"; do
    run "$tmp/${case%%:*}.lock"
    [ "$rc" -ne 0 ] && grep -q 'is not a locked github input' "$tmp/out" && [ -z "$(output file)" ] && check "$parser: ${case#*:} fails" ok || check "$parser: ${case#*:} fails" bad
  done
  # Values that would split into other fields are refused before any download,
  # by the reader or by the script's checks on what it splits back.
  for case in "repo-space-newline:a repo holding a space and a newline" "repo-space:a repo holding a space" \
    "owner-newline:an owner holding a newline" "rev-junk:a rev with trailing text"; do
    run "$tmp/${case%%:*}.lock"
    [ "$rc" -ne 0 ] && grep -q '^::error::' "$tmp/out" &&
      grep -Eq 'is not a locked github input|more than one line|fields, not owner, repo and rev|the Nix pin is read only from|is not 40 lowercase hex digits' "$tmp/out" &&
      [ ! -s "$tmp/curls" ] && [ -z "$(output file)" ] && check "$parser: ${case#*:} is refused before any download" ok ||
      { check "$parser: ${case#*:} is refused before any download" bad; cat "$tmp/out"; }
  done

  mv "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/moved.json"
  run "$tmp/direct.lock"
  [ "$rc" -ne 0 ] && grep -q 'cannot download the Nix pin' "$tmp/out" && [ -z "$(output file)" ] && check "$parser: a revision without the pin fails" ok || check "$parser: a revision without the pin fails" bad
  [ "$(tr '\n' ' ' <"$tmp/sleeps")" = "1 " ] && check "$parser: the download is retried" ok || check "$parser: the download is retried" bad

  # 4. When the runner already has Nix, a failure only warns.
  run "$tmp/direct.lock" true
  [ "$rc" -eq 0 ] && grep -q '::warning::' "$tmp/out" && [ -z "$(output file)" ] && check "$parser: optional: a failure warns and succeeds" ok || check "$parser: optional: a failure warns and succeeds" bad
  run "$tmp/owner.lock" true
  [ "$rc" -eq 0 ] && grep -q '::warning::.*the Nix pin is read only from' "$tmp/out" && [ -z "$(output file)" ] && check "$parser: optional: another owner warns and hands on no pin" ok || check "$parser: optional: another owner warns and hands on no pin" bad
  mv "$tmp/moved.json" "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json"
  run "$tmp/direct.lock" true
  [ "$rc" -eq 0 ] && [ -n "$(output file)" ] && ! grep -q '::warning::' "$tmp/out" && check "$parser: optional: a success is the same as required" ok || check "$parser: optional: a success is the same as required" bad
  run "$tmp/direct.lock"
  grep -q "read with $parser" "$tmp/out" && check "$parser: that reader read the lock" ok || check "$parser: that reader read the lock" bad
}

have_python3=false have_nix=false
command -v python3 >/dev/null 2>&1 && have_python3=true
command -v nix-instantiate >/dev/null 2>&1 && have_nix=true
for parser in python3 nix; do
  tool=$parser
  [ "$parser" = nix ] && tool=nix-instantiate
  if command -v "$tool" >/dev/null 2>&1; then
    lock_cases
  else
    echo "skip - $parser: $tool is not on PATH, so its reader was not tested"
  fi
done
parser=""

# 4b. Without a forced reader: python3 when it is on PATH; Nix when only Nix
# is; and a clear failure with neither. A PATH holding only the tools the
# script needs, so python3 is absent whatever the host has.
mkdir -p "$tmp/nopy" "$tmp/neither"
for tool in curl dirname mkdir rm nix-instantiate; do
  if found="$(command -v "$tool")"; then
    ln -s "$found" "$tmp/nopy/$tool"
    [ "$tool" = nix-instantiate ] || ln -s "$found" "$tmp/neither/$tool"
  fi
done
if [ "$have_nix" = true ]; then
  RUN_PATH="$tmp/nopy" run "$tmp/direct.lock"
  [ "$rc" -eq 0 ] && [ "$(output rev)" = "$rev" ] && grep -q 'read with nix' "$tmp/out" && check "no python3 on PATH: Nix reads the lock" ok || { check "no python3 on PATH: Nix reads the lock" bad; cat "$tmp/out"; }
  RUN_PATH="$tmp/nopy" run "$tmp/owner.lock"
  [ "$rc" -ne 0 ] && grep -q 'the Nix pin is read only from' "$tmp/out" && check "no python3 on PATH: another owner still fails" ok || check "no python3 on PATH: another owner still fails" bad
else
  echo "skip - nix-instantiate is not on PATH, so the fallback reader was not tested"
fi
RUN_PATH="$tmp/neither" run "$tmp/direct.lock"
[ "$rc" -ne 0 ] && grep -q 'needs python3 or nix-instantiate' "$tmp/out" && [ -z "$(output file)" ] && check "neither python3 nor Nix: fails and names both" ok || check "neither python3 nor Nix: fails and names both" bad
RUN_PATH="$tmp/neither" run "$tmp/direct.lock" true
[ "$rc" -eq 0 ] && grep -q '::warning::.*needs python3 or nix-instantiate' "$tmp/out" && check "neither python3 nor Nix, optional: warns" ok || check "neither python3 nor Nix, optional: warns" bad
if [ "$have_python3" = true ]; then
  run "$tmp/direct.lock"
  [ "$rc" -eq 0 ] && grep -q 'read with python3' "$tmp/out" && check "python3 on PATH is used by default" ok || check "python3 on PATH is used by default" bad
fi

# 4c. The action makes the pin optional only when no later step needs it: the
# steps that take the pin's Nixpkgs are the two whose conditions the
# expression negates. A third such step, or a changed condition, fails here.
action="$here/../action.yml"
# shellcheck disable=SC2016 # GitHub's ${{ ... }}, not the shell's.
want_optional="        SETUP_NIX_PIN_OPTIONAL: \${{ steps.check-nix.outputs.has_nix == 'true' && (inputs.attic-token == '' || inputs.attic-cache == '') && inputs.devshell == '' && !fromJSON(inputs.use-direnv || 'false') }}"
[ "$(sed -n '/^      id: nix-pin$/,/^      run: /p' "$action" | grep -cxF -- "$want_optional")" = 1 ] && [ "$(grep -c 'SETUP_NIX_PIN_OPTIONAL:' "$action")" = 1 ] &&
  check "action.yml: the pin is optional only when no later step needs it" ok || check "action.yml: the pin is optional only when no later step needs it" bad
name="" cond="" users=""
while IFS= read -r line; do
  trimmed="${line#"${line%%[![:space:]]*}"}"
  case "$line" in
    "    - "*) name="${line#    - name: }" cond="" ;;
    "      if: "*) cond="${line#      if: }" ;;
    *'pinned-nix.sh" nixpkgs'* | *'pinned-nix.sh nixpkgs'*) [ "${trimmed#\#}" = "$trimmed" ] && users="$users$name: $cond"$'\n' ;;
  esac
done <"$action"
# shellcheck disable=SC2016
want_users='Start Attic watch-store: ${{ inputs.attic-token != '"''"' && inputs.attic-cache != '"''"' }}
Activate the Nix DevShell: ${{ fromJSON(inputs.use-direnv || '"'false'"') || inputs.devshell != '"''"' }}
'
[ "$users" = "$want_users" ] && check "action.yml: the steps that need the pin are the two it is required for" ok || { check "action.yml: the steps that need the pin are the two it is required for" bad; printf '%s' "$users"; }

# 5. This repository's own flake.lock locks metacraft-github-actions so.
repo_lock="$here/../../../flake.lock"
if [ -r "$repo_lock" ]; then
  if [ "$have_python3" = true ]; then
    want="$(python3 -I -c 'import json, sys; l = json.load(open(sys.argv[1])); print(l["nodes"][l["nodes"]["root"]["inputs"]["metacraft-github-actions"]]["locked"]["rev"])' "$repo_lock")"
  else
    # shellcheck disable=SC2016 # Nix's ${...}, not the shell's.
    want="$(nix-instantiate --eval --strict --json --argstr f "$repo_lock" --expr '{ f }: let l = builtins.fromJSON (builtins.readFile f); in l.nodes.${l.nodes.${l.root}.inputs.metacraft-github-actions}.locked.rev' | tr -d '"')"
  fi
  mkdir -p "$tmp/mirror/metacraft-labs/metacraft-github-actions/$want/pins"
  cp "$tmp/mirror/metacraft-labs/metacraft-github-actions/$rev/pins/nix.json" "$tmp/mirror/metacraft-labs/metacraft-github-actions/$want/pins/"
  run "$repo_lock"
  [ "$rc" -eq 0 ] && [ "$(output rev)" = "$want" ] && check "this repository's flake.lock names metacraft-github-actions $want" ok || { check "this repository's flake.lock names metacraft-github-actions" bad; cat "$tmp/out"; }
fi

exit "$fail"
