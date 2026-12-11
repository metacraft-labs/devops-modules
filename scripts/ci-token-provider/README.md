# ci-token-provider

Org-agnostic tooling for the cross-repo **clone App**: a GitHub App that
holds `contents: read` only, whose **non-expiring** private key mints
**short-lived** installation tokens on demand, replacing long-lived PATs
for cloning private repositories in CI.

The App behind this tooling must be that contents:read clone App, never a
GARM runner App. GARM runner Apps administer self-hosted runners, and their
keys are not distributed as Actions secrets. `lib.sh` enforces this before
anything is decrypted or written, exiting non-zero with a message when:

- `CTP_KEY_AGE` resolves to a path containing `/github-runners/`, where GARM
  runner App keys are kept; or
- a configured secret name starts with `CI_TOKEN_PROVIDER_`. Those names are
  deprecated and no workflow reads them.

Two halves:

- **Consumption** (in CI): `reusable-lint.yml` and `reusable-recorder-ci.yml`
  read the `CI_CLONE_APP_ID` / `CI_CLONE_APP_KEY` secrets and mint a token
  narrowed to `permission-contents: read`; the
  [`create-app-token`](../../.github/create-app-token/action.yml) composite
  action mints a scoped token from the App ID + private key.
- **Provisioning** (this dir): `configure-github-repo.sh` writes the
  `CI_CLONE_APP_ID` / `CI_CLONE_APP_KEY` secrets onto a repo, decrypting
  the key from agenix.

This code carries **no company-specific values**. Each infra repo passes
its own `CTP_APP_ID`, `CTP_KEY_AGE`, `CTP_AGE_IDENTITY`, and repo list
(e.g. via its flake devshell / Justfile, with `nixos-modules` as a flake
input). Terraform-managed infra repos should instead declare the two
secrets via `github_actions_secret` sourced from the same agenix key.
