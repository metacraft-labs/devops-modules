#!/usr/bin/env bash
# The nix-diff job instantiates system derivations and then dix reads those
# .drv files. Nothing used to root them, so a garbage collection on a shared
# store deletes the derivation and dix fails with "no such file or directory".
#
# This runs against a throwaway local store (never the host store):
#   1. without the root step, nix-collect-garbage deletes the .drv files;
#   2. with the root step, the same collection leaves them, and the inputs
#      they reference, in place;
#   3. releasing the roots makes them collectable again;
#   4. the workflow roots before the comparison and releases with if: always().
#
# Invoke with bash so a store path without /usr/bin/env still runs:
#   bash .github/nix-diff/tests/gc-roots-test.sh

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../root-gc-roots.sh"
fixture="$here/fixture"
workflow="$here/../../workflows/reusable-nix-diff.yml"
action="$here/../action.yml"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp:?}"' EXIT

store="$tmp/store"
runner_temp="$tmp/runner-temp"
work="$tmp/flake"
mkdir -p "$store" "$runner_temp" "$tmp/home" "$work"
cp -a "$fixture/." "$work/"
chmod -R u+w "$work"

export HOME="$tmp/home"
export RUNNER_TEMP="$runner_temp"
unset NIX_REMOTE
export NIX_CONFIG
NIX_CONFIG="$(cat <<EOF
store = local?root=$store
experimental-features = nix-command flakes
substituters =
sandbox = false
build-users-group =
warn-dirty = false
EOF
)"

store_url="$(nix --extra-experimental-features nix-command config show store | tail -n 1)"
case "$store_url" in
  "local://?root=$store"|"local?root=$store") ;;
  *) fail "refusing to collect garbage: nix store is '$store_url', not the throwaway store" ;;
esac

attr_alpha="nixosConfigurations.alpha.config.system.build.toplevel"
attr_beta="nixosConfigurations.beta.config.system.build.toplevel"
ATTRIBUTES="$(cat <<EOF
- displayName: alpha
  attribute: ${attr_alpha}
- displayName: beta
  attribute: ${attr_beta}
EOF
)"
export ATTRIBUTES

physical() {
  printf '%s/nix/store/%s\n' "$store" "$(basename "$1")"
}

valid() {
  nix-store --check-validity "$1" >/dev/null 2>&1 && [ -e "$(physical "$1")" ]
}

# Every referenced store path, one per line. Empty if the derivation has none.
references_of() {
  nix-store --query --references "$1"
}

echo "== without a GC root, nix-collect-garbage deletes the derivations"
(
  cd "$work"
  drv_alpha="$(nix eval --accept-flake-config --raw ".#${attr_alpha}.drvPath")"
  drv_beta="$(nix eval --accept-flake-config --raw ".#${attr_beta}.drvPath")"
  [ "$drv_alpha" != "$drv_beta" ] || fail "the two machines evaluated to the same derivation"
  valid "$drv_alpha" || fail "alpha was not instantiated"
  valid "$drv_beta" || fail "beta was not instantiated"
  refs="$(references_of "$drv_alpha")"
  [ -n "$refs" ] || fail "the fixture derivation references nothing, so the test cannot see inputs survive"
  printf '%s\n' "$drv_alpha" > "$tmp/alpha.drv"
  printf '%s\n' "$drv_beta" > "$tmp/beta.drv"
  printf '%s\n' "$refs" > "$tmp/alpha.refs"
)
nix-collect-garbage
drv_alpha="$(cat "$tmp/alpha.drv")"
drv_beta="$(cat "$tmp/beta.drv")"
if valid "$drv_alpha" || valid "$drv_beta"; then
  fail "unrooted derivations survived nix-collect-garbage; the positive check would prove nothing"
fi
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  if valid "$ref"; then
    fail "unrooted input $ref survived nix-collect-garbage"
  fi
done < "$tmp/alpha.refs"
echo "ok   unrooted .drv files and their inputs were collected"

[ -f "$script" ] || fail "missing $script; the comparison has nothing that roots the derivations dix reads"

echo "== the root step keeps both derivations across nix-collect-garbage"
(
  cd "$work"
  bash "$script"
)
root_alpha="$RUNNER_TEMP/nix-diff-gc-roots/alpha"
root_beta="$RUNNER_TEMP/nix-diff-gc-roots/beta"
[ -L "$root_alpha" ] || fail "no indirect root for alpha at $root_alpha"
[ -L "$root_beta" ] || fail "no indirect root for beta at $root_beta"
[ ! -e "$RUNNER_TEMP/nix-diff-gc-roots/toplevel" ] || fail "roots were named by the shared basename toplevel, so only one machine is held"
# Record the paths dix will read before collecting. A later eval would
# recreate a deleted derivation and the check would pass for the wrong reason.
(
  cd "$work"
  nix path-info --derivation ".#${attr_alpha}" > "$tmp/alpha.drv"
  nix path-info --derivation ".#${attr_beta}" > "$tmp/beta.drv"
)
drv_alpha="$(cat "$tmp/alpha.drv")"
drv_beta="$(cat "$tmp/beta.drv")"
nix-store --query --requisites "$(readlink "$root_alpha")" | grep -qx "$drv_alpha" \
  || fail "the alpha root does not hold the derivation nix path-info --derivation reads"
nix-store --query --requisites "$(readlink "$root_beta")" | grep -qx "$drv_beta" \
  || fail "the beta root does not hold the derivation nix path-info --derivation reads"
[ "$drv_alpha" != "$drv_beta" ] || fail "both machines resolved to the same derivation"
refs="$(references_of "$drv_alpha")"
[ -n "$refs" ] || fail "the rooted derivation references nothing"
printf '%s\n' "$refs" > "$tmp/alpha.refs"
nix-collect-garbage
valid "$drv_alpha" || fail "rooted alpha derivation was collected: $drv_alpha"
valid "$drv_beta" || fail "rooted beta derivation was collected: $drv_beta"
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  valid "$ref" || fail "input $ref of the rooted derivation was collected"
done < "$tmp/alpha.refs"
(
  cd "$work"
  [ "$(nix eval --accept-flake-config --raw ".#${attr_alpha}.drvPath")" = "$drv_alpha" ] \
    || fail "nix eval .#attr.drvPath moved after the root was taken"
  [ "$(nix path-info --derivation ".#${attr_alpha}")" = "$drv_alpha" ] \
    || fail "nix path-info --derivation moved after the root was taken"
)
echo "ok   both .drv files and their inputs survived nix-collect-garbage"

echo "== releasing the roots makes the derivations collectable again"
NIX_DIFF_GC_MODE=release bash "$script"
[ ! -d "$RUNNER_TEMP/nix-diff-gc-roots" ] || fail "release left $RUNNER_TEMP/nix-diff-gc-roots behind"
nix-collect-garbage
if valid "$drv_alpha" || valid "$drv_beta"; then
  fail "derivations survived nix-collect-garbage after the roots were released"
fi
echo "ok   released derivations were collected"

echo "== the workflow roots before the comparison and always releases"
[ -f "$workflow" ] || fail "missing workflow $workflow"
[ -f "$action" ] || fail "missing action $action"
root_line="$(grep -n 'name: Root system derivations before the closure comparison' "$workflow" | head -n 1 | cut -d: -f1)"
diff_line="$(grep -n 'name: Diff NixOS system closures' "$workflow" | head -n 1 | cut -d: -f1)"
release_line="$(grep -n 'name: Release nix-diff GC roots' "$workflow" | head -n 1 | cut -d: -f1)"
[ -n "$root_line" ] || fail "the workflow has no root step"
[ -n "$diff_line" ] || fail "the workflow has no comparison step"
[ -n "$release_line" ] || fail "the workflow has no release step"
[ "$root_line" -lt "$diff_line" ] || fail "derivations are rooted after the comparison starts"
[ "$diff_line" -lt "$release_line" ] || fail "GC roots are released before the comparison finishes"
# Stop the root block at the comparison step: that step is continue-on-error,
# and the root step must not be.
root_block="$(sed -n "${root_line},$((diff_line - 1))p" "$workflow")"
release_block="$(sed -n "${release_line},\$p" "$workflow")"
printf '%s\n' "$root_block" | grep -q 'uses: \$/.github/nix-diff' \
  || fail "the root step does not run the called workflow's helper"
printf '%s\n' "$root_block" | grep -q 'steps.discover.outputs.attributes' \
  || fail "the root step does not receive the discovered attributes"
printf '%s\n' "$root_block" | grep -q "count != '0'" \
  || fail "the root step runs when there is nothing to diff"
if printf '%s\n' "$root_block" | grep -q 'continue-on-error'; then
  fail "a failure to root must fail the job, not the comparison"
fi
printf '%s\n' "$release_block" | grep -q 'if: always()' \
  || fail "GC roots are not released on failure"
printf '%s\n' "$release_block" | grep -q 'mode: release' \
  || fail "the release step does not release the roots"
grep -q 'root-gc-roots.sh' "$action" \
  || fail "the helper action does not run root-gc-roots.sh"
# Indirect roots have to live where the daemon can resolve them. Naming
# TMPDIR in a comment or an error is fine; expanding it is not.
if grep -nE '\$\{?TMPDIR' "$script" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -q .; then
  fail "root script uses TMPDIR; indirect roots belong under RUNNER_TEMP"
fi
grep -q 'RUNNER_TEMP' "$script" || fail "root script does not use RUNNER_TEMP"
grep -q 'builtins.storePath' "$script" \
  || fail "the root does not reference the derivation dix reads"
grep -q -- '--add-root' "$script" \
  || fail "the root is not registered through nix-store --add-root"
if grep -n 'gcroots/auto' "$script" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -q .; then
  fail "root script writes the daemon GC directory itself"
fi
echo "ok   the workflow holds the roots for the whole comparison"

echo "nix-diff GC roots: all contracts hold."
