#!/usr/bin/env bash
# Gate for milestone G3 (Sovereign-CI-Fleet): proves the standalone
# Actions-secrets engine (../actions-secrets.nix) emits organization-scoped
# secrets and the deployment-fact outputs a secrets-only Layer-0 root needs, AND
# that the backward-compatible repo-only path (no fact params) still renders a
# valid config that plans cleanly.
#
# Two cases, both terranix -> config.tf.json -> `tofu init` -> `tofu test`:
#   * facts-set  (actions-secrets-org-scope/)          org secrets + fact outputs
#   * facts-unset (actions-secrets-org-scope/repo-only/) no fact outputs present;
#     reproduces the exact regression the review found (terranix strips
#     `value = null`, leaving value-less outputs OpenTofu rejects at plan time)
#     and proves it is fixed by asserting the fact outputs are absent and the
#     config plans cleanly.
#
# No credentials and no GitHub API calls: both fixtures use `mock_provider
# "github"` with `command = plan`. Mirrors the terranix -> config.tf.json ->
# `tofu test` flow github-bootstrap uses for the real roots.
#
# Provider acquisition is NOT mocked. Each case runs `tofu init` in a fresh
# temporary root with no lock file, so OpenTofu asks registry.opentofu.org for
# the newest integrations/github release matching the engine's "~> 6.0"
# constraint, then downloads that release's checksums, signature and executable
# and verifies the signature. That needs network access to the registry and the
# provider's release downloads. A warm TF_PLUGIN_CACHE_DIR does not remove the
# registry query; an OpenTofu CLI configuration (TF_CLI_CONFIG_FILE) whose
# `provider_installation` points at a filesystem or network mirror holding a
# matching provider does.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
src="${here}/actions-secrets-org-scope"

# --- Case 1: facts set (org-scoped secrets + deployment-fact outputs) ---------
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

terranix "${src}/default.nix" > "${work}/config.tf.json"
jq . "${work}/config.tf.json" >/dev/null
# Only the managed environment secret is rendered, and only under its own type.
jq -e '(.resource.github_actions_environment_secret | keys) == ["secret_example-org_infra_package-publishing_REPO_SECRET"]
  and (.resource.github_actions_secret | keys) == ["secret_example-org_infra_REPO_SECRET"]' \
  "${work}/config.tf.json" >/dev/null || {
  echo "FAIL: the environment secret must render once, as github_actions_environment_secret only" >&2
  exit 1
}
cp "${src}"/*.tftest.hcl "${work}/"

( cd "$work" && tofu init -input=false -backend=false >/dev/null && tofu test )

# --- Case 2: facts unset (repo-only backward-compatible path) -----------------
# Reproduces the regression: with null fact params, the fact outputs must be
# ABSENT from the rendered config (not present-but-value-less) so the config is
# valid and plans cleanly.
repo_only_src="${src}/repo-only"
repo_only_work="$(mktemp -d)"
trap 'rm -rf "$work" "$repo_only_work"' EXIT

terranix "${repo_only_src}/default.nix" > "${repo_only_work}/config.tf.json"
jq . "${repo_only_work}/config.tf.json" >/dev/null

# Direct regression assertions on the rendered config: none of the three fact
# outputs may be present, and each present output MUST carry a `value` key (the
# precise defect: terranix strips `value = null`, leaving a value-less output).
for fact in expected_aws_account_id aws_region github_access_check_repository; do
  if jq -e --arg k "$fact" '.output | has($k)' "${repo_only_work}/config.tf.json" >/dev/null; then
    echo "FAIL: fact output '${fact}' must be absent for a repo-only (facts-unset) caller" >&2
    exit 1
  fi
done

# A root without environment secrets renders nothing about them.
if jq -e '(.resource | has("github_actions_environment_secret")) or (.output | has("managed_environment_secret_count"))' \
  "${repo_only_work}/config.tf.json" >/dev/null; then
  echo "FAIL: a root without environment secrets must render exactly as before" >&2
  exit 1
fi

missing_value="$(jq -r '.output | to_entries[] | select(.value | has("value") | not) | .key' "${repo_only_work}/config.tf.json")"
if [ -n "$missing_value" ]; then
  echo "FAIL: rendered output(s) missing required 'value' key: ${missing_value}" >&2
  exit 1
fi

cp "${repo_only_src}"/*.tftest.hcl "${repo_only_work}/"
( cd "$repo_only_work" && tofu init -input=false -backend=false >/dev/null && tofu test )
