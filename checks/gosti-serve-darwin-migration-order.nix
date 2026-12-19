top@{ ... }:
{
  # gate: gosti-serve-darwin-migration-order
  #
  # The darwin serve module's `stateMigrations` move state directories from an
  # old path to a new one. nix-darwin's `activate` runs `preActivation`, then
  # `system.checks`, then the rest (modules/system/activation-scripts.nix). A
  # generation whose checks refuse is rolled back to the previous generation,
  # which still expects its state at the OLD path. The deploy agent rolls back
  # such a generation on purpose (docs/deployment/pull-agent.md, "Full Disk
  # Access Refusals"), so code in `preActivation` must be safe to run for a
  # generation that is then rolled back. A move there is not: it leaves the
  # restored previous generation without its state. The move must run after
  # the checks, so a refused generation never moves anything.
  #
  # The check runs the module's REAL rendered snippets, in nix-darwin's order,
  # against fixture directories:
  #   A. preActivation, then the checks refuse (nothing after them runs):
  #      the state is still at the old path, the new path holds none of it.
  #   B. extraActivation (a generation whose checks pass): the state moved,
  #      including onto the empty new directory preActivation created.
  #   C. extraActivation again: idempotent, nothing changes.
  #   D. both paths hold data: the move refuses, exit non-zero, and nothing is
  #      moved or clobbered.
  #
  # Mock policy: preActivation also creates root-owned directories
  # (`install -o root -g wheel`), which an unprivileged build sandbox cannot.
  # That one tool is replaced by a shim that drops the owner and group, so the
  # directories are created as the build user. The move, the checks order and
  # the guards are the production text, run unchanged.
  perSystem =
    {
      pkgs,
      lib,
      ...
    }:
    let
      fixtureRoot = "/tmp/gosti-serve-migration-order-fixture";
      oldState = "${fixtureRoot}/old-state";
      newState = "${fixtureRoot}/new-state";
      darwinCfg =
        (top.inputs.nix-darwin.lib.darwinSystem {
          inherit (pkgs.stdenv.hostPlatform) system;
          modules = [
            top.config.flake.modules.darwin.gosti-serve
            (
              { ... }:
              {
                networking.hostName = "gosti-serve-migration-order-fixture";
                system.stateVersion = 6;
                services.gosti-serve = {
                  enable = true;
                  listenAddress = "127.0.0.1";
                  authTokenFile = "/run/agenix/gosti-serve/token";
                  backend = "tart-macos";
                  # Fixture paths the build sandbox can create; the new state
                  # directory is also the one preActivation creates, as in
                  # production (stateDir is the migration target there too).
                  stateDir = newState;
                  standardOutLog = "${fixtureRoot}/log/out.log";
                  standardErrorLog = "${fixtureRoot}/log/err.log";
                  stateMigrations = lib.mkForce [
                    {
                      from = oldState;
                      to = newState;
                    }
                  ];
                };
                services.gosti-serve.healthcheck.standardOutLog = "${fixtureRoot}/hc/out.log";
              }
            )
          ];
        }).config;
      scripts = darwinCfg.system.activationScripts;
      installShim = pkgs.writeShellScript "install" ''
        # Drop -o/-g (owner, group): the sandbox user cannot chown to root.
        args=()
        while [ $# -gt 0 ]; do
          case "$1" in
            -o|-g) shift 2 ;;
            *) args+=("$1"); shift ;;
          esac
        done
        exec ${pkgs.coreutils}/bin/install "''${args[@]}"
      '';
      withShim =
        text: builtins.replaceStrings [ "${pkgs.coreutils}/bin/install" ] [ "${installShim}" ] text;
      preActivation = pkgs.writeText "preActivation.sh" (withShim scripts.preActivation.text);
      extraActivation = pkgs.writeText "extraActivation.sh" (withShim scripts.extraActivation.text);
    in
    {
      checks.gosti-serve-darwin-migration-order =
        pkgs.runCommand "gosti-serve-darwin-migration-order"
          {
            nativeBuildInputs = [
              pkgs.coreutils
              pkgs.bash
            ];
          }
          ''
            set -eu
            run() { ${pkgs.bash}/bin/bash -eu -o pipefail "$1"; }
            reset() {
              rm -rf ${fixtureRoot}
              mkdir -p ${oldState}
              echo pre-rename > ${oldState}/sentinel
            }

            # A. A refused generation: preActivation runs, then system.checks
            # refuses and nothing after it runs. The state must not have moved.
            reset
            run ${preActivation}
            test -f ${oldState}/sentinel || {
              echo "A: preActivation moved the state; a refused, rolled-back generation leaves the previous one without it" >&2
              exit 1
            }
            test ! -e ${newState}/sentinel
            echo "A: a refused generation moves nothing"

            # B. A generation whose checks pass: the move runs after them,
            # onto the empty directory preActivation created.
            run ${extraActivation}
            test -f ${newState}/sentinel
            test ! -e ${oldState}
            test "$(cat ${newState}/sentinel)" = pre-rename
            echo "B: the move runs after the checks"

            # C. Idempotent.
            run ${extraActivation}
            test -f ${newState}/sentinel
            test ! -e ${oldState}
            echo "C: a second run changes nothing"

            # D. Both paths hold data: refuse, move and clobber nothing.
            reset
            mkdir -p ${newState}
            echo other > ${newState}/other
            if run ${extraActivation} 2>err; then
              echo "D: the move ran although both paths hold data" >&2
              exit 1
            fi
            grep -q 'both ${oldState} and ${newState} exist' err
            test -f ${oldState}/sentinel
            test -f ${newState}/other
            test ! -e ${newState}/sentinel
            echo "D: both present: refused, nothing moved or clobbered"

            touch "$out"
          '';
    };
}
