{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # The darwin image builder's call to yaml-automation-runner, read from
      # the builder's source and run through the runner's real command line.
      # Its two cases are strict expected failures (unittest.expectedFailure):
      # this check stays green while the builder's call is refused and its
      # status discarded, and turns red once either is fixed (see the test's
      # header). No VM: the subject is the command line.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        vm-automation-darwin-builder-invocation =
          pkgs.runCommand "vm-automation-darwin-builder-invocation"
            {
              nativeBuildInputs = [
                (pkgs.python3.withPackages (
                  ps: with ps; [
                    pyyaml
                    pillow
                    pytesseract
                    paramiko
                  ]
                ))
              ];
            }
            ''
              AUTOMATION_ENGINE=${../packages/vm-automation/automation_engine.py} \
              DARWIN_BUILDER=${../vm-images/darwin/default.nix} \
                python3 ${../packages/vm-automation/tests/test_darwin_builder_invocation.py}
              touch "$out"
            '';
      };
    };
}
