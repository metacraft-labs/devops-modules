{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # The InstallAssistant fetcher's release-to-major-version mapping and
      # the headers of the per-release automation configs, held to the
      # "macOS Release Names" table of docs/virtualisation/vm-images.md
      # (Tahoe is 26; there is no macOS 16). No network: the catalog is not
      # read.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        vm-images-macos-release-mapping =
          pkgs.runCommand "vm-images-macos-release-mapping" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              VM_IMAGES_DOC=${../docs/virtualisation/vm-images.md} \
              INSTALLASSISTANT_FETCHER=${../vm-images/lib/fetch-installassistant.py} \
              VM_AUTOMATION_CONFIGS=${../packages/vm-automation/configs} \
                python3 ${../vm-images/lib/tests/test_macos_release_mapping.py}
              touch "$out"
            '';
      };
    };
}
