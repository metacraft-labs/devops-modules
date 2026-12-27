{ ... }:
{
  # gate: t_garm_scripts_list_their_tools
  #
  # Every shell script the GARM module runs must find every command it calls
  # on its own PATH (writeShellApplication's runtimeInputs), and a command
  # that is missing anyway must stop the script loudly. A missing awk in
  # garm-reconcile once returned 127 inside a condition, read as "not in the
  # failure ledger", and turned a do-not-retry run into a retried one; only a
  # VM run showed it.
  #
  #  (1) GREEN: scripts/ci/check_garm_script_tools.py passes on all nine
  #      scripts, taken from the test nodes that enable each feature.
  #      Anti-vacuity: nine distinct scripts, garm-reconcile among them, and
  #      the checker resolved at least 20 commands in it.
  #  (2) RED, falsifying mutation: the real garm-reconcile with gnugrep cut
  #      out of its PATH line is refused, naming grep.
  #  (3) RED, fixture: a script that calls awk without listing it is refused.
  #  (3b) RED, fixtures: the command behind a wrapper (`timeout -s KILL 5`),
  #      in a trap body and double-quoted is still checked, and `bash -c` is
  #      refused, as is a wrapper it does not unwrap (`flock`); GREEN:
  #      `trap - ERR` runs nothing and `command -v` is a probe.
  #  (4) GUARD: with modules/garm/missing-tool-guard.sh (what every module
  #      script starts with), a missing command used as a condition stops the
  #      script with exit 127 and an err-level line naming it; no line after
  #      it runs, and the script's EXIT trap still does (its cleanup). Run as
  #      its process group's leader (as systemd starts a service), a missing
  #      command in a `| while read` loop body stops the loop too; run inside
  #      another program's group, the script still stops before its next
  #      line. Negative control: the same script without the guard prints
  #      "no" and carries on, the hazard the guard exists for.
  #
  # Runs in the build sandbox; no VM. The scripts are real build outputs, not
  # copies, so a change to any of them re-runs this check.
  #
  # Linux only: the scripts come from the nodes of three VM tests, which exist
  # on Linux only.
  perSystem =
    { pkgs, self', ... }:
    let
      inherit (pkgs) lib;
      checker = ../scripts/ci/check_garm_script_tools.py;
      guard = builtins.readFile ../modules/garm/missing-tool-guard.sh;

      isoServices = self'.checks.t_garm_repo_entity_isolation.nodes.controller.systemd.services;
      recovery = self'.checks.t_central_garm_recovery.nodes.central;
      renamed =
        self'.checks.t_garm_pools_labels.nodes.controller.specialisation.renamed-provider.configuration.systemd.services;
      restore = lib.filter (
        p: lib.hasInfix "garm-db-restore" (toString p)
      ) recovery.environment.systemPackages;
      # All nine: render, bind-verify, reconcile, both credential kinds,
      # healthcheck, db backup and restore, provider rename.
      scripts = lib.unique (
        map toString (
          isoServices.garm.serviceConfig.ExecStartPre
          ++ isoServices.garm.serviceConfig.ExecStartPost
          ++ [
            isoServices.garm-reconcile.serviceConfig.ExecStart
            isoServices.garm-credential-dotfiles-pat.serviceConfig.ExecStart
            isoServices.garm-credential-relabelled-app.serviceConfig.ExecStart
            isoServices.garm-healthcheck.serviceConfig.ExecStart
            recovery.systemd.services.garm-db-backup.serviceConfig.ExecStart
          ]
          ++ map (p: "${p}/bin/garm-db-restore") restore
          ++ renamed.garm.serviceConfig.ExecStartPre
        )
      );
      reconcile = toString isoServices.garm-reconcile.serviceConfig.ExecStart;

      # Deliberately wrong fixtures: shellcheck is not their judge.
      fixture =
        name: text:
        pkgs.writeShellApplication {
          inherit name text;
          runtimeInputs = [ pkgs.coreutils ];
          checkPhase = "";
        };
      awkFixture = fixture "calls-awk-unlisted" "awk 'BEGIN { print 1 }'";
      wrapperFixtures = [
        (fixture "wrapped-awk" "timeout -s KILL 5 awk 'BEGIN { exit }'")
        (fixture "trap-awk" ''trap 'awk "BEGIN { exit }"' EXIT'')
        (fixture "quoted-awk" ''"awk" 'BEGIN { exit }' '')
        (fixture "inline-shell" "bash -c 'cat /dev/null'")
        (fixture "opaque-wrapper" "flock /dev/null cat /dev/null")
      ];
      # GREEN: resetting a trap and probing for a tool require nothing.
      trapReset = fixture "trap-reset" "trap - ERR; trap '' INT; command -v awk || true; cat /dev/null";

      probe =
        withGuard: body:
        pkgs.writeShellApplication {
          name = "missing-tool-probe";
          runtimeInputs = [ pkgs.coreutils ];
          text =
            lib.optionalString withGuard guard
            + ''
              trap 'echo cleaned-up >&2' EXIT
            ''
            + body;
        };
      condition = ''
        if no-such-tool-for-this-check; then echo yes; else echo no; fi
        echo after
      '';
      loop = ''
        printf 'a\nb\n' | while read -r x; do
          no-such-tool-for-this-check || true
          echo "loop $x"
        done
        echo after
      '';
    in
    {
      checks = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        t_garm_scripts_list_their_tools =
          pkgs.runCommand "t_garm_scripts_list_their_tools"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.coreutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.util-linux
              ];
            }
            ''
              set -euo pipefail
              fail() { echo "[t_garm_scripts_list_their_tools][FAIL] $1" >&2; exit 1; }
              scan() { python3 -I ${checker} ${pkgs.shfmt}/bin/shfmt "$@"; }

              # (1) GREEN on every module script, with anti-vacuity.
              # render-config is built twice (with and without a provider
              # rename); both builds are checked, and nine scripts are distinct.
              n="$(for s in ${lib.escapeShellArgs scripts}; do basename "$s"; done | sort -u | wc -l)"
              [ "$n" = 9 ] || fail "expected 9 distinct module scripts, found $n"
              scan ${lib.escapeShellArgs scripts} | tee green.out || fail "a module script calls a command its PATH lacks"
              grep -q '^garm-reconcile: OK ' green.out || fail "garm-reconcile was not checked"
              checked="$(sed -n 's/^garm-reconcile: OK \([0-9]*\)$/\1/p' green.out)"
              [ "$checked" -ge 20 ] || fail "only $checked commands resolved in garm-reconcile"
              echo "[1] all $n module scripts list their tools"

              # (2) RED: the real reconcile without gnugrep on its PATH.
              grepdir="${pkgs.gnugrep}/bin"
              grep -qF "$grepdir" ${reconcile} || fail "gnugrep is not on garm-reconcile's PATH line"
              sed "/^export PATH=/s|$grepdir:||" ${reconcile} > garm-reconcile
              if scan garm-reconcile > mut.out; then cat mut.out; fail "the mutant reconcile was accepted"; fi
              grep -Eq '^garm-reconcile: MISSING [0-9]+: (.* )?grep( |$)' mut.out || { cat mut.out; fail "the mutant was not refused for grep"; }
              echo "[2] the reconcile without gnugrep is refused"

              # (3) RED: a fixture that calls awk unlisted.
              if scan ${lib.getExe awkFixture} > awk.out; then cat awk.out; fail "the awk fixture was accepted"; fi
              grep -q ': MISSING 1: awk$' awk.out || { cat awk.out; fail "the awk fixture was not refused for awk"; }
              echo "[3] an unlisted awk is refused"

              # (3b) wrappers, trap bodies, quoting, inline shells.
              for f in ${lib.concatMapStringsSep " " lib.getExe wrapperFixtures}; do
                if scan "$f" > w.out; then cat w.out; fail "$f was accepted"; fi
                case "$f" in
                  *inline-shell) grep -q ': MISSING .*bash (runs a command string' w.out ;;
                  *opaque-wrapper) grep -q ': MISSING .*flock (runs a command this check does not unwrap)' w.out ;;
                  *) grep -Eq ': MISSING [0-9]+: awk$' w.out ;;
                esac || { cat w.out; fail "$f was refused for the wrong reason"; }
              done
              scan ${lib.getExe trapReset} > reset.out || { cat reset.out; fail "trap - ERR or command -v was taken for a requirement"; }
              echo "[3b] wrapped, trapped and quoted commands are checked; bash -c and flock are refused; command -v is a probe"

              # (4) GUARD, then its negative control. run NAME EXE LEADER runs
              # a probe directly, or as its process group's leader (setsid -w).
              run() {
                local name=$1 exe=$2 leader=$3 rc=0
                if [ "$leader" = 1 ]; then
                  setsid -w "$exe" > "$name.out" 2> "$name.err" || rc=$?
                else
                  "$exe" > "$name.out" 2> "$name.err" || rc=$?
                fi
                echo "$rc" > "$name.rc"
              }
              stopped() {
                local name=$1
                [ "$(cat "$name.rc")" = 127 ] || { cat "$name.out" "$name.err"; fail "$name: exit status $(cat "$name.rc"), expected 127"; }
                grep -qF "<3>missing-tool-probe: required command 'no-such-tool-for-this-check' is not on PATH" "$name.err" \
                  || { cat "$name.err"; fail "$name: the guard did not name the missing command"; }
                grep -qx cleaned-up "$name.err" || { cat "$name.err"; fail "$name: the EXIT trap did not run"; }
                if grep -q after "$name.out"; then cat "$name.out"; fail "$name: the script carried on"; fi
                # Without a pipeline nothing the user sees dies of the signal:
                # the handler ignores it. (With one, bash names the loop it
                # stopped, which is the point.)
                case "$name" in
                  cond*)
                    if grep -q 'User defined signal' "$name.err"; then cat "$name.err"; fail "$name: the stop signal was reported as a crash"; fi ;;
                esac
              }
              run cond ${lib.getExe (probe true condition)} 0
              stopped cond
              [ ! -s cond.out ] || { cat cond.out; fail "cond: the condition was read as an answer"; }
              run cond-leader ${lib.getExe (probe true condition)} 1
              stopped cond-leader
              run loop-leader ${lib.getExe (probe true loop)} 1
              stopped loop-leader
              [ ! -s loop-leader.out ] || { cat loop-leader.out; fail "loop-leader: the loop body carried on"; }
              run loop ${lib.getExe (probe true loop)} 0
              stopped loop
              run unguarded ${lib.getExe (probe false condition)} 0
              [ "$(cat unguarded.rc)" = 0 ] || fail "the unguarded probe failed"
              [ "$(cat unguarded.out)" = "$(printf 'no\nafter')" ] || { cat unguarded.out; fail "negative control: expected the hazard (no, after)"; }
              echo "[4] the guard stops a script, and as group leader its loop, at a missing command; its cleanup runs; unguarded, the command reads as false"

              touch $out
            '';
      };
    };
}
