#!/usr/bin/env bash
# Offline gate: the standalone Actions-secrets engine (../actions-secrets.nix)
# refuses to render inconsistent managed/payload/manifest id sets, with the same
# three diagnostics governance.nix raises:
#
#   * a managed id with no rendered payload
#       -> "missing GitHub secret payload ids: <ids>"
#   * a managed id that is not a manageWithTerraform manifest secret
#       -> "unknown managed GitHub secret ids: <ids>"
#   * a payload id that is not a manageWithTerraform manifest secret
#       -> "unknown GitHub secret payload ids: <ids>"
#
# Without these refusals a managed id with no payload rendered exit 0 with no
# resource and no diagnostic: a secret declared as managed was silently not
# managed. The consistent cases (with and without a manifest) must still render.
#
# Each case is rendered with terranix exactly as a consumer root would be. No
# credentials, no network, no provider download.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
engine="$(cd -- "${here}/.." && pwd)/actions-secrets.nix"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

repo_id="example-org/infra:REPO_SECRET"
org_id="example-org/ORG_SECRET"
stray_id="example-org/infra:STRAY_SECRET"

repo_payload="\"${repo_id}\" = {
      version = 1;
      providerId = \"${repo_id}\";
      providerResource = \"github_actions_secret\";
      scope = \"repository\";
      owner = \"example-org\";
      name = \"REPO_SECRET\";
      repository = \"infra\";
      keyId = \"1111111111111111111\";
      valueEncrypted = \"cmVwby1lbmNyeXB0ZWQtcGxhY2Vob2xkZXI=\";
    };"

stray_payload="\"${stray_id}\" = {
      version = 1;
      providerId = \"${stray_id}\";
      providerResource = \"github_actions_secret\";
      scope = \"repository\";
      owner = \"example-org\";
      name = \"STRAY_SECRET\";
      repository = \"infra\";
      keyId = \"1111111111111111111\";
      valueEncrypted = \"c3RyYXktZW5jcnlwdGVkLXBsYWNlaG9sZGVy\";
    };"

# A manifest in governance.nix's shape: only manageWithTerraform secrets are
# eligible; ORG_SECRET is declared but not Terraform-managed.
manifest="manifest = {
    secrets = [
      { providerId = \"${repo_id}\"; scope = \"repository\"; manageWithTerraform = true; }
      { providerId = \"${org_id}\"; scope = \"organization\"; manageWithTerraform = false; }
    ];
  };"

# write_case NAME MANAGED_IDS PAYLOAD_ENTRIES [EXTRA_ARGS]
write_case() {
  local name="$1" managed="$2" payloads="$3" extra="${4:-}"
  cat >"${work}/${name}.nix" <<EOF
{ ... }:
import ${engine} {
  githubOwner = "example-org";
  stateKey = "bootstrap/github/example-secrets.tfstate";
  managedDoc = {
    version = 1;
    providerIds = [ ${managed} ];
  };
  payloadDoc = {
    version = 1;
    payloads = {
    ${payloads}
    };
  };
  ${extra}
}
EOF
}

# expect_refusal NAME DIAGNOSTIC
expect_refusal() {
  local name="$1" diagnostic="$2" status=0
  terranix "${work}/${name}.nix" >"${work}/${name}.json" 2>"${work}/${name}.err" || status=$?
  if [ "$status" -eq 0 ]; then
    fail "${name}: terranix exited 0; expected a refusal naming '${diagnostic}'" \
      "(.resource = $(jq -c '.resource' "${work}/${name}.json")," \
      "managed_secret_count = $(jq -c '.output.managed_secret_count.value' "${work}/${name}.json"))"
  elif ! grep -qF -- "$diagnostic" "${work}/${name}.err"; then
    fail "${name}: terranix exited ${status} without the diagnostic '${diagnostic}'; stderr tail:"
    tail -n 5 "${work}/${name}.err" >&2
  else
    echo "ok: ${name} refused: ${diagnostic}"
  fi
}

# expect_render NAME REPO_SECRET_COUNT
expect_render() {
  local name="$1" count="$2" status=0
  terranix "${work}/${name}.nix" >"${work}/${name}.json" 2>"${work}/${name}.err" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "${name}: terranix exited ${status}; expected a clean render; stderr tail:"
    tail -n 5 "${work}/${name}.err" >&2
    return
  fi
  local got
  got="$(jq -r '.output.managed_secret_count.value' "${work}/${name}.json")"
  if [ "$got" != "$count" ]; then
    fail "${name}: managed_secret_count = ${got}; expected ${count}"
  elif ! jq -e --arg k "secret_example-org_infra_REPO_SECRET" \
    '.resource.github_actions_secret | has($k)' "${work}/${name}.json" >/dev/null; then
    fail "${name}: github_actions_secret.secret_example-org_infra_REPO_SECRET not rendered"
  else
    echo "ok: ${name} rendered ${count} repository secret(s)"
  fi
}

# 1. The reported defect: a managed id with no payload, no manifest.
write_case missing-payload "\"${repo_id}\"" ""
expect_refusal missing-payload "missing GitHub secret payload ids: ${repo_id}"

# 2. The same with a manifest that does know the id: still missing.
write_case missing-payload-manifest "\"${repo_id}\"" "" "$manifest"
expect_refusal missing-payload-manifest "missing GitHub secret payload ids: ${repo_id}"

# 3. A managed id the manifest does not declare at all.
write_case unknown-managed "\"${repo_id}\" \"${stray_id}\"" "${repo_payload}" "$manifest"
expect_refusal unknown-managed "unknown managed GitHub secret ids: ${stray_id}"

# 4. A managed id the manifest declares, but not as manageWithTerraform.
write_case unknown-managed-ineligible "\"${repo_id}\" \"${org_id}\"" "${repo_payload}" "$manifest"
expect_refusal unknown-managed-ineligible "unknown managed GitHub secret ids: ${org_id}"

# 5. A payload id the manifest does not declare.
write_case unknown-payload "\"${repo_id}\"" "${repo_payload} ${stray_payload}" "$manifest"
expect_refusal unknown-payload "unknown GitHub secret payload ids: ${stray_id}"

# 6. Consistent sets still render, with and without a manifest.
write_case consistent "\"${repo_id}\"" "${repo_payload}"
expect_render consistent 1
write_case consistent-manifest "\"${repo_id}\"" "${repo_payload}" "$manifest"
expect_render consistent-manifest 1

if [ "$failures" -ne 0 ]; then
  echo "${failures} case(s) failed" >&2
  exit 1
fi
echo "all actions-secrets payload-validation cases passed"
