{
  description = "Test fixture for the setup-nix action: a devShell that fails to build and one that succeeds.";

  # nixos-26.05, at the revision this repository's flake.lock locks.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/b25309931cfda5f0b8805f462a29897eeae50168";

  outputs =
    { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          # A devShell whose build always fails. Used to assert that the
          # setup-nix action fails fast instead of silently reporting success
          # (see the action's "Build the Nix DevShell" step).
          failing = pkgs.mkShell {
            packages = [
              (pkgs.runCommand "always-fails" { } ''
                echo "deliberately failing build for the setup-nix regression test" >&2
                exit 1
              '')
            ];
          };

          # A devShell that builds and puts `hello` on PATH. Used to assert the
          # success path still exports the environment to $GITHUB_ENV.
          default = pkgs.mkShell {
            packages = [ pkgs.hello ];
          };
        }
      );
    };
}
