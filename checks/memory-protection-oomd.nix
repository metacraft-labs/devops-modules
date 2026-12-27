top@{ ... }:
{
  # Fleet-OOM-Policy OOM-M2 gate: t_memory_protection_oomd — the headless VM
  # suite in ../tests/memory-protection-oomd.nix (M2.1-M2.4 + OOM-AREQ7).
  # Needs a KVM builder (the `kvm` system feature).
  perSystem =
    { pkgs, lib, ... }:
    {
      checks = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        t_memory_protection_oomd = import ../tests/memory-protection-oomd.nix {
          inherit pkgs;
          memoryProtectionModule = top.config.flake.modules.nixos.memory-protection;
        };
      };
    };
}
