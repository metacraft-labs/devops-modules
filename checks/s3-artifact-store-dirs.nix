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
        # Metadata on the data dataset as well: both directories are
        # outside the StateDirectory and below the mountpoint.
        prodMetaOnDataset = {
          dirs = {
            metadataDir = "/storage/s3-artifact-store/meta";
            dataDir = "/storage/s3-artifact-store/data";
            dataDirMountpoint = "/storage/s3-artifact-store";
          };
          underState = [ ];
          outside = [
            "/storage/s3-artifact-store/meta"
            "/storage/s3-artifact-store/data"
          ];
        };
      };

      checkLayout =
        name: layout:
        let
          cfg = evalWith layout.dirs;
          rules = cfg.systemd.tmpfiles.rules;
          unit = cfg.systemd.services.garage-storage-dirs;
          script = unit.script;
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
          ++ lib.optional (!(layout.dirs ? dataDirMountpoint)) {
            ok = (unit.serviceConfig.Restart or "no") == "no" && !(unit.serviceConfig ? ExecStartPost);
            msg = "${name}: without dataDirMountpoint the oneshot should not retry or start garage itself";
          }
          ++ map (d: {
            ok = lib.hasInfix d script && lib.hasInfix "check_ancestors \"$d\"" script;
            msg = "${name}: ${d} is not created by the oneshot behind its ancestor check";
          }) layout.outside
          ++ lib.optionals (layout.dirs ? dataDirMountpoint) [
            {
              ok =
                lib.hasInfix "mp=${layout.dirs.dataDirMountpoint}" script
                && lib.hasInfix "mountpoint -q --nofollow \"$mp\"" script;
              msg = "${name}: the oneshot does not refuse an unmounted ${layout.dirs.dataDirMountpoint} (with --nofollow)";
            }
            {
              ok =
                (unit.serviceConfig.Restart or null) == "on-failure"
                && (unit.serviceConfig ? RestartSec)
                && (unit.startLimitIntervalSec or null) == 0
                && lib.hasSuffix "/bin/systemctl --no-block start garage.service" (
                  toString (unit.serviceConfig.ExecStartPost or "")
                )
                && (unit.onSuccess or [ ]) == [ ];
              msg = "${name}: a refused start is not retried, or a successful run does not start garage (ExecStartPost, --no-block)";
            }
            {
              ok = lib.hasInfix "others_can_write" script && !(lib.hasInfix "garage_gids" script);
              msg = "${name}: the ancestor check considers only garage, not every account other than root";
            }
          ];
        in
        map (c: c.msg) (lib.filter (c: !c.ok) checks);

      # A dataDir outside its dataDirMountpoint is refused at evaluation.
      mismatched =
        (evalWith {
          dataDir = "/storage/s3-artifact-store/data";
          dataDirMountpoint = "/storage/elsewhere";
        }).assertions;
      # Only this module's assertion counts: the bare test system fails
      # unrelated NixOS assertions of its own.
      mismatchFailures = lib.optional (
        !(lib.any (a: !a.assertion && lib.hasInfix "must be below dataDirMountpoint" a.message) mismatched)
      ) "a dataDir outside dataDirMountpoint is not refused by an assertion";

      # So is a metadataDir outside both the StateDirectory and the
      # mountpoint (it would sit directly in /storage, whose exemption is
      # for the mountpoint only).
      metaMismatched =
        (evalWith {
          metadataDir = "/storage/garage-meta";
          dataDir = "/storage/s3-artifact-store/data";
          dataDirMountpoint = "/storage/s3-artifact-store";
        }).assertions;
      metaMismatchFailures = lib.optional (
        !(lib.any (
          a:
          !a.assertion
          && lib.hasInfix "/storage/garage-meta" a.message
          && lib.hasInfix "must be below dataDirMountpoint" a.message
        ) metaMismatched)
      ) "a metadataDir outside dataDirMountpoint is not refused by an assertion";

      # The prod oneshot's script, whose ancestor check the builder runs.
      prodScript = pkgs.writeText "garage-storage-dirs-prod.sh" (evalWith layouts.prod.dirs)
      .systemd.services.garage-storage-dirs.script;

      failures =
        lib.concatLists (lib.mapAttrsToList checkLayout layouts)
        ++ mismatchFailures
        ++ metaMismatchFailures;
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_s3_artifact_store_dirs =
          assert lib.assertMsg (failures == [ ]) (
            "t_s3_artifact_store_dirs:\n  " + lib.concatStringsSep "\n  " failures
          );
          pkgs.runCommand "t_s3_artifact_store_dirs"
            {
              nativeBuildInputs = [
                pkgs.util-linux
                pkgs.gnused
              ];
            }
            ''
              # What --nofollow is for: a symlink to a real mountpoint passes a
              # plain `mountpoint -q`, and must not pass the oneshot's test.
              ln -s /proc proc-link
              mountpoint -q /proc || { echo "/proc is not a mountpoint here; the test below would prove nothing" >&2; exit 1; }
              mountpoint -q proc-link || { echo "plain mountpoint does not follow the link; the control does not hold" >&2; exit 1; }
              if mountpoint -q --nofollow proc-link; then
                echo "mountpoint --nofollow accepts a symlink to a mountpoint" >&2
                exit 1
              fi
              # The ancestor check itself, with `stat` reporting every directory
              # as root's 0755 except a stand-in for /storage, which is group
              # writable. The exemption for it must hold below the mountpoint
              # and nowhere else.
              R=$PWD/root
              mkdir -p "$R/storage/s3-artifact-store/data" "$R/storage/garage-meta"
              sed -n '/^others_can_write() {$/,/^for d in /p' ${prodScript} | sed '$d' >ancestors.sh
              grep -q '^check_ancestors() {$' ancestors.sh || { echo "check_ancestors not found in the prod script" >&2; exit 1; }
              stat() {
                if [ "$3" = "$R/storage" ]; then
                  case $2 in %u) echo 0 ;; %g) echo 1000 ;; %a) echo 775 ;; *) echo "root:users 775" ;; esac
                else
                  case $2 in %u | %g) echo 0 ;; %a) echo 755 ;; *) echo "root:root 755" ;; esac
                fi
              }
              . ./ancestors.sh
              mp=$R/storage/s3-artifact-store
              check_ancestors "$mp/data" || { echo "a directory below the mountpoint is refused" >&2; exit 1; }
              if check_ancestors "$R/storage/garage-meta/x" 2>/dev/null; then
                echo "a directory outside the mountpoint passes the exemption for the directory above it" >&2
                exit 1
              fi
              echo "GATE PASS: Garage directories under ${stateDir} are tmpfiles rules; the root oneshot creates only directories outside it" >"$out"
            '';
      };
    };
}
