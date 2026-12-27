_: {
  # Fleet-OOM-Policy OOM-AREQ7 gate: t_memory_protection_exporter.
  #
  # Runs the textfile exporter against a synthetic cgroup2 tree, /proc/vmstat,
  # /proc/pressure/memory and journal fixtures (two systemd-oomd PSI kills in
  # one user's runquota.slice, one swap kill in builds.slice, one
  # runner-memory-guard cgroup.kill line plus a non-matching line), then:
  #   * `promtool check metrics` accepts the file (node-exporter would too);
  #   * every expected series carries the expected value — per-slice memory,
  #     limits (max -> +Inf), events, PSI, direct-reclaim and kill counters;
  #   * NEGATIVE CONTROL: a glob that matches nothing and a cgroup without
  #     memory.current produce no series, and the unrelated guard line is not
  #     counted (guard kills == 1, not 2).
  perSystem =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_memory_protection_exporter =
          pkgs.runCommand "t_memory_protection_exporter"
            {
              nativeBuildInputs = [
                config.packages.memory-protection-exporter
                pkgs.prometheus.cli
              ];
            }
            ''
              set -euo pipefail
              fail() { echo "[t_memory_protection_exporter][FAIL] $*" >&2; exit 1; }
              cg=$PWD/cg
              u="user.slice/user-1003.slice/user@1003.service"
              for d in critical.slice "$u/background.slice" "$u/runquota.slice" lxc.payload.garm-abc; do
                mkdir -p "$cg/$d"; p=$cg/$d
                echo 1048576 > $p/memory.current; echo 4096 > $p/memory.swap.current
                echo max > $p/memory.max; echo 8589934592 > $p/memory.high
                echo 2147483648 > $p/memory.min; echo 0 > $p/memory.low; echo 0 > $p/memory.swap.max
                printf 'low 0\nhigh 3\nmax 0\noom 1\noom_kill 2\noom_group_kill 0\n' > $p/memory.events
                printf 'some avg10=12.50 avg60=1.00 avg300=0.00 total=5000000\nfull avg10=3.00 avg60=0.00 avg300=0.00 total=1000000\n' > $p/memory.pressure
                printf 'anon 100\nfile 200\npgscan 7\npgsteal 6\nunrelated 1\n' > $p/memory.stat
              done
              mkdir -p "$cg/no-memory.slice"   # no memory.current: must be skipped
              printf 'pgscan_direct 11\npgsteal_direct 9\nallocstall_normal 4\noom_kill 3\nnr_free_pages 1\n' > vmstat
              printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=42\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=7\n' > pressure
              mkdir j
              cp ${./fixtures/memory-protection/systemd-oomd.journal} j/systemd-oomd.service
              cp ${./fixtures/memory-protection/runner-memory-guard.journal} j/runner-memory-guard.service

              MP_CGROUP_ROOT=$cg MP_VMSTAT=$PWD/vmstat MP_PRESSURE=$PWD/pressure MP_JOURNAL_DIR=$PWD/j \
              MP_CGROUP_GLOBS=$'critical.slice\nuser.slice/user-*.slice/user@*.service/background.slice\nuser.slice/user-*.slice/user@*.service/runquota.slice\nlxc.payload.garm-*\nno-memory.slice\nnothing-here-*.slice' \
              MP_KILL_SOURCES='runner-memory-guard|runner-memory-guard.service|cgroup\.kill' \
                memory-protection-exporter out/memory_protection.prom state
              f=out/memory_protection.prom
              cat $f
              promtool check metrics < $f || fail "promtool rejected the textfile"

              want() { grep -qxF -- "$1" $f || fail "missing: $1"; }
              rq='cgroup="'"$u"'/runquota.slice",slice="runquota",uid="1003"'
              want "memory_protection_cgroup_memory_bytes{$rq,kind=\"ram\"} 1048576"
              want "memory_protection_cgroup_memory_bytes{$rq,kind=\"swap\"} 4096"
              want "memory_protection_cgroup_limit_bytes{$rq,kind=\"max\"} +Inf"
              want "memory_protection_cgroup_limit_bytes{$rq,kind=\"high\"} 8589934592"
              want "memory_protection_cgroup_limit_bytes{$rq,kind=\"swap_max\"} 0"
              want "memory_protection_cgroup_events_total{$rq,event=\"oom_kill\"} 2"
              want "memory_protection_cgroup_pressure_avg10_ratio{$rq,kind=\"full\"} 0.0300"
              want "memory_protection_cgroup_pressure_seconds_total{$rq,kind=\"some\"} 5.000000"
              want "memory_protection_cgroup_stat{$rq,field=\"pgscan\"} 7"
              want 'memory_protection_cgroup_memory_bytes{cgroup="critical.slice",slice="critical",uid="",kind="ram"} 1048576'
              want 'memory_protection_cgroup_memory_bytes{cgroup="lxc.payload.garm-abc",slice="lxc.payload",uid="",kind="ram"} 1048576'
              want 'memory_protection_vmstat_total{counter="pgscan_direct"} 11'
              want 'memory_protection_vmstat_total{counter="allocstall_normal"} 4'
              want 'memory_protection_vmstat_total{counter="oom_kill"} 3'
              want 'memory_protection_host_pressure_seconds_total{kind="full"} 0.000007'
              want "memory_protection_oomd_kills_total{monitored=\"$u/runquota.slice\",slice=\"runquota\",uid=\"1003\",reason=\"memory_pressure\"} 2"
              want 'memory_protection_oomd_kills_total{monitored="builds.slice",slice="builds",uid="",reason="swap"} 1'
              want "memory_protection_oomd_kills_total{monitored=\"$u/background.slice\",slice=\"background\",uid=\"1003\",reason=\"memory_pressure\"} 1"
              want 'memory_protection_guard_kills_total{source="runner-memory-guard"} 1'

              # Negative controls.
              ! grep -q 'no-memory' $f || fail "cgroup without memory.current exported"
              ! grep -q 'nothing-here' $f || fail "unmatched glob exported"
              ! grep -q 'field="unrelated"' $f || fail "unlisted memory.stat field exported"
              ! grep -q 'nr_free_pages' $f || fail "unlisted vmstat counter exported"
              [ "$(ls out)" = memory_protection.prom ] || fail "temporary file left in the textfile dir: $(ls out)"
              cp $f $out
            '';
      };
    };
}
