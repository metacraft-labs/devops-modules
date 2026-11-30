#!/usr/bin/env bash
# Two repositories whose names give the same resource key must not render.
#
# Every per-repository address is keyed by governanceResourceKey, which maps
# `-` and `.` (among others) to `_`, so `codetracer.nvim` and
# `codetracer-nvim` share every address. The resources are built with
# listToAttrs, where one entry silently replaces the other: the second
# repository would get no resources of its own. Evaluating such a model must
# fail and name both repositories.
#
# EXPECTED TO FAIL until the engine rejects a key collision.
#
# Offline (Nix eval only); no credentials, no network.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT

entry() {
  cat <<NIX
      {
        name = "$1";
        visibility = "public";
        hasIssues = true;
        hasProjects = false;
        hasWiki = false;
        hasDiscussions = false;
        allowForking = true;
        archived = false;
        isTemplate = false;
        webCommitSignoffRequired = false;
        defaultBranch = "dev";
        description = "Collision fixture.";
      }
NIX
}

cp "${here}/../governance.nix" "${scratch}/governance.nix"
{
  sed -n '1,/^    repositories = \[$/p' "${here}/../governance.example.nix"
  entry codetracer.nvim
  entry codetracer-nvim
  sed -n '/^    repositories = \[$/,$p' "${here}/../governance.example.nix" | tail -n +2
} >"${scratch}/model.nix"
# The example imports its siblings by relative path; resolve them from here.
for f in "${here}"/../*.nix; do
  [[ -e "${scratch}/$(basename "$f")" ]] || ln -s "$f" "${scratch}/$(basename "$f")"
done

if out="$(nix eval --json --impure --expr "import ${scratch}/model.nix" 2>&1)"; then
  repos="$(jq -r '.resource.github_repository | [.[].name] | sort | join(",")' <<<"$out")"
  echo "FAIL: a model with codetracer.nvim and codetracer-nvim rendered (github_repository names: ${repos})"
  exit 1
fi
if ! grep -q 'codetracer.nvim' <<<"$out" || ! grep -q 'codetracer-nvim' <<<"$out"; then
  echo "FAIL: evaluation failed, but its error does not name both repositories:"
  echo "$out" | tail -5
  exit 1
fi
echo "ok: the key collision is rejected, naming both repositories"
