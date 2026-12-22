#!/usr/bin/env bash
# Offline gate for github-governance-secrets-render's organization-secret path:
# an organization secret with visibility "selected" must render, whether it
# selects no repository or some.
#
# The renderer encrypts with `gh secret set --org --visibility V --no-store`.
# gh refuses `--visibility selected` unless `--repos` or `--no-repos-selected`
# is also passed, and it refuses even with --no-store, before anything is
# encrypted (cli/cli pkg/cmd/secret/set/set.go, the `--visibility` flag checks).
# So a manifest that narrows an organization secret to selected repositories
# could not be rendered at all.
#
# The real renderer runs against a temporary secrets dir. `gh` and `agenix` are
# stubs on PATH: the gh stub applies gh's argv rules for `secret set` verbatim
# (same conditions, same messages) and logs each argv, so the gate fails for the
# reason gh would, without network or credentials. Run by hand:
#
#   bash terraform/github/tests/test-secrets-render-org-visibility.sh
#
# Cases:
#   1. selected, no repository  -> renders; gh got --no-repos-selected
#   2. selected, two repositories -> renders; gh got --repos with their names
#   3. all                        -> renders; gh got neither flag
#   4. selected, ids but no names -> refused by the renderer, naming the field
#      (gh's --repos takes names, and the ids alone cannot be turned into them)
#   C. control: the gh stub itself refuses the argv shape the renderer used to
#      send, with gh's message, so cases 1 and 2 test what gh would do
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
renderer="${here}/../github-governance-secrets-render"
for t in jq nix bash; do command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 2; }; done

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
mkdir -p "$work/bin" "$work/ssh"
stub_log="$work/gh-argv.log"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh stub: `auth status`, `api <endpoint> -q .key_id`, and `secret set`.
set -euo pipefail
case "${1:-} ${2:-}" in
  "auth status") exit 0 ;;
  "api "*) echo "stub-key-id"; exit 0 ;;
  "secret set") shift 2 ;;
  *) echo "gh stub: unexpected: $*" >&2; exit 64 ;;
esac
printf '%s\n' "secret set $*" >> "$GH_STUB_LOG"
org="" visibility_changed=0 visibility="private" repos="" no_repos=0
while (($# > 0)); do
  case "$1" in
    --org | -o) org="$2"; shift 2 ;;
    --visibility | -v) visibility="$2"; visibility_changed=1; shift 2 ;;
    --repos | -r) repos="$2"; shift 2 ;;
    --no-repos-selected) no_repos=1; shift ;;
    --app | -a | --repo | -R | --env | -e) shift 2 ;;
    --no-store) shift ;;
    -*) echo "gh stub: unknown flag $1" >&2; exit 64 ;;
    *) shift ;;
  esac
done
# The `--visibility` checks of gh's `secret set`, in gh's order and words.
if ((visibility_changed)); then
  [[ -n "$org" ]] || { echo '`--visibility` is only supported with `--org`' >&2; exit 1; }
  if [[ "$visibility" != selected && -n "$repos" ]]; then
    echo '`--repos` is only supported with `--visibility=selected`' >&2; exit 1
  fi
  if [[ "$visibility" != selected ]] && ((no_repos)); then
    echo '`--no-repos-selected` is only supported with `--visibility=selected`' >&2; exit 1
  fi
  if [[ "$visibility" == selected && -z "$repos" ]] && ((no_repos == 0)); then
    echo '`--repos` or `--no-repos-selected` required with `--visibility=selected`' >&2; exit 1
  fi
fi
cat > /dev/null
echo "c3R1Yi1lbmNyeXB0ZWQ="
STUB
cat > "$work/bin/agenix" <<'STUB'
#!/usr/bin/env bash
echo "stub-plaintext"
STUB
chmod +x "$work/bin/gh" "$work/bin/agenix"
export PATH="$work/bin:$PATH" GH_STUB_LOG="$stub_log" SSH_DIR="$work/ssh"

fail=0
pass() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }

# render <case> <nix attrs of the one organization secret>: run the renderer on a
# one-secret manifest; sets $rc, $out and $argv (the gh `secret set` line).
render() {
  local case="$1" attrs="$2" sd="$work/$1/secrets"
  mkdir -p "$sd/actions/org"
  echo "sealed" > "$sd/actions/org/K.age"
  echo '{ }' > "$sd/secrets.nix"
  cat > "$sd/manifest.nix" <<NIX
{
  version = 1;
  owner = "example-org";
  secrets = [
    ({
      providerResource = "github_actions_organization_secret";
      scope = "organization";
      name = "K";
      providerId = "example-org/K";
      ageFile = "secrets/actions/org/K.age";
      rotationGroup = "test";
      manageWithTerraform = true;
    } // ${attrs})
  ];
}
NIX
  : > "$stub_log"
  set +e
  out="$(GOVERNANCE_ROOT_CONFIG=test GOVERNANCE_REPO_ROOT="$work/$case" GOVERNANCE_SECRETS_DIR="$sd" \
    bash "$renderer" --all 2>&1)"
  rc=$?
  set -e
  argv="$(grep '^secret set' "$stub_log" || true)"
  payload_visibility="$( [[ -f "$sd/payloads.generated.nix" ]] && nix eval --raw --file "$sd/payloads.generated.nix" 'payloads."example-org/K".visibility' 2>/dev/null || echo none)"
}

render empty '{ visibility = "selected"; selectedRepositoryIds = [ ]; }'
if ((rc == 0)) && [[ "$argv" == *"--no-repos-selected"* && "$argv" != *"--repos "* && "$payload_visibility" == selected ]]; then
  pass "1. selected over no repository renders, with --no-repos-selected"
else
  bad "1. selected over no repository: rc=$rc argv=[$argv] payload visibility=$payload_visibility"; echo "$out" | tail -3
fi

render some '{ visibility = "selected"; selectedRepositories = [ "repo-a" "repo-b" ]; selectedRepositoryIds = [ 11 22 ]; }'
if ((rc == 0)) && [[ "$argv" == *"--repos repo-a,repo-b"* && "$argv" != *"--no-repos-selected"* && "$payload_visibility" == selected ]]; then
  pass "2. selected over two repositories renders, with --repos repo-a,repo-b"
else
  bad "2. selected over two repositories: rc=$rc argv=[$argv] payload visibility=$payload_visibility"; echo "$out" | tail -3
fi

render all '{ visibility = "all"; }'
if ((rc == 0)) && [[ "$argv" != *"--repos"* && "$argv" != *"--no-repos-selected"* && "$payload_visibility" == all ]]; then
  pass "3. visibility all renders with neither repository flag"
else
  bad "3. visibility all: rc=$rc argv=[$argv] payload visibility=$payload_visibility"; echo "$out" | tail -3
fi

render idsonly '{ visibility = "selected"; selectedRepositoryIds = [ 11 ]; }'
if ((rc != 0)) && [[ -z "$argv" && "$out" == *"selectedRepositories"* ]]; then
  pass "4. selected by ids without names is refused before gh, naming selectedRepositories"
else
  bad "4. selected by ids only: rc=$rc argv=[$argv]"; echo "$out" | tail -3
fi

# Control: the stub refuses the old argv shape exactly as gh does.
set +e
cmsg="$(echo x | gh secret set K --app actions --org example-org --visibility selected --no-store 2>&1 >/dev/null)"
crc=$?
set -e
if ((crc != 0)) && [[ "$cmsg" == '`--repos` or `--no-repos-selected` required with `--visibility=selected`' ]]; then
  pass "C. control: the gh stub refuses --visibility selected alone, with gh's message"
else
  bad "C. control: the gh stub accepted the argv gh refuses (rc=$crc: $cmsg)"
fi

exit "$fail"
