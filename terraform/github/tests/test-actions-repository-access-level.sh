#!/usr/bin/env bash
# Exercises governance.nix's `actionsRepositoryAccessLevels` dimension: a
# private repository's "Actions > General > Access" setting, rendered as
# `github_actions_repository_access_level`.
#
# THE DEFECT THIS EXISTS FOR. With the level at `none` (the default for a new
# private repository), a workflow in another repository that calls this one's
# reusable workflow fails at workflow resolution, before any job starts
# (https://docs.github.com/en/actions/sharing-automations/sharing-actions-and-workflows-with-your-organization).
# The engine had no way to set it, so a consumer could only change it by hand,
# outside review and drift detection.
#
# WHAT IT ASSERTS.
#   1. ABSENT: a model with no `actionsRepositoryAccessLevels` renders no such
#      resource and no such output, and renders byte-identically to the same
#      model with an empty list (existing consumers are unaffected);
#   2. SHAPE: each row renders one resource keyed by repository, carrying
#      `repository` and `access_level`, and the count output;
#   3. REJECTED (negative controls): an unknown level, a public repository
#      (GitHub answers 422), an archived repository, a repository the model
#      does not know, a row without a repository, and a repository listed twice
#      each THROW, with their own message.
#
# Offline: Nix eval of the real engine over a literal inventory. No mocks.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
engine="${here}/../governance.nix"
fail=0

# $1 = extra governance fields (Nix attrset body), $2 = jq-free Nix projection
render() {
  nix eval --json --impure --expr "
    let
      repo = name: extra: {
        inherit name;
        visibility = \"private\"; hasIssues = true; hasProjects = false;
        hasWiki = false; hasDiscussions = false; allowForking = false; archived = false;
        isTemplate = false; webCommitSignoffRequired = false; defaultBranch = \"dev\";
      } // extra;
      rendered = import ${engine} {
        awsAccountId = \"000000000000\";
        awsRegion = \"us-east-1\";
        githubOwner = \"example-org\";
        githubBootstrapStateKey = \"x.tfstate\";
        manifest.secrets = [ ];
        governance = {
          snapshot.source = \"fixture\";
          organization.actionsPermissions = { enabledRepositories = \"all\"; allowedActions = \"all\"; shaPinningRequired = false; };
          repositories = [
            (repo \"lib\" { })
            (repo \"other-private\" { })
            (repo \"open\" { visibility = \"public\"; })
            (repo \"frozen\" { archived = true; })
          ];
          memberships = [ ];
          teamRepositories = [ ];
          outsideCollaborators = [ ];
          branchProtections = [ ];
          repositoryEnvironments = [ ];
          actionsRepositoryPermissions = [ ];
          actionsVariables = [ ];
          issueLabels = [ ];
          repositoryRulesets = [ ];
          organizationRulesets = [ ];
          deferredResources = [ ];
        } // { $1 };
      };
    in { inherit (rendered) resource output; }
  "
}

expect_reject() { # $1 desc, $2 fields, $3 expected message fragment
  if out="$(render "$2" 2>&1)"; then
    echo "FAIL: $1 (was accepted)"
    fail=1
  elif grep -qF -- "$3" <<<"$out"; then
    echo "ok: $1"
  else
    echo "FAIL: $1 (rejected, but not with \"$3\": ${out: -400})"
    fail=1
  fi
}

# 1. ABSENT
absent="$(render "")"
empty="$(render "actionsRepositoryAccessLevels = [ ];")"
if [[ "$(jq '.resource | has("github_actions_repository_access_level")' <<<"$absent")" != false ]]; then
  echo "FAIL: a model without actionsRepositoryAccessLevels rendered an access-level resource"
  fail=1
elif [[ "$(jq '.output | has("github_governance_actions_repository_access_level_count")' <<<"$absent")" != false ]]; then
  echo "FAIL: a model without actionsRepositoryAccessLevels rendered the count output"
  fail=1
elif [[ "$(jq -S . <<<"$absent")" != "$(jq -S . <<<"$empty")" ]]; then
  echo "FAIL: an empty actionsRepositoryAccessLevels list must render byte-identically to none"
  fail=1
else
  echo "ok: no rows render nothing, identically to an absent list"
fi

# 2. SHAPE
shaped="$(render 'actionsRepositoryAccessLevels = [
  { repository = "lib"; accessLevel = "organization"; }
  { repository = "other-private"; accessLevel = "none"; }
];')"
want='{"actions_repository_access_level_lib":{"access_level":"organization","repository":"lib"},"actions_repository_access_level_other_private":{"access_level":"none","repository":"other-private"}}'
got="$(jq -cS '.resource.github_actions_repository_access_level' <<<"$shaped")"
if [[ "$got" != "$want" ]]; then
  echo "FAIL: access-level resources: got $got, want $want"
  fail=1
elif [[ "$(jq '.output.github_governance_actions_repository_access_level_count.value' <<<"$shaped")" != 2 ]]; then
  echo "FAIL: github_governance_actions_repository_access_level_count"
  fail=1
else
  echo "ok: each row renders one resource keyed by repository, and the count"
fi

# 3. REJECTED
# The backticks are literal: they are part of the expected message.
# shellcheck disable=SC2016
expect_reject "an unknown access level is rejected" \
  'actionsRepositoryAccessLevels = [ { repository = "lib"; accessLevel = "org"; } ];' \
  'lib: accessLevel `org` is not one of none, user, organization, enterprise'
expect_reject "a public repository is rejected" \
  'actionsRepositoryAccessLevels = [ { repository = "open"; accessLevel = "organization"; } ];' \
  'open: is public; the access level applies to private and internal repositories only'
expect_reject "an archived repository is rejected" \
  'actionsRepositoryAccessLevels = [ { repository = "frozen"; accessLevel = "organization"; } ];' \
  'frozen: is archived'
expect_reject "a repository the model does not know is rejected" \
  'actionsRepositoryAccessLevels = [ { repository = "ghost"; accessLevel = "organization"; } ];' \
  'ghost: not a repository in the governance model'
expect_reject "a row without a repository is rejected with its message" \
  'actionsRepositoryAccessLevels = [ { accessLevel = "organization"; } ];' \
  '<no repository>: not a repository in the governance model'
expect_reject "a repository listed twice is rejected" \
  'actionsRepositoryAccessLevels = [ { repository = "lib"; accessLevel = "organization"; } { repository = "lib"; accessLevel = "none"; } ];' \
  'lib: listed more than once'

if [[ "$fail" == 0 ]]; then
  echo "OK: actionsRepositoryAccessLevels renders and validates as specified"
else
  exit 1
fi
