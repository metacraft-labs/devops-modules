# Shared GitHub Terraform library

Company-agnostic Terranix helpers for managing GitHub via Terraform/OpenTofu.
Consumers supply their own data (repositories, policy, credentials); this
directory ships only the reusable logic. Pairs with the reusable Terraform CI
workflow (`.github/workflows/reusable-terraform-ci.yml`) and the plan policy in
`scripts/tofu-plan-policy.py`.

## `branch-protection.nix` — branch-protection rulesets

Renders `github_repository_ruleset` resources from a **branch-protection
policy** plus per-repository configuration. It standardizes on repository
rulesets (not classic branch protection), which is what lets a single
wildcard rule protect _every_ branch.

The policy is org-agnostic and best kept as shared data (for Metacraft this is
`metacraft-dev-guidelines/policies/branch-protection-policy.json`, consumed as a
`flake = false` input — no flake needed in the source repo). The policy fixes
_which branch classes gate on CI_; the caller passes each repository's concrete
required-check contexts.

### Usage

```nix
let
  branchProtection = import ./branch-protection.nix { inherit lib; };
in
branchProtection.mkRulesets {
  policy = builtins.fromJSON (builtins.readFile
    "${inputs.dev-guidelines}/policies/branch-protection-policy.json");
  repositories = {
    "my-product" = {
      repoClass = "product";                      # product | spec | infra | product-adapted-fork
      checks = {
        dev = [ "ci / build" "ci / test" ];       # concrete required-check contexts
        stable = [ "release" ];
      };
    };
    "my-infra" = {
      repoClass = "infra";
      checks.live = [ "terraform / plan" "lint" ];
    };
  };
}
```

`mkRulesets` returns `{ resource.github_repository_ruleset = { ... }; }`,
mergeable into a Terranix root that also declares the `github` provider.

### What it emits

- **One baseline ruleset per repository** targeting `~ALL` branches, blocking
  force pushes and deletions (`non_fast_forward` / `deletion`) — this is the
  "every branch protected from force push" universal rule.
  A class that overrides the baseline with `allowDeletion = true` (e.g.
  `agents-to-dev-*`, deleted once it lands) is excluded from that deletion
  rule. Its branches get a `baseline-protect-deletable-branches` ruleset that
  still blocks force pushes.
- **One ruleset per applicable branch class** (matched by `repoClass`) that
  gates on CI: `required_status_checks` with the repo's contexts, plus a
  `pull_request` rule when the class is PR-only. Classes that require neither
  (e.g. `agents`) emit no extra ruleset and rely on the baseline — so `agents`
  is protected from force-push but does **not** gate on CI, matching the
  branching policy.

### The two pull-request fields are not interchangeable

Both renderers here read them through the same
[`branch-policy-lib.nix`](./branch-policy-lib.nix), so one policy file cannot
render two different GitHub states:

| Policy field               | Decides                                                                                                                                                                              |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `requirePullRequest`       | whether the branch is **PR-only** — i.e. whether a `pull_request` rule is emitted at all. Absent means `true` on a `role = "mainline"` class or a default branch, `false` elsewhere. |
| `requirePullRequestReview` | the **required approval count only**. `false` yields `0`, which still leaves the PR gate in place.                                                                                   |

Gating the rule on the approval field is wrong in both directions. Required
approvals are being removed org-wide, so every class now carries
`requirePullRequestReview = false`: gating on it drops the PR requirement from
`stable`, `dev` and `live`, while deriving PR-only from a hand-maintained
repository list instead imposes one on spec `latest`, which the policy and the
operator both say accepts direct pushes. Tested offline by
[`tests/test-branch-protection.sh`](./tests/test-branch-protection.sh), including
the absent-value default and both ways the two fields can disagree.

### Validate offline

```bash
nix-instantiate --eval --strict --json example/config.nix > example/config.tf.json
cd example && tofu init -backend=false && tofu validate
```

The example is validated against the real `integrations/github` provider
schema (`tofu validate` → `Success`). A real consumer swaps the fixture for the
shared policy file and its own repository list.

## `mainline-protection.nix` — mainline PR-only rulesets for `governance.nix`

Renders one `mainline-protect` repository ruleset per repository whose
**mainline** branch (every policy branch class with `role = "mainline"`: product
`dev`, spec `latest`, infra `live`) is protectable, as plain entries in the
engine's `repositoryRulesets` schema. Each ruleset forbids deletion and
force-push, keeps an `OrganizationAdmin` bypass (not `enforce_admins`), and pins
**no** required status checks. It also requires a pull request (PR-only) unless
the mainline's policy class sets `requirePullRequest = false` (absent means
`true`, so older policies stay PR-only) or the caller lists the repository in
`directPushRepos`; such mainlines keep deletion + force-push protection only.
The `agents` integration branch is never targeted.

```nix
let
  mainline = import "${devops-modules}/terraform/github/mainline-protection.nix" {
    policy = builtins.fromJSON (builtins.readFile ./branch-protection-policy.json);
    repositories = inventory.repositories;
    overrides = { product = "dev"; };   # real mainline != inventory default branch
    excludeRepos = [ "some-fork" ];      # rebased onto upstream (force-push)
    directPushRepos = [ "workspace" ];   # OVERRIDE: loosen a PR-only class only
    visibilities = [ "public" ];         # GitHub Free: rulesets 403 on private
    enforcement = "evaluate";            # Enterprise: dry-run a cycle first
    requiredApprovingReviewCount = 0;    # null = derive from the policy class
  };
in
{
  governance = inventory // {
    repositoryRulesets = inventory.repositoryRulesets ++ mainline.rulesets;
  };
}
```

`directPushRepos` is an **override of** the policy field, never a substitute for
it. It exists for a repository whose class _is_ PR-only but that must accept
tooling pushes under the invoking user's own identity, so it may only loosen.
Naming a repository the policy had already made direct-push grants nothing, and
because the partition reports caller-named entries first, such an entry otherwise
looks exactly like one that is doing work — so it is listed in
`redundantDirectPushRepos`, which a caller's coverage gate should assert is
empty. A repository must not appear to get direct pushes merely because somebody
remembered to list it.

**Merge queue.** A mainline whose policy class carries an enabled `mergeQueue`
block (product `dev`/`stable`, infra `live`) can get a GitHub merge queue: the
ruleset `merge_queue` rule, with the class's settings (merge method, grouping
strategy, min/max group size, wait time, build concurrency, check timeout). It
is opt-in per repository through `mergeQueueRepos`. This is the policy's rollout
gate: a repository is listed only once every workflow that produces one of its
mainline's required checks triggers on `merge_group`. Otherwise the queue waits
for checks that never report, and the mainline freezes. `mergeQueueOverrides =
{ <repo> = { maxEntriesToBuild = 1; }; }` adjusts settings per repository,
except the merge method: the queue always merges with `MERGE`, the one method
that lands the merge commit it tested with the reviewed commits unchanged. The
renderer rejects a queue on a class without one, on a repository that is not
PR-only, a `mergeMethod` override (or a policy method other than `MERGE`), an
unknown key, and out-of-range values.

**Optional queues.** A class whose `mergeQueue` block says `enabled = false`
(the Metacraft policy since 2026-09-30: strict required checks, no queue by
default) renders no queue. A repository may still opt in by being listed in
`mergeQueueRepos` with a documented reason (>= 20 characters) in
`mergeQueueOptIns = { <repo> = "<reason>"; }`. Without a reason, it is
rejected.

**Allowed merge methods.** A PR-gated class's `allowedMergeMethods` (the
Metacraft policy: `["merge"]` on `stable`, `dev` and `live`) is rendered as the
`pull_request` rule's `allowed_merge_methods`, by this helper and by
`branch-protection.nix`. Squash collapses the reviewed series and rebase
rewrites every SHA, so neither may land on a PR-gated mainline
(branching-policy.md, "Repository Merge-Method Settings"). A ruleset that allows
only merge commits on a repository whose settings disable them leaves no
allowed method at all, so the helper also returns `repositoryMergeSettings`,
`{ <repo> = { allowMergeCommit; allowSquashMerge; allowRebaseMerge; }; }` for
every PR-only covered repository, derived from the same field. The caller
merges it into its `repositories` in the same change:

```nix
repositories = map (r: r // (mainline.repositoryMergeSettings.${r.name} or { })) inventory.repositories;
```

The `mergeQueues` output reports each queued
repository's settings, branch and the policy's `strictRequiredStatusChecks`
(false). The caller drops "require branches to be up to date" on that branch in
the same change, because the queue already tests every group against the
latest mainline.

It also returns `protectedRepos`, `prOnlyRepos`, `directPushRepos` (named by the
caller), `policyDirectPushRepos` (on a `requirePullRequest = false` class),
`directPushClasses`, `redundantDirectPushRepos`, `mainlines` and `uncovered`
(repo -> reason) for the caller's coverage report; the three direct-push/PR-only
repo lists partition `protectedRepos`. Unknown repo
names in the corrections, and overrides naming a non-mainline branch, fail the
evaluation. Unlike `branch-protection.nix` (raw resources for a hand-written
map), these entries flow through `governance.nix` and any caller-side filter,
such as an import-only adoption window. Tested offline by
[`tests/test-mainline-protection.sh`](./tests/test-mainline-protection.sh).

### No bypass (`noBypassPolicy`)

The shared branch-protection policy forbids bypass (`noBypass` in
`branch-protection-policy.json`; branching-policy.md, "No bypass"). Agents act
under their operator's identity, so any bypass the operator holds — an
`OrganizationAdmin` / `RepositoryRole` ruleset bypass actor, classic
`enforce_admins = false`, or `pull_request_bypassers` — is a bypass every agent
holds.

- `mainline-protection.nix` renders `bypassActors = [ ]` and
  `enforcement = "active"` by default. A non-empty `bypassActors` needs
  `bypassException`, and a non-active enforcement needs `enforcementException`
  (each the reason, at least 20 characters). Otherwise the evaluation throws.
- `governance.nix` takes an opt-in `noBypassPolicy = { rulesetExceptions ? { };
branchProtectionExceptions ? { }; }`. When it is set, the render throws on
  any rendered repository/organization ruleset with bypass actors or a
  non-`active` enforcement, and on any classic branch protection with
  `enforce_admins = false` or pull-request bypassers — unless its engine
  resource key (`repository-ruleset:<repo>:<name>`,
  `organization-ruleset:<name>`, `branch-protection:<repo>:<pattern>`) is listed
  with a documented reason. An exception naming no rendered resource also
  throws. The engine additionally exports
  `github_governance_ruleset_bypass_actor_count`,
  `github_governance_ruleset_non_active_count` and
  `github_governance_branch_protection_admin_bypass_count` for `tofu test`
  assertions. Tested by
  [`tests/test-no-bypass-policy.sh`](./tests/test-no-bypass-policy.sh).

A bypass that tooling genuinely needs, for example a release App that must write to
a PR-only branch, is granted narrowly (`Integration` by App id) as a documented
exception, never as an admin role.

## `forbidden-branches.nix` — rulesets for branches a repository class may not have

A policy branch class may carry `forbiddenBranches`: branch names or fnmatch
patterns that may not exist in a repository of that class. The Metacraft
policy forbids `agents` and `agents-to-dev-*` on spec `latest`, infra `live`
and `product-fork`, because only product repositories have an agent landing
branch. This helper renders one `forbidden-branches` repository ruleset per
repository in scope, as entries in the engine's `repositoryRulesets` schema:

- `target = "branch"`, `refNameInclude` = the class's list as `refs/heads/<name>`;
- rules `creation`, `update` and `nonFastForward`, and **no** `deletion`, so a
  stray branch can still be removed (the same shape as a `no-main-branch`
  ruleset). A creation restriction does not delete an existing branch;
- `enforcement = "active"`, `bypassActors = [ ]`. A deviation needs
  `enforcementException` / `bypassException` (at least 20 characters), as in
  `mainline-protection.nix`.

Repositories on a policy mainline are **derived** from the `mainlines` output of
`mainline-protection.nix`, so class derivation lives in one place. Product
`dev` forbids nothing, so product repositories are never in scope.
Product-adapted forks are **listed** in `forkRepos` with their product branch,
because a fork's product branch is not a policy mainline and cannot be derived.

```nix
let
  mainline = import "${devops-modules}/terraform/github/mainline-protection.nix" { ... };
  forbidden = import "${devops-modules}/terraform/github/forbidden-branches.nix" {
    inherit policy;
    repositories = inventory.repositories;
    mainlines = mainline.mainlines;
    excludeRepos = [ "some-fork" ];            # the SAME list mainline-protection gets
    forkRepos = { nim = "codetracer"; };       # fork -> product branch (= its default branch)
  };
in
{
  governance = inventory // {
    repositoryRulesets = inventory.repositoryRulesets ++ mainline.rulesets ++ forbidden.rulesets;
  };
}
```

It returns `rulesets`, `coveredRepos` (sorted), `byRepo`
(`{ <repo> = { class; branch; source = "mainline" | "fork"; forbidden; }; }`)
and `forbiddenByClass`. A policy with no `forbiddenBranches` renders nothing.
The evaluation throws, each case with its own message, on a forbidden entry that
matches a policy mainline, a branch class of the same `repoClass` as the
forbidding class (so `agents` cannot be forbidden on a product repository), or
the repository's own mainline or product branch. It also throws on a malformed
`forbiddenBranches`, and on a `forkRepos` entry that is unknown, archived,
excluded, already derived through `mainlines`, on a policy mainline, or whose
product branch is not its default branch. Undocumented bypass and non-active
enforcement throw too. The helper imports nothing, so a governance root can
vendor it verbatim. Tested offline, with the real helper, `mainline-protection.nix`
and engine and one named mutation per throw, by
[`tests/test-forbidden-branches.sh`](./tests/test-forbidden-branches.sh):

```bash
bash terraform/github/tests/test-forbidden-branches.sh
```

## `tf-bootstrap.nix` — CI-enabling GitHub Layer-0 root

The GitHub counterpart of the AWS `tf-bootstrap.nix`. It renders only the GitHub
facts the Terraform workflow reads to authenticate: the three AWS OIDC role-ARN
Actions variables (`AWS_TERRAFORM_{PLAN,APPLY,DRIFT}_ROLE_ARN`) and
`BACKEND_CONFIG_FILE`. Each consumer's `bootstrap/github/<name>/default.nix` is a
thin caller:

```nix
{ ... }:
import "${inputs.nixos-modules}/terraform/github/tf-bootstrap.nix" {
  awsAccountId = "…";
  namePrefix = "…-prod";               # state key derives: bootstrap/github/<namePrefix>.tfstate
  githubOwner = "…";                   # githubRepo defaults to "infra"
}
```

The reviewer team, its maintainers and repository grant, the `sensitive-change`
and `allow-destroy` labels, the `production` Environment and the deploy branch's
classic protection used to be rendered here. They are org governance, so each
consumer now models them in its CI-applied governance root
([`governance.nix`](#governancenix--github-governance-engine)). This module emits
`removed` blocks (`destroy = false`) for their old addresses, so bumping a
consumer's pin forgets them without touching GitHub. Import them into the
governance root **first**, then bump. The retired arguments (`reviewerTeam`,
`requiredStatusCheckContexts`, `enforceAdmins`, …) are still accepted;
`reviewerTeam.additionalMaintainers` is read only to name the membership
addresses to forget.

The `production` Environment's existence is CI-authentication plumbing (the
apply role trusts `repo:<owner>/<repo>:environment:production`), but it moved to
governance as a whole: GitHub models existence and policy as one object, and the
trust binds to the name, so an org admin can restore it with one GitHub call and
no AWS login. See metacraft-pm `infrastructure/terraform-bootstrap-boundary.md`.

See [`tf-bootstrap.example.nix`](./tf-bootstrap.example.nix) and
[`tests/test-bootstrap-render.sh`](./tests/test-bootstrap-render.sh).

## `governance.nix` — GitHub governance engine

Maps a declarative **governance model** (repositories, memberships, teams,
branch protection, Environments, Actions permissions/variables/access levels,
issue labels)
plus a **secret manifest** and the GitHub-encrypted **payloads** rendered by
`github-governance-secrets-render` into `github_*` Terraform resources, and
exposes the rich `output` block the bootstrap helper reads. It is the engine
behind each org's `terraform/github/<name>-governance-prod` root.

**Environment deployment-branch patterns.** An Environment's
`deploymentBranchPolicy` may name the branches allowed to deploy to it:
`branchPatterns = [ "cloud" ]` together with `customBranchPolicies = true` and
`protectedBranches = false`. Each pattern renders a
`github_repository_environment_deployment_policy` bound to the Environment's
resource. Without patterns, custom mode accepts no branch, and an Environment
with no policy at all accepts any branch. Patterns under the protected-branches
mode, or with custom policies off, are refused at eval time, since GitHub
allows only one mode.

**That root is Layer 1+, not Layer 0.** Org governance is policy, not pipeline
plumbing: nothing the CI/CD pipeline needs in order to run lives in it, so it
carries a `metadata.json` (`credential_mode: "github-app"`), is discovered by
`terraform/ci/terraform-ci-matrix`, and is plan-comment-applied like every other
managed root. The genuinely Layer-0 slice — the Actions secrets holding the CI
App credentials and the CI agenix key — belongs in a separate, small
`bootstrap/github/<name>-governance-secrets-prod` root built on
[`actions-secrets.nix`](#actions-secretsnix--standalone-actions-secrets-engine),
so the pipeline's own credentials are never writable by the pipeline. See
[root layering](../../docs/Terraform-Root-Layering.md#which-layer-a-root-belongs-to).

Everything company-specific is a parameter; the machinery (name sanitizers,
list→resource mappers, the secret-manifest validation that throws on unknown or
missing managed/payload ids) is org-agnostic. A consumer's `root.nix` becomes a
thin caller that resolves its local generated documents and passes its own data:

```nix
{ managedFile ? ./secrets/managed.generated.nix, payloadFile ? ./secrets/payloads.generated.nix, ... }:
{ ... }:
import "${inputs.nixos-modules}/terraform/github/governance.nix" {
  awsAccountId = "…";
  awsRegion = "us-east-1";
  githubOwner = "…";                                   # githubAccessCheckRepository defaults to <owner>/infra
  githubBootstrapStateKey = "bootstrap/github/…-governance-prod.tfstate";
  governance = import ./governance.nix;                 # the org inventory model (per-company data)
  manifest = import ./secrets/manifest.nix;             # the secret registry (per-company data)
  managedDoc = if builtins.pathExists managedFile then import managedFile else { providerIds = [ ]; };
  payloadDoc = if builtins.pathExists payloadFile then import payloadFile else { payloads = { }; };
}
```

The `governance` and `manifest` documents stay in each infra repo — they are the
org's inventory and secret facts. Only the mapper is shared. See
[`governance.example.nix`](./governance.example.nix) for a minimal renderable
model and [`tests/test-render.sh`](./tests/test-render.sh) for the offline check.

### Creating a repository with Terraform alone (`seed`)

Without help, a Terraform create of a modelled repository fails partway
through the apply. `github_repository` creates an **empty** repository. Every
repository also gets a `github_branch_default`, and that resource needs the
mainline to exist. GitHub gives an empty repository no branches.

A repository row may carry an opt-in `seed`:

```nix
{
  name = "new-tool";
  defaultBranch = "dev";
  description = "One sentence.";
  # …the usual fields…
  seed = {
    authorName = "Jane Operator";          # identity of the first commit
    authorEmail = "jane@example.com";
    message = "Initial commit";            # optional
    readme = "# new-tool\n";               # optional; default "# <name>\n\n<description>\n"
  };
}
```

The engine then renders a `terraform_data.seed_<key>` whose `local-exec`
provisioner pushes one commit (a `README.md`) to `refs/heads/<defaultBranch>`
over HTTPS. It authenticates with the `GITHUB_TOKEN` the provider already uses.
An empty repository takes the **first branch pushed** as its default branch, so
the mainline becomes the default and `main` is never created. Every resource
that names the repository, through `repository` or the `repository_id` node
reference, gets a `depends_on` on the seed. Those resources include the
`github_branch_default` and the rulesets, so a PR-only ruleset cannot exist yet
when the seed push runs.

Rejected alternatives, checked against `integrations/github` v6.12.1:

- `github_repository.auto_init` commits to GitHub's default branch name, which
  is usually `main`. That is the branch the `no-main-branch` ruleset forbids.
  Creating it and deleting it afterwards still creates it. The org's default
  branch name cannot be set through the API either.
- `github_repository_file` with `branch = <mainline>` first checks that the
  branch exists. `autocreate_branch` branches from a source ref, and an empty
  repository has none. Without `branch`, the file is committed to the
  repository's reported default branch, which is `main` again.
- The Git database API (blobs, trees, commits, refs) returns 409 on an empty
  repository.
- `template` needs a template repository for each mainline name, and it copies
  that repository's content.

Properties:

- **Opt-in and inert for everything else.** With no `seed` row, the render is
  byte-identical to the render without this feature: no `terraform_data`, and
  no `depends_on`. Existing repositories plan no diff.
- **Idempotent.** The script lists the remote heads first. If the mainline
  already exists, it exits 0 without pushing, so a re-run after a partial
  apply, or a `seed` left on an adopted repository, does nothing. A repository
  that has other branches but not the mainline is refused rather than pushed
  to, because it would no longer take the mainline as its default.
- **Runs once.** Provisioners run at create time only. The seed is replaced
  only if the repository's `node_id` or the mainline name changes. Removing
  `seed` once the repository exists destroys only the `terraform_data`, which
  is a no-op on GitHub.
- **Refused at eval:** a `seed` on an archived repository, and a `seed` without
  `authorName`/`authorEmail`, because a public repository keeps its first
  commit forever.
- Requirements on the apply host: `bash`, `git` and `base64` on `PATH`. The
  token must be able to push contents. A GitHub App installation token needs
  `contents: write`. The token is passed to git through `GIT_CONFIG_*`
  environment variables, so it never appears in a command line.
  `GOVERNANCE_SEED_REMOTE`, when set, replaces the GitHub URL. It is the seam
  the offline test uses to push to a local bare repository.

[`tests/test-repository-seed.sh`](./tests/test-repository-seed.sh) checks the
golden no-diff for unseeded repositories and the ordering in the render and the
plan graph. It also runs a mock-provider `tofu test` apply whose real
provisioner pushes to a local bare repository, then checks that only the
mainline exists and that a second run is a no-op.

### Org-wide team grants

`governance.teamRepositories` enumerates one grant per (team, repo). For an
access policy phrased as _"this team reaches **every** repo"_, enumerating is the
wrong shape: the list is correct only until the next repo is created, and the
gap it leaves is invisible — the rule still reads as "all".

`governance.orgWideTeamRepositories` states that policy once and lets the engine
expand it over `governance.repositories`:

```nix
orgWideTeamRepositories = [
  { teamSlug = "codetracer"; permission = "maintain"; }
];
```

A repository added to the model later inherits the grant with no edit to the
rule.

Where a rule and an explicit `teamRepositories` entry cover the same (team,
repo) pair, **the stronger permission wins** (`pull` < `triage` < `push` <
`maintain` < `admin`). Both directions are deliberate:

- an explicit `admin` is **not** downgraded by a blanket `maintain` rule — adding
  an org-wide floor must never quietly strip a privilege someone chose;
- an explicit `push` **is** raised to `maintain` — otherwise a single stale row
  silently falsifies a rule that claims to cover everything.

Two guardrails throw at eval rather than half-applying a rule: a rule whose
`permission` is a custom repository role (unrankable, so it could not be
compared consistently against explicit grants), and more than one rule for the
same team (the outcome would depend on list order). An _explicit_ custom role is
left exactly as written — the engine cannot know whether it outranks `maintain`,
and guessing could strip privileges or invent them.

[`tests/test-org-wide-team-grants.sh`](./tests/test-org-wide-team-grants.sh)
covers the expansion, both precedence directions, and both throws.

### Actions access from other repositories (`actionsRepositoryAccessLevels`)

A private or internal repository's actions and reusable workflows are usable
from other repositories only as far as its "Actions > General > Access" setting
allows. At `none`, the default for a new private repository, a caller's
`uses: <owner>/<repo>/.github/workflows/<file>@<ref>` fails at workflow
resolution
([GitHub docs](https://docs.github.com/en/actions/sharing-automations/sharing-actions-and-workflows-with-your-organization)).
The optional `actionsRepositoryAccessLevels` list governs it:

```nix
actionsRepositoryAccessLevels = [
  { repository = "shared-ci"; accessLevel = "organization"; }  # none | user | organization | enterprise
];
```

Each row renders one `github_actions_repository_access_level` (importable by
bare repository name) and the model gains the
`github_governance_actions_repository_access_level_count` output. A model
without rows renders exactly as before. The list is sparse: name only the
repositories whose level you govern. Removing a row destroys the resource, and
the provider's delete sets the level back to `none`, so removal revokes the
access.

The render throws on an unknown level, on a repository listed twice, on one the
model does not know, on an archived one, and on a public one: GitHub answers 422
for a public repository, whose actions every repository may use already.
[`tests/test-actions-repository-access-level.sh`](./tests/test-actions-repository-access-level.sh)
covers the shape, the absent-list identity and each rejection.

### Security posture the engine models

Three free-on-every-plan dimensions, all optional and all rendered only when the
consumer's inventory supplies them:

| Inventory field                      | Resource                                        | Notes                                                                                                                                                                 |
| ------------------------------------ | ----------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `repositories[].securityAndAnalysis` | `github_repository.security_and_analysis`       | `secretScanning` + `secretScanningPushProtection`, both required together. Nested block — rides the existing `github_repository` import, so it needs no import block. |
| `vulnerabilityAlerts[]`              | `github_repository_vulnerability_alerts`        | `{ repository, enabled }`, imported by bare repository name.                                                                                                          |
| `dependabotSecurityUpdates[]`        | `github_repository_dependabot_security_updates` | `{ repository, enabled }`, imported by bare repository name.                                                                                                          |

Two constraints are enforced rather than documented. `advancedSecurity` and the
other `security_and_analysis` sub-blocks are rejected at eval time: GitHub
renamed `advanced_security` to `code_security` in its responses while provider
6.12.1 still sends and reads `advanced_security`, and `code_security`,
`secret_scanning_ai_detection` and `secret_scanning_non_provider_patterns` are
schema-only — declaring any of them yields a permanent diff and no API call. And
the two sub-blocks must be supplied together, because an omitted one is left
Computed and drifts silently.

Model **every** repository in the two list-shaped dimensions, not only the
enabled ones: a disabled feature imports cleanly as `enabled = false`, whereas an
unmodelled repository is a creation waiting to happen. Seed from observed values;
enabling is a later, separately reviewed change against a populated state.

Verifying an extraction is a no-op is the same as for the AWS module: render the
original `root.nix` and the thin caller with identical data and `diff` the
`nix eval --json | jq -S` output — empty diff == zero plan diff == safe.

## Import-phase tooling

Company-agnostic tools for adopting an existing GitHub org into Terraform (the
one-time [import phase](../../docs/Terraform-Import-Phase.md)). None hardcode an
org — owner / root-config / repo-root are parameters.

- **`github-inventory`** — read-only inventory of the org (repos, branch
  protection, Environments, Actions vars/permissions, labels, team grants,
  security posture) into `.result/` as raw JSON + a redacted `inventory.md`.
  Secret values are never read. `--owner <org>` (or `GITHUB_OWNER`),
  `--all-repos`.

  Collaborators are captured under three affiliations and they are **not**
  interchangeable. `repo-collaborators-*.json` is `affiliation=direct` and is
  the only one that corresponds to a `github_repository_collaborator`;
  `repo-outside-collaborators-*.json` is `affiliation=outside`; and
  `repo-effective-access-*.json` is `affiliation=all` — effective access,
  including team-derived and owner-derived grants. Reading the last one as if it
  were the first produces import blocks for collaborations that do not exist,
  and, if applied as creations, direct grants that survive removal from the
  team. [`tests/test-collaborator-affiliation.sh`](./tests/test-collaborator-affiliation.sh)
  is the negative control.

- **`github-governance-import-blocks`** — credential-free generator that reads a
  repo's reviewed `terraform/<root-config>/governance.nix` (falling back to
  `bootstrap/<root-config>/` for a Layer-0 root) and emits OpenTofu
  `import {}` blocks. `--owner`, `--root-config`, `--root-dir`, `--scope`. Output
  stays under `.result/<layer>/<root-config>/` and is never committed. Scopes
  include `vulnerability-alerts` and `dependabot-security-updates`;
  `security_and_analysis` has no scope of its own because it is a nested block on
  `github_repository` and rides the `repositories` import.
- **`github-governance-import-ci`** — the CI harness (plan / gated apply) that
  runs the generator + plan and **refuses any non-import action** (≥1 import, 0
  add/change/destroy/replace; typed confirm for apply). Driven by env
  (`GOVERNANCE_ROOT_CONFIG`, `GOVERNANCE_ROOT`, `GOVERNANCE_RESULT_ROOT`,
  `BACKEND_CONFIG_FILE`, `GOVERNANCE_TOKEN_PATH`).

## Secret adoption + rotation tooling (M3/M4)

Company-agnostic tools for the secret side of governance — backing up, rendering,
and rotating the GitHub Actions secrets the [governance engine](#governancenix--github-governance-engine)
manages. All are parameterized by env: `GOVERNANCE_ROOT_CONFIG`
(e.g. `github/<name>-governance-prod`) and `GOVERNANCE_REPO_ROOT` (default CWD).
See the [import-phase methodology](../../docs/Terraform-Import-Phase.md) (M3/M4)
and [secret-rotation methodology](../../docs/GitHub-Secret-Rotation.md).

- **`github-governance-secrets-render`** — renders GitHub-encrypted (libsodium
  sealed-box) payloads for the managed secrets from their agenix `.age` sources,
  writing `secrets/{payloads,managed}.generated.nix`. Plaintext is decrypted only
  into a private temp dir, never onto the command line. Select with `--secret`,
  `--group`, `--all`, or `--set SET` (data-driven: matches the manifest secret's
  `sets` field — no hardcoded credential sets).
  An organization secret with `visibility = "selected"` names its repositories
  in `selectedRepositories` (gh's `--repos` takes names); one that selects no
  repository renders with `--no-repos-selected`. Tested offline by
  [`tests/test-secrets-render-org-visibility.sh`](./tests/test-secrets-render-org-visibility.sh).
- **`github-secret-rotation-intake`** — creates/verifies the `.age` replacement
  files for rotation; never writes to GitHub, never prints values.
- **`github-secret-rotation-plan`** / **`github-secret-consumer-matrix`** —
  read-only Markdown reports (rotation groups from the manifest; consumer matrix
  from `secrets/consumers.nix`).
- **`github-secret-rotate`** — issuer-aware dispatcher. Reads the matched
  manifest secret's `rotationHandler` and execs the per-repo handler under
  `$GOVERNANCE_SECRET_HANDLERS_DIR` (default `<root>/secret-handlers`); prints the
  manifest entry and stops if none is declared. Issuer handlers stay per-repo.
- **`github-governance-token`** — CI helper that mints a short-lived GitHub App
  installation token (already org-agnostic).

To adopt secrets, a consumer adds entries to `secrets/manifest.nix` (optionally
with `sets` / `rotationHandler`), places `.age` sources under `secrets/actions/`,
then runs render → reviewed governance plan/apply.

## `actions-secrets.nix` — standalone Actions-secrets engine

Emits only `github_actions_secret` resources from rendered, GitHub-encrypted
payloads — no repos, no teams, no org settings. Two distinct uses:

- as a **managed** root (`terraform/github/secrets-<name>-prod`, `credential_mode:
github-app`) for ordinary per-repo application secrets, which are
  plan-comment-applied like anything else; and
- as the small **Layer-0** root (`bootstrap/github/<name>-governance-secrets-prod`)
  holding only the chicken-and-egg secrets the pipeline authenticates with.

Resource keys and attribute shape match `governance.nix` exactly
(`github_actions_secret.secret_<providerId>`, `key_id` + `value_encrypted`), so
state and the targeted `github-bootstrap` secret flows are interchangeable
between the two engines.

It also refuses inconsistent id sets the way `governance.nix` does: a managed
provider id with no rendered payload fails the render ("missing GitHub secret
payload ids") instead of silently emitting no resource. Passing the optional
reviewed `manifest` additionally refuses managed or payload ids that are not
`manageWithTerraform` manifest secrets ("unknown managed GitHub secret ids",
"unknown GitHub secret payload ids"). See
[`tests/test-actions-secrets-payload-validation.sh`](./tests/test-actions-secrets-payload-validation.sh).

## `github-bootstrap` — GitHub Layer-0 driver

Org-admin driver for the GitHub side of Layer 0: the CI-enabling repo settings
(the `production` Environment, deploy-branch protection, OIDC role-ARN Actions
variables, CODEOWNERS) and the small governance-secrets root. Human-applied,
out-of-band — never through the pipeline it enables, because the pipeline
depends on these settings and secrets to run. It is **not** the path for the org
governance root itself: that is Layer 1+ and runs through the PR workflow.

Subcommands: `plan` / `apply` / `outputs`, plus the targeted
`governance-app-secrets-{plan,apply}` (writes the two `GH_GOVERNANCE_APP_*` org
secrets so governance CI can authenticate). Like `aws-bootstrap` it guards the
AWS account owning the shared S3 state backend via STS, verifies the GitHub
token can administer the target repo, and hardcodes nothing company-specific:

```bash
github-bootstrap plan github/<name> --root-dir <repo>
```

The backend file derives from the config (`backends/<config-slug>.hcl`,
overridable via `GITHUB_BOOTSTRAP_BACKEND_FILE`); the org for the governance
secret targets is read from the rendered outputs.
