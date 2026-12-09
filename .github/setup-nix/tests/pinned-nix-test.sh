#!/usr/bin/env bash
# Contract test for ../pinned-nix.sh.
#
# Real: the script, curl (over file:// URLs into a scratch mirror laid out as
# releases.nixos.org is), the hashing tool and the pin files, which the cases
# write. Stubbed, and why: `nix` (the cases need a Nix of a chosen version on
# PATH, and installing one is not something a test may do) and `sleep`
# (records the backoff instead of spending it). Every failure case is paired
# with the case that must succeed, so a script that always passes or always
# fails cannot pass this suite: a wrong version or a wrong hash must fail.
#
# With SETUP_NIX_REAL_PIN set to a real pins/nix.json, the script must also
# read that file for every system setup-nix installs on (no download).
#
# This file is kept byte-identical in metacraft-labs/devops-modules
# (.github/setup-nix/tests) and metacraft-labs/metacraft-github-actions
# (setup-nix/tests).

# `A && check .. ok || check .. bad` is intended: check always returns 0, so
# the `bad` branch runs exactly when A fails.
# shellcheck disable=SC2015

set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../pinned-nix.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT
fail=0
check() { if [ "$2" = ok ]; then echo "ok   - $1"; else echo "FAIL - $1"; fail=1; fi; }

stubs="$tmp/bin"
mkdir -p "$stubs"
# Stubs run this bash: the Nix build sandbox has no /usr/bin/env.
stub() { { printf '#!%s\n' "$BASH"; cat; } >"$1"; chmod +x "$1"; }
stub "$stubs/sleep" <<'EOF'
echo "$1" >>"$STUB_DIR/sleeps"
EOF
# A Nix that reports $STUB_NIX_VERSION, in the format upstream Nix uses.
mkdir -p "$tmp/nixbin"
stub "$tmp/nixbin/nix" <<'EOF'
[ "$1" = --version ] || exit 64
[ -n "$STUB_NIX_VERSION" ] || exit 1
echo "nix (Nix) $STUB_NIX_VERSION"
EOF

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# A mirror holding nix-9.9.9 for x86_64-linux and aarch64-darwin. The bytes
# are not a real tarball: the script verifies the hash, the installer reads
# the archive.
mirror="$tmp/mirror"
mkdir -p "$mirror/nix-9.9.9"
for system in x86_64-linux aarch64-darwin; do
  printf 'tarball of nix 9.9.9 for %s\n' "$system" >"$mirror/nix-9.9.9/nix-9.9.9-$system.tar.xz"
done
good_linux="$(sha256_of "$mirror/nix-9.9.9/nix-9.9.9-x86_64-linux.tar.xz")"
good_darwin="$(sha256_of "$mirror/nix-9.9.9/nix-9.9.9-aarch64-darwin.tar.xz")"

# write_pin <file> <version> <x86_64-linux sha> [tool] [schema]
write_pin() {
  cat >"$1" <<EOF
{
  "schema": ${5:-1},
  "tool": "${4:-nix}",
  "owner": "NixOS",
  "repo": "nix",
  "rev": "0123456789abcdef0123456789abcdef01234567",
  "narHash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
  "flake": false,
  "version": "$2",
  "kind": "tag",
  "tarballs": {
    "x86_64-linux": "$3",
    "aarch64-darwin": "$good_darwin"
  }
}
EOF
}
write_pin "$tmp/good.json" 9.9.9 "$good_linux"

# run <mode> <pin> [system]: the script with a fresh RUNNER_TEMP and output
# file; its exit status in $rc, its output in $tmp/out.
run() {
  rm -rf "$tmp/runner"
  mkdir -p "$tmp/runner"
  : >"$tmp/runner/output"
  : >"$tmp/sleeps"
  rc=0
  env PATH="$stubs:$PATH" STUB_DIR="$tmp" RUNNER_TEMP="$tmp/runner" \
    GITHUB_OUTPUT="$tmp/runner/output" SETUP_NIX_NIX_PIN="$2" \
    SETUP_NIX_SYSTEM="${3:-x86_64-linux}" SETUP_NIX_PINNED_NIX_BASE_URL="file://$mirror" \
    SETUP_NIX_PINNED_NIX_ATTEMPTS=3 SETUP_NIX_PINNED_NIX_DELAY=1 \
    bash "$script" "$1" >"$tmp/out" 2>&1 || rc=$?
}
output() { sed -n "s/^$1=//p" "$tmp/runner/output"; }
downloaded="$tmp/runner/setup-nix-pinned-nix/nix-9.9.9-x86_64-linux.tar.xz"

# 1. fetch: the pinned tarball is downloaded, verified and handed on.
run fetch "$tmp/good.json"
[ "$rc" -eq 0 ] && check "fetch: a tarball that hashes as pinned succeeds" ok || { check "fetch: a tarball that hashes as pinned succeeds" bad; cat "$tmp/out"; }
[ "$(output path)" = "$downloaded" ] && check "fetch: path names the download" ok || check "fetch: path names the download" bad
[ "$(output version)" = 9.9.9 ] && [ "$(output system)" = x86_64-linux ] && check "fetch: version and system are output" ok || check "fetch: version and system are output" bad
cmp -s "$downloaded" "$mirror/nix-9.9.9/nix-9.9.9-x86_64-linux.tar.xz" && check "fetch: the download is the mirror's file" ok || check "fetch: the download is the mirror's file" bad
[ ! -e "$downloaded.part" ] && check "fetch: no partial file is left" ok || check "fetch: no partial file is left" bad

# 1b. The same pin selects each system's own tarball.
run fetch "$tmp/good.json" aarch64-darwin
[ "$rc" -eq 0 ] && cmp -s "$(output path)" "$mirror/nix-9.9.9/nix-9.9.9-aarch64-darwin.tar.xz" && check "fetch: another system gets its own tarball" ok || check "fetch: another system gets its own tarball" bad

# 2. Negative control: a wrong hash fails and leaves nothing to install.
write_pin "$tmp/bad-hash.json" 9.9.9 "$(printf '0%.0s' {1..64})"
run fetch "$tmp/bad-hash.json"
[ "$rc" -ne 0 ] && check "fetch: a tarball that hashes otherwise fails" ok || check "fetch: a tarball that hashes otherwise fails" bad
grep -q "hashes to $good_linux, but the pin says" "$tmp/out" && check "fetch: the failure names both hashes" ok || check "fetch: the failure names both hashes" bad
[ -z "$(ls -A "$tmp/runner/setup-nix-pinned-nix" 2>/dev/null)" ] && [ -z "$(output path)" ] && check "fetch: a wrong hash leaves no file and no path" ok || check "fetch: a wrong hash leaves no file and no path" bad

# 3. Negative control: a wrong version is another URL; the mirror has none.
write_pin "$tmp/bad-version.json" 9.9.8 "$good_linux"
run fetch "$tmp/bad-version.json"
[ "$rc" -ne 0 ] && grep -q 'cannot download the pinned Nix 9.9.8' "$tmp/out" && check "fetch: a version the mirror lacks fails" ok || check "fetch: a version the mirror lacks fails" bad
[ "$(tr '\n' ' ' <"$tmp/sleeps")" = "1 2 " ] && check "fetch: the download is retried with doubling backoff" ok || check "fetch: the download is retried with doubling backoff" bad

# 4. A pin with no tarball for this system fails rather than install another Nix.
run fetch "$tmp/good.json" aarch64-linux
[ "$rc" -ne 0 ] && grep -q 'no tarball SHA-256 for aarch64-linux' "$tmp/out" && check "fetch: a system the pin lacks fails" ok || check "fetch: a system the pin lacks fails" bad

# 5. Only a schema 1 Nix pin is read.
write_pin "$tmp/other-tool.json" 9.9.9 "$good_linux" reprobuild
run fetch "$tmp/other-tool.json"
[ "$rc" -ne 0 ] && grep -q 'is not the Nix pin' "$tmp/out" && check "fetch: another tool's pin is refused" ok || check "fetch: another tool's pin is refused" bad
write_pin "$tmp/schema-2.json" 9.9.9 "$good_linux" nix 2
run fetch "$tmp/schema-2.json"
[ "$rc" -ne 0 ] && grep -q 'not a schema 1 pin' "$tmp/out" && check "fetch: another schema is refused" ok || check "fetch: another schema is refused" bad
run fetch "$tmp/missing.json"
[ "$rc" -ne 0 ] && grep -q 'cannot read the Nix pin' "$tmp/out" && check "fetch: a missing pin fails" ok || check "fetch: a missing pin fails" bad

# 6. describe prints the selection and downloads nothing.
run describe "$tmp/good.json"
[ "$rc" -eq 0 ] && [ "$(cat "$tmp/out")" = "9.9.9 x86_64-linux $good_linux file://$mirror/nix-9.9.9/nix-9.9.9-x86_64-linux.tar.xz" ] && check "describe: version, system, hash and URL" ok || { check "describe: version, system, hash and URL" bad; cat "$tmp/out"; }
[ ! -e "$tmp/runner/setup-nix-pinned-nix" ] && check "describe: downloads nothing" ok || check "describe: downloads nothing" bad

# 6b. Without SETUP_NIX_SYSTEM, the runner's own system is selected.
rc=0
own="$(env SETUP_NIX_NIX_PIN="$tmp/good.json" SETUP_NIX_PINNED_NIX_BASE_URL="file://$mirror" bash "$script" describe 2>&1)" || rc=$?
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64 | Linux-amd64) want=x86_64-linux ;;
  Darwin-arm64 | Darwin-aarch64) want=aarch64-darwin ;;
  *) want="" ;;
esac
if [ -n "$want" ]; then
  [ "$rc" -eq 0 ] && [ "$(cut -d' ' -f2 <<<"$own")" = "$want" ] && check "describe: this runner's system is detected ($want)" ok || check "describe: this runner's system is detected ($want)" bad
else
  [ "$rc" -ne 0 ] && check "describe: a system the test pin lacks fails ($(uname -s) $(uname -m))" ok || check "describe: a system the test pin lacks fails ($(uname -s) $(uname -m))" bad
fi

# 7. check: the installed Nix must be the pinned version.
run fetch "$tmp/good.json"
PATH="$tmp/nixbin:$PATH" STUB_NIX_VERSION=9.9.9 run check "$tmp/good.json"
[ "$rc" -eq 0 ] && check "check: the pinned version passes" ok || { check "check: the pinned version passes" bad; cat "$tmp/out"; }
[ ! -e "$tmp/runner/setup-nix-pinned-nix" ] && check "check: the download is removed" ok || check "check: the download is removed" bad
PATH="$tmp/nixbin:$PATH" STUB_NIX_VERSION=9.9.8 run check "$tmp/good.json"
[ "$rc" -ne 0 ] && grep -q 'is 9.9.8, not the pinned 9.9.9' "$tmp/out" && check "check: another version fails" ok || check "check: another version fails" bad
PATH="$tmp/nixbin:$PATH" STUB_NIX_VERSION="" run check "$tmp/good.json"
[ "$rc" -ne 0 ] && check "check: a Nix that reports no version fails" ok || check "check: a Nix that reports no version fails" bad

# 8. report: a preinstalled Nix is compared with the pin, never failed on.
PATH="$tmp/nixbin:$PATH" STUB_NIX_VERSION=9.9.9 run report "$tmp/good.json"
[ "$rc" -eq 0 ] && grep -q 'is 9.9.9, the pinned version' "$tmp/out" && ! grep -q '::warning::' "$tmp/out" && check "report: the pinned version, no warning" ok || check "report: the pinned version, no warning" bad
PATH="$tmp/nixbin:$PATH" STUB_NIX_VERSION=9.9.8 run report "$tmp/good.json"
[ "$rc" -eq 0 ] && grep -q '::warning::.*is 9.9.8, not the pinned 9.9.9' "$tmp/out" && check "report: another version warns and succeeds" ok || check "report: another version warns and succeeds" bad
PATH="$tmp/nixbin:$PATH" STUB_NIX_VERSION=9.9.9 run report "$tmp/missing.json"
[ "$rc" -eq 0 ] && grep -q '::warning::' "$tmp/out" && check "report: an unreadable pin warns and succeeds" ok || check "report: an unreadable pin warns and succeeds" bad

# 9. Usage.
run bogus "$tmp/good.json"
[ "$rc" -eq 2 ] && check "an unknown mode is a usage error" ok || check "an unknown mode is a usage error" bad

# 10. The real pin, when given: readable for every system setup-nix installs on.
if [ -n "${SETUP_NIX_REAL_PIN:-}" ]; then
  for system in x86_64-linux aarch64-linux aarch64-darwin; do
    rc=0
    line="$(env SETUP_NIX_NIX_PIN="$SETUP_NIX_REAL_PIN" SETUP_NIX_SYSTEM="$system" bash "$script" describe 2>&1)" || rc=$?
    re="^[0-9]+\.[0-9]+\.[0-9]+ $system [0-9a-f]{64} https://releases\.nixos\.org/nix/nix-[0-9.]+/nix-[0-9.]+-$system\.tar\.xz$"
    [ "$rc" -eq 0 ] && [[ $line =~ $re ]] && check "the real pin names a tarball for $system" ok || { check "the real pin names a tarball for $system" bad; echo "$line"; }
  done
fi

# 11. The action runs the script around its install, in that order.
action="$here/../action.yml"
fetch_at="$(grep -n 'pinned-nix.sh" fetch' "$action" | head -1 | cut -d: -f1)"
install_at="$(grep -n 'uses: DeterminateSystems/nix-installer-action@' "$action" | head -1 | cut -d: -f1)"
check_at="$(grep -n 'pinned-nix.sh" check' "$action" | head -1 | cut -d: -f1)"
[ -n "$fetch_at" ] && [ -n "$install_at" ] && [ -n "$check_at" ] && [ "$fetch_at" -lt "$install_at" ] && [ "$install_at" -lt "$check_at" ] && check "action.yml fetches before the install and checks after it" ok || check "action.yml fetches before the install and checks after it" bad
[ "$(grep -c 'nix-package-url: ${{ steps.pinned-nix.outputs.path }}' "$action")" -eq 2 ] && check "action.yml hands the tarball to the install and its retry" ok || check "action.yml hands the tarball to the install and its retry" bad
grep -q 'pinned-nix.sh" report' "$action" && check "action.yml reports a preinstalled Nix against the pin" ok || check "action.yml reports a preinstalled Nix against the pin" bad

exit "$fail"
