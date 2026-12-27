# Fleet OOM & memory-protection policy (Fleet-OOM-Policy.md, OOM-M1a).
# Consumers: `inputs.nixos-modules.modules.nixos.memory-protection`, options
# under `services.memory-protection` (README.md in this directory).
{ ... }:
{
  flake.modules.nixos.memory-protection = import ./module.nix {
    exporterPackage = import ./package.nix;
  };

  perSystem =
    { pkgs, lib, ... }:
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        memory-protection-exporter = import ./package.nix pkgs;
      };
    };
}
