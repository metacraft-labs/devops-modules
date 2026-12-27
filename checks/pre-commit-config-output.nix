# `packages.<system>.pre-commit-config` (checks/pre-commit.nix) must be the
# file the dev shells put at `.pre-commit-config.yaml`, byte for byte. A
# checkout whose hooks were installed with `nix build .#pre-commit-config` and
# one whose hooks a shell installed must run the same hooks.
#
# Two shells link the configuration: `devShells.pre-commit` with its own
# `ln -fvs`, and `devShells.default` through upstream git-hooks.nix's
# installer inside `mcl.gitHooks.installationScript`. Their shellHook texts are
# passed in with their string context, so every store path they name is an
# input of the check and is present in its sandbox.
#
# `pre-commit-config-output-red` is the negative control: the same check, given
# a mutated configuration, must fail, and fail for the identity reason.
{ ... }:
{
  perSystem =
    { config, pkgs, ... }:
    let
      identity =
        name: candidate:
        pkgs.runCommand name
          {
            inherit candidate;
            shellPreCommit = config.devShells.pre-commit.shellHook;
            shellDefault = config.devShells.default.shellHook;
            passAsFile = [
              "shellPreCommit"
              "shellDefault"
            ];
          }
          ''
            set -euo pipefail
            fail() { echo "FAIL: $*" >&2; exit 1; }
            [ -f "$candidate" ] || fail "packages.pre-commit-config is not a regular file: $candidate"
            check_shell() {
              local shell="$1" hook="$2" linked count
              linked="$(grep -oE '/nix/store/[0-9a-z]{32}-pre-commit-config\.json' "$hook" | sort -u || true)"
              count="$(printf '%s' "$linked" | grep -c . || true)"
              [ "$count" = 1 ] || fail "devShells.$shell links $count configurations, expected 1: $linked"
              cmp "$candidate" "$linked" \
                || fail "devShells.$shell links $linked, which differs from packages.pre-commit-config ($candidate)"
              echo "devShells.$shell: $linked is byte-identical to packages.pre-commit-config"
            }
            check_shell pre-commit "$shellPreCommitPath"
            check_shell default "$shellDefaultPath"
            touch "$out"
          '';

      # One hook id renamed. The guard makes a mutation that changed nothing
      # fail here, instead of letting the RED pass for the wrong reason.
      mutated =
        pkgs.runCommand "pre-commit-config-mutated.json" { original = config.packages.pre-commit-config; }
          ''
            sed 's/"id": "nixfmt"/"id": "nixfmt-mutated"/' "$original" > "$out"
            if cmp -s "$original" "$out"; then
              echo "FAIL: the mutation left the configuration unchanged" >&2
              exit 1
            fi
          '';
    in
    {
      checks.pre-commit-config-output = identity "pre-commit-config-output" config.packages.pre-commit-config;

      checks.pre-commit-config-output-red =
        pkgs.runCommand "pre-commit-config-output-red"
          {
            failed = pkgs.testers.testBuildFailure (identity "pre-commit-config-output-mutated" mutated);
          }
          ''
            set -euo pipefail
            grep -F 'differs from packages.pre-commit-config' "$failed/testBuildFailure.log"
            [ "$(cat "$failed/testBuildFailure.exit")" = 1 ]
            touch "$out"
          '';
    };
}
