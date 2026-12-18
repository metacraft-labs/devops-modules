# services.memory-protection — the fleet OOM & memory-protection policy
# (metacraft-labs/infra docs/Fleet-OOM-Policy.md, approved 2026-12-18 as
# 1A + 2B + 3B + 4A(GPU-only) + 5A + 6A + OOM-AREQ7; milestone OOM-M1a).
#
# One module for every Linux NixOS host: infra applies it per host class,
# dotfiles applies it to home-pc. It holds NO host list beyond the §2.3 Incus
# overcommit allowlist; every size comes from the consumer's host profile.
#
# What it sets up (each part is an option below; the README has the schema):
#   * critical.slice (MemoryMin/MemoryLow, CPUWeight, ManagedOOMPreference=omit)
#     holding the SSH login & control path: sshd (OOMScoreAdjust=0, so OpenSSH
#     keeps its native -1000 listener / 0 session split), logind, dbus,
#     runquotad and whatever the host adds.
#   * nixdaemon.slice with concrete MemoryHigh/MemoryMax, MemorySwapMax=0, and
#     nix-daemon at OOMScoreAdjust=+300. Not monitored by systemd-oomd while
#     Nix runs with use-cgroups=false (the whole daemon would be the victim).
#   * builds.slice for persistent CI runner services (oomd kill, +300, no swap).
#   * per-user slices (systemd.user.slices): runquota.slice is oomd-monitored
#     with MemorySwapMax=0; background.slice is oomd-monitored and carries NO
#     MemoryHigh/MemoryMax/MemorySwapMax (any of them makes RunQuota refuse
#     cgroup placement: cgroup_placement.nim limitingCgroup).
#   * tmux-spawn-.scope -> background.slice on every host, and an optional
#     drop-in for the tmux server user service (OOMScoreAdjust=0, avoid).
#   * systemd-oomd watching only those workload cgroups, never user-.slice,
#     with DefaultMemoryPressureDurationSec=15s.
#   * kernel reclaim tuning (watermark_scale_factor, swappiness, optional
#     zram, MGLRU min_ttl_ms), optional 4A watchdog/RCU alignment.
#   * OOMScoreAdjust=-300 for protected services and protected cgroups (VMs).
#   * the OOM-AREQ7 textfile exporter (per-slice memory/swap/PSI, direct
#     reclaim counters, oomd / kernel / guard kill counters).
#   * NixOS assertions for the OOM-AREQ4 invariants.
{ exporterPackage }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    mkOption
    mkEnableOption
    mkIf
    mkMerge
    mkDefault
    types
    ;
  cfg = config.services.memory-protection;
  hp = cfg.hostProfile;

  # ---- sizes -------------------------------------------------------------
  # "20G", "512M", "1.5G", "4096", "60%" (of hostProfile.memTotal) -> bytes.
  units = {
    "" = 1;
    K = 1024;
    M = 1024 * 1024;
    G = 1024 * 1024 * 1024;
    T = 1024 * 1024 * 1024 * 1024;
  };
  parseSize =
    s:
    if s == null then
      null
    else if builtins.isInt s then
      s
    else
      let
        abs = builtins.match "([0-9]+(\\.[0-9]+)?)([KMGT]?)" s;
        pct = builtins.match "([0-9]+(\\.[0-9]+)?)%" s;
      in
      if abs != null then
        builtins.floor (builtins.fromJSON (builtins.head abs) * units.${builtins.elemAt abs 2})
      else if pct != null then
        (
          if hp.memTotal == null then
            null
          else
            builtins.floor (builtins.fromJSON (builtins.head pct) * parseSize hp.memTotal / 100)
        )
      else
        throw "services.memory-protection: cannot parse size '${s}' (use e.g. 512M, 20G, 1.5G or 60%)";
  gib = b: if b == null then "?" else "${toString (b / (1024 * 1024 * 1024))}G";

  sizeType = types.either types.ints.unsigned (types.strMatching "[0-9]+(\\.[0-9]+)?[KMGT%]?");
  memoryLimitKeys = [
    "MemoryHigh"
    "MemoryMax"
    "MemorySwapMax"
  ];

  # The dbus unit actually present on this host.
  dbusUnit = if config.services.dbus.implementation == "broker" then "dbus-broker" else "dbus";

  hasRunquotad = config.services.runquotad.enable or false;
  hasNodeExporter = config.services.prometheus.exporters.node.enable or false;
  hasDeployAgent = config.services.mcl-deploy-agent.enable or false;

  defaultCriticalServices = [
    "sshd"
    "systemd-logind"
    dbusUnit
  ]
  ++ lib.optional hasRunquotad "runquotad"
  ++ lib.optional hasNodeExporter "prometheus-node-exporter"
  ++ lib.optional hasDeployAgent "mcl-deploy-agent";

  criticalServices = lib.unique (
    (lib.optionals cfg.criticalSlice.includeDefaultServices defaultCriticalServices)
    ++ cfg.criticalSlice.extraServices
  );

  oomdKill = {
    ManagedOOMMemoryPressure = "kill";
    ManagedOOMMemoryPressureLimit = cfg.oomd.pressureLimit;
  };

  # ---- assertion inputs (read back from the merged config) ---------------
  memTotal = parseSize hp.memTotal;
  arcCap = parseSize hp.arcCap;
  tmpfsReserve = parseSize hp.tmpfsReserve;
  critMin = parseSize cfg.criticalSlice.memoryMin;
  critLow = parseSize cfg.criticalSlice.memoryLow;
  ndHigh = parseSize cfg.nixDaemon.memoryHigh;
  ndMax = parseSize cfg.nixDaemon.memoryMax;
  ndMax' = if ndOn then ndMax else 0;
  incusTotal = lib.foldl' (a: b: a + parseSize b) 0 hp.incusSlotCaps;
  ndOn = cfg.nixDaemon.enable && ndHigh != null && ndMax != null;
  ceiling = if memTotal == null then null else memTotal - arcCap - critLow;
  usableRam = if memTotal == null then null else memTotal - arcCap - tmpfsReserve;
  overcommitted = memTotal != null && incusTotal > memTotal - arcCap;
  allowlisted = builtins.elem config.networking.hostName cfg.incusOvercommitAllowlist;

  bgSlice = config.systemd.user.slices.background.sliceConfig or { };
  appSlice = config.systemd.user.slices.app.sliceConfig or { };
  limitsOn = sc: builtins.filter (k: sc ? ${k}) memoryLimitKeys;
  unitText = name: config.systemd.user.units.${name}.text or "";
  limitInText = t: builtins.any (k: lib.hasInfix "${k}=" t) memoryLimitKeys;

  sshdCfg = config.systemd.services.sshd.serviceConfig or { };
  ndCfg = config.systemd.services.nix-daemon.serviceConfig or { };
  ndSliceCfg = config.systemd.slices.nixdaemon.sliceConfig or { };
  userSliceCfgs = [
    (config.systemd.slices."user-".sliceConfig or { })
    (config.systemd.slices.user.sliceConfig or { })
  ];
  monitors =
    sc: (sc.ManagedOOMMemoryPressure or "auto") == "kill" || (sc.ManagedOOMSwap or "auto") == "kill";
  tmuxDropin = cfg.userDropins."tmux-spawn-.scope" or "";
  useCgroups = config.nix.settings.use-cgroups or false;

  killSources = lib.concatMapStringsSep "\n" (
    s: "${s.name}|${s.unit}|${s.pattern}"
  ) cfg.exporter.killSources;
in
{
  options.services.memory-protection = {
    enable = mkEnableOption "the fleet OOM & memory-protection policy (Fleet-OOM-Policy.md)";

    hostProfile = {
      memTotal = mkOption {
        type = types.nullOr sizeType;
        default = null;
        example = "125.6G";
        description = ''
          Verified host RAM (MemTotal). Required for the OOM-AREQ4 ceiling
          assertions and for percentage sizes; null skips those assertions.
        '';
      };
      arcCap = mkOption {
        type = sizeType;
        default = 0;
        example = "32G";
        description = "ZFS ARC cap (zfs_arc_max), 0 on hosts without ZFS.";
      };
      tmpfsReserve = mkOption {
        type = sizeType;
        default = 0;
        example = "14G";
        description = ''
          Sum of RAM-backed filesystem ceilings that stay charged after a kill:
          tmpfs /tmp, the /dev/shm cap and /run/user (RuntimeDirectorySize x
          logged-in users). Used for usable_ram = memTotal - arcCap - tmpfsReserve.
        '';
      };
      incusSlotCaps = mkOption {
        type = types.listOf sizeType;
        default = [ ];
        example = [
          "24G"
          "24G"
        ];
        description = "limits.memory of every GARM Incus runner slot on this host.";
      };
      sharedPool = mkOption {
        type = types.bool;
        default = false;
        description = ''
          The host shares RAM dynamically between Incus, nixdaemon.slice and user
          sessions (or an occasional large VM), so their ceilings may overlap
          above usable_ram; oomd / runner-memory-guard arbitrate. Must be set
          explicitly whenever they do overlap.
        '';
      };
    };

    incusOvercommitAllowlist = mkOption {
      type = types.listOf types.str;
      default = [
        "high-mem-server"
        "gpu-server-001"
        "gpu-server-002"
        "nixos-ci-bare-003"
      ];
      description = ''
        Hosts allowed to configure Incus slot caps summing above
        memTotal - arcCap (§2.3 decision 3B, operator-approved overcommit).
      '';
    };

    criticalSlice = {
      memoryMin = mkOption {
        type = sizeType;
        default = "1G";
        description = "critical.slice MemoryMin (hard reservation).";
      };
      memoryLow = mkOption {
        type = sizeType;
        default = "2G";
        description = "critical.slice MemoryLow (best-effort reservation); must exceed memoryMin.";
      };
      cpuWeight = mkOption {
        type = types.int;
        default = 2000;
        description = "critical.slice CPUWeight.";
      };
      includeDefaultServices = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Place sshd, systemd-logind, the dbus unit, and (when enabled)
          runquotad, prometheus-node-exporter and mcl-deploy-agent in critical.slice.
        '';
      };
      extraServices = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "netbird-wt0"
          "runner-memory-guard"
          "atticd"
        ];
        description = "More system services (names without .service) to place in critical.slice. Each must exist on the host.";
      };
    };

    nixDaemon = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Move nix-daemon.service into nixdaemon.slice.";
      };
      memoryHigh = mkOption {
        type = types.nullOr sizeType;
        default = null;
        example = "20G";
        description = "nixdaemon.slice MemoryHigh (host profile, OOM-AREQ4 table). Required while nixDaemon.enable.";
      };
      memoryMax = mkOption {
        type = types.nullOr sizeType;
        default = null;
        example = "24G";
        description = "nixdaemon.slice MemoryMax (host profile, OOM-AREQ4 table). Required while nixDaemon.enable.";
      };
      oomScoreAdjust = mkOption {
        type = types.int;
        default = 300;
        description = "nix-daemon.service OOMScoreAdjust (inherited by builders).";
      };
      oomdKill = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Let systemd-oomd kill inside nixdaemon.slice. Only allowed with
          nix.settings.use-cgroups = true (per-build cgroups); with it off the
          only candidate would be the whole daemon.
        '';
      };
    };

    buildsSlice.services = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "github-runner-ci-1" ];
      description = ''
        Persistent CI runner services to place in builds.slice
        (oomd-monitored, MemorySwapMax=0, OOMScoreAdjust=+300).
      '';
    };

    userSlices = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Configure the per-user runquota.slice and background.slice.";
      };
      runquotaSwapMax = mkOption {
        type = types.str;
        default = "0";
        description = "MemorySwapMax of each user's runquota.slice (policy: 0).";
      };
    };

    tmux = {
      spawnScopesInBackground = mkOption {
        type = types.bool;
        default = true;
        description = "Drop-in placing every tmux-spawn-*.scope (tmux >= 3.4 pane) in the user's background.slice.";
      };
      serverUnit = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "tmux-server.service";
        description = ''
          Name of the user service running the tmux server, if the host runs it
          as one. Gets a drop-in with OOMScoreAdjust=0 and ManagedOOMPreference=avoid.
        '';
      };
    };

    userManager = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Run user@.service (the systemd user manager) at oomScoreAdjust and
          pin its services at serviceDefault (dotfiles user-manager-oom, OOM-AREQ1).
          The manager's score is the floor its unprivileged children can reach:
          at upstream's 100 a tmux server unit cannot go down to 0.
        '';
      };
      oomScoreAdjust = mkOption {
        type = types.int;
        default = -100;
        description = "OOMScoreAdjust of user@.service.";
      };
      serviceDefault = mkOption {
        type = types.int;
        default = 200;
        description = "DefaultOOMScoreAdjust for user services (user.conf).";
      };
    };

    userDropins = mkOption {
      type = types.attrsOf types.lines;
      default = { };
      internal = true;
      description = ''
        User-unit drop-ins this module ships (unit name -> drop-in text),
        installed as <unit>.d/50-memory-protection.conf.
      '';
    };

    agentHarborDaemon = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Drop-in bounding the per-user agent-harbor-daemon.service.";
      };
      memoryHigh = mkOption {
        type = types.str;
        default = "6G";
        description = "agent-harbor-daemon MemoryHigh.";
      };
      memoryMax = mkOption {
        type = types.str;
        default = "8G";
        description = "agent-harbor-daemon MemoryMax.";
      };
    };

    oomd = {
      pressureDuration = mkOption {
        type = types.str;
        default = "15s";
        description = "systemd-oomd DefaultMemoryPressureDurationSec (§2.4: 15s).";
      };
      pressureLimit = mkOption {
        type = types.str;
        default = "60%";
        description = "DefaultMemoryPressureLimit and the per-slice ManagedOOMMemoryPressureLimit.";
      };
    };

    protected = {
      oomScoreAdjust = mkOption {
        type = types.int;
        default = -300;
        description = "OOMScoreAdjust for protected services and cgroups (§2.5 decision 5A).";
      };
      services = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "postgresql"
          "atticd"
        ];
        description = "Stateful system services to protect from the kernel OOM killer.";
      };
      cgroups = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "machine.slice" ];
        description = ''
          cgroups (relative to /sys/fs/cgroup) whose processes are swept to
          protected.oomScoreAdjust every sweepInterval — for VMs (libvirt
          machine.slice) whose processes no unit option reaches. Only lowers
          scores that are above the target; never raises one.
        '';
      };
      sweepInterval = mkOption {
        type = types.str;
        default = "30s";
        description = "How often protected cgroups are swept.";
      };
    };

    kernel = {
      watermarkScaleFactor = mkOption {
        type = types.nullOr types.int;
        default = 100;
        description = "vm.watermark_scale_factor (wake kswapd at ~1% free).";
      };
      swappiness = mkOption {
        type = types.nullOr types.int;
        default = 10;
        description = "vm.swappiness (null leaves the kernel default).";
      };
      mglruMinTtlMs = mkOption {
        type = types.nullOr types.int;
        default = 0;
        description = ''
          /sys/kernel/mm/lru_gen/min_ttl_ms. Policy: 0 (off) — any value > 0
          makes the kernel OOM killer act during sustained thrash, ahead of oomd.
        '';
      };
      rcuStallTimeout = mkOption {
        type = types.nullOr types.int;
        default = null;
        example = 60;
        description = "rcupdate.rcu_cpu_stall_timeout kernel parameter, also written to /sys/module/rcupdate/parameters at boot (§2.4 4A: 60 on GPU hosts).";
      };
      softlockupPanic = mkOption {
        type = types.nullOr types.bool;
        default = null;
        example = false;
        description = "kernel.softlockup_panic (§2.4 4A: false on GPU hosts).";
      };
      watchdogRuntime = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "120s";
        description = "systemd RuntimeWatchdogSec (§2.4 4A: 120s on GPU hosts only).";
      };
    };

    zram = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Add zram swap at a higher priority than the existing disk swap (§2.2 2B).";
      };
      memoryPercent = mkOption {
        type = types.int;
        default = 25;
        description = "zram size as a percentage of RAM.";
      };
      priority = mkOption {
        type = types.int;
        default = 100;
        description = "zram swap priority (disk swap defaults to -2 or lower).";
      };
    };

    exporter = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Write OOM-AREQ7 per-slice metrics to the node-exporter textfile directory.";
      };
      textfileDir = mkOption {
        type = types.str;
        default = "/var/lib/prometheus-node-exporter/textfile";
        description = "node-exporter --collector.textfile.directory (the fleet's one textfile dir).";
      };
      interval = mkOption {
        type = types.str;
        default = "15s";
        description = "Timer period.";
      };
      cgroups = mkOption {
        type = types.listOf types.str;
        default = [
          "critical.slice"
          "nixdaemon.slice"
          "builds.slice"
          "system.slice"
          "machine.slice"
          "user.slice"
          "user.slice/user-*.slice/user@*.service"
          "user.slice/user-*.slice/user@*.service/background.slice"
          "user.slice/user-*.slice/user@*.service/runquota.slice"
          "user.slice/user-*.slice/user@*.service/app.slice"
          "user.slice/user-*.slice/user@*.service/session.slice"
          "lxc.payload.garm-*"
        ];
        description = "cgroup globs (relative to /sys/fs/cgroup) to export.";
      };
      extraCgroups = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "More cgroup globs to export.";
      };
      killSources = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              name = mkOption { type = types.str; };
              unit = mkOption { type = types.str; };
              pattern = mkOption {
                type = types.str;
                description = "Extended regex; each matching journal line counts as one kill.";
              };
            };
          }
        );
        default = [
          {
            name = "runner-memory-guard";
            unit = "runner-memory-guard.service";
            pattern = "cgroup\\.kill";
          }
        ];
        description = "Journal kill counters for host arbiters other than systemd-oomd.";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    # ---- critical.slice --------------------------------------------------
    {
      systemd.slices.critical = {
        description = "Reserved slice for the SSH login & control path";
        sliceConfig = {
          MemoryAccounting = true;
          MemoryMin = mkDefault (toString cfg.criticalSlice.memoryMin);
          MemoryLow = mkDefault (toString cfg.criticalSlice.memoryLow);
          CPUWeight = mkDefault cfg.criticalSlice.cpuWeight;
          ManagedOOMPreference = "omit";
        };
      };
      systemd.services = lib.genAttrs criticalServices (_: {
        serviceConfig.Slice = "critical.slice";
      });
    }
    {
      # OpenSSH runs its listener at -1000 and resets each session to 0 only when
      # it starts at 0; any other unit value breaks that split.
      systemd.services.sshd.serviceConfig.OOMScoreAdjust = 0;
    }

    # ---- nixdaemon.slice -------------------------------------------------
    (mkIf cfg.nixDaemon.enable {
      systemd.slices.nixdaemon = {
        description = "Nix daemon and its builds";
        sliceConfig = {
          MemoryAccounting = true;
          MemorySwapMax = 0;
        }
        // lib.optionalAttrs (cfg.nixDaemon.memoryHigh != null) {
          MemoryHigh = toString cfg.nixDaemon.memoryHigh;
        }
        // lib.optionalAttrs (cfg.nixDaemon.memoryMax != null) {
          MemoryMax = toString cfg.nixDaemon.memoryMax;
        }
        // lib.optionalAttrs cfg.nixDaemon.oomdKill oomdKill;
      };
      systemd.services.nix-daemon.serviceConfig = {
        Slice = "nixdaemon.slice";
        OOMScoreAdjust = cfg.nixDaemon.oomScoreAdjust;
      };
    })

    # ---- builds.slice ----------------------------------------------------
    (mkIf (cfg.buildsSlice.services != [ ]) {
      systemd.slices.builds = {
        description = "Persistent CI runner services";
        sliceConfig = {
          MemoryAccounting = true;
          MemorySwapMax = 0;
        }
        // oomdKill;
      };
      systemd.services = lib.genAttrs cfg.buildsSlice.services (_: {
        serviceConfig = {
          Slice = "builds.slice";
          OOMScoreAdjust = 300;
          MemorySwapMax = 0;
        };
      });
    })

    # ---- per-user slices -------------------------------------------------
    (mkIf cfg.userSlices.enable {
      # RunQuota leases land in user@<uid>.service/runquota.slice/<group>/cap-*.
      systemd.user.slices.runquota.sliceConfig = {
        MemorySwapMax = cfg.userSlices.runquotaSwapMax;
      }
      // oomdKill;
      # CPU/IO weights and oomd only: a memory limit here disables RunQuota placement.
      systemd.user.slices.background.sliceConfig = {
        CPUWeight = mkDefault 20;
        IOWeight = mkDefault 20;
      }
      // oomdKill;
    })
    # User drop-ins ship as a package in systemd.packages, under their own
    # file name, so they merge with however the host defines the unit (a
    # NixOS systemd.user.services entry, a home-manager unit, or none yet).
    (mkIf cfg.userManager.enable {
      systemd.services."user@".serviceConfig.OOMScoreAdjust = cfg.userManager.oomScoreAdjust;
      systemd.user.extraConfig = ''
        DefaultOOMScoreAdjust=${toString cfg.userManager.serviceDefault}
      '';
      # The unit change applies when a manager starts; NixOS never restarts
      # user@ on a switch, so set the running managers too (as root).
      system.activationScripts.memoryProtectionUserManagerOom.text = ''
        for procs in /sys/fs/cgroup/user.slice/user-*.slice/user@*.service/init.scope/cgroup.procs; do
          [ -r "$procs" ] || continue
          while read -r pid; do
            case "$(cat "/proc/$pid/comm" 2>/dev/null)" in systemd | "(sd-pam)") ;; *) continue ;; esac
            echo ${toString cfg.userManager.oomScoreAdjust} > "/proc/$pid/oom_score_adj" 2>/dev/null || true
          done < "$procs"
        done
      '';
    })
    (mkIf cfg.tmux.spawnScopesInBackground {
      services.memory-protection.userDropins."tmux-spawn-.scope" = ''
        [Scope]
        Slice=background.slice
      '';
    })
    (mkIf (cfg.tmux.serverUnit != null) {
      services.memory-protection.userDropins.${cfg.tmux.serverUnit} = ''
        [Service]
        OOMScoreAdjust=0
        ManagedOOMPreference=avoid
      '';
    })
    (mkIf cfg.agentHarborDaemon.enable {
      services.memory-protection.userDropins."agent-harbor-daemon.service" = ''
        [Service]
        MemoryHigh=${cfg.agentHarborDaemon.memoryHigh}
        MemoryMax=${cfg.agentHarborDaemon.memoryMax}
        MemorySwapMax=0
        ManagedOOMPreference=avoid
      '';
    })
    (mkIf (cfg.userDropins != { }) {
      systemd.packages = [
        (pkgs.runCommand "memory-protection-user-dropins" { } (
          lib.concatStrings (
            lib.mapAttrsToList (unit: text: ''
              mkdir -p "$out/lib/systemd/user/${unit}.d"
              cp ${pkgs.writeText "dropin.conf" text} "$out/lib/systemd/user/${unit}.d/50-memory-protection.conf"
            '') cfg.userDropins
          )
        ))
      ];
    })

    # ---- systemd-oomd ----------------------------------------------------
    {
      systemd.oomd = {
        enable = true;
        settings.OOM = {
          DefaultMemoryPressureDurationSec = cfg.oomd.pressureDuration;
          DefaultMemoryPressureLimit = cfg.oomd.pressureLimit;
        };
      };
      # Swap accounting must be live before oomd reads it.
      systemd.services.systemd-oomd = {
        after = [ "swap.target" ];
        serviceConfig.Slice = "critical.slice";
      };
    }

    # ---- kernel reclaim / deadlines --------------------------------------
    {
      # mkDefault: a host that already sets one of these (high-mem-server's
      # vm.swappiness, infra's GPU softlockup_panic) keeps its own value.
      boot.kernel.sysctl = {
        # Above mkDefault (NixOS test instrumentation sets mkDefault 2 = panic on
        # any OOM), below a host's plain setting.
        "vm.panic_on_oom" = lib.mkOverride 900 0;
      }
      // lib.mapAttrs (_: mkDefault) (
        lib.optionalAttrs (cfg.kernel.watermarkScaleFactor != null) {
          "vm.watermark_scale_factor" = cfg.kernel.watermarkScaleFactor;
        }
        // lib.optionalAttrs (cfg.kernel.swappiness != null) {
          "vm.swappiness" = cfg.kernel.swappiness;
        }
        // lib.optionalAttrs (cfg.kernel.softlockupPanic != null) {
          "kernel.softlockup_panic" = if cfg.kernel.softlockupPanic then 1 else 0;
        }
      );
      # There is no rcu_cpu_stall_timeout sysctl: the kernel parameter sets it at
      # boot and the module parameter file applies it to the running kernel.
      boot.kernelParams = lib.optional (
        cfg.kernel.rcuStallTimeout != null
      ) "rcupdate.rcu_cpu_stall_timeout=${toString cfg.kernel.rcuStallTimeout}";
      systemd.tmpfiles.rules =
        lib.optional (
          cfg.kernel.mglruMinTtlMs != null
        ) "w- /sys/kernel/mm/lru_gen/min_ttl_ms - - - - ${toString cfg.kernel.mglruMinTtlMs}"
        ++
          lib.optional (cfg.kernel.rcuStallTimeout != null)
            "w- /sys/module/rcupdate/parameters/rcu_cpu_stall_timeout - - - - ${toString cfg.kernel.rcuStallTimeout}";
    }
    (mkIf (cfg.kernel.watchdogRuntime != null) {
      systemd.settings.Manager.RuntimeWatchdogSec = cfg.kernel.watchdogRuntime;
    })
    (mkIf cfg.zram.enable {
      zramSwap = {
        enable = true;
        algorithm = mkDefault "zstd";
        memoryPercent = cfg.zram.memoryPercent;
        priority = cfg.zram.priority;
      };
    })

    # ---- 5A protection ---------------------------------------------------
    {
      systemd.services = lib.genAttrs cfg.protected.services (_: {
        serviceConfig.OOMScoreAdjust = cfg.protected.oomScoreAdjust;
      });
    }
    (mkIf (cfg.protected.cgroups != [ ]) {
      systemd.services.memory-protection-oom-adjust = {
        description = "Lower oom_score_adj of processes in protected cgroups";
        serviceConfig = {
          Type = "oneshot";
          Slice = "critical.slice";
        };
        path = [ pkgs.coreutils ];
        script = ''
          target=${toString cfg.protected.oomScoreAdjust}
          for cg in ${lib.escapeShellArgs cfg.protected.cgroups}; do
            dir=/sys/fs/cgroup/$cg
            [ -d "$dir" ] || continue
            find "$dir" -name cgroup.procs -print0 | while IFS= read -r -d "" procs; do
              while read -r pid; do
                cur=$(cat "/proc/$pid/oom_score_adj" 2>/dev/null) || continue
                [ "$cur" -gt "$target" ] && echo "$target" > "/proc/$pid/oom_score_adj" 2>/dev/null || true
              done < "$procs"
            done
          done
        '';
      };
      systemd.timers.memory-protection-oom-adjust = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "30s";
          OnUnitActiveSec = cfg.protected.sweepInterval;
          AccuracySec = "1s";
        };
      };
    })

    # ---- OOM-AREQ7 exporter ----------------------------------------------
    (mkIf cfg.exporter.enable {
      systemd.services.memory-protection-exporter = {
        description = "Per-slice memory/PSI/reclaim/OOM-kill metrics for node-exporter";
        environment = {
          MP_CGROUP_GLOBS = lib.concatStringsSep "\n" (cfg.exporter.cgroups ++ cfg.exporter.extraCgroups);
          MP_KILL_SOURCES = killSources;
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${exporterPackage pkgs}/bin/memory-protection-exporter ${cfg.exporter.textfileDir}/memory_protection.prom /var/lib/memory-protection-exporter";
          StateDirectory = "memory-protection-exporter";
          Slice = "critical.slice";
          Nice = 10;
          ProtectSystem = "strict";
          ReadWritePaths = [ cfg.exporter.textfileDir ];
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };
      systemd.timers.memory-protection-exporter = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "20s";
          OnUnitActiveSec = cfg.exporter.interval;
          AccuracySec = "1s";
        };
      };
      systemd.tmpfiles.rules = [ "d ${cfg.exporter.textfileDir} 0755 root root -" ];
    })

    # ---- OOM-AREQ4 invariants --------------------------------------------
    {
      assertions = [
        {
          assertion = critMin < critLow;
          message = "memory-protection: critical.slice MemoryMin (${toString cfg.criticalSlice.memoryMin}) must be < MemoryLow (${toString cfg.criticalSlice.memoryLow}).";
        }
        {
          assertion = limitsOn bgSlice == [ ] && !(limitInText (unitText "background.slice"));
          message = "memory-protection: user background.slice must carry no MemoryHigh/MemoryMax/MemorySwapMax (found: ${toString (limitsOn bgSlice)}); any of them makes RunQuota refuse cgroup placement (cgroup_placement.nim limitingCgroup).";
        }
        {
          assertion = limitsOn appSlice == [ ] && !(limitInText (unitText "app.slice"));
          message = "memory-protection: user app.slice must carry no MemoryHigh/MemoryMax/MemorySwapMax (RunQuota placement).";
        }
        {
          assertion = (sshdCfg.OOMScoreAdjust or 0) == 0;
          message = "memory-protection: sshd.service OOMScoreAdjust must be 0 (got ${
            toString (sshdCfg.OOMScoreAdjust or 0)
          }); OpenSSH then runs its listener at -1000 and every session at 0.";
        }
        {
          assertion = !cfg.criticalSlice.includeDefaultServices || (sshdCfg.Slice or "") == "critical.slice";
          message = "memory-protection: sshd.service must run in critical.slice (got '${
            sshdCfg.Slice or "system.slice"
          }').";
        }
        {
          assertion =
            !cfg.nixDaemon.enable
            || ((ndCfg.Slice or "") == "nixdaemon.slice" && ndSliceCfg ? MemoryHigh && ndSliceCfg ? MemoryMax);
          message = "memory-protection: nix-daemon.service must run in nixdaemon.slice with concrete MemoryHigh/MemoryMax (got Slice='${ndCfg.Slice or "system.slice"}').";
        }
        {
          assertion = !ndOn || ndHigh <= ndMax;
          message = "memory-protection: nixdaemon.slice MemoryHigh must be <= MemoryMax.";
        }
        {
          assertion = monitors ndSliceCfg -> useCgroups;
          message = "memory-protection: systemd-oomd may not monitor nixdaemon.slice while nix.settings.use-cgroups is off (the victim would be the whole nix-daemon).";
        }
        {
          assertion = !(builtins.any monitors userSliceCfgs) && !config.systemd.oomd.enableUserSlices;
          message = "memory-protection: systemd-oomd must never monitor root-owned user-.slice / user.slice (it ignores user-unit avoid/omit and would kill SSH session scopes).";
        }
        {
          assertion = !config.systemd.oomd.enableRootSlice && !config.systemd.oomd.enableSystemSlice;
          message = "memory-protection: systemd-oomd must monitor workload cgroups only, not -.slice or system.slice.";
        }
        {
          assertion =
            cfg.userSlices.enable && monitors (config.systemd.user.slices.runquota.sliceConfig or { })
            || cfg.buildsSlice.services != [ ];
          message = "memory-protection: systemd-oomd monitors no workload cgroup (enable userSlices or list buildsSlice.services).";
        }
        {
          assertion =
            cfg.tmux.serverUnit == null
            || cfg.userManager.enable && cfg.userManager.oomScoreAdjust <= 0
            || (config.systemd.services."user@".serviceConfig.OOMScoreAdjust or 100) <= 0;
          message = "memory-protection: the tmux server unit can only reach OOMScoreAdjust=0 if user@.service runs at <= 0 (enable userManager).";
        }
        {
          assertion = !cfg.tmux.spawnScopesInBackground || lib.hasInfix "Slice=background.slice" tmuxDropin;
          message = "memory-protection: the tmux-spawn-.scope drop-in must place panes in background.slice.";
        }
        {
          assertion = !cfg.userSlices.enable || cfg.userSlices.runquotaSwapMax == "0";
          message = "memory-protection: user runquota.slice must have MemorySwapMax=0 (OOM-AREQ3).";
        }
        {
          assertion = (cfg.kernel.mglruMinTtlMs or 0) == 0;
          message = "memory-protection: MGLRU min_ttl_ms must stay 0 (§2.2: > 0 lets the kernel OOM killer act ahead of oomd).";
        }
        # Per-slice ceilings (OOM-AREQ4 2a).
        {
          assertion = ceiling == null || !ndOn || ndMax < ceiling;
          message = "memory-protection: nixdaemon.slice MemoryMax ${gib ndMax} must be < MemTotal - ARC cap - critical.slice MemoryLow = ${gib ceiling}.";
        }
        # Standalone hosts (2b).
        {
          assertion = usableRam == null || hp.sharedPool || ndMax' + incusTotal <= usableRam;
          message = "memory-protection: nixdaemon.slice MemoryMax + Incus slots (${gib (ndMax' + incusTotal)}) exceed usable_ram ${gib usableRam}; shrink them or set hostProfile.sharedPool = true.";
        }
        # Incus overcommit (2c / §2.3).
        {
          assertion = !overcommitted || allowlisted;
          message = "memory-protection: Incus slot caps (${gib incusTotal}) exceed MemTotal - ARC cap on '${config.networking.hostName}', which is not in incusOvercommitAllowlist.";
        }
        {
          assertion = !overcommitted || hp.sharedPool;
          message = "memory-protection: an overcommitted Incus host must set hostProfile.sharedPool = true.";
        }
      ];
    }
  ]);
}
