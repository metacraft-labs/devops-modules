top@{ ... }:
{
  # gate: t_gosti_serve_busy_daemon_is_not_restarted
  #
  # docs/gosti-serve.md, "A listener health watchdog (MA12)": the watchdog
  # restarts "only after `healthcheck.failureThreshold` CONSECUTIVE failures
  # ... so a busy daemon is never restarted". The same bullet, and the
  # watchdog script in modules/gosti-serve/default.nix, count a `503` (every
  # handler busy) as a failure. `gosti serve`'s acceptor answers 503 to EVERY
  # connection while its pool is full, the unauthenticated `/v1/info` probe
  # included, so a pool kept full by legitimate long requests for
  # `failureThreshold` probe intervals is restarted, and the restart kills
  # the requests in flight.
  #
  # Real modules, the real gosti binary, real incus and systemd. The one
  # legitimate long request is a remote `run --ephemeral --backend incus ...
  # -- sleep` (a CI job's shape), with `serveThreads = 1` so one request
  # fills the pool.
  #
  # STATUS: the busy case is a strict EXPECTED FAILURE. The script's own
  # `check_fixed` records the property while it does not hold, and the
  # subtest raises "UNEXPECTED PASS" once it does, so this check is green
  # while the defect stands and turns red when it is fixed (then turn the
  # `check_fixed` calls into asserts). Plain asserts are the fixture: the
  # pool really was saturated (the probe got 503) and the watchdog really
  # ran. The control, which must keep passing after the fix: a WEDGED daemon
  # (SIGSTOP) is restarted by the watchdog.
  perSystem =
    {
      pkgs,
      lib,
      self',
      ...
    }:
    let
      flake = top.config.flake;
      system = pkgs.stdenv.hostPlatform.system;
      port = 8873;
      token = "gosti-busy-bearer-3c9d";
      sleepSec = 75;

      releases = import "${pkgs.path}/nixos/release.nix" {
        configuration =
          { lib, ... }:
          {
            documentation.enable = lib.mkForce false;
            documentation.nixos.enable = lib.mkForce false;
            system.installer.channel.enable = lib.mkForce false;
            environment.etc."nix/registry.json".text = lib.mkForce "{}";
          };
      };
      containerMetaDir = releases.incusContainerMeta.${system};
      containerSquashfs = "${releases.incusContainerImage.${system}}/nixos-lxc-image-${system}.squashfs";
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_gosti_serve_busy_daemon_is_not_restarted = pkgs.testers.nixosTest {
          name = "t_gosti_serve_busy_daemon_is_not_restarted";
          nodes.host =
            { ... }:
            {
              imports = [
                flake.modules.nixos.gosti-serve
                flake.modules.nixos.garm-incus-runner-host
              ];
              networking.nftables.enable = true;
              virtualisation.incus.enable = true;
              virtualisation.diskSize = 10240;
              virtualisation.memorySize = 4096;
              virtualisation.cores = 4;
              services.garm-incus-runner-host = {
                enable = true;
                bridgeSubnet = "10.157.161.0/24";
                image.enable = false;
              };
              system.activationScripts.gostiServeToken.text = ''
                mkdir -p /run/gosti-secrets
                printf '%s' '${token}' > /run/gosti-secrets/token
                chmod 0400 /run/gosti-secrets/token
              '';
              services.gosti-serve = {
                enable = true;
                listenAddress = "127.0.0.1";
                inherit port;
                backend = "incus";
                overlayInterface = null;
                authTokenFile = "/run/gosti-secrets/token";
                serveThreads = 1;
                healthcheck = {
                  enable = true;
                  interval = "5s";
                  probeTimeout = 2;
                  failureThreshold = 3;
                  minRestartInterval = "1s";
                };
              };
              environment.systemPackages = [
                self'.packages.gosti
                pkgs.curl
              ];
            };

          testScript = ''
            import time

            defects = []

            def check_fixed(cond, what):
                if not cond:
                    print(f"[DEFECT STILL PRESENT] {what}")
                    defects.append(what)

            def main_pid():
                return host.succeed(
                    "systemctl show -p MainPID --value gosti-serve.service").strip()

            def watchdog_restarts():
                out = host.succeed(
                    "journalctl -q -o cat -u gosti-serve-healthcheck.service "
                    "| grep -c 'watchdog recovery' || true").strip()
                return int(out or "0")

            def probe():
                return host.succeed(
                    "curl -s -o /dev/null -w '%{http_code}' --max-time 2 "
                    "http://127.0.0.1:${toString port}/v1/info || true").strip()

            start_all()
            host.wait_for_unit("incus.service")
            host.wait_for_unit("garm-incus-storage-network.service")
            host.wait_for_unit("gosti-serve.service")
            host.wait_for_file("/run/gosti-serve/port")
            host.succeed(
                "incus image import "
                "${containerMetaDir}/tarball/nixos-image-lxc-*-${system}.tar.xz "
                "${containerSquashfs} --alias gosti-base"
            )
            assert probe() == "401", "the idle daemon answers the probe"

            with subtest("EXPECTED FAILURE: a daemon busy with a legitimate long request is not restarted"):
                pid_before = main_pid()
                restarts_before = watchdog_restarts()
                host.succeed(
                    "systemd-run --unit busy-run --property=Type=exec "
                    "gosti --remote 127.0.0.1:${toString port} --auth-token ${token} "
                    "run --ephemeral --backend incus --baseline gosti-busy-job "
                    "--base-image gosti-base --timeout-sec 300 -- sleep ${toString sleepSec}"
                )
                # Fixture: the one handler is taken, so the probe gets 503.
                saturated = False
                for _ in range(60):
                    if probe() == "503":
                        saturated = True
                        break
                    time.sleep(1)
                assert saturated, "the pool never saturated"
                # Fixture: the container really is running the job.
                host.wait_until_succeeds(
                    "incus list --format csv -c n | grep -q gosti-busy-job", timeout=60)
                # Well over failureThreshold x interval (15 s) of saturation.
                time.sleep(40)
                print("probe during the job:", probe())
                restarts = watchdog_restarts() - restarts_before
                pid_after_window = main_pid()
                host.wait_until_fails("systemctl is-active busy-run.service", timeout=300)
                job = " ".join(
                    host.succeed(f"systemctl show -p {p} --value busy-run.service").strip()
                    for p in ("ExecMainStatus", "Result"))
                print(f"watchdog restarts during the job: {restarts}; "
                      f"MainPID {pid_before} -> {pid_after_window}; busy-run: {job!r}")
                print(host.succeed(
                    "journalctl -q -o cat -u gosti-serve-healthcheck.service | tail -n 12"))
                check_fixed(restarts == 0, "the watchdog restarted a busy daemon")
                check_fixed(pid_after_window == pid_before,
                            "gosti-serve's MainPID changed while it was busy")
                check_fixed(job.split() == ["0", "success"],
                            "the long request in flight did not complete")
                if not defects:
                    raise Exception(
                        "UNEXPECTED PASS: a busy daemon is no longer restarted. Make this "
                        "case must-pass (check_fixed -> assert) and close the record.")
                print(f"[OK] EXPECTED FAILURE: {len(defects)} defect assertion(s) still fail")

            with subtest("control: a wedged daemon is restarted by the watchdog"):
                host.wait_until_succeeds(
                    "curl -s -o /dev/null -w '%{http_code}' --max-time 2 "
                    "http://127.0.0.1:${toString port}/v1/info | grep -q 401", timeout=120)
                restarts_before = watchdog_restarts()
                pid_before = main_pid()
                host.succeed(f"kill -STOP {pid_before}")
                host.wait_until_succeeds(
                    f"test \"$(systemctl show -p MainPID --value gosti-serve.service)\" != {pid_before} "
                    "&& test \"$(systemctl show -p MainPID --value gosti-serve.service)\" != 0",
                    timeout=120)
                assert watchdog_restarts() == restarts_before + 1, "one watchdog restart"
                host.wait_until_succeeds(
                    "curl -s -o /dev/null -w '%{http_code}' --max-time 2 "
                    "http://127.0.0.1:${toString port}/v1/info | grep -q 401", timeout=120)
          '';
        };
      };
    };
}
