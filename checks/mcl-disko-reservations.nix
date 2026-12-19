top@{ ... }:
{
  # t_mcl_disko_reservations: pure-EVAL proof of which ZFS reservations
  # mcl-disko's base layout puts on a pool.
  #
  #   * DEFAULT (a nixos-ci-bare host's declaration: four disks, stripe, 96G
  #     swap): `root/var/lib/docker` and `root/var/lib/containers` carry
  #     neither `refreservation` nor `reservation`, in the dataset options
  #     AND in disko's generated create script (what `zfs create` would run).
  #     `root/nix` keeps `refreservation=100GiB` and `root/home` keeps
  #     `reservation=200GiB`.
  #   * OPT-IN (negative control): the same host with
  #     `zpool.dockerReservation` / `containersReservation` set gets a plain
  #     `reservation` of that size on each, and still no refreservation.
  #     Without this case a module that dropped the options would pass the
  #     default case vacuously.
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      flake = top.config.flake;
      evalHost =
        zpoolExtra:
        lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            flake.modules.nixos.mcl-disko
            {
              boot.loader.grub.enable = false;
              networking.hostId = "00000000";
              system.stateVersion = "24.05";
              mcl.disko = {
                enable = true;
                swap.size = "96G";
                disks = [
                  "/dev/disk/by-id/nvme-a"
                  "/dev/disk/by-id/nvme-b"
                  "/dev/disk/by-id/nvme-c"
                  "/dev/disk/by-id/nvme-d"
                ];
                zpool = zpoolExtra;
              };
            }
          ];
        };

      summarise =
        host:
        let
          inherit (host.config.disko) devices;
          ds = devices.zpool.zfs_root.datasets;
          opts = name: ds.${name}.options;
          prop = name: p: (opts name).${p} or null;
          pick = name: {
            refreservation = prop name "refreservation";
            reservation = prop name "reservation";
          };
          createScript = devices._create;
          # The `zfs create` invocation for one dataset, as disko renders it:
          # the `zfs create -up "<pool>/<name>" \` line and the `-o ...`
          # continuation line that follows it.
          createLine =
            name:
            let
              lines = lib.splitString "\n" createScript;
              n = builtins.length lines;
              isCreate = l: lib.hasInfix "zfs create" l && lib.hasInfix "\"zfs_root/${name}\"" l;
              hits = lib.filter (i: isCreate (builtins.elemAt lines i)) (lib.range 0 (n - 2));
            in
            lib.concatMapStringsSep "\n" (
              i: builtins.elemAt lines i + "\n" + builtins.elemAt lines (i + 1)
            ) hits;
        in
        {
          docker = pick "root/var/lib/docker";
          containers = pick "root/var/lib/containers";
          nix = pick "root/nix";
          home = pick "root/home";
          createDocker = createLine "root/var/lib/docker";
          createContainers = createLine "root/var/lib/containers";
          createNix = createLine "root/nix";
        };

      results = {
        default = summarise (evalHost { });
        optIn = summarise (evalHost {
          dockerReservation = "50GiB";
          containersReservation = "20GiB";
        });
      };
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_mcl_disko_reservations =
          pkgs.runCommand "t_mcl_disko_reservations"
            {
              nativeBuildInputs = [ pkgs.jq ];
              results = builtins.toJSON results;
              passAsFile = [ "results" ];
            }
            ''
              set -euo pipefail
              r=$resultsPath
              fail=0
              bad() { echo "[t_mcl_disko_reservations][FAIL] $*" >&2; fail=1; }
              want() { # <jq path> <expected json>
                got=$(jq -c "$1" "$r")
                if [ "$got" = "$2" ]; then echo "ok   $1 = $2"; else bad "$1 = $got, want $2"; fi
              }
              # Guard against a vacuous grep: the create lines must exist.
              for k in createDocker createContainers createNix; do
                for c in default optIn; do
                  [ -n "$(jq -r ".$c.$k" "$r")" ] || bad "$c.$k: no 'zfs create' line found in disko's _create script"
                done
              done
              has() { jq -r "$1" "$r" | grep -q -- "$2"; }

              # DEFAULT: no reservation of either kind on container storage.
              want .default.docker '{"refreservation":null,"reservation":null}'
              want .default.containers '{"refreservation":null,"reservation":null}'
              for k in createDocker createContainers; do
                if has ".default.$k" 'reservation='; then
                  bad "default $k still reserves space: $(jq -r ".default.$k" "$r")"
                else
                  echo "ok   default $k has no reservation"
                fi
              done
              # KEPT: the store and /home guarantees.
              want .default.nix '{"refreservation":"100GiB","reservation":null}'
              want .default.home '{"refreservation":null,"reservation":"200GiB"}'
              has .default.createNix 'refreservation=100GiB' || bad "root/nix lost refreservation=100GiB in the create script"

              # OPT-IN (negative control): a plain reservation, no refreservation.
              want .optIn.docker '{"refreservation":null,"reservation":"50GiB"}'
              want .optIn.containers '{"refreservation":null,"reservation":"20GiB"}'
              has .optIn.createDocker 'reservation=50GiB' || bad "opt-in docker reservation missing from the create script"
              has .optIn.createContainers 'reservation=20GiB' || bad "opt-in containers reservation missing from the create script"
              if has .optIn.createDocker 'refreservation='; then bad "opt-in docker carries a refreservation"; fi

              [ "$fail" = 0 ] || exit 1
              cp "$r" $out
            '';
      };
    };
}
