{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # nix-diff compares .drv paths with dix. Nothing rooted them, so a GC on
      # a shared store during the comparison deleted the derivation and the
      # job failed with "no such file or directory". The test runs the helper
      # the workflow calls, against a throwaway local store, and collects it
      # with the real nix-collect-garbage. Linux only: a `local?root=` store
      # inside the build sandbox.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        reusable-nix-diff-gc-roots =
          pkgs.runCommand "reusable-nix-diff-gc-roots"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.findutils
                pkgs.gawk
                pkgs.git
                pkgs.gnugrep
                pkgs.gnused
                pkgs.nix
              ];
            }
            ''
              set -euo pipefail
              mkdir -p repo/.github/workflows "$TMPDIR/home"
              cp -r ${../.github/nix-diff} repo/.github/nix-diff
              cp ${../.github/workflows/reusable-nix-diff.yml} repo/.github/workflows/reusable-nix-diff.yml
              chmod -R u+w repo
              export HOME="$TMPDIR/home"
              bash repo/.github/nix-diff/tests/gc-roots-test.sh
              touch "$out"
            '';
      };
    };
}
