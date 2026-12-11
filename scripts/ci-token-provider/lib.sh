#!/usr/bin/env bash
# Org-agnostic helpers for provisioning the cross-repo clone App secrets
# onto repositories.
#
# Model
# -----
# The clone App is a separate GitHub App that holds `contents: read` only.
# Its non-expiring private key mints short-lived installation tokens on
# demand: in CI via the reusable workflows, which narrow the token to
# `permission-contents: read`, or via the `create-app-token` composite
# action in this repo, whose `permission-contents` defaults to `read`.
# Consumers store the App ID and the App private key as per-repo Actions
# secrets:
#
#   * CI_CLONE_APP_ID  — numeric App ID (public)
#   * CI_CLONE_APP_KEY — App RSA private key, PEM
#
# The App behind this tooling must be that contents:read clone App, never a
# GARM runner App: GARM runner Apps' keys are not distributed as Actions
# secrets. Two guards hold that line, and each refuses (non-zero status,
# message on stderr) before anything is decrypted or written:
#
#   * ctp_refuse_runner_app_key — CTP_KEY_AGE must not resolve to a path
#     containing /github-runners/, where GARM runner App keys are kept;
#   * ctp_refuse_deprecated_secret_names — neither secret name may start
#     with CI_TOKEN_PROVIDER_ (deprecated names that no workflow reads).
#
# This library is deliberately company-agnostic: the App ID, the agenix
# file holding the private key, the age identity, the target repos, and
# (optionally) the secret names are all provided by the caller. Each
# company's infra repo supplies those values; the logic lives here.
#
# Required inputs (env):
#   CTP_APP_ID        numeric GitHub App ID of the clone App
#   CTP_KEY_AGE       path to the agenix file holding the clone App private key
#   CTP_AGE_IDENTITY  path to an age identity that can decrypt CTP_KEY_AGE
#
# Optional inputs (env), with defaults:
#   CTP_APP_ID_SECRET_NAME       (default: CI_CLONE_APP_ID)
#   CTP_PRIVATE_KEY_SECRET_NAME  (default: CI_CLONE_APP_KEY)

set -euo pipefail

CTP_APP_ID_SECRET_NAME="${CTP_APP_ID_SECRET_NAME:-CI_CLONE_APP_ID}"
CTP_PRIVATE_KEY_SECRET_NAME="${CTP_PRIVATE_KEY_SECRET_NAME:-CI_CLONE_APP_KEY}"

ctp_require_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ci-token-provider: required command '$cmd' is not on PATH" >&2
    return 1
  fi
}

ctp_require_env() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "ci-token-provider: required env '$name' is not set" >&2
    return 1
  fi
}

# Print $1 as an absolute path, with symlinks resolved where realpath or
# readlink -f can do it, else lexically.
ctp_resolve_path() {
  local path="$1" out
  if out=$(realpath -- "$path" 2>/dev/null) && [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  elif out=$(readlink -f -- "$path" 2>/dev/null) && [[ -n "$out" ]]; then
    printf '%s\n' "$out"
  elif [[ "$path" == /* ]]; then
    printf '%s\n' "$path"
  else
    printf '%s\n' "$PWD/$path"
  fi
}

# Refuse a CTP_KEY_AGE that resolves to a path containing /github-runners/:
# GARM runner App keys are kept there, and this tooling provisions only the
# contents:read clone App's key. The path as given, its absolute form and its
# resolved form are all checked, case-insensitively (macOS volumes usually
# are). Every return is explicit: callers run this inside $(...), where bash
# clears errexit.
ctp_refuse_runner_app_key() {
  ctp_require_env CTP_KEY_AGE || return 1
  local given="$CTP_KEY_AGE" absolute resolved candidate
  if [[ "$given" == /* ]]; then
    absolute="$given"
  else
    absolute="$PWD/$given"
  fi
  resolved=$(ctp_resolve_path "$given")
  for candidate in "$given" "$absolute" "$resolved"; do
    candidate=$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')
    if [[ "$candidate" == */github-runners/* ]]; then
      echo "ci-token-provider: refusing CTP_KEY_AGE '$given' (resolves to '$resolved'): it is under a github-runners/ directory, where GARM runner App keys are kept. This tooling provisions only the contents:read clone App's key; point CTP_KEY_AGE at that App's agenix file." >&2
      return 1
    fi
  done
}

# Refuse a secret name that starts with CI_TOKEN_PROVIDER_: those names are
# deprecated, no workflow reads them, and the clone App's secrets are
# CI_CLONE_APP_ID / CI_CLONE_APP_KEY. GitHub secret names are
# case-insensitive, so the comparison is too.
ctp_refuse_deprecated_secret_names() {
  local name upper
  for name in "$CTP_APP_ID_SECRET_NAME" "$CTP_PRIVATE_KEY_SECRET_NAME"; do
    upper=$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')
    if [[ "$upper" == CI_TOKEN_PROVIDER_* ]]; then
      echo "ci-token-provider: refusing secret name '$name': CI_TOKEN_PROVIDER_* names are deprecated and no workflow reads them; use CI_CLONE_APP_ID / CI_CLONE_APP_KEY (the defaults)." >&2
      return 1
    fi
  done
}

# Every guard, for entry points to run before decrypting anything.
ctp_preflight() {
  ctp_refuse_deprecated_secret_names || return 1
  ctp_refuse_runner_app_key || return 1
}

# Decrypt the App private key from the age file and print the PEM to
# stdout. Run once and reuse to avoid repeated passphrase prompts.
ctp_decrypt_private_key() {
  ctp_refuse_runner_app_key || return 1
  ctp_require_command age
  ctp_require_env CTP_KEY_AGE
  ctp_require_env CTP_AGE_IDENTITY
  if [[ ! -f "$CTP_KEY_AGE" ]]; then
    echo "ci-token-provider: agenix file not found at: $CTP_KEY_AGE" >&2
    return 1
  fi
  if [[ ! -f "$CTP_AGE_IDENTITY" ]]; then
    echo "ci-token-provider: age identity not found at: $CTP_AGE_IDENTITY" >&2
    return 1
  fi
  age --decrypt -i "$CTP_AGE_IDENTITY" "$CTP_KEY_AGE"
}

# Set both secrets on a single repo. The PEM is piped in over stdin so it
# never lands in `ps` output, on disk, or in shell history.
#
#   $1    — owner/name of the repo
#   stdin — the App private key PEM
ctp_apply_to_repo() {
  local repo="$1"
  ctp_refuse_deprecated_secret_names || return 1
  ctp_require_command gh
  ctp_require_env CTP_APP_ID

  if [[ ! "$repo" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]]; then
    echo "ci-token-provider: repo '$repo' must be in owner/name form" >&2
    return 2
  fi

  local pem
  pem=$(cat)
  if [[ -z "$pem" ]]; then
    echo "ci-token-provider: empty PEM piped in for $repo" >&2
    return 1
  fi

  echo "==> $repo"
  gh secret set "$CTP_APP_ID_SECRET_NAME" --body "$CTP_APP_ID" --repo "$repo"
  printf '%s' "$pem" | gh secret set "$CTP_PRIVATE_KEY_SECRET_NAME" --repo "$repo"
}
