#!/usr/bin/env bash
# Keeps the comments of the Actions-secrets org-scope gate
# (test-actions-secrets-org-scope.sh and its actions-secrets-org-scope/
# fixtures) true to what the gate does.
#
# The fixtures mock the GitHub API (`mock_provider "github"` + `command =
# plan`), so the gate needs no credentials and makes no GitHub API call. They do
# not provision the provider executable: each case's `tofu init` runs in a fresh
# temporary root with no lock file, asks registry.opentofu.org for an
# integrations/github version matching the engine's constraint, then downloads
# and signature-checks that release. A warm TF_PLUGIN_CACHE_DIR does not avoid
# the registry query; only a CLI-configured provider mirror does. The comments
# once called the gate "fully offline" and "no network", so this check refuses
# those claims, requires the provider-acquisition prerequisite to be stated, and
# pins the assertion and case counts so a comment edit cannot drop either.
#
# Static: reads the files only. Needs bash and grep.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
gate="${here}/test-actions-secrets-org-scope.sh"
src="${here}/actions-secrets-org-scope"
facts_set="${src}/actions-secrets.tftest.hcl"
repo_only="${src}/repo-only/repo-only.tftest.hcl"
files=("$gate" "$facts_set" "$repo_only" "${src}/default.nix" "${src}/repo-only/default.nix")

fail=0
complain() {
  echo "FAIL: $*" >&2
  fail=1
}

# Comment lines only: these are the claims under test.
comments() { grep -E '^[[:space:]]*#' "$1" || true; }

for f in "${files[@]}"; do
  rel="${f#"${here}"/}"
  text="$(comments "$f")"
  if grep -qiE 'fully offline|no network|^[[:space:]]*#[[:space:]]*offline\b' <<<"$text"; then
    complain "${rel}: a comment claims the gate is offline / uses no network, but tofu init acquires the provider"
  fi
done

# Each file that runs or configures `tofu init` must state what it acquires and
# what lets it run without the network.
for f in "$gate" "$facts_set" "$repo_only"; do
  rel="${f#"${here}"/}"
  text="$(comments "$f")"
  for want in 'tofu init' 'integrations/github' 'registry\.opentofu\.org' 'mirror'; do
    grep -qE "$want" <<<"$text" || complain "${rel}: comments must mention '${want}' (provider acquisition and its prerequisite)"
  done
done
grep -qE 'TF_PLUGIN_CACHE_DIR' <<<"$(comments "$gate")" ||
  complain "test-actions-secrets-org-scope.sh: comments must say whether a plugin cache avoids the registry"

# Comment edits must not remove assertions or cases.
count() { grep -cE "$1" "$2" || true; }
[ "$(count '^  assert \{' "$facts_set")" -eq 13 ] || complain "actions-secrets.tftest.hcl must keep its 13 assertions"
[ "$(count '^  assert \{' "$repo_only")" -eq 5 ] || complain "repo-only.tftest.hcl must keep its 5 assertions"
[ "$(count '^run "' "$facts_set")" -eq 1 ] || complain "actions-secrets.tftest.hcl must keep its run block"
[ "$(count '^run "' "$repo_only")" -eq 1 ] || complain "repo-only.tftest.hcl must keep its run block"
[ "$(count '&& tofu test \)$' "$gate")" -eq 2 ] || complain "test-actions-secrets-org-scope.sh must keep both tofu test cases"

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: actions-secrets org-scope gate comments match its provider acquisition"
