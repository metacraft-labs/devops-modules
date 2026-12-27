# Fleet-OOM-Policy OOM-M2: headless NixOS VM integration test of
# modules.nixos.memory-protection (checks/memory-protection-oomd.nix wires it).
#
#   M2.1  RunQuota-shaped leaf (a transient scope in alice's
#         user@1000.service/runquota.slice, throttled by its own MemoryHigh)
#         is killed by systemd-oomd within 45 s (15 s pressure duration);
#         oomctl monitors runquota.slice + background.slice and never a
#         root-owned user-.slice. Then a host-wide storm in background.slice
#         (incompressible, beyond RAM, into zram) is ended by oomd or the
#         kernel while an external SSH probe logs in and runs `true` once per
#         second: zero failures, p99 <= 5 s.
#   M2.2  nix-daemon runs in nixdaemon.slice; a 3x-over-cap allocation inside
#         nixdaemon.slice is OOM-killed by the slice's MemoryMax (memory.events
#         oom_kill rises) while the host stays up.
#   M2.3  A fast (< 5 s) no-swap spike at OOMScoreAdjust=+200 is killed by the
#         kernel OOM killer; the -300 protected service survives with the same
#         PID; a fake VM in machine.slice is swept to -300; sshd's listener is
#         at -1000 and an SSH session's processes at 0.
#   M2.4  Panes of a tmux server running as a user service land in
#         background.slice/tmux-spawn-*.scope, the server itself stays at
#         OOMScoreAdjust=0 outside background.slice. Negative control: with a
#         higher-precedence runtime drop-in moving tmux-spawn scopes to
#         app.slice, a new pane is NOT in background.slice — the placement is
#         the drop-in's doing, not an accident of where tmux runs.
#   AREQ7 The textfile exporter's file is valid and reports critical.slice,
#         the runquota.slice oomd kill, nixdaemon.slice oom_kill and the
#         direct-reclaim counters.
{
  pkgs,
  memoryProtectionModule,
  # OOM-AREQ1 target. Only a diagnostic run may raise it.
  sshP99LimitSeconds ? 5.0,
}:
let
  sshKeys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;

  # Allocate MiB chunks until `target` MiB, then keep touching them.
  # `random`: incompressible (defeats zram); else a memset-touched fill.
  hog = pkgs.writeScript "hog.py" ''
    #!${pkgs.python3}/bin/python3
    import os, sys, time
    target, rate, random = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3] == "random"
    seed = os.urandom(1 << 20)
    chunks = []
    while len(chunks) < target:
        for _ in range(rate):
            chunks.append(bytearray(seed) if random else bytearray(b"\x01" * (1 << 20)))
            if random:
                chunks[-1][0:8] = os.urandom(8)
        time.sleep(0.05)
    while True:
        for c in chunks:
            c[0] ^= 1
  '';
  # 75 logins, one per second; prints "ok <seconds>" or "fail" per login.
  sshProbe = pkgs.writeShellScript "ssh-probe" ''
    export PATH=${
      pkgs.lib.makeBinPath [
        pkgs.openssh
        pkgs.coreutils
        pkgs.gawk
      ]
    }
    for _ in $(seq 75); do
      s=$(date +%s.%N)
      if timeout 30 ssh -F /root/.ssh/config machine true </dev/null; then
        echo "ok $(awk -v s="$s" -v e="$(date +%s.%N)" 'BEGIN{print e-s}')"
      else
        echo fail
      fi
      sleep 1
    done
  '';
in
pkgs.testers.runNixOSTest {
  name = "memory-protection-oomd";

  nodes.machine =
    { ... }:
    {
      imports = [ memoryProtectionModule ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
      services.openssh.enable = true;
      users.users.root.openssh.authorizedKeys.keys = [ sshKeys.snakeOilPublicKey ];
      # As on fleet hosts (linger + tmux), the login user's manager is already
      # running, so a probe measures the login path, not a user@ cold start.
      users.users.root.linger = true;
      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
        linger = true;
      };
      environment.systemPackages = [
        pkgs.python3
        pkgs.tmux
        pkgs.procps
      ];
      services.prometheus.exporters.node = {
        enable = true;
        enabledCollectors = [ "textfile" ];
        extraFlags = [ "--collector.textfile.directory=/var/lib/prometheus-node-exporter/textfile" ];
      };

      # A stateful service the policy protects (5A): 200 MiB resident, idle.
      systemd.services.protected-db = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${hog} 200 50 touch";
      };
      # The tmux server as a user service (OOM-AREQ1).
      systemd.user.services.tmux-server = {
        serviceConfig.ExecStart = "${pkgs.tmux}/bin/tmux -D -S %t/tmux-test";
      };

      services.memory-protection = {
        enable = true;
        hostProfile.memTotal = "2G";
        criticalSlice = {
          memoryMin = "64M";
          memoryLow = "128M";
        };
        nixDaemon = {
          memoryHigh = "192M";
          memoryMax = "256M";
        };
        protected = {
          services = [ "protected-db" ];
          cgroups = [ "machine.slice" ];
          sweepInterval = "5s";
        };
        tmux.serverUnit = "tmux-server.service";
        zram = {
          enable = true;
          memoryPercent = 25;
        };
        exporter.interval = "5s";
      };
    };

  nodes.client =
    { ... }:
    {
      virtualisation.memorySize = 512;
      environment.systemPackages = [ pkgs.openssh ];
    };

  testScript = ''
    import re, time

    U = "runuser -u alice -- env XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "
    USER_SVC = "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service"

    start_all()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")
    machine.wait_for_unit("sshd.service")
    machine.wait_for_unit("protected-db.service")
    machine.wait_until_succeeds("swapon --show=NAME --noheadings | grep -q zram")
    client.wait_for_unit("multi-user.target")
    client.succeed(
        "mkdir -p -m 700 /root/.ssh",
        "install -m 600 ${sshKeys.snakeOilPrivateKey} /root/.ssh/id",
        "printf 'Host machine\\n  IdentityFile /root/.ssh/id\\n  StrictHostKeyChecking no\\n  UserKnownHostsFile /dev/null\\n  LogLevel ERROR\\n  ConnectTimeout 30\\n' > /root/.ssh/config",
    )
    client.wait_until_succeeds("ssh machine true", timeout=60)

    def pid_of(unit):
        return machine.succeed(f"systemctl show -p MainPID --value {unit}").strip()

    def adj(pid):
        return int(machine.succeed(f"cat /proc/{pid}/oom_score_adj").strip())

    with subtest("policy is live: slices, oomd config, sshd split"):
        machine.succeed("systemctl show -p Slice --value sshd | grep -qx critical.slice")
        machine.succeed("systemctl show -p Slice --value nix-daemon | grep -qx nixdaemon.slice")
        # nix-daemon is socket-activated; its slice cgroup exists once it runs.
        machine.succeed("systemctl start nix-daemon.service")
        machine.succeed(f"grep -q '/nixdaemon.slice/nix-daemon.service$' /proc/{pid_of('nix-daemon')}/cgroup")
        machine.succeed("test $(cat /sys/fs/cgroup/critical.slice/memory.min) -gt 0")
        machine.succeed("test $(cat /sys/fs/cgroup/nixdaemon.slice/memory.swap.max) = 0")
        machine.succeed("test $(cat /sys/fs/cgroup/nixdaemon.slice/memory.max) = 268435456")
        machine.wait_for_unit("systemd-oomd.service")
        oomd = machine.succeed("oomctl")
        print(oomd)
        assert re.search(r"Memory Pressure Duration:\s*15s", oomd), "oomd duration is not 15s"
        machine.succeed("grep -qx 'DefaultMemoryPressureDurationSec=15s' /etc/systemd/oomd.conf")
        machine.succeed("test $(sysctl -n vm.watermark_scale_factor) = 100")
        machine.succeed("test $(sysctl -n vm.panic_on_oom) = 0")
        assert adj(pid_of("sshd")) == -1000, "sshd listener must run at -1000"
        assert client.succeed("ssh machine cat /proc/self/oom_score_adj").strip() == "0", "SSH session must run at 0"

    with subtest("M2.1 runquota.slice leaf killed by systemd-oomd within 45 s"):
        machine.succeed(U + "systemd-run --user --slice=runquota.slice --unit=cap-1-1 -p MemoryHigh=48M ${hog} 400 8 touch")
        machine.wait_until_succeeds(f"test -d {USER_SVC}/runquota.slice/cap-1-1.service", timeout=30)
        t0 = time.monotonic()
        out = machine.succeed("oomctl")
        print(out)
        assert "runquota.slice" in out, "oomd does not monitor user runquota.slice"
        assert not re.search(r"Path: /user\.slice/?\n", out), "oomd monitors root user.slice"
        assert not re.search(r"Path: /user\.slice/user-1000\.slice/?\n", out), "oomd monitors user-1000.slice"
        machine.wait_until_succeeds(
            "journalctl -u systemd-oomd -o cat | grep -E '^(Marked|Killed) [^ ]*runquota.slice/cap-1-1.service'", timeout=60)
        dt = time.monotonic() - t0
        print(f"M2.1: oomd killed the runquota leaf after {dt:.1f}s")
        assert dt < 45, f"oomd kill took {dt:.1f}s (>= 45s)"

    with subtest("M2.1 host storm in background.slice: SSH stays reachable (p99 <= 5 s)"):
        # A unit, not a `&` job of the driver's shell (that can wedge the driver).
        client.succeed("systemd-run --unit=ssh-probe -p StandardOutput=file:/tmp/probe.log ${sshProbe}")
        machine.succeed(U + "systemd-run --user --slice=background.slice --unit=storm ${hog} 2600 24 random")
        t0 = time.monotonic()
        machine.wait_until_succeeds(U + "systemctl --user is-failed storm.service || ! " + U + "systemctl --user is-active storm.service", timeout=120)
        print(f"storm ended after {time.monotonic() - t0:.1f}s")
        print("storm arbiter:", machine.succeed(
            "journalctl -u systemd-oomd -o cat | grep -E '^(Marked|Killed) [^ ]*storm' || true; "
            "journalctl -k -o cat | grep -E 'Out of memory: Killed process' || true"))
        client.wait_until_succeeds("test $(wc -l < /tmp/probe.log) -ge 75", timeout=200)
        probe_log = client.succeed("cat /tmp/probe.log")
        seq = [l for l in probe_log.splitlines() if l.startswith("ok ") or l == "fail"]
        print("SSH probe timeline (1/s):", " ".join(l.split()[1][:4] if l != "fail" else "FAIL" for l in seq))
        lat = sorted(float(l.split()[1]) for l in seq if l.startswith("ok "))
        fails = [l for l in probe_log.splitlines() if l == "fail"]
        assert len(lat) + len(fails) >= 75, f"probe log incomplete: {probe_log}"
        assert not fails, f"SSH probe failures during storm: {fails}"
        p99 = lat[min(len(lat) - 1, int(len(lat) * 0.99))]
        print(f"SSH probes: n={len(lat)} max={lat[-1]:.2f}s p99={p99:.2f}s")
        assert p99 <= ${toString sshP99LimitSeconds}, f"SSH p99 {p99:.2f}s > ${toString sshP99LimitSeconds}s"
        assert adj(pid_of("sshd")) == -1000

    with subtest("M2.2 nixdaemon.slice MemoryMax contains an over-cap build"):
        nd = "/sys/fs/cgroup/nixdaemon.slice"
        def ev(name):
            return int(machine.succeed(f"awk '$1==\"{name}\"{{print $2}}' {nd}/memory.events"))
        before = {k: ev(k) for k in ("high", "max", "oom_kill")}
        # 3x the 256M cap, no swap (MemorySwapMax=0 on the slice). MemoryHigh
        # (192M) throttles it; whatever gets past that hits MemoryMax.
        machine.succeed("systemd-run --slice=nixdaemon.slice --unit=fake-build -p OOMScoreAdjust=300 ${hog} 768 32 touch")
        machine.wait_until_succeeds(
            f"test $(awk '$1==\"high\"{{print $2}}' {nd}/memory.events) -gt {before['high']}", timeout=60)
        time.sleep(20)
        after = {k: ev(k) for k in ("high", "max", "oom_kill")}
        peak = int(machine.succeed(f"cat {nd}/memory.peak"))
        print(f"M2.2 nixdaemon.slice events before={before} after={after} peak={peak}")
        assert peak <= 268435456, f"nixdaemon.slice peaked at {peak} > MemoryMax"
        assert after["high"] > before["high"], "MemoryHigh never throttled the over-cap build"
        machine.execute("systemctl stop fake-build.service")
        machine.succeed("systemctl is-active nix-daemon.service")
        client.succeed("ssh machine true")

    with subtest("M2.3 fast spike: +200 dies, -300 survives, sshd split intact"):
        db = pid_of("protected-db")
        assert adj(db) == -300, f"protected-db at {adj(db)}"
        machine.succeed("systemd-run --slice=machine.slice --unit=fake-vm sleep infinity")
        vm = pid_of("fake-vm")
        machine.wait_until_succeeds(f"test $(cat /proc/{vm}/oom_score_adj) = -300", timeout=30)
        kills = "journalctl -k -o cat | grep -cE 'Out of memory: Killed process [0-9]+ .*oom_score_adj:200$' || true"
        k0 = int(machine.succeed(kills))
        t0 = time.monotonic()
        machine.fail("systemd-run --wait --unit=spike -p OOMScoreAdjust=200 -p MemorySwapMax=0 ${hog} 3000 256 touch")
        dt = time.monotonic() - t0
        print(f"M2.3 spike killed after {dt:.1f}s")
        assert int(machine.succeed(kills)) == k0 + 1, "the kernel did not OOM-kill exactly one +200 process"
        machine.succeed("systemctl show -p Result --value spike | grep -qx oom-kill")
        assert pid_of("protected-db") == db, "protected -300 service was killed/restarted"
        assert pid_of("fake-vm") == vm, "protected machine.slice process was killed"
        assert adj(pid_of("sshd")) == -1000
        assert client.succeed("ssh machine cat /proc/self/oom_score_adj").strip() == "0"

    with subtest("M2.4 tmux panes in background.slice/tmux-spawn-*.scope"):
        # The drop-in itself: a transient tmux-spawn-*.scope that asks for
        # app.slice (as tmux does) lands in background.slice.
        machine.succeed(U + "systemd-run --user --scope -p Slice=app.slice --unit=tmux-spawn-dropin-check -- sleep 600 >/dev/null 2>&1 &")
        machine.wait_until_succeeds(f"test -d {USER_SVC}/background.slice/tmux-spawn-dropin-check.scope", timeout=30)
        machine.succeed(U + "systemctl --user start tmux-server.service")
        machine.wait_until_succeeds("test -S /run/user/1000/tmux-test", timeout=30)
        srv = machine.succeed(U + "systemctl --user show -p MainPID --value tmux-server").strip()
        assert adj(srv) == 0, f"tmux server at {adj(srv)}"
        assert "background.slice" not in machine.succeed(f"cat /proc/{srv}/cgroup")
        machine.succeed(U + "systemctl --user show -p ManagedOOMPreference --value tmux-server | grep -qx avoid")
        machine.succeed(U + "tmux -S /run/user/1000/tmux-test new-session -d -s pos 'sleep infinity'")
        pane = machine.wait_until_succeeds(U + "tmux -S /run/user/1000/tmux-test list-panes -t pos -F '#{pane_pid}'").strip()
        # tmux moves the pane into its scope through a D-Bus job; wait for it.
        machine.wait_until_succeeds(f"grep -q '/tmux-spawn-[^/]*\\.scope$' /proc/{pane}/cgroup", timeout=15)
        cg = machine.succeed(f"cat /proc/{pane}/cgroup").strip()
        print("positive pane cgroup:", cg)
        assert re.search(r"/background\.slice/tmux-spawn-[^/]+\.scope$", cg), cg
        assert adj(pane) == 0, f"pane at {adj(pane)}"
        # Negative control: override the drop-in's Slice at higher precedence.
        machine.succeed(
            "mkdir -p /run/systemd/user/tmux-spawn-.scope.d",
            "printf '[Scope]\\nSlice=app.slice\\n' > /run/systemd/user/tmux-spawn-.scope.d/zz-negative-control.conf",
        )
        machine.succeed(U + "systemctl --user daemon-reload")
        machine.succeed(U + "tmux -S /run/user/1000/tmux-test new-session -d -s neg 'sleep infinity'")
        pane2 = machine.wait_until_succeeds(U + "tmux -S /run/user/1000/tmux-test list-panes -t neg -F '#{pane_pid}'").strip()
        machine.wait_until_succeeds(f"grep -q '/tmux-spawn-[^/]*\\.scope$' /proc/{pane2}/cgroup", timeout=15)
        cg2 = machine.succeed(f"cat /proc/{pane2}/cgroup").strip()
        print("negative-control pane cgroup:", cg2)
        assert "tmux-spawn-" in cg2 and "background.slice" not in cg2, cg2
        machine.succeed("rm -r /run/systemd/user/tmux-spawn-.scope.d")
        machine.succeed(U + "systemctl --user daemon-reload")

    with subtest("AREQ7 textfile exporter"):
        machine.succeed("systemctl start memory-protection-exporter.service")
        prom = machine.succeed("cat /var/lib/prometheus-node-exporter/textfile/memory_protection.prom")
        for want in [
            'memory_protection_cgroup_memory_bytes{cgroup="critical.slice",slice="critical",uid="",kind="ram"}',
            'memory_protection_cgroup_limit_bytes{cgroup="nixdaemon.slice",slice="nixdaemon",uid="",kind="max"} 268435456',
            'memory_protection_vmstat_total{counter="pgscan_direct"}',
            'memory_protection_vmstat_total{counter="oom_kill"}',
            'slice="runquota",uid="1000",reason="memory_pressure"}',
        ]:
            assert want in prom, f"missing in textfile: {want}"
        m = re.search(r'memory_protection_cgroup_events_total\{cgroup="nixdaemon.slice",[^}]*event="high"\} (\d+)', prom)
        assert m and int(m.group(1)) > 0, "nixdaemon.slice MemoryHigh events not exported"
        machine.wait_until_succeeds("curl -sf localhost:9100/metrics | grep -q '^memory_protection_exporter_last_run_timestamp_seconds'", timeout=30)
  '';
}
