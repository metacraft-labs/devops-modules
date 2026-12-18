#!/usr/bin/env bash
# Hold the derivations nix-diff compares so a shared-store garbage collection
# cannot delete them while dix reads the closure.
#
# nix-diff-action runs `nix path-info --derivation` for the base and for the
# PR, then dix. path-info keeps no permanent root, so each .drv is
# collectable the moment that process exits. On a runner whose store is
# shared, an automatic GC in that window removes a derivation and dix fails
# with "no such file or directory" (metacraft-labs/devops-modules#805).
#
# Both sides have to be held:
#
#   head  `.#<attr>`, the checkout, exactly as the action evaluates it.
#   base  `path:<worktree>#<attr>`. The action checks out origin/<base ref>
#         as a git worktree at <os.tmpdir()>/dix-base-<ref>-<run id> and
#         evaluates it as a `path:` flake. A `path:` source includes the
#         worktree's `.git` file, which names the worktree, so `self` (and
#         every derivation that uses it) differs per worktree path. This
#         script therefore recreates that same worktree, roots what it
#         evaluates to, and removes it again; the action then recreates it
#         under the same name and gets the same derivations. This follows
#         natsukium/nix-diff-action v1.2.1 (src/services/git.ts
#         createWorktree, src/programs/full.ts processDiffResults); the test
#         fails if the workflow pins another version.
#
# `nix-store --add-root` is not an operation of its own: without `--realise`
# it errors with "no operation specified", and `--realise` of a .drv builds
# the system and roots the output. dix compares the .drv (the workflow passes
# build: false), so the derivation itself has to stay. A store file whose
# string context is that .drv references it, and `--realise --add-root` of
# that file (it is not a derivation) asks the daemon to root it. The runner
# cannot write the daemon's GC state directory, so the registration has to
# go through the daemon. The symlinks live under $RUNNER_TEMP, a path the
# daemon can resolve; the system temp directory is only where the action
# puts its base worktree.
#
# Root names are the display name from the discover step. Every machine's
# attribute ends in `.toplevel`, so `basename` of the attribute would register
# one symlink and leave every earlier derivation collectable.
#
#   ATTRIBUTES         YAML list from steps.discover.outputs.attributes
#   RUNNER_TEMP        required; roots go in $RUNNER_TEMP/nix-diff-gc-roots
#   NIX_DIFF_GC_MODE   root (default) or release
#   NIX_DIFF_BASE_REF  base branch (default: GITHUB_BASE_REF), root mode only
#   GITHUB_RUN_ID      names the action's base worktree, root mode only
#
# Keep it bash 3.2 compatible: the runner input can select the darwin hosts,
# whose `shell: bash` is still /bin/bash 3.2.

set -euo pipefail

mode="${1:-${NIX_DIFF_GC_MODE:-root}}"

trim() {
  t=$1
  t=${t#"${t%%[![:space:]]*}"}
  t=${t%"${t##*[![:space:]]}"}
  printf '%s' "$t"
}

strip_quotes() {
  s=$1
  case "$s" in
    \"*\") s=${s#\"}; s=${s%\"} ;;
    \'*\') s=${s#\'}; s=${s%\'} ;;
  esac
  printf '%s' "$s"
}

require_runner_temp() {
  if [ -z "${RUNNER_TEMP:-}" ]; then
    echo "::error::RUNNER_TEMP is unset. Indirect GC roots must live on a path the Nix daemon can resolve, not under TMPDIR." >&2
    exit 1
  fi
  case "$RUNNER_TEMP" in
    *[[:space:]]*)
      echo "::error::RUNNER_TEMP contains whitespace, which an indirect GC root path cannot." >&2
      exit 1
      ;;
    /*) ;;
    *)
      echo "::error::RUNNER_TEMP must be absolute so the Nix daemon can resolve indirect roots." >&2
      exit 1
      ;;
  esac
}

root_dir() {
  require_runner_temp
  printf '%s/nix-diff-gc-roots\n' "$RUNNER_TEMP"
}

# A store path that references $drv, rooted through the daemon.
#
# `builtins.storePath` puts the .drv in the string context, so the file Nix
# writes has that derivation as a reference. `--realise` of this file does
# not build anything: it is already a valid store path, and it is not a
# derivation, so the root is the file rather than a build output. The
# collector then keeps the file, the .drv, and the inputs dix reads.
# `--add-root` is what asks the daemon to register the root. Writing that
# registration from the runner fails, because the daemon owns it.
hold_derivation() {
  link=$1
  drv=$2
  case "$drv" in
    /nix/store/*.drv) ;;
    *)
      echo "::error::not a derivation path: ${drv}" >&2
      return 1
      ;;
  esac
  case "$drv" in
    *[!A-Za-z0-9./_+-]*)
      echo "::error::derivation path has unexpected characters: ${drv}" >&2
      return 1
      ;;
  esac
  keeper=$(nix eval --extra-experimental-features nix-command --impure --raw \
    --expr "builtins.toFile \"nix-diff-gc-root\" \"\${builtins.storePath ${drv}}\"") \
    || return 1
  case "$keeper" in
    /nix/store/*) ;;
    *)
      echo "::error::could not record a reference to ${drv}" >&2
      return 1
      ;;
  esac
  rm -f "$link"
  nix-store --realise --add-root "$link" --indirect "$keeper" >/dev/null || return 1
  nix-store --query --references "$keeper" | grep -qx "$drv" || return 1
  nix-store --check-validity "$drv"
}

root_name() {
  display=$1
  attr=$2
  name=$(printf '%s' "$display" | tr -c 'A-Za-z0-9._+-' '_')
  if [ -z "$name" ]; then
    name=$(printf '%s' "$attr" | tr -c 'A-Za-z0-9._+-' '_')
  fi
  if [ -z "$name" ]; then
    echo "::error::cannot name a GC root for ${attr}" >&2
    exit 1
  fi
  printf '%s\n' "$name"
}

release_roots() {
  dir=$(root_dir)
  [ -d "$dir" ] || exit 0
  # The daemon's roots point at these symlinks. Removing the symlinks is
  # what makes the derivations collectable; the next GC drops the dangling
  # registration. Same as the flake-checks source roots.
  find "$dir" -type l -exec rm -f {} +
  find "$dir" -depth -type d -exec rmdir {} + 2>/dev/null || true
}

# root_one SIDE DISPLAY ATTR FLAKE: hold FLAKE#ATTR at <root dir>/SIDE/<name>.
root_one() {
  side=$1
  display=$2
  attr=$3
  flake=$4
  case "$attr" in
    ""|*[!A-Za-z0-9._-]*)
      echo "::error::not a flake attribute path: ${attr}" >&2
      exit 1
      ;;
  esac
  name=$(root_name "$display" "$attr")
  link="$(root_dir)/${side}/${name}"
  if [ -e "$link" ] || [ -L "$link" ]; then
    echo "::error::GC root name '${side}/${name}' is already used; refusing to drop an earlier derivation" >&2
    exit 1
  fi
  attempt=1
  while [ "$attempt" -le 3 ]; do
    drv=""
    if drv=$(nix eval --extra-experimental-features 'nix-command flakes' \
      --accept-flake-config --option warn-dirty false --raw "${flake}#${attr}.drvPath"); then
      case "$drv" in
        /nix/store/*.drv) ;;
        *) drv="" ;;
      esac
    else
      drv=""
    fi
    if [ -n "$drv" ] && hold_derivation "$link" "$drv"; then
      echo "Rooted ${side} ${attr} (${drv}) at ${link}"
      return 0
    fi
    rm -f "$link"
    echo "::warning::attempt ${attempt} to root ${side} ${attr} lost the race with the garbage collector; retrying" >&2
    attempt=$((attempt + 1))
  done
  echo "::error::could not GC-root ${side} ${attr}; dix would fail if the derivation is collected during the comparison" >&2
  exit 1
}

# The directory nix-diff-action creates its base worktree in: Node's
# os.tmpdir() (TMPDIR, TMP, TEMP, else /tmp, without a trailing slash),
# resolved through symlinks with realpathSync.
action_tmpdir() {
  d=${TMPDIR:-${TMP:-${TEMP:-/tmp}}}
  (cd -P "$d" && pwd -P)
}

worktree_registered() {
  git worktree list --porcelain | grep -qxF "worktree $1"
}

case "$mode" in
  release)
    release_roots
    exit 0
    ;;
  root) ;;
  *)
    echo "::error::unknown mode: ${mode}" >&2
    exit 1
    ;;
esac

base_ref="${NIX_DIFF_BASE_REF:-${GITHUB_BASE_REF:-}}"
if [ -z "$base_ref" ]; then
  echo "::error::no base branch (NIX_DIFF_BASE_REF or GITHUB_BASE_REF); cannot root the base side of the comparison" >&2
  exit 1
fi
if [ -z "${GITHUB_RUN_ID:-}" ]; then
  echo "::error::GITHUB_RUN_ID is unset; it names the base worktree nix-diff-action evaluates" >&2
  exit 1
fi

mkdir -p "$(root_dir)/head" "$(root_dir)/base"
parsed=$(mktemp)
base_worktree="$(action_tmpdir)/dix-base-$(printf '%s' "$base_ref" | sed 's/[^a-zA-Z0-9-]/-/g')-${GITHUB_RUN_ID}"
cleanup() {
  rm -f "$parsed"
  if worktree_registered "$base_worktree"; then
    git worktree remove --force "$base_worktree" || true
  fi
}
trap cleanup EXIT

display=""
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%$'\r'}
  line=$(trim "$line")
  case "$line" in
    -*) line=$(trim "${line#-}") ;;
  esac
  case "$line" in
    displayName:*)
      display=$(strip_quotes "$(trim "${line#displayName:}")")
      ;;
    attribute:*)
      attr=$(strip_quotes "$(trim "${line#attribute:}")")
      printf '%s\t%s\n' "$display" "$attr" >> "$parsed"
      display=""
      ;;
  esac
done <<EOF
${ATTRIBUTES:-}
EOF

if ! grep -q . "$parsed"; then
  echo "::error::no attributes to root" >&2
  exit 1
fi

while IFS="$(printf '\t')" read -r display attr; do
  [ -n "${attr:-}" ] || continue
  root_one head "$display" "$attr" "."
done < "$parsed"

# The base, from the worktree the action is about to recreate. Fetch the ref
# the way the action does, so both resolve the same commit; origin is the
# synthetic base when the workflow pinned base inputs.
if worktree_registered "$base_worktree"; then
  git worktree remove --force "$base_worktree"
fi
git fetch --quiet origin "+${base_ref}:refs/remotes/origin/${base_ref}"
git worktree add --quiet --detach "$base_worktree" "origin/${base_ref}"
while IFS="$(printf '\t')" read -r display attr; do
  [ -n "${attr:-}" ] || continue
  root_one base "$display" "$attr" "path:${base_worktree}"
done < "$parsed"
