{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # The Windows image builder's call to yaml-automation-runner, read from
      # the builder's source and run through the runner's real command line:
      # argparse must accept the flags the builder passes. No VM: the subject
      # is the command line.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        vm-automation-windows-builder-invocation =
          pkgs.runCommand "vm-automation-windows-builder-invocation"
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
              WINDOWS_BUILDER=${../vm-images/windows/default.nix} \
                python3 ${../packages/vm-automation/tests/test_windows_builder_invocation.py}
              touch "$out"
            '';
      };
    };
}
