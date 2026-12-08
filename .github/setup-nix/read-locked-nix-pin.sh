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
# digits); a lock naming any other repository is refused.
#
# Writes `file` (the downloaded pin) and `rev` (the revision read) to
# GITHUB_OUTPUT. When SETUP_NIX_PIN_OPTIONAL is `true` (the runner already has
# Nix, so the pin is only compared with it), a failure is a warning and the
# step succeeds with an empty `file`; otherwise it fails the step.
#
# Inputs: SETUP_NIX_FLAKE_LOCK (default: the flake.lock two levels above this
# script), SETUP_NIX_PIN_INPUT (default metacraft-github-actions),
# SETUP_NIX_PIN_BASE_URL (default https://raw.githubusercontent.com),
# SETUP_NIX_PIN_DIR (default RUNNER_TEMP/setup-nix-nix-pin),
# SETUP_NIX_PIN_ATTEMPTS (default 3) and SETUP_NIX_PIN_DELAY (default 5).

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

command -v python3 >/dev/null 2>&1 || give_up "python3 is needed to read $lock"
[ -r "$lock" ] || give_up "cannot read $lock"

# `<owner> <repo> <rev>` of the root input, following a `follows` path.
locked="$(python3 -I - "$lock" "$input" <<'PY'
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
if locked.get("type") != "github" or not all(isinstance(v, str) and v for v in fields) \
        or not re.fullmatch(r"[0-9a-f]{40}", fields[2]):
    sys.exit(f"the root input {sys.argv[2]!r} is not a locked github input: {locked!r}")
print(" ".join(fields))
PY
)" || give_up "cannot read the locked $input input from $lock (see above)"
read -r owner repo rev <<<"$locked"

# The pin's tarball hashes decide which Nix the installer runs as root, so the
# pin is read from the organisation's repository and nowhere else. A relock to
# a fork, or a hand-edited flake.lock, must not move it silently.
pin_owner=metacraft-labs
pin_repo=metacraft-github-actions
if [ "$owner" != "$pin_owner" ] || [ "$repo" != "$pin_repo" ]; then
  give_up "the locked $input input is $owner/$repo, not $pin_owner/$pin_repo; the Nix pin is read only from $pin_owner/$pin_repo"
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
echo "setup-nix: the Nix pin is $owner/$repo pins/nix.json at $rev (this repository's flake.lock)"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'file=%s\nrev=%s\n' "$file" "$rev" >>"$GITHUB_OUTPUT"
fi
