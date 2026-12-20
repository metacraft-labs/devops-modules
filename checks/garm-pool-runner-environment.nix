top@{ ... }:
{
  # gate: t_garm_pool_runner_environment
  #
  # `services.garm.pools.<name>.runnerEnvironment` at the module level,
  # hermetically (evaluation and a jq read of the rendered reconcile manifest;
  # no VM, no GARM, no provider). The provider half -- what garm-provider-vmharness
  # does with the `runner_environment` extra spec in the guest -- is the Go
  # suite's (internal/provider/runner_environment_test.go, run by
  # t_garm_provider_gosti_windows_toolchain).
  #
  # ASSERTIONS:
  #  (1) A pool without runnerEnvironment renders `extraSpecs = "{}"`, as every
  #      pool did before the option existed, so the reconcile's `pool add/update`
  #      argv is unchanged for it.
  #  (2) A pool with runnerEnvironment renders exactly
  #      {"runner_environment": {...}} and nothing else.
  #  (3) A malformed name, a value with a newline and an empty value each fail
  #      a module assertion naming the pool and the variable; a well-formed
  #      declaration fails none (the positive control for (3)).
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      flake = top.config.flake;

      provider = {
        backend = "qemu-windows-arm";
        vmHarnessPath = "/nonexistent/vm-harness";
        stateDir = "/var/lib/garm-provider-vmharness";
        images.golden.sourceImage = "/nonexistent/golden";
      };
      pool = {
        provider = "host";
        org = "example-org";
        credentials = "example-app";
        image = "golden";
        osType = "linux";
        maxRunners = 1;
      };
      garmCfg = env: {
        enable = true;
        mode = "pools";
        reconcile.enable = true;
        github.example-app = {
          appId = 111;
          installationId = 222;
          appKeyFile = "/run/agenix/garm/example-app-key";
        };
        providers.host = provider;
        pools = {
          generic = pool;
          marked = pool // {
            runnerEnvironment = env;
          };
        };
      };
      evalWith =
        env:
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
            services.garm = garmCfg env;
          }
        )).config;
      envFailures =
        env:
        map (a: a.message) (
          lib.filter (a: !a.assertion && lib.hasInfix ".runnerEnvironment." a.message)
            (evalWith env).assertions
        );

      marker = {
        EXAMPLE_POOL_MARKER = "1";
      };
      reconcileUnit = (evalWith marker).systemd.units."garm-reconcile.service".unit;
      bad = {
        lowercase-name = {
          example_marker = "1";
        };
        newline-value = {
          EXAMPLE_POOL_MARKER = "1\nOTHER=1";
        };
        empty-value = {
          EXAMPLE_POOL_MARKER = "";
        };
      };
      badFailures = lib.mapAttrs (_: envFailures) bad;
      goodFailures = envFailures marker;
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_garm_pool_runner_environment =
          pkgs.runCommand "t_garm_pool_runner_environment"
            {
              nativeBuildInputs = [
                pkgs.jq
                pkgs.coreutils
                pkgs.gawk
              ];
              inherit reconcileUnit;
              badFailures = builtins.toJSON badFailures;
              goodFailures = builtins.toJSON goodFailures;
            }
            ''
              set -euo pipefail
              fail() { echo "[t_garm_pool_runner_environment][FAIL] $1" >&2; exit 1; }

              exec_start=$(grep '^ExecStart=' "$reconcileUnit/garm-reconcile.service" | head -1 | cut -d= -f2-)
              script=$(echo "$exec_start" | awk '{print $1}')
              [ -f "$script" ] || fail "reconcile ExecStart script not found at $script"
              manifest=$(grep -ohE '/nix/store/[a-z0-9]+-garm-reconcile-manifest\.json' "$script" | head -1)
              [ -f "$manifest" ] || fail "reconcile manifest not found (from $script)"

              # (1) the generic pool: no extra specs, as before.
              got=$(jq -r '.pools[] | select(.name | test("generic")) | .extraSpecs' "$manifest")
              [ "$got" = "{}" ] || fail "generic pool extraSpecs = '$got', want '{}'"

              # (2) the marked pool: exactly the runner environment.
              got=$(jq -r '.pools[] | select(.name | test("marked")) | .extraSpecs' "$manifest")
              echo "$got" | jq -e '. == {"runner_environment": {"EXAMPLE_POOL_MARKER": "1"}}' >/dev/null \
                || fail "marked pool extraSpecs = '$got', want exactly the runner environment"

              # (3) malformed declarations fail an assertion; the good one none.
              [ "$(echo "$goodFailures" | jq 'length')" = 0 ] || fail "well-formed runnerEnvironment failed: $goodFailures"
              for c in lowercase-name newline-value empty-value; do
                n=$(echo "$badFailures" | jq --arg c "$c" '.[$c] | length')
                [ "$n" = 1 ] || fail "$c: $n runnerEnvironment assertion(s) failed, want 1: $badFailures"
                echo "$badFailures" | jq -e --arg c "$c" '.[$c][0] | test("services.garm.pools.marked.runnerEnvironment.")' >/dev/null \
                  || fail "$c: assertion does not name the pool and variable: $badFailures"
              done

              echo "t_garm_pool_runner_environment: OK"
              touch "$out"
            '';
      };
    };
}
