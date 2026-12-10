#!/usr/bin/env bash
# The dev shell's `terranix` must render with this flake's locked nixpkgs, not
# with whatever `<nixpkgs>` the host's NIX_PATH names.
#
# Upstream Terranix defaults its package set to `<nixpkgs>`, and the governance
# tests here call it without `--pkgs`, so their renders silently followed the
# host. The reusable Terraform workflow already passes
# `--pkgs "$(nix eval --raw nixpkgs#path --inputs-from <flake>)"`; the dev shell
# must select the same package set when the caller passes none.
#
# Three checks, each on a real governance root (actions-secrets-org-scope):
#   1. With NIX_PATH naming a nixpkgs that throws when imported, a bare
#      `terranix <root>` still renders.
#   2. That render is byte-identical to an explicit
#      `terranix --pkgs <flake nixpkgs> <root>`, the workflow's command.
#   3. A caller's own `--pkgs` still wins: pointing it at the throwing nixpkgs
#      fails with that nixpkgs' error, even with NIX_PATH naming the locked one.
#
# Run inside the dev shell (`nix develop`). No credentials, no network beyond
# what the dev shell already needs.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
flake="$(cd -- "${here}/../../.." && pwd)"
root="${here}/actions-secrets-org-scope/default.nix"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A stand-in for a host nixpkgs that differs from the flake's: importing it
# fails with a recognisable message, so any use of it is visible.
host_pkgs="${work}/host-nixpkgs"
marker="host <nixpkgs> was imported instead of the flake's locked nixpkgs"
mkdir "$host_pkgs"
printf '_: throw "%s"\n' "$marker" > "${host_pkgs}/default.nix"

locked_pkgs="$(nix eval --raw nixpkgs#path --inputs-from "$flake")"
[[ -e "${locked_pkgs}/default.nix" ]] || {
  echo "FAIL: flake nixpkgs path '${locked_pkgs}' has no default.nix" >&2
  exit 1
}

fail=0

# 1. A bare render ignores the host alias.
if NIX_PATH="nixpkgs=${host_pkgs}" terranix "$root" \
  > "${work}/default.json" 2> "${work}/default.stderr"; then
  echo "ok: bare terranix renders with a poisoned host NIX_PATH"
else
  echo "FAIL: bare terranix used the host NIX_PATH instead of the flake's nixpkgs:" >&2
  cat "${work}/default.stderr" >&2
  fail=1
fi

# 2. ... and selects exactly the flake's nixpkgs, as the workflow does.
NIX_PATH="nixpkgs=${host_pkgs}" terranix --pkgs "$locked_pkgs" "$root" \
  > "${work}/locked.json"
jq . "${work}/locked.json" >/dev/null
if [[ "$fail" == 0 ]] && cmp -s "${work}/locked.json" "${work}/default.json"; then
  echo "ok: bare render is byte-identical to --pkgs <flake nixpkgs>"
else
  echo "FAIL: bare render is missing or differs from terranix --pkgs ${locked_pkgs}" >&2
  fail=1
fi

# 3. An explicit --pkgs from the caller still takes precedence.
if NIX_PATH="nixpkgs=${locked_pkgs}" terranix --pkgs "$host_pkgs" "$root" \
  > "${work}/override.json" 2> "${work}/override.stderr"; then
  echo "FAIL: caller's explicit --pkgs ${host_pkgs} was ignored" >&2
  fail=1
elif grep -qF -- "$marker" "${work}/override.stderr"; then
  echo "ok: caller's explicit --pkgs overrides the shell's default"
else
  echo "FAIL: explicit --pkgs failed for another reason:" >&2
  cat "${work}/override.stderr" >&2
  fail=1
fi

exit "$fail"
