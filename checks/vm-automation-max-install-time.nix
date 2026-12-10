{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # max_install_time bounds a whole run of the YAML automation runner, as
      # packages/vm-automation/configs/YAML-AUTOMATION-SCHEMA.md "Execution"
      # requires: a delay, an OCR wait and health-check retries that outlast a
      # 2 s budget each end the run within about 2 s and make the runner exit
      # non-zero, and the same delay under a 10 s budget completes. No VM: the
      # VNC connection and OCR are stubbed.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        vm-automation-max-install-time =
          pkgs.runCommand "vm-automation-max-install-time"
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
                python3 ${../packages/vm-automation/tests/test_max_install_time.py}
              touch "$out"
            '';
      };
    };
}
