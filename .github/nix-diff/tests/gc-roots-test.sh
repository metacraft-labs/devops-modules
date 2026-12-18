#!/usr/bin/env bash
# The nix-diff job instantiates the base and PR system derivations and then
# dix reads those .drv files. Nothing used to root them, so a garbage
# collection on a shared store deletes a derivation and dix fails with "no
# such file or directory".
#
# This runs against a throwaway local store (never the host store) and a
# throwaway git checkout with an origin and a base branch:
#   1. without the root step, nix-collect-garbage deletes the .drv files of
#      both sides;
#   2. with the root step, the same collection leaves them, and the inputs
#      they reference, in place: the PR side as `.#attr`, the base side as
#      nix-diff-action evaluates it, from its own worktree path;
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
tmp="$(cd -P "$tmp" && pwd -P)"
trap 'rm -rf "${tmp:?}"' EXIT

store="$tmp/store"
runner_temp="$tmp/runner-temp"
work="$tmp/checkout"
origin="$tmp/origin.git"
# The system temp directory is where nix-diff-action puts its base worktree.
# Keep it apart from RUNNER_TEMP, and behind a symlink, which the action
# resolves (realpathSync).
system_tmp_real="$tmp/system-tmp"
system_tmp="$tmp/system-tmp-link"
mkdir -p "$store" "$runner_temp" "$tmp/home" "$system_tmp_real"
ln -s "$system_tmp_real" "$system_tmp"

export HOME="$tmp/home"
export RUNNER_TEMP="$runner_temp"
export GITHUB_RUN_ID=4242
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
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

# A base branch whose name needs sanitising, as the action does it.
base_ref="release/2026.12"
export GITHUB_BASE_REF="$base_ref"
# natsukium/nix-diff-action v1.2.1 (src/services/git.ts createWorktree):
#   join(realpathSync(os.tmpdir()), `dix-base-${ref.replace(/[^a-zA-Z0-9-]/g, "-")}-${GITHUB_RUN_ID}`)
# and src/programs/full.ts evaluates the base as `path:<that worktree>`.
action_worktree="$system_tmp_real/dix-base-release-2026-12-4242"

git init --quiet --bare "$origin"
git init --quiet -b main "$work"
cp -a "$fixture/." "$work/"
chmod -R u+w "$work"
git -C "$work" add -A
git -C "$work" commit --quiet -m base
git -C "$work" remote add origin "$origin"
git -C "$work" push --quiet origin "HEAD:refs/heads/$base_ref"
git -C "$work" fetch --quiet origin
printf 'changed by the pull request\n' > "$work/pr-change.txt"
git -C "$work" add -A
git -C "$work" commit --quiet -m pr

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

# What nix-diff-action reads, written to $tmp/drvs as "<side> <attr> <drv>":
# `nix path-info --derivation` of `.#attr` in the checkout, and of
# `path:<worktree>#attr` in a worktree of origin/<base> at the action's path.
# Each process holds only a temporary root, so nothing here roots anything.
record_action_derivations() {
  : > "$tmp/drvs"
  git -C "$work" worktree add --quiet --detach "$action_worktree" "origin/$base_ref"
  for attr in "$attr_alpha" "$attr_beta"; do
    printf 'head %s %s\n' "$attr" "$(cd "$work" && nix path-info --derivation ".#${attr}")" >> "$tmp/drvs"
    printf 'base %s %s\n' "$attr" "$(cd "$work" && nix path-info --derivation "path:${action_worktree}#${attr}")" >> "$tmp/drvs"
  done
  git -C "$work" worktree remove --force "$action_worktree"
  [ "$(awk '{print $3}' "$tmp/drvs" | sort -u | wc -l)" -eq 4 ] \
    || fail "expected four distinct derivations (two machines, base and PR): $(cat "$tmp/drvs")"
  : > "$tmp/refs"
  while read -r _ _ drv; do
    refs="$(references_of "$drv")"
    [ -n "$refs" ] || fail "$drv references nothing, so the test cannot see inputs survive"
    printf '%s\n' "$refs" >> "$tmp/refs"
  done < "$tmp/drvs"
}

echo "== without a GC root, nix-collect-garbage deletes the derivations"
record_action_derivations
nix-collect-garbage
while read -r side attr drv; do
  if valid "$drv"; then
    fail "unrooted $side $attr survived nix-collect-garbage; the positive check would prove nothing"
  fi
done < "$tmp/drvs"
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  if valid "$ref"; then
    fail "unrooted input $ref survived nix-collect-garbage"
  fi
done < "$tmp/refs"
echo "ok   unrooted .drv files of both sides and their inputs were collected"

[ -f "$script" ] || fail "missing $script; the comparison has nothing that roots the derivations dix reads"

echo "== the root step keeps both sides across nix-collect-garbage"
(
  cd "$work"
  TMPDIR="$system_tmp" bash "$script"
)
for side in head base; do
  for machine in alpha beta; do
    [ -L "$RUNNER_TEMP/nix-diff-gc-roots/$side/$machine" ] \
      || fail "no indirect root for $side $machine under $RUNNER_TEMP/nix-diff-gc-roots"
  done
done
[ ! -e "$RUNNER_TEMP/nix-diff-gc-roots/head/toplevel" ] \
  || fail "roots were named by the shared basename toplevel, so only one machine is held"
[ ! -e "$action_worktree" ] || fail "the root step left the base worktree at $action_worktree"
if git -C "$work" worktree list --porcelain | grep -qxF "worktree $action_worktree"; then
  fail "the root step left the base worktree registered"
fi
# Every registration the store holds must resolve through RUNNER_TEMP: the
# daemon cannot resolve a link in the job's private temp directory.
auto="$store/nix/var/nix/gcroots/auto"
[ -n "$(ls -A "$auto")" ] || fail "the root step registered no indirect roots"
for reg in "$auto"/*; do
  case "$(readlink "$reg")" in
    "$RUNNER_TEMP/nix-diff-gc-roots/"*) ;;
    *) fail "indirect root $(readlink "$reg") is not under RUNNER_TEMP" ;;
  esac
done
# Record the paths dix will read before collecting. A later eval would
# recreate a deleted derivation and the check would pass for the wrong reason.
record_action_derivations
nix-collect-garbage
while read -r side attr drv; do
  valid "$drv" || fail "rooted $side derivation of $attr was collected: $drv"
done < "$tmp/drvs"
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  valid "$ref" || fail "input $ref of a rooted derivation was collected"
done < "$tmp/refs"
echo "ok   both sides' .drv files and their inputs survived nix-collect-garbage"

echo "== releasing the roots makes the derivations collectable again"
NIX_DIFF_GC_MODE=release bash "$script"
[ ! -d "$RUNNER_TEMP/nix-diff-gc-roots" ] || fail "release left $RUNNER_TEMP/nix-diff-gc-roots behind"
nix-collect-garbage
while read -r side attr drv; do
  if valid "$drv"; then
    fail "$side derivation of $attr survived nix-collect-garbage after the roots were released"
  fi
done < "$tmp/drvs"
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
compare_block="$(sed -n "${diff_line},$((release_line - 1))p" "$workflow")"
release_block="$(sed -n "${release_line},\$p" "$workflow")"
printf '%s\n' "$root_block" | grep -q 'uses: \$/.github/nix-diff' \
  || fail "the root step does not run the called workflow's helper"
printf '%s\n' "$root_block" | grep -q 'steps.discover.outputs.attributes' \
  || fail "the root step does not receive the discovered attributes"
# shellcheck disable=SC2016 # a literal workflow expression
printf '%s\n' "$root_block" | grep -q 'base-ref: \${{ github.event.pull_request.base.ref }}' \
  || fail "the root step does not receive the base branch nix-diff-action reads"
printf '%s\n' "$root_block" | grep -q "count != '0'" \
  || fail "the root step runs when there is nothing to diff"
if printf '%s\n' "$root_block" | grep -q 'continue-on-error'; then
  fail "a failure to root must fail the job, not the comparison"
fi
# The base worktree path above is v1.2.1's. Another version, or a
# `directory` input, changes what the action evaluates: re-check the helper.
uses_lines="$(printf '%s\n' "$compare_block" | grep 'uses: natsukium/nix-diff-action@' || true)"
[ -n "$uses_lines" ] || fail "the comparison no longer uses natsukium/nix-diff-action"
if printf '%s\n' "$uses_lines" | grep -qv 'nix-diff-action@v1.2.1$'; then
  fail "nix-diff-action is not v1.2.1; check root-gc-roots.sh still evaluates what it reads"
fi
if printf '%s\n' "$compare_block" | grep -qE '^[[:space:]]+directory:'; then
  fail "the comparison sets a directory; root-gc-roots.sh evaluates the repository root"
fi
printf '%s\n' "$release_block" | grep -q 'if: always()' \
  || fail "GC roots are not released on failure"
printf '%s\n' "$release_block" | grep -q 'mode: release' \
  || fail "the release step does not release the roots"
grep -q 'root-gc-roots.sh' "$action" \
  || fail "the helper action does not run root-gc-roots.sh"
# shellcheck disable=SC2016 # a literal workflow expression
grep -q 'NIX_DIFF_BASE_REF: \${{ inputs.base-ref }}' "$action" \
  || fail "the helper action does not pass the base branch on"
grep -q 'builtins.storePath' "$script" \
  || fail "the root does not reference the derivation dix reads"
grep -q -- '--add-root' "$script" \
  || fail "the root is not registered through nix-store --add-root"
if grep -n 'gcroots/auto' "$script" | grep -vE '^[0-9]+:[[:space:]]*#' | grep -q .; then
  fail "root script writes the daemon GC directory itself"
fi
echo "ok   the workflow holds the roots for the whole comparison"

echo "nix-diff GC roots: all contracts hold."
