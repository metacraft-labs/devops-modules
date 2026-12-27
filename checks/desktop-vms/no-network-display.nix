top@{ ... }:
{
  # No desktop VM console listens on a network address.
  #
  # Evaluates the desktop-vms module with a SPICE Linux VM (default listen),
  # a Looking Glass VM on a UNIX-socket console, and the deprecated
  # `firewallPorts.spice = true`, then checks what the host would run:
  #
  #   * neither domain XML has a TCP listener (no `type="address"`, no
  #     `autoport`, no `port=`, no `listen=` attribute on <graphics>); the
  #     default renders `<listen type="none"/>`, the socket VM its socket;
  #   * the deprecated switch opens no firewall port and only warns;
  #   * the socket directory is root-owned 0750 and the start hook hands the
  #     socket to the group only;
  #   * the Windows create script asks virt-install for `listen=none`;
  #   * an explicit `displayListen = "loopback"` is the only way to get a TCP
  #     console, and it warns;
  #   * `vm-<name> view`, and the viewer command the Windows create script
  #     prints, start virt-viewer with `--attach`, the only way to open a
  #     console that has no listener (the default); for each of the three
  #     `displayListen` settings.
  perSystem =
    { pkgs, lib, ... }:
    let
      flake = top.config.flake;
      mkSystem =
        vms: extra:
        (pkgs.nixos (
          { ... }:
          {
            imports = [ flake.modules.nixos.desktop-vms ];
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "/dev/vda";
              fsType = "ext4";
            };
            system.stateVersion = "24.11";
            virtualisation.desktopVMs = {
              enable = true;
              inherit vms;
            }
            // extra;
          }
        )).config;

      c = mkSystem {
        lin = {
          enable = true;
          osType = "linux";
          display = "spice";
        };
        win = {
          enable = true;
          display = "looking-glass";
          displayListen = "socket";
        };
      } { firewallPorts.spice = true; };

      loop = mkSystem {
        lb = {
          enable = true;
          osType = "linux";
          displayListen = "loopback";
        };
      } { };

      noFirewallPort =
        !(lib.any (r: r.from <= 5999 && r.to >= 5900) c.networking.firewall.allowedTCPPortRanges)
        && !(lib.any (p: p >= 5900 && p <= 5999) c.networking.firewall.allowedTCPPorts);
      warnsDeprecated = lib.any (lib.hasInfix "firewallPorts") c.warnings;
      warnsLoopback = lib.any (lib.hasInfix "displayListen = \"loopback\"") loop.warnings;
      socketDir = lib.elem "d /run/libvirt-display 0750 root libvirtd -" c.systemd.tmpfiles.rules;
      hook = c.virtualisation.libvirtd.hooks.qemu.desktop-vms-display-socket or null;
      # The `vm-<name>` management script the module installs for a VM.
      vmScript =
        cfg: name:
        let
          pkg = lib.findFirst (p: (p.name or "") == "vm-${name}") null cfg.environment.systemPackages;
        in
        assert lib.assertMsg (pkg != null) "no vm-${name} management script";
        "${pkg}/bin/vm-${name}";

    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        desktop-vms-no-network-display =
          assert lib.assertMsg noFirewallPort "desktop-vms opens a 5900-5999 firewall port";
          assert lib.assertMsg warnsDeprecated "firewallPorts.spice = true does not warn";
          assert lib.assertMsg warnsLoopback "displayListen = loopback does not warn";
          assert lib.assertMsg socketDir "the socket console directory is not 0750 root:libvirtd";
          assert lib.assertMsg (hook != null) "no libvirt start hook for socket consoles";
          pkgs.runCommand "desktop-vms-no-network-display"
            {
              lin = c.systemd.services.lin.serviceConfig.ExecStart;
              win = c.systemd.services.win.serviceConfig.ExecStart;
              lb = loop.systemd.services.lb.serviceConfig.ExecStart;
              linView = vmScript c "lin";
              winView = vmScript c "win";
              lbView = vmScript loop "lb";
              inherit hook;
              windowsNix = ../../modules/virtualisation/desktop-vms/windows.nix;
            }
            ''
              set -eu
              xml() { grep -o '/nix/store/[^ ]*-domain.xml' "$1" | head -1; }
              graphics() { sed -n '/<graphics/,/<\/graphics>/p' "$(xml "$1")"; }
              for vm in lin win; do
                eval script=\$$vm
                g=$(graphics "$script")
                [ -n "$g" ] || { echo "FAIL: $vm has no <graphics> block"; exit 1; }
                if printf '%s\n' "$g" | grep -Eq 'type="address"|autoport=|port=|<graphics[^>]* listen='; then
                  echo "FAIL: $vm console has a TCP listener:"; printf '%s\n' "$g"; exit 1
                fi
              done
              graphics "$lin" | grep -q '<listen type="none"/>' || { echo "FAIL: default listen is not none"; exit 1; }
              graphics "$win" | grep -q '<listen type="socket" socket="/run/libvirt-display/win.sock"/>' || { echo "FAIL: socket console not rendered"; exit 1; }
              graphics "$lb" | grep -q '<listen type="address" address="127.0.0.1"/>' || { echo "FAIL: loopback opt-in not rendered"; exit 1; }
              grep -q 'chmod 0660' "$hook" && grep -q 'chown root:libvirtd' "$hook" || { echo "FAIL: hook does not restrict the socket"; exit 1; }
              grep -q -- '--graphics spice,listen=none' "$windowsNix" || { echo "FAIL: Windows create script keeps a listener"; exit 1; }
              if grep -Eq -- '--graphics [a-z]+,listen=(127|0\.0\.0\.0)' "$windowsNix"; then echo "FAIL: Windows create script listens on TCP"; exit 1; fi
              # A console without a listener opens only through libvirt, so
              # every virt-viewer the scripts start or print needs --attach.
              for vm in lin win lb; do
                eval script=\$''${vm}View
                view=$(sed -n '/^ *view)/,/;;/p' "$script")
                printf '%s\n' "$view" | grep -v '^ *#' | grep -q 'virt-viewer' || { echo "FAIL: vm-$vm view starts no virt-viewer"; exit 1; }
                # Shell comments are skipped: they start nothing.
                calls=$(grep -v '^ *#' "$script" | grep 'virt-viewer' || true)
                if printf '%s\n' "$calls" | grep 'virt-viewer' | grep -vq -- '--attach'; then
                  echo "FAIL: vm-$vm starts virt-viewer without --attach:"; printf '%s\n' "$calls"; exit 1
                fi
              done
              grep -q 'virt-viewer' "$windowsNix" || { echo "FAIL: Windows create script names no viewer"; exit 1; }
              if grep 'virt-viewer' "$windowsNix" | grep -vq -- '--attach'; then
                echo "FAIL: Windows create script prints virt-viewer without --attach"; exit 1
              fi
              echo "ok: no desktop VM console listens on a network address" > $out
            '';
      };
    };
}
