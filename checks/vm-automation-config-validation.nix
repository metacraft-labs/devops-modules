{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # The runner's validation of a config against
      # packages/vm-automation/configs/YAML-AUTOMATION-SCHEMA.md: the runner
      # refuses a command field its type does not define and a hotkey
      # modifier outside the schema's list (see the test's header). No VM:
      # the subject is the parser.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        vm-automation-config-validation =
          pkgs.runCommand "vm-automation-config-validation"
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
                python3 ${../packages/vm-automation/tests/test_config_validation.py}
              touch "$out"
            '';
      };
    };
}
