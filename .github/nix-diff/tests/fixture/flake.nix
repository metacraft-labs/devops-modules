{
  description = "Two system-shaped derivations for the nix-diff GC-root test.";

  # Both attribute paths end in `toplevel`, which is what the workflow diffs
  # (`nixosConfigurations.<machine>.config.system.build.toplevel`). A GC root
  # named by `basename` of the attribute would keep only the last machine.
  # `src` and `note` are store paths the derivation references, the way a
  # system derivation references the inputs dix reads.
  outputs =
    { self }:
    let
      drv =
        name:
        derivation {
          inherit name;
          system = "x86_64-linux";
          builder = "/bin/sh";
          args = [
            "-c"
            "printf '%s\n' ${name} > \$out"
          ];
          src = self;
          note = builtins.toFile "${name}-note" "${name}\n";
        };
    in
    {
      nixosConfigurations = {
        alpha.config.system.build.toplevel = drv "alpha-system";
        beta.config.system.build.toplevel = drv "beta-system";
      };
    };
}
