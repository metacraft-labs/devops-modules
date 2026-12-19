top@{ ... }:
{
  # Fleet-OOM-Policy OOM-M1a gate: t_memory_protection_eval.
  #
  # Pure-EVAL proof that `modules.nixos.memory-protection` renders the approved
  # policy (1A + 2B + 3B + 4A + 5A) and that its OOM-AREQ4 assertions reject
  # every known way of breaking it.
  #
  #   * POSITIVE: two host profiles (an overcommitted GPU runner host and a
  #     standalone workstation) evaluate with ZERO failed assertions, and the
  #     rendered units carry the policy values (critical.slice, sshd at 0,
  #     nixdaemon.slice caps without oomd, runquota/background oomd kill,
  #     background without memory limits, tmux-spawn drop-in, oomd 15s,
  #     reclaim sysctls, exporter timer).
  #   * MUTATIONS (negative controls): each case starts from the passing GPU
  #     profile and applies ONE known-bad change; it must make the assertion
  #     whose message names that invariant fail. A mutation that stays green
  #     means the guard is gone, and this check fails.
  #   * VACUITY: every mutation's own failing-assertion list must be non-empty
  #     AND the baseline's must be empty, so a guard that always fires (or
  #     never fires) is caught either way.
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      flake = top.config.flake;
      evalHost =
        extra:
        lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            flake.modules.nixos.memory-protection
            (
              { ... }:
              {
                boot.loader.grub.enable = false;
                fileSystems."/" = {
                  device = "none";
                  fsType = "tmpfs";
                };
                system.stateVersion = "24.05";
                services.openssh.enable = true;
              }
            )
            extra
          ];
        };

      gpuProfile = {
        networking.hostName = "gpu-server-001";
        # The host defines the tmux server unit itself; the module's drop-in
        # must merge with it, not conflict (regression: it used to collide on
        # systemd.user.units."tmux-server.service".overrideStrategy).
        systemd.user.services.tmux-server.serviceConfig.ExecStart = "/run/current-system/sw/bin/tmux -D";
        services.memory-protection = {
          enable = true;
          hostProfile = {
            memTotal = "125.6G";
            arcCap = "32G";
            incusSlotCaps = lib.genList (_: "24G") 8;
            sharedPool = true;
          };
          criticalSlice = {
            memoryMin = "2G";
            memoryLow = "4G";
          };
          nixDaemon = {
            memoryHigh = "20G";
            memoryMax = "24G";
          };
          protected.services = [ "postgresql" ];
          protected.cgroups = [ "machine.slice" ];
          tmux.serverUnit = "tmux-server.service";
          agentHarborDaemon.enable = true;
          zram.enable = true;
          kernel = {
            rcuStallTimeout = 60;
            softlockupPanic = false;
            watchdogRuntime = "120s";
          };
        };
      };

      xpsProfile = {
        networking.hostName = "xps-nixos";
        services.memory-protection = {
          enable = true;
          hostProfile = {
            memTotal = "31G";
            tmpfsReserve = "7.1G";
          };
          nixDaemon = {
            memoryHigh = "5G";
            memoryMax = "6G";
          };
        };
      };

      failed = ev: map (a: a.message) (builtins.filter (a: !a.assertion) ev.config.assertions);

      # name -> { mutation; expect = substring of the assertion message that must fire }
      mutations = {
        background-memorymax = {
          expect = "background.slice must carry no";
          mod.systemd.user.slices.background.sliceConfig.MemoryMax = "68G";
        };
        background-swapmax = {
          expect = "background.slice must carry no";
          mod.systemd.user.slices.background.sliceConfig.MemorySwapMax = "24G";
        };
        nix-daemon-system-slice = {
          expect = "nix-daemon.service must run in nixdaemon.slice";
          mod.systemd.services.nix-daemon.serviceConfig.Slice = lib.mkForce "system.slice";
        };
        nixdaemon-oomd-without-cgroups = {
          expect = "may not monitor nixdaemon.slice";
          mod.services.memory-protection.nixDaemon.oomdKill = true;
        };
        monitor-user-dash-slice = {
          expect = "must never monitor root-owned user-.slice";
          mod.systemd.slices."user-".sliceConfig.ManagedOOMMemoryPressure = "kill";
        };
        oomd-enable-user-slices = {
          expect = "must never monitor root-owned user-.slice";
          mod.systemd.oomd.enableUserSlices = true;
        };
        oomd-system-slice = {
          expect = "workload cgroups only";
          mod.systemd.oomd.enableSystemSlice = true;
        };
        sshd-minus-900 = {
          expect = "sshd.service OOMScoreAdjust must be 0";
          mod.systemd.services.sshd.serviceConfig.OOMScoreAdjust = lib.mkForce (-900);
        };
        sshd-system-slice = {
          expect = "sshd.service must run in critical.slice";
          mod.systemd.services.sshd.serviceConfig.Slice = lib.mkForce "system.slice";
        };
        critical-min-ge-low = {
          expect = "MemoryMin";
          mod.services.memory-protection.criticalSlice.memoryMin = lib.mkForce "4G";
        };
        nixdaemon-over-ceiling = {
          expect = "must be < MemTotal - ARC cap";
          mod.services.memory-protection.nixDaemon = {
            memoryHigh = lib.mkForce "80G";
            memoryMax = lib.mkForce "90G";
          };
        };
        overcommit-not-allowlisted = {
          expect = "not in incusOvercommitAllowlist";
          mod.networking.hostName = lib.mkForce "nixos-ci-bare-002";
        };
        overcommit-without-shared-pool = {
          expect = "must set hostProfile.sharedPool";
          mod.services.memory-protection.hostProfile.sharedPool = lib.mkForce false;
        };
        tmux-server-without-user-manager = {
          expect = "tmux server unit can only reach OOMScoreAdjust=0";
          mod.services.memory-protection.userManager.enable = false;
        };
        mglru-min-ttl = {
          expect = "min_ttl_ms must stay 0";
          mod.services.memory-protection.kernel.mglruMinTtlMs = 1000;
        };
        runquota-swap = {
          expect = "MemorySwapMax=0";
          mod.services.memory-protection.userSlices.runquotaSwapMax = "8G";
        };
        no-tmux-dropin-text = {
          expect = "tmux-spawn-.scope drop-in";
          mod.services.memory-protection.userDropins."tmux-spawn-.scope" = lib.mkForce "[Scope]\n";
        };
      };

      gpu = evalHost gpuProfile;
      xps = evalHost xpsProfile;
      # A standalone host whose caps overlap above usable_ram must declare it.
      xpsOverlap = evalHost {
        imports = [ xpsProfile ];
        services.memory-protection.nixDaemon = {
          memoryHigh = lib.mkForce "20G";
          memoryMax = lib.mkForce "22G";
        };
        services.memory-protection.hostProfile.incusSlotCaps = [ "4G" ];
      };

      mutationResults = lib.mapAttrs (
        _: m:
        let
          f = failed (evalHost {
            imports = [
              gpuProfile
              m.mod
            ];
          });
        in
        {
          inherit (m) expect;
          failed = f;
          caught = builtins.any (lib.hasInfix m.expect) f;
        }
      ) mutations;

      # A host with its own reclaim sysctls (high-mem-server sets vm.swappiness)
      # must still evaluate, and keep its values.
      sysctlOverride =
        (evalHost {
          imports = [ gpuProfile ];
          boot.kernel.sysctl = {
            "vm.swappiness" = 1;
            "vm.watermark_scale_factor" = 50;
            "kernel.softlockup_panic" = 1;
            "vm.panic_on_oom" = 0;
          };
        }).config.boot.kernel.sysctl;
      # NixOS test instrumentation sets vm.panic_on_oom = mkDefault 2; the policy's 0 must win.
      panicOnOomVsDefault =
        (evalHost {
          imports = [ gpuProfile ];
          boot.kernel.sysctl."vm.panic_on_oom" = lib.mkDefault 2;
        }).config.boot.kernel.sysctl."vm.panic_on_oom";
      u = gpu.config.systemd.units;
      uu = gpu.config.systemd.user.units;
      text = n: u.${n}.text or "";
      utext = n: uu.${n}.text or "";
      etc = n: gpu.config.environment.etc.${n}.text or "";
      sysctl = gpu.config.boot.kernel.sysctl;

      positive = {
        "critical.slice MemoryMin=2G" = lib.hasInfix "MemoryMin=2G" (text "critical.slice");
        "critical.slice MemoryLow=4G" = lib.hasInfix "MemoryLow=4G" (text "critical.slice");
        "critical.slice omit" = lib.hasInfix "ManagedOOMPreference=omit" (text "critical.slice");
        "sshd in critical.slice" = lib.hasInfix "Slice=critical.slice" (text "sshd.service");
        "sshd OOMScoreAdjust=0" = lib.hasInfix "OOMScoreAdjust=0" (text "sshd.service");
        "logind in critical.slice" = lib.hasInfix "Slice=critical.slice" (text "systemd-logind.service");
        "nix-daemon in nixdaemon.slice" = lib.hasInfix "Slice=nixdaemon.slice" (text "nix-daemon.service");
        "nix-daemon +300" = lib.hasInfix "OOMScoreAdjust=300" (text "nix-daemon.service");
        "nixdaemon.slice MemoryHigh=20G" = lib.hasInfix "MemoryHigh=20G" (text "nixdaemon.slice");
        "nixdaemon.slice MemoryMax=24G" = lib.hasInfix "MemoryMax=24G" (text "nixdaemon.slice");
        "nixdaemon.slice MemorySwapMax=0" = lib.hasInfix "MemorySwapMax=0" (text "nixdaemon.slice");
        "nixdaemon.slice not oomd-monitored" =
          !(lib.hasInfix "ManagedOOMMemoryPressure" (text "nixdaemon.slice"));
        "runquota.slice oomd kill" = lib.hasInfix "ManagedOOMMemoryPressure=kill" (utext "runquota.slice");
        "runquota.slice MemorySwapMax=0" = lib.hasInfix "MemorySwapMax=0" (utext "runquota.slice");
        "background.slice oomd kill" = lib.hasInfix "ManagedOOMMemoryPressure=kill" (
          utext "background.slice"
        );
        "background.slice limit-free" =
          !(builtins.any (k: lib.hasInfix k (utext "background.slice")) [
            "MemoryHigh"
            "MemoryMax"
            "MemorySwapMax"
          ]);
        "host's own tmux-server unit kept" = lib.hasInfix "tmux -D" (utext "tmux-server.service");
        "oomd 15s" = lib.hasInfix "DefaultMemoryPressureDurationSec=15s" (etc "systemd/oomd.conf");
        "oomd 60%" = lib.hasInfix "DefaultMemoryPressureLimit=60%" (etc "systemd/oomd.conf");
        "user-.slice not monitored" = !(lib.hasInfix "ManagedOOM" (text "user-.slice"));
        "postgresql -300" = lib.hasInfix "OOMScoreAdjust=-300" (text "postgresql.service");
        "machine.slice sweep timer" = u ? "memory-protection-oom-adjust.timer";
        "exporter timer" = u ? "memory-protection-exporter.timer";
        "watermark_scale_factor=100" = sysctl."vm.watermark_scale_factor" == 100;
        "swappiness=10" = sysctl."vm.swappiness" == 10;
        "panic_on_oom=0" = sysctl."vm.panic_on_oom" == 0;
        "softlockup_panic=0" = sysctl."kernel.softlockup_panic" == 0;
        "rcu stall 60 cmdline" =
          builtins.elem "rcupdate.rcu_cpu_stall_timeout=60" gpu.config.boot.kernelParams;
        "rcu stall 60 live" =
          builtins.elem "w- /sys/module/rcupdate/parameters/rcu_cpu_stall_timeout - - - - 60" gpu.config.systemd.tmpfiles.rules;
        "panic_on_oom=0 beats mkDefault 2" = panicOnOomVsDefault == 0;
        "user@ at -100" = lib.hasInfix "OOMScoreAdjust=-100" (text "user@.service");
        "user services default 200" = lib.hasInfix "DefaultOOMScoreAdjust=200" (etc "systemd/user.conf");
        "no rcu sysctl" = !(sysctl ? "kernel.rcu_cpu_stall_timeout");
        "host sysctls win" =
          sysctlOverride."vm.swappiness" == 1
          && sysctlOverride."vm.watermark_scale_factor" == 50
          && sysctlOverride."kernel.softlockup_panic" == 1;
        "zram priority above disk" = gpu.config.zramSwap.enable && gpu.config.zramSwap.priority == 100;
        "watchdog 120s" = gpu.config.systemd.settings.Manager.RuntimeWatchdogSec == "120s";
        "min_ttl_ms 0 tmpfile" =
          builtins.elem "w- /sys/kernel/mm/lru_gen/min_ttl_ms - - - - 0" gpu.config.systemd.tmpfiles.rules;
      };

      results = {
        gpuFailed = failed gpu;
        xpsFailed = failed xps;
        xpsOverlapFailed = failed xpsOverlap;
        inherit positive mutationResults;
      };
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_memory_protection_eval =
          pkgs.runCommand "t_memory_protection_eval"
            {
              nativeBuildInputs = [ pkgs.jq ];
              # The generated /etc/systemd/user tree (a cheap symlink farm).
              userUnits = gpu.config.environment.etc."systemd/user".source;
              results = builtins.toJSON results;
              passAsFile = [ "results" ];
            }
            ''
              set -euo pipefail
              r=$resultsPath
              fail=0
              bad() { echo "[t_memory_protection_eval][FAIL] $*" >&2; fail=1; }

              # Baselines: zero failed assertions (vacuity guard for the mutations).
              for k in gpuFailed xpsFailed; do
                n=$(jq ".$k | length" "$r")
                [ "$n" = 0 ] || bad "$k: baseline has failing assertions: $(jq -c ".$k" "$r")"
              done
              jq -e '.xpsOverlapFailed | any(test("usable_ram"))' "$r" >/dev/null \
                || bad "standalone host above usable_ram without sharedPool was not rejected"

              # Rendered policy values.
              while IFS=$'\t' read -r name ok; do
                if [ "$ok" = true ]; then echo "ok   $name"; else bad "rendered: $name"; fi
              done < <(jq -r '.positive | to_entries[] | [.key, (.value|tostring)] | @tsv' "$r")

              # Mutations: every one must be caught by its own assertion.
              while IFS=$'\t' read -r name caught expect n; do
                if [ "$caught" = true ]; then
                  echo "RED  $name (caught: '$expect'; $n assertion(s) failed)"
                else
                  bad "mutation $name stayed GREEN (expected an assertion containing '$expect')"
                fi
              done < <(jq -r '.mutationResults | to_entries[] | [.key, (.value.caught|tostring), .value.expect, (.value.failed|length|tostring)] | @tsv' "$r")

              # User drop-ins as systemd will read them.
              d=50-memory-protection.conf
              grep -qx 'Slice=background.slice' "$userUnits/tmux-spawn-.scope.d/$d" || bad "tmux-spawn-.scope drop-in missing from the user unit tree"
              grep -qx 'OOMScoreAdjust=0' "$userUnits/tmux-server.service.d/$d" || bad "tmux server OOMScoreAdjust=0 drop-in missing"
              grep -qx 'ManagedOOMPreference=avoid' "$userUnits/tmux-server.service.d/$d" || bad "tmux server avoid drop-in missing"
              grep -q 'tmux -D' "$userUnits/tmux-server.service" || bad "host's own tmux-server.service lost"
              grep -qx 'MemorySwapMax=0' "$userUnits/agent-harbor-daemon.service.d/$d" || bad "agent-harbor-daemon drop-in missing"
              grep -Rq 'ManagedOOMMemoryPressure=kill' "$userUnits/runquota.slice"* || bad "runquota.slice oomd kill missing from the tree"
              ! grep -RqE '^Memory(High|Max|SwapMax)=' "$userUnits/background.slice"* || bad "background.slice carries a memory limit in the tree"
              grep -Rq 'ManagedOOMMemoryPressure=kill' "$userUnits/background.slice"* || bad "background.slice oomd kill missing from the tree"
              echo "ok   user unit tree"

              [ "$fail" = 0 ] || exit 1
              cp "$r" $out
            '';
      };
    };
}
