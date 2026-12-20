top@{ ... }:
{
  # gate: t_s3_artifact_store_dirs
  #
  # Pure-EVAL check of how the module creates the Garage directories.
  #
  # A directory under the StateDirectory (`/var/lib/garage`) must be a
  # tmpfiles `d` rule, and the root pre-start oneshot must not name it.
  #
  # Two layouts: the module's defaults (meta and data both under the
  # StateDirectory) and the prod layout (meta under it, data on a dedicated
  # dataset outside it, which stays with the oneshot and its ancestor check).
  #
  # In the prod layout the oneshot must also refuse when the dataset is not
  # mounted (`mountpoint -q`), and its ancestor check must refuse a directory
  # that any account other than root can write. Negative control for that
  # part: the module's previous check fails it.
  #
  # Negative control: the module's previous oneshot body fails every case
  # below.
  perSystem =
    { pkgs, lib, ... }:
    let
      flake = top.config.flake;
      stateDir = "/var/lib/garage";

      evalWith =
        dirs:
        (lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            flake.modules.nixos.mcl-s3-artifact-store
            (
              { ... }:
              {
                boot.loader.grub.enable = false;
                fileSystems."/" = {
                  device = "none";
                  fsType = "tmpfs";
                };
                system.stateVersion = "24.05";
                mcl.s3-artifact-store = {
                  enable = true;
                  domain = "s3.test.local";
                  environmentFile = "/run/garage.env";
                  networkAcl.allow = [ "192.168.1.1/32" ];
                  buckets = [ { name = "ci-artifacts"; } ];
                }
                // dirs;
              }
            )
          ];
        }).config;

      layouts = {
        default = {
          dirs = { };
          underState = [
            "${stateDir}/meta"
            "${stateDir}/data"
          ];
          outside = [ ];
        };
        prod = {
          dirs = {
            metadataDir = "${stateDir}/meta";
            dataDir = "/storage/s3-artifact-store/data";
            dataDirMountpoint = "/storage/s3-artifact-store";
          };
          underState = [ "${stateDir}/meta" ];
          outside = [ "/storage/s3-artifact-store/data" ];
        };
      };

      checkLayout =
        name: layout:
        let
          cfg = evalWith layout.dirs;
          rules = cfg.systemd.tmpfiles.rules;
          script = cfg.systemd.services.garage-storage-dirs.script;
          checks = [
            {
              ok = lib.elem "d ${stateDir} 0755 garage garage -" rules;
              msg = "${name}: ${stateDir} is not a tmpfiles `d` rule owned by garage";
            }
            {
              ok = !(lib.hasInfix "chown garage:garage ${stateDir}" script);
              msg = "${name}: the root oneshot still chowns ${stateDir} by path";
            }
          ]
          ++ map (d: {
            ok = lib.elem "d ${d} 0700 garage garage -" rules;
            msg = "${name}: ${d} (under the garage-owned StateDirectory) is not a tmpfiles `d` rule";
          }) layout.underState
          ++ map (d: {
            ok = !(lib.hasInfix d script);
            msg = "${name}: the root oneshot still names ${d}, whose parent garage owns";
          }) layout.underState
          ++ map (d: {
            ok = lib.hasInfix d script && lib.hasInfix "check_ancestors \"$d\"" script;
            msg = "${name}: ${d} is not created by the oneshot behind its ancestor check";
          }) layout.outside
          ++ lib.optionals (layout.dirs ? dataDirMountpoint) [
            {
              ok =
                lib.hasInfix "mp=${layout.dirs.dataDirMountpoint}" script
                && lib.hasInfix "mountpoint -q \"$mp\"" script;
              msg = "${name}: the oneshot does not refuse an unmounted ${layout.dirs.dataDirMountpoint}";
            }
            {
              ok = lib.hasInfix "others_can_write" script && !(lib.hasInfix "garage_gids" script);
              msg = "${name}: the ancestor check considers only garage, not every account other than root";
            }
          ];
        in
        map (c: c.msg) (lib.filter (c: !c.ok) checks);

      failures = lib.concatLists (lib.mapAttrsToList checkLayout layouts);
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_s3_artifact_store_dirs =
          assert lib.assertMsg (failures == [ ]) (
            "t_s3_artifact_store_dirs:\n  " + lib.concatStringsSep "\n  " failures
          );
          pkgs.runCommand "t_s3_artifact_store_dirs" { } ''
            echo "GATE PASS: Garage directories under ${stateDir} are tmpfiles rules; the root oneshot creates only directories outside it" >"$out"
          '';
      };
    };
}
