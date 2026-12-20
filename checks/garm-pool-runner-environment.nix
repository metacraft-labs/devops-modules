top@{ ... }:
{
  # gate: t_garm_pool_runner_environment
  #
  # `services.garm.pools.<name>.runnerEnvironment` at the module level,
  # hermetically (evaluation, a jq read of the rendered reconcile manifest, and
  # the rendered reconcile's own `pool_apply` run against a stub garm-cli; no
  # VM, no GARM, no provider). The provider half -- what garm-provider-vmharness
  # does with the `runner_environment` extra spec in the guest -- is the Go
  # suite's (internal/provider/runner_environment_test.go, run by
  # t_garm_provider_vmharness_windows_toolchain).
  #
  # ASSERTIONS:
  #  (1) A pool without runnerEnvironment renders `extraSpecs = "{}"`, as every
  #      pool did before the option existed, so the reconcile's `pool add/update`
  #      argv is unchanged for it.
  #  (2) A pool with runnerEnvironment renders exactly
  #      {"runner_environment": {...}} and nothing else.
  #  (3) A malformed name, a value with a newline and an empty value each fail
  #      a module assertion naming the pool and the variable; a well-formed
  #      declaration fails none (the positive control for (3)-(5)).
  #  (4) Routes: a runner environment is accepted on a Linux pool whose
  #      provider is `incus` or `remote` -> `incus`, and refused, naming the
  #      pool, on `remote` -> `libvirt`, local `libvirt`, `aws`,
  #      `qemu-windows-arm`, and on a Windows pool of an `incus` provider.
  #  (5) Runner groups: a scale set, a capability pool or a burst pool that
  #      shares a runner group with a pool exporting a runner environment
  #      fails an assertion naming it; the same entries in another group fail
  #      none. Names compare trimmed and case-insensitively, and "" and
  #      "Default" (any case) are one default group, so " lane " meets "lane"
  #      and "Default" meets "".
  #  (6) The reconcile's `pool_apply` passes the extra specs to `garm-cli pool
  #      add` and `pool update` as ONE argv word, byte-equal to the rendered
  #      JSON, even when a value carries spaces and glob characters. Control:
  #      the same function with that expansion unquoted is caught.
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      flake = top.config.flake;

      providers = {
        host = {
          backend = "incus";
          incusIPv4CIDR = "10.0.100.0/24";
          incusIPv4Gateway = "10.0.100.1";
          images.golden.sourceImage = "runner-linux";
        };
        remote-incus = {
          backend = "remote";
          remote = {
            endpoint = "192.0.2.10:8873";
            targetBackend = "incus";
            authTokenFile = "/run/agenix/vm-harness-serve/example-token";
          };
        };
        remote-libvirt = {
          backend = "remote";
          remote = {
            endpoint = "192.0.2.10:8873";
            targetBackend = "libvirt";
            authTokenFile = "/run/agenix/vm-harness-serve/example-token";
          };
        };
        local-libvirt = {
          backend = "libvirt";
          poolDir = "/var/lib/garm/pool-example";
          images.golden.sourceImage = "/nonexistent/golden.qcow2";
        };
        win-arm = {
          backend = "qemu-windows-arm";
          vmHarnessPath = "/nonexistent/vm-harness";
          stateDir = "/var/lib/garm-provider-vmharness";
          images.golden.sourceImage = "/nonexistent/golden";
        };
        cloud = {
          backend = "aws";
          aws = {
            region = "eu-central-1";
            subnetId = "subnet-0123456789abcdef0";
            credentialType = "role";
          };
          guestMetadataURL = "https://garm.example.com/api/v1/metadata";
          guestCallbackURL = "https://garm.example.com/api/v1/callbacks";
        };
      };
      pool = {
        provider = "host";
        org = "example-org";
        credentials = "example-app";
        image = "golden";
        osType = "linux";
        maxRunners = 1;
      };
      marker = {
        EXAMPLE_POOL_MARKER = "1";
      };
      # `extra` is merged over the base services.garm (pools: one generic and
      # one marked pool in runner group "lane").
      evalWith =
        extra:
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
            services.garm = lib.recursiveUpdate {
              enable = true;
              mode = "pools";
              reconcile.enable = true;
              github.example-app = {
                appId = 111;
                installationId = 222;
                appKeyFile = "/run/agenix/garm/example-app-key";
              };
              inherit providers;
              pools = {
                generic = pool;
                marked = pool // {
                  runnerGroup = "lane";
                  runnerEnvironment = marker;
                };
              };
            } extra;
          }
        )).config;
      # The failing assertions this option owns.
      envFailures =
        extra:
        map (a: a.message) (
          lib.filter (
            a:
            !a.assertion
            && (
              lib.hasInfix ".runnerEnvironment" a.message || lib.hasInfix "export a runner environment" a.message
            )
          ) (evalWith extra).assertions
        );
      markedWith = attrs: { pools.marked = attrs; };

      bad = {
        lowercase-name = markedWith { runnerEnvironment.example_marker = "1"; };
        newline-value = markedWith { runnerEnvironment.EXAMPLE_POOL_MARKER = "1\nOTHER=1"; };
        empty-value = markedWith { runnerEnvironment.EXAMPLE_POOL_MARKER = ""; };
      };
      routes = {
        accept = {
          incus = markedWith { provider = "host"; };
          remote-incus = markedWith { provider = "remote-incus"; };
        };
        refuse = {
          remote-libvirt = markedWith { provider = "remote-libvirt"; };
          local-libvirt = markedWith { provider = "local-libvirt"; };
          aws = markedWith { provider = "cloud"; };
          qemu-windows-arm = markedWith { provider = "win-arm"; };
          windows-on-incus = markedWith { osType = "windows"; };
        };
      };
      scaleSet = group: {
        scaleSets.lane-ss = {
          provider = "host";
          org = "example-org";
          credentials = "example-app";
          image = "golden";
          osType = "linux";
          runnerGroup = group;
        };
      };
      capabilityPool = group: {
        capabilityPools.lane-cap = {
          org = "example-org";
          credentials = "example-app";
          image = "golden";
          osType = "linux";
          providers = [ "host" ];
          runnerGroup = group;
        };
      };
      burstPool = {
        burstPools.burst = {
          poolName = "burst";
          provider = "cloud";
          org = "example-org";
          credentials = "example-app";
          image = "ubuntu";
          flavor = "t3.large";
          osType = "linux";
          labels = [ "burst" ];
        };
      };
      groups = {
        refuse = {
          scale-set = scaleSet "lane";
          scale-set-case = scaleSet "LANE";
          capability-pool = capabilityPool "lane";
          burst-pool-default-group = burstPool // markedWith { runnerGroup = ""; };
          default-vs-empty = scaleSet "Default" // markedWith { runnerGroup = ""; };
          default-case-padded = scaleSet " DEFAULT " // markedWith { runnerGroup = ""; };
          empty-vs-default = scaleSet "" // markedWith { runnerGroup = "default"; };
          padded = scaleSet " lane ";
        };
        accept = {
          scale-set-other-group = scaleSet "shared";
          capability-pool-other-group = capabilityPool "shared";
          burst-pool-other-group = burstPool;
        };
      };

      reconcileUnit = (evalWith { }).systemd.units."garm-reconcile.service".unit;
      results = builtins.toJSON {
        good = envFailures { };
        bad = lib.mapAttrs (_: envFailures) bad;
        routes = lib.mapAttrs (_: lib.mapAttrs (_: envFailures)) routes;
        groups = lib.mapAttrs (_: lib.mapAttrs (_: envFailures)) groups;
      };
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
                pkgs.gnused
                pkgs.bash
              ];
              inherit reconcileUnit results;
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
              r() { echo "$results" | jq -c "$@"; }
              [ "$(r '.good | length')" = 0 ] || fail "well-formed runnerEnvironment failed: $(r .good)"
              for c in lowercase-name newline-value empty-value; do
                [ "$(r --arg c "$c" '.bad[$c] | length')" = 1 ] || fail "$c: want exactly 1 failure: $(r .bad)"
                r -e --arg c "$c" '.bad[$c][0] | test("services.garm.pools.marked.runnerEnvironment.")' >/dev/null \
                  || fail "$c: assertion does not name the pool and variable: $(r .bad)"
              done

              # (4) routes.
              for c in $(r -r '.routes.accept | keys[]'); do
                [ "$(r --arg c "$c" '.routes.accept[$c] | length')" = 0 ] \
                  || fail "route $c refused: $(r --arg c "$c" '.routes.accept[$c]')"
              done
              for c in $(r -r '.routes.refuse | keys[]'); do
                [ "$(r --arg c "$c" '.routes.refuse[$c] | length')" = 1 ] \
                  || fail "route $c: want exactly 1 failure: $(r --arg c "$c" '.routes.refuse[$c]')"
                r -e --arg c "$c" '.routes.refuse[$c][0] | test("^services.garm.pools.marked.runnerEnvironment: .*does not deliver")' >/dev/null \
                  || fail "route $c: assertion does not name the pool: $(r --arg c "$c" '.routes.refuse[$c]')"
              done
              [ "$(r '.routes.refuse | length')" = 5 ] || fail "route controls missing: $(r '.routes.refuse | keys')"

              # (5) runner groups.
              for c in $(r -r '.groups.accept | keys[]'); do
                [ "$(r --arg c "$c" '.groups.accept[$c] | length')" = 0 ] \
                  || fail "group $c refused: $(r --arg c "$c" '.groups.accept[$c]')"
              done
              want_name='{"scale-set":"scaleSets.lane-ss","scale-set-case":"scaleSets.lane-ss","capability-pool":"capabilityPools.lane-cap","burst-pool-default-group":"burstPools.burst","default-vs-empty":"scaleSets.lane-ss","default-case-padded":"scaleSets.lane-ss","empty-vs-default":"scaleSets.lane-ss","padded":"scaleSets.lane-ss"}'
              for c in $(r -r '.groups.refuse | keys[]'); do
                name=$(echo "$want_name" | jq -r --arg c "$c" '.[$c]')
                [ "$(r --arg c "$c" '.groups.refuse[$c] | length')" = 1 ] \
                  || fail "group $c: want exactly 1 failure: $(r --arg c "$c" '.groups.refuse[$c]')"
                r -e --arg c "$c" --arg n "services.garm.$name: " '.groups.refuse[$c][0] | startswith($n) and test("marked")' >/dev/null \
                  || fail "group $c: assertion does not name $name and the pool: $(r --arg c "$c" '.groups.refuse[$c]')"
              done
              [ "$(r '.groups.refuse | length')" = 8 ] || fail "group controls missing: $(r '.groups.refuse | keys')"

              # (6) pool_apply hands the extra specs over as one argv word.
              awk '
                !on && /^ *pool_apply\(\) \{$/ { on = 1; match($0, /^ */); ind = substr($0, 1, RLENGTH) }
                on { print }
                on && $0 == ind "}" { exit }
              ' "$script" > pool_apply.sh
              grep -q -- '--extra-specs' pool_apply.sh || fail "pool_apply not extracted from $script"

              specs='{"runner_environment":{"EXAMPLE_POOL_MARKER":"a  b * [x]"}}'
              run_apply() {
                local fn="$1" dir="$2"
                mkdir -p "$dir"
                (
                  cd "$dir"
                  touch a.json b.json
                  echo '{}' > pool_state.json
                  : > applied
                  log() { :; }
                  pool_failed() { echo "pool_failed: $*" >&2; return 1; }
                  gcli() { return 0; }
                  garm-cli() { printf '%s\0' "$@" > "argv.$1.$(ls argv.* 2>/dev/null | wc -l)"; echo '{"id":"p1"}'; }
                  pool_state=pool_state.json applied_pools=applied
                  # shellcheck disable=SC1090
                  . "$fn"
                  pool_apply lane oid prov tags img flv linux amd64 0 1 0 20 true lane "$specs"
                  pool_apply lane oid prov tags img flv linux amd64 0 1 0 20 true lane "$specs"
                )
              }
              words() { tr '\0' '\n' < "$1" | grep -c '^--extra-specs=' || true; }
              word() { tr '\0' '\n' < "$1" | sed -n 's/^--extra-specs=//p'; }

              run_apply "$PWD/pool_apply.sh" quoted
              n=$(ls quoted/argv.* | wc -l)
              [ "$n" = 2 ] || fail "pool_apply ran garm-cli $n time(s), want 2 (add, then update)"
              for f in quoted/argv.*; do
                [ "$(words "$f")" = 1 ] || fail "$f: $(words "$f") --extra-specs word(s), want 1"
                [ "$(word "$f")" = "$specs" ] || fail "$f: --extra-specs='$(word "$f")', want '$specs'"
              done
              tr '\0' '\n' < "$(ls quoted/argv.* | head -1)" | grep -qx add || fail "first garm-cli call is not pool add"

              # Control: the same function with the expansion unquoted.
              sed 's/"\''${extras_args\[@\]}"/''${extras_args[@]}/g' pool_apply.sh > pool_apply_unquoted.sh
              cmp -s pool_apply.sh pool_apply_unquoted.sh && fail "control: could not unquote the extra-specs expansion"
              run_apply "$PWD/pool_apply_unquoted.sh" unquoted 2>/dev/null || true
              split_ok=1
              for f in unquoted/argv.*; do
                [ "$(word "$f")" = "$specs" ] || split_ok=0
              done
              [ "$split_ok" = 0 ] || fail "control: the unquoted expansion was not caught"

              echo "t_garm_pool_runner_environment: OK"
              touch "$out"
            '';
      };
    };
}
