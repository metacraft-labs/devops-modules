top@{ ... }:
{
  # Remote Incus capability-grant contract.
  #
  # This is a hermetic module render/evaluation gate. It proves the two
  # provider-admin booleans and ordered profiles reach only [remote] TOML, are absent by
  # default, render in deterministic order when enabled, and fail closed for a
  # non-Incus remote target or a non-remote provider. The real /dev/kvm attach
  # and read/write-open proof lives in gosti; concrete host enablement and
  # a live runner build requiring the `kvm` Nix system feature belong in the
  # consuming private infrastructure repository.
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      flake = top.config.flake;

      mkSystem =
        provider:
        (pkgs.nixos (
          { ... }:
          {
            imports = [ flake.modules.nixos.garm ];
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "/dev/vda";
              fsType = "ext4";
            };
            system.stateVersion = "24.11";
            services.garm = {
              enable = true;
              providers.generic = provider;
            };
          }
        )).config;

      remoteProvider = targetBackend: capability: {
        backend = "remote";
        remote = {
          endpoint = "192.0.2.1:8873";
          inherit targetBackend;
        }
        // capability;
      };

      defaultConfig = mkSystem (remoteProvider "incus" { });
      enabledConfig = mkSystem (
        remoteProvider "incus" {
          incusSecurityNesting = true;
          incusNestedKvm = true;
          incusLimitsCpu = 6;
          incusLimitsMemoryMb = 16384;
          incusShareHostNixStore = true;
          incusReprobuildStore = "/var/lib/reprobuild/shared-store";
          incusReprobuildStoreGuestPath = "/srv/repro-store";
          incusShareHostRunquota = true;
          incusRunquotaHostSocket = "/run/runquota/class-ci.sock";
          incusProfiles = [
            "default"
            "ci-store"
          ];
        }
      );
      badLimitsTarget = mkSystem (
        remoteProvider "libvirt" {
          incusLimitsCpu = 6;
        }
      );
      badProfilesTarget = mkSystem (remoteProvider "noop" { incusProfiles = [ "ci-store" ]; });
      badProfilesNonRemote = mkSystem {
        backend = "libvirt";
        remote = {
          targetBackend = "incus";
          incusProfiles = [ "ci-store" ];
        };
      };
      badEmptyProfile = mkSystem (remoteProvider "incus" { incusProfiles = [ "" ]; });
      badSecurityTarget = mkSystem (
        remoteProvider "noop" {
          incusSecurityNesting = true;
        }
      );
      badKvmTarget = mkSystem (
        remoteProvider "libvirt" {
          incusNestedKvm = true;
        }
      );
      badStoresTarget = mkSystem (
        remoteProvider "libvirt" {
          incusShareHostNixStore = true;
        }
      );
      badStoresNonRemote = mkSystem {
        backend = "libvirt";
        remote = {
          targetBackend = "incus";
          incusReprobuildStore = "/var/lib/reprobuild/shared-store";
        };
      };
      badGuestPathOnly = mkSystem (
        remoteProvider "incus" {
          incusReprobuildStoreGuestPath = "/srv/repro-store";
        }
      );
      badRunquotaTarget = mkSystem (
        remoteProvider "libvirt" {
          incusShareHostRunquota = true;
        }
      );
      badRunquotaSocketOnly = mkSystem (
        remoteProvider "incus" {
          incusRunquotaHostSocket = "/run/runquota/class-ci.sock";
        }
      );
      badRunquotaSocket =
        socket:
        mkSystem (
          remoteProvider "incus" {
            incusShareHostRunquota = true;
            incusRunquotaHostSocket = socket;
          }
        );
      # Each must be refused by the clean-path rule alone.
      uncleanRunquotaSockets = [
        "run/runquota/class-ci.sock"
        "/run/runquota/../runquota/class-ci.sock"
        "/run/runquota/./class-ci.sock"
        "/run//runquota/class-ci.sock"
        "/run/runquota/"
        "/"
        # 108 bytes: one past a Unix socket path's limit.
        ("/" + lib.concatStrings (lib.replicate 107 "a"))
      ];
      # 107 bytes: the longest accepted.
      longestRunquotaSocket = badRunquotaSocket ("/" + lib.concatStrings (lib.replicate 106 "a"));
      badNonRemote = mkSystem {
        backend = "libvirt";
        remote = {
          targetBackend = "incus";
          incusNestedKvm = true;
        };
      };

      failedMessages =
        config: map (a: a.message) (builtins.filter (a: !a.assertion) (config.assertions or [ ]));
      securityMessage = "remote.incusSecurityNesting requires backend = \"remote\" and remote.targetBackend = \"incus\"";
      kvmMessage = "remote.incusNestedKvm requires backend = \"remote\" and remote.targetBackend = \"incus\"";
      limitsMessage = "remote.incusLimitsCpu/incusLimitsMemoryMb require backend = \"remote\" and remote.targetBackend = \"incus\"";
      profilesMessage = "remote.incusProfiles requires backend = \"remote\" and remote.targetBackend = \"incus\"";
      runquotaMessage = "remote.incusShareHostRunquota/incusRunquotaHostSocket require backend = \"remote\" and remote.targetBackend = \"incus\"";
      storesMessage = "remote.incusShareHostNixStore/incusReprobuildStore/incusReprobuildStoreGuestPath require backend = \"remote\" and remote.targetBackend = \"incus\"";
      isExactFailure =
        needle: config:
        let
          failures = failedMessages config;
        in
        builtins.length failures == 1 && lib.hasInfix needle (lib.head failures);

      policyFailures =
        lib.optional (
          failedMessages defaultConfig != [ ]
        ) "default remote Incus provider was rejected: ${toString (failedMessages defaultConfig)}"
        ++ lib.optional (
          failedMessages enabledConfig != [ ]
        ) "enabled remote Incus capabilities were rejected: ${toString (failedMessages enabledConfig)}"
        ++
          lib.optional (!isExactFailure securityMessage badSecurityTarget)
            "remote.incusSecurityNesting did not fail exactly once for targetBackend=noop: ${toString (failedMessages badSecurityTarget)}"
        ++
          lib.optional (!isExactFailure kvmMessage badKvmTarget)
            "remote.incusNestedKvm did not fail exactly once for targetBackend=libvirt: ${toString (failedMessages badKvmTarget)}"
        ++
          lib.optional (!isExactFailure kvmMessage badNonRemote)
            "remote.incusNestedKvm did not fail exactly once for a non-remote provider: ${toString (failedMessages badNonRemote)}"
        ++
          lib.optional (!isExactFailure limitsMessage badLimitsTarget)
            "remote.incusLimitsCpu did not fail exactly once for targetBackend=libvirt: ${toString (failedMessages badLimitsTarget)}"
        ++ lib.optional (
          !isExactFailure profilesMessage badProfilesTarget
        ) "remote profiles did not fail exactly once for targetBackend=noop"
        ++ lib.optional (
          !isExactFailure profilesMessage badProfilesNonRemote
        ) "remote profiles did not fail exactly once for a local provider"
        ++ lib.optional (
          !isExactFailure "incusProfiles must contain non-empty" badEmptyProfile
        ) "an empty profile name was not refused exactly once"
        ++
          lib.optional (!isExactFailure storesMessage badStoresTarget)
            "remote shared stores did not fail exactly once for targetBackend=libvirt: ${toString (failedMessages badStoresTarget)}"
        ++
          lib.optional (!isExactFailure storesMessage badStoresNonRemote)
            "remote shared stores did not fail exactly once for a non-remote provider: ${toString (failedMessages badStoresNonRemote)}"
        ++
          lib.optional
            (
              !isExactFailure "incusReprobuildStoreGuestPath requires remote.incusReprobuildStore" badGuestPathOnly
            )
            "a reprobuild guest path without a store was not refused exactly once: ${toString (failedMessages badGuestPathOnly)}"
        ++
          lib.optional (!isExactFailure runquotaMessage badRunquotaTarget)
            "remote host RunQuota did not fail exactly once for targetBackend=libvirt: ${toString (failedMessages badRunquotaTarget)}"
        ++
          lib.optional
            (
              !isExactFailure "incusRunquotaHostSocket requires remote.incusShareHostRunquota" badRunquotaSocketOnly
            )
            "a RunQuota host socket without the grant was not refused exactly once: ${toString (failedMessages badRunquotaSocketOnly)}"
        ++ lib.concatMap (
          socket:
          lib.optional
            (
              !isExactFailure "incusRunquotaHostSocket must be an absolute, clean path" (badRunquotaSocket socket)
            )
            "the unclean RunQuota host socket ${socket} was not refused exactly once: ${toString (failedMessages (badRunquotaSocket socket))}"
        ) uncleanRunquotaSockets
        ++ lib.optional (
          failedMessages longestRunquotaSocket != [ ]
        ) "a 107-byte RunQuota host socket was refused: ${toString (failedMessages longestRunquotaSocket)}";
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_garm_remote_incus_capabilities =
          assert lib.assertMsg (policyFailures == [ ]) (lib.concatStringsSep "\n" policyFailures);
          pkgs.runCommand "t_garm_remote_incus_capabilities"
            {
              nativeBuildInputs = [ pkgs.coreutils ];
              defaultUnit = defaultConfig.systemd.units."garm.service".unit;
              enabledUnit = enabledConfig.systemd.units."garm.service".unit;
            }
            ''
              set -euo pipefail

              provider_config() {
                unit="$1/garm.service"
                pre="$(grep '^ExecStartPre=' "$unit" | head -1 | cut -d= -f2-)"
                template="$(grep -oE '/nix/store/[a-z0-9]+-garm-config.toml.tmpl' "$pre" | head -1)"
                grep -oE '/nix/store/[a-z0-9]+-garm-provider-generic.toml' "$template" | head -1
              }

              default_config="$(provider_config "$defaultUnit")"
              enabled_config="$(provider_config "$enabledUnit")"

              grep -Fx '[remote]' "$default_config"
              grep -Fx 'target_backend = "incus"' "$default_config"
              if grep -Eq '^incus_(security_nesting|nested_kvm|limits_cpu|limits_memory_mb|profiles|share_host_nix_store|reprobuild_store|reprobuild_store_guest_path|share_host_runquota|runquota_host_socket)[[:space:]]*=' "$default_config"; then
                echo "default remote provider rendered an unrequested Incus capability" >&2
                cat "$default_config" >&2
                exit 1
              fi

              grep -Fx '[remote]' "$enabled_config"
              grep -Fx 'incus_security_nesting = true' "$enabled_config"
              grep -Fx 'incus_nested_kvm = true' "$enabled_config"
              nesting_line="$(grep -nFx 'incus_security_nesting = true' "$enabled_config" | cut -d: -f1)"
              kvm_line="$(grep -nFx 'incus_nested_kvm = true' "$enabled_config" | cut -d: -f1)"
              test "$nesting_line" -lt "$kvm_line"
              grep -Fx 'incus_limits_cpu = 6' "$enabled_config"
              grep -Fx 'incus_limits_memory_mb = 16384' "$enabled_config"
              grep -Fx 'incus_profiles = ["default","ci-store"]' "$enabled_config"
              # PM2/PM3 and the host RunQuota grant land in the [remote] table (after its header), the
              # table garm-provider-gosti reads remote.* from.
              remote_line="$(grep -nFx '[remote]' "$enabled_config" | cut -d: -f1)"
              for key in 'incus_share_host_nix_store = true' \
                'incus_reprobuild_store = "/var/lib/reprobuild/shared-store"' \
                'incus_reprobuild_store_guest_path = "/srv/repro-store"' \
                'incus_share_host_runquota = true' \
                'incus_runquota_host_socket = "/run/runquota/class-ci.sock"'; do
                line="$(grep -nFx "$key" "$enabled_config" | cut -d: -f1)"
                test -n "$line"
                test "$line" -gt "$remote_line"
              done

              # Fixed capabilities and existing host profiles never expose a
              # caller-selected Incus key, path, type, or mode.
              if grep -Eq '^incus_(config|device|device_path|device_mode)[[:space:]]*=' "$enabled_config"; then
                echo "remote provider rendered an arbitrary Incus privilege field" >&2
                cat "$enabled_config" >&2
                exit 1
              fi

              touch "$out"
            '';
      };
    };
}
