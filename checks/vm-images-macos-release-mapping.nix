{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    {
      # The InstallAssistant fetcher's release-to-major-version mapping,
      # held to the "macOS Release Names" table of
      # docs/virtualisation/vm-images.md (Tahoe is 26, not 16; see the
      # test's header). No network: the catalog is not read.
      checks = lib.optionalAttrs pkgs.stdenv.isLinux {
        vm-images-macos-release-mapping =
          pkgs.runCommand "vm-images-macos-release-mapping" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              VM_IMAGES_DOC=${../docs/virtualisation/vm-images.md} \
              INSTALLASSISTANT_FETCHER=${../vm-images/lib/fetch-installassistant.py} \
                python3 ${../vm-images/lib/tests/test_macos_release_mapping.py}
              touch "$out"
            '';
      };
    };
}
