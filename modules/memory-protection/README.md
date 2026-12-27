# memory-protection

The fleet OOM & memory-protection policy as one NixOS module (metacraft-labs/infra
`docs/Fleet-OOM-Policy.md`, approved 2026-12-18: 1A + 2B + 3B + 4A + 5A + 6A +
OOM-AREQ7). Consumed by `infra` (per host class) and `dotfiles` (`home-pc`).

```nix
imports = [ inputs.nixos-modules.modules.nixos.memory-protection ];
services.memory-protection = {
  enable = true;
  hostProfile = { memTotal = "125.6G"; arcCap = "32G"; incusSlotCaps = [ "24G" ... ]; sharedPool = true; };
  criticalSlice = { memoryMin = "2G"; memoryLow = "4G"; extraServices = [ "netbird-wt0" "runner-memory-guard" ]; };
  nixDaemon = { memoryHigh = "20G"; memoryMax = "24G"; };
};
```

## Options (`services.memory-protection.*`)

| Option                                                           | Default                                                | Effect                                                                                                                                                                               |
| ---------------------------------------------------------------- | ------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `enable`                                                         | `false`                                                | Everything below.                                                                                                                                                                    |
| `hostProfile.memTotal`                                           | `null`                                                 | Verified RAM. Needed for the ceiling assertions and `%` sizes.                                                                                                                       |
| `hostProfile.arcCap`                                             | `0`                                                    | ZFS ARC cap.                                                                                                                                                                         |
| `hostProfile.tmpfsReserve`                                       | `0`                                                    | tmpfs `/tmp` + `/dev/shm` cap + `/run/user`; `usable_ram = memTotal - arcCap - tmpfsReserve`.                                                                                        |
| `hostProfile.incusSlotCaps`                                      | `[]`                                                   | `limits.memory` of each GARM Incus slot.                                                                                                                                             |
| `hostProfile.sharedPool`                                         | `false`                                                | Incus / nixdaemon / users share RAM above `usable_ram` (must be set when they do).                                                                                                   |
| `incusOvercommitAllowlist`                                       | high-mem-server, gpu-server-001/002, nixos-ci-bare-003 | §2.3 3B.                                                                                                                                                                             |
| `criticalSlice.memoryMin` / `memoryLow`                          | `1G` / `2G`                                            | `critical.slice` reservations (`mkDefault`, so a host's own value wins).                                                                                                             |
| `criticalSlice.cpuWeight`                                        | `2000`                                                 |                                                                                                                                                                                      |
| `criticalSlice.includeDefaultServices`                           | `true`                                                 | sshd, systemd-logind, dbus(-broker), and when enabled runquotad, prometheus-node-exporter, mcl-deploy-agent.                                                                         |
| `criticalSlice.extraServices`                                    | `[]`                                                   | More services (must exist on the host): netbird-\*, runner-memory-guard, atticd, nginx...                                                                                            |
| `nixDaemon.enable`                                               | `true`                                                 | nix-daemon → `nixdaemon.slice`, `OOMScoreAdjust=+300`, `MemorySwapMax=0`.                                                                                                            |
| `nixDaemon.memoryHigh` / `memoryMax`                             | required                                               | Host profile caps.                                                                                                                                                                   |
| `nixDaemon.oomScoreAdjust`                                       | `300`                                                  |                                                                                                                                                                                      |
| `nixDaemon.oomdKill`                                             | `false`                                                | Only with `nix.settings.use-cgroups = true`.                                                                                                                                         |
| `buildsSlice.services`                                           | `[]`                                                   | CI runner services → `builds.slice` (oomd kill, +300, no swap).                                                                                                                      |
| `userSlices.enable`                                              | `true`                                                 | Per-user `runquota.slice` (oomd kill, `MemorySwapMax=0`) and `background.slice` (oomd kill, CPU/IO weight 20, **no memory limits**).                                                 |
| `tmux.spawnScopesInBackground`                                   | `true`                                                 | `tmux-spawn-.scope` → `background.slice` drop-in.                                                                                                                                    |
| `tmux.serverUnit`                                                | `null`                                                 | User service running the tmux server: drop-in `OOMScoreAdjust=0`, `ManagedOOMPreference=avoid`.                                                                                      |
| `agentHarborDaemon.enable` / `memoryHigh` / `memoryMax`          | `false` / `6G` / `8G`                                  | User drop-in, `MemorySwapMax=0`, `avoid`.                                                                                                                                            |
| `userManager.enable` / `oomScoreAdjust` / `serviceDefault`       | `true` / `-100` / `200`                                | `user@.service` score (also applied to running managers on activation) and `DefaultOOMScoreAdjust` for user services; the manager's score is the floor a tmux server unit can reach. |
| `oomd.pressureDuration` / `pressureLimit`                        | `15s` / `60%`                                          | `oomd.conf` and per-slice limit.                                                                                                                                                     |
| `protected.services`                                             | `[]`                                                   | `OOMScoreAdjust = protected.oomScoreAdjust` (`-300`).                                                                                                                                |
| `protected.cgroups` / `sweepInterval`                            | `[]` / `30s`                                           | Timer lowering `oom_score_adj` of processes in e.g. `machine.slice` (VMs).                                                                                                           |
| `kernel.watermarkScaleFactor`                                    | `100`                                                  |                                                                                                                                                                                      |
| `kernel.swappiness`                                              | `10`                                                   | `null` = kernel default.                                                                                                                                                             |
| `kernel.mglruMinTtlMs`                                           | `0`                                                    | Asserted to stay 0.                                                                                                                                                                  |
| `kernel.rcuStallTimeout` / `softlockupPanic` / `watchdogRuntime` | `null`                                                 | §2.4 4A on GPU hosts: `60` / `false` / `"120s"`.                                                                                                                                     |
| `zram.enable` / `memoryPercent` / `priority`                     | `false` / `25` / `100`                                 | zram above existing disk swap (2B).                                                                                                                                                  |
| `exporter.enable`                                                | `true`                                                 | OOM-AREQ7 textfile exporter (below).                                                                                                                                                 |
| `exporter.textfileDir`                                           | `/var/lib/prometheus-node-exporter/textfile`           |                                                                                                                                                                                      |
| `exporter.interval`                                              | `15s`                                                  |                                                                                                                                                                                      |
| `exporter.cgroups` / `extraCgroups`                              | fleet slices, user@ subtrees, `lxc.payload.garm-*`     | Globs relative to `/sys/fs/cgroup`.                                                                                                                                                  |
| `exporter.killSources`                                           | runner-memory-guard (`cgroup\.kill`)                   | Journal lines counted as kills per source.                                                                                                                                           |

Sysctls are `mkDefault` (a host's own value wins), except `vm.panic_on_oom = 0`,
which also beats other `mkDefault`s. `rcuStallTimeout` is a kernel parameter
plus `/sys/module/rcupdate/parameters` at boot (there is no such sysctl).

Always set: `sshd` `OOMScoreAdjust=0` (OpenSSH keeps listener `-1000`, sessions `0`),
`vm.panic_on_oom=0`, `systemd-oomd` after `swap.target` in `critical.slice`.

OOMScoreAdjust is a process property, so a slice cannot carry one: the `+300` of
nix builds comes from `nix-daemon.service`, and RunQuota leases get theirs from
the launcher (`bin/ai` / `heavy-slot` self-raise to `+200`).

## Assertions (OOM-AREQ4)

`critical.slice` MemoryMin < MemoryLow; user `background.slice` and `app.slice`
carry no MemoryHigh/MemoryMax/MemorySwapMax; `sshd` OOMScoreAdjust == 0 and in
`critical.slice`; nix-daemon in `nixdaemon.slice` with MemoryHigh ≤ MemoryMax;
`nixdaemon.slice` not oomd-monitored without `use-cgroups`; oomd never on
`user-.slice` / `user.slice` / `-.slice` / `system.slice`, and on at least one
workload cgroup; tmux-spawn drop-in present; user `runquota.slice` MemorySwapMax=0;
MGLRU min_ttl_ms 0; nixdaemon MemoryMax < memTotal − arcCap − critical MemoryLow;
nixdaemon MemoryMax + Incus slots ≤ usable_ram unless `sharedPool`; Incus slots >
memTotal − arcCap only on allowlisted hosts with `sharedPool`.

## Metrics (`memory_protection.prom`)

Cgroup series carry `cgroup` (path relative to `/sys/fs/cgroup`), `slice` (last
path component without `.slice`/`.service`/`.scope`; `lxc.payload` for Incus) and
`uid` (owning `user@<uid>.service`, else empty).

| Metric                                                  | Labels                                                                                                                                                            | Source                                  |
| ------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------- |
| `memory_protection_cgroup_memory_bytes`                 | `kind="ram"\|"swap"`                                                                                                                                              | `memory.current`, `memory.swap.current` |
| `memory_protection_cgroup_limit_bytes`                  | `kind="min"\|"low"\|"high"\|"max"\|"swap_max"`                                                                                                                    | limits, `max` → `+Inf`                  |
| `memory_protection_cgroup_events_total`                 | `event="low"\|"high"\|"max"\|"oom"\|"oom_kill"\|"oom_group_kill"`                                                                                                 | `memory.events`                         |
| `memory_protection_cgroup_pressure_seconds_total`       | `kind="some"\|"full"`                                                                                                                                             | `memory.pressure` total                 |
| `memory_protection_cgroup_pressure_avg10_ratio`         | `kind`                                                                                                                                                            | `memory.pressure` avg10 / 100           |
| `memory_protection_cgroup_stat`                         | `field="anon"\|"file"\|"shmem"\|"pgscan"\|"pgsteal"\|"pgmajfault"\|"workingset_refault_*"`                                                                        | `memory.stat`                           |
| `memory_protection_vmstat_total`                        | `counter="pgscan_direct"\|"pgsteal_direct"\|"pgscan_kswapd"\|"pgsteal_kswapd"\|"allocstall_*"\|"pgmajfault"\|"oom_kill"\|"pswpin"\|"pswpout"\|"compact_stall"...` | `/proc/vmstat`                          |
| `memory_protection_host_pressure_seconds_total`         | `kind`                                                                                                                                                            | `/proc/pressure/memory`                 |
| `memory_protection_oomd_kills_total`                    | `monitored`, `slice`, `uid`, `reason="memory_pressure"\|"swap"`                                                                                                   | systemd-oomd journal, this boot         |
| `memory_protection_guard_kills_total`                   | `source`                                                                                                                                                          | `exporter.killSources`, this boot       |
| `memory_protection_exporter_last_run_timestamp_seconds` |                                                                                                                                                                   |                                         |
| `memory_protection_exporter_duration_seconds`           |                                                                                                                                                                   |                                         |

## Tests

- `checks.<system>.t_memory_protection_eval`: rendered policy + 16 mutations, each of which must trip its own assertion.
- `checks.<system>.t_memory_protection_exporter`: exporter on a fixture cgroup tree + journal, `promtool check metrics`.
- `checks.x86_64-linux.t_memory_protection_oomd` (`tests/memory-protection-oomd.nix`): headless VM, M2.1–M2.4 + exporter (needs KVM).
