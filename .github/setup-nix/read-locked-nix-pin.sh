#!/usr/bin/env bash
# Fetch the organisation's Nix pin at the revision this repository locks.
#
# The Nix this action installs is metacraft-labs/metacraft-github-actions'
# `pins/nix.json`, the one pin of the fleet's Nix (that repository's
# pins/README.md, "The Nix pin"). This repository already locks that
# repository as its `metacraft-github-actions` flake input, which is how
# its flake reaches the Reprobuild pin (`flake.pins`). The action cannot
# evaluate the flake before Nix is installed, so this script reads the input's
# locked revision from flake.lock and downloads `pins/nix.json` at exactly
# that commit. The pin therefore moves here when this repository relocks
# metacraft-github-actions, and never on its own; nothing in this repository
# states a Nix version. The input must lock exactly
# metacraft-labs/metacraft-github-actions at a full commit (40 lowercase hex
# digits); a lock naming any other repository is refused. The owner, repo and
# rev become the download URL, so each is checked twice: by the reader, which
# refuses anything that is not a plain name or a full revision before it
# prints them, and again by this script on the exact values the URL uses.
#
# Writes `file` (the downloaded pin) and `rev` (the revision read) to
# GITHUB_OUTPUT. When SETUP_NIX_PIN_OPTIONAL is `true` (the runner already has
# Nix and no later step builds a tool from the pin's Nixpkgs, so the pin is
# only compared with that Nix), a failure is a warning and the step succeeds
# with an empty `file`; otherwise it fails the step.
#
# Inputs: SETUP_NIX_FLAKE_LOCK (default: the flake.lock two levels above this
# script), SETUP_NIX_PIN_INPUT (default metacraft-github-actions),
# SETUP_NIX_PIN_BASE_URL (default https://raw.githubusercontent.com),
# SETUP_NIX_PIN_DIR (default RUNNER_TEMP/setup-nix-nix-pin),
# SETUP_NIX_PIN_ATTEMPTS (default 3), SETUP_NIX_PIN_DELAY (default 5) and
# SETUP_NIX_LOCK_PARSER (default: python3 if on PATH, else nix-instantiate).

set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lock="${SETUP_NIX_FLAKE_LOCK:-$here/../../flake.lock}"
input="${SETUP_NIX_PIN_INPUT:-metacraft-github-actions}"
base_url="${SETUP_NIX_PIN_BASE_URL:-https://raw.githubusercontent.com}"
dir="${SETUP_NIX_PIN_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/setup-nix-nix-pin}"
attempts="${SETUP_NIX_PIN_ATTEMPTS:-3}"
first_delay="${SETUP_NIX_PIN_DELAY:-5}"
optional="${SETUP_NIX_PIN_OPTIONAL:-false}"

give_up() {
  if [ "$optional" = true ]; then
    echo "::warning::setup-nix: $*"
    exit 0
  fi
  echo "::error::setup-nix: $*" >&2
  exit 1
}

[ -r "$lock" ] || give_up "cannot read $lock"
case "$lock" in /*) ;; *) lock="$PWD/$lock" ;; esac

# `<owner> <repo> <rev>` of the root input, following a `follows` path, on
# one line. Each reader refuses an owner or repo outside [A-Za-z0-9._-]+ and a
# rev that is not 40 lowercase hex digits, so none of the three can hold a
# space or a newline and the line splits back into exactly those values. Two
# readers that apply the same rules: python3, which every GitHub-hosted image
# has (and the install path needs, since it has no Nix yet), and Nix's own
# JSON parser for a runner that has Nix but no python3 on PATH (the
# self-hosted macOS runners), so the pin is still compared there.
# SETUP_NIX_LOCK_PARSER (python3 or nix) forces one, for the contract suite.
parser="${SETUP_NIX_LOCK_PARSER:-}"
if [ -z "$parser" ]; then
  if command -v python3 >/dev/null 2>&1; then
    parser=python3
  elif command -v nix-instantiate >/dev/null 2>&1; then
    parser=nix
  else
    give_up "reading $lock needs python3 or nix-instantiate, and neither is on PATH"
  fi
fi

read_with_nix() {
  local expr out
  # `read -d ''` reads to the end and returns 1 there; that is not an error.
  IFS= read -r -d '' expr <<'NIX' || :
{ lockFile, input }:
let
  lock = builtins.fromJSON (builtins.readFile lockFile);
  nodes = lock.nodes or { };
  inputsOf = node: if builtins.isString node then (nodes.${node} or { }).inputs or { } else { };
  resolve =
    depth: ref:
    if depth > 32 then
      null
    else if builtins.isString ref then
      ref
    else if builtins.isList ref then
      builtins.foldl' (
        node: step: if node == null then null else resolve (depth + 1) ((inputsOf node).${step} or null)
      ) (lock.root or null) ref
    else
      null;
  key = resolve 0 ((inputsOf (lock.root or null)).${input} or null);
  locked = if key == null then { } else (nodes.${key} or { }).locked or { };
  field = k: if builtins.isString (locked.${k} or null) && locked.${k} != "" then locked.${k} else null;
  fields = map field [ "owner" "repo" "rev" ];
  name = k: builtins.match "[A-Za-z0-9._-]+" (field k) != null;
in
if
  (locked.type or null) == "github"
  && !(builtins.elem null fields)
  && name "owner"
  && name "repo"
  && builtins.match "[0-9a-f]{40}" (field "rev") != null
then
  builtins.concatStringsSep " " fields
else
  throw "the root input ${builtins.toJSON input} is not a locked github input: ${builtins.toJSON locked}"
NIX
  out="$(nix-instantiate --eval --strict --json --argstr lockFile "$lock" --argstr input "$input" --expr "$expr")" || return 1
  out="${out#\"}"
  printf '%s\n' "${out%\"}"
}

read_with_python() {
  python3 -I - "$lock" "$input" <<'PY'
import json, re, sys
lock = json.load(open(sys.argv[1]))
nodes, root = lock.get("nodes", {}), lock.get("root")

def resolve(ref, depth=0):
    if depth > 32:
        return None
    if isinstance(ref, str):
        return ref
    if not isinstance(ref, list):
        return None
    node = root
    for step in ref:
        node = resolve(nodes.get(node, {}).get("inputs", {}).get(step), depth + 1)
        if node is None:
            return None
    return node

key = resolve(nodes.get(root, {}).get("inputs", {}).get(sys.argv[2]))
locked = nodes.get(key, {}).get("locked", {}) if key else {}
fields = [locked.get(k) for k in ("owner", "repo", "rev")]
if locked.get("type") != "github" or not all(isinstance(v, str) for v in fields) \
        or not all(re.fullmatch(r"[A-Za-z0-9._-]+", v) for v in fields[:2]) \
        or not re.fullmatch(r"[0-9a-f]{40}", fields[2]):
    sys.exit(f"the root input {sys.argv[2]!r} is not a locked github input: {locked!r}")
print(" ".join(fields))
PY
}

case "$parser" in
  python3) locked="$(read_with_python)" ;;
  nix) locked="$(read_with_nix)" ;;
  *) give_up "SETUP_NIX_LOCK_PARSER is $parser, not python3 or nix" ;;
esac || give_up "cannot read the locked $input input from $lock with $parser (see above)"
# Check the values the URL is built from, not the ones the reader checked:
# splitting the reader's output again must give back exactly three fields
# from one line. A newline or a space inside a field would otherwise shift
# text from the owner or the repo into the rev (`../..` segments included).
case "$locked" in
  *$'\n'* | *$'\r'*) give_up "the locked $input input in $lock is more than one line once read: refused" ;;
esac
read -r -a fields <<<"$locked"
if [ "${#fields[@]}" -ne 3 ]; then
  give_up "the locked $input input in $lock reads as ${#fields[@]} fields, not owner, repo and rev: refused"
fi
owner="${fields[0]}" repo="${fields[1]}" rev="${fields[2]}"

# The pin's tarball hashes decide which Nix the installer runs as root, so the
# pin is read from the organisation's repository and nowhere else. A relock to
# a fork, or a hand-edited flake.lock, must not move it silently.
pin_owner=metacraft-labs
pin_repo=metacraft-github-actions
if [ "$owner" != "$pin_owner" ] || [ "$repo" != "$pin_repo" ]; then
  give_up "the locked $input input is $owner/$repo, not $pin_owner/$pin_repo; the Nix pin is read only from $pin_owner/$pin_repo"
fi
if ! [[ $rev =~ ^[0-9a-f]{40}$ ]]; then
  give_up "the locked $input input's rev is not 40 lowercase hex digits: refused"
fi

url="${base_url%/}/$owner/$repo/$rev/pins/nix.json"
mkdir -p "$dir" || give_up "cannot create $dir"
file="$dir/nix.json"
delay=$first_delay
for ((attempt = 1; ; attempt++)); do
  rc=0
  curl -fsSL --connect-timeout 20 --max-time 60 -o "$file" "$url" || rc=$?
  [ "$rc" -eq 0 ] && break
  echo "Attempt $attempt of $attempts to download $url failed (curl exit $rc)."
  if [ "$attempt" -ge "$attempts" ]; then
    rm -f "$file"
    give_up "cannot download the Nix pin from $url"
  fi
  sleep "$delay"
  delay=$((delay * 2))
done
echo "setup-nix: the Nix pin is $owner/$repo pins/nix.json at $rev (this repository's flake.lock, read with $parser)"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'file=%s\nrev=%s\n' "$file" "$rev" >>"$GITHUB_OUTPUT"
fi
