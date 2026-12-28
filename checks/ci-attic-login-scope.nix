_: {
  # t_ci_attic_login_scope: scripts/ci/check_attic_login_scope.py refuses an
  # `attic login` whose client configuration, which holds the token, could
  # outlive the job: every Attic client command of a script that logs in must
  # set XDG_CONFIG_HOME to a private directory under RUNNER_TEMP or one an
  # EXIT trap removes, and such a script must not name a netrc or an Attic
  # configuration under $HOME, other than to read it. Shell scripts are
  # checked like `run:` steps, including a client run through an `attic`
  # wrapper function or a variable. This repository's workflows, actions and
  # scripts pass.
  #
  # The body of a here-document is checked as commands, unless the line that
  # opens it hands it to `cat`, `tee` or `printf` as text, written to a file
  # or the terminal: not piped on, not read by a command substitution, and
  # with no shell, `source`, `.` or `eval` after it on that line. A
  # here-string or a shift opens none, and a text here-document that no line
  # closes is refused (ALS4) and the rest of the script checked.
  #
  # REDs: each refused shape in the fixtures is named, and five mutations of
  # the real files, each undoing one site, are each refused. GREENs: the
  # accepted forms, and the repository.
  perSystem =
    { pkgs, ... }:
    let
      py = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      checker = ../scripts/ci/check_attic_login_scope.py;
      fixtures = ../scripts/tests/fixtures/attic-login-scope;
      github = ../.github;
      modules = ../modules;
      scripts = ../scripts;
    in
    {
      checks.t_ci_attic_login_scope =
        pkgs.runCommand "t_ci_attic_login_scope" { nativeBuildInputs = [ py ]; }
          ''
            set -euo pipefail
            fail() { echo "[t_ci_attic_login_scope][FAIL] $1" >&2; exit 1; }
            scan() { python3 ${checker} "$@"; }

            if scan ${fixtures}/red-login.yml > red.out 2> red.err; then
              cat red.out red.err >&2; fail "red-login.yml was NOT refused"
            fi
            cat red.err
            for want in "ALS1 ${fixtures}/red-login.yml: step \`plain-login\` runs \`attic login\`" \
              "ALS1 ${fixtures}/red-login.yml: step \`array-without-config\` runs \`attic login\`" \
              "ALS1 ${fixtures}/red-login.yml: step \`home-config\` runs \`attic login\`" \
              "ALS1 ${fixtures}/red-login.yml: step \`kept-tmp-config\` runs \`attic login\`" \
              "ALS2 ${fixtures}/red-login.yml: step \`push-without-config\` runs \`attic push\`" \
              "ALS3 ${fixtures}/red-login.yml: step \`home-netrc\` handles the Attic token"; do
              grep -qF -- "$want" red.err || fail "red-login.yml: not refused: $want"
            done
            [ "$(grep -c '^ALS' red.err)" = 6 ] || fail "red-login.yml: expected 6 findings"
            scan ${fixtures}/green-login.yml || fail "green-login.yml was wrongly refused"

            # Shell scripts: each RED file is refused once, with its code.
            for red in red-script-function:ALS1 red-script-scalar:ALS1 red-script-export-home:ALS1 \
              red-script-home-netrc:ALS3 red-script-here-string:ALS1 \
              red-script-shell-variable:ALS1 red-script-source-stdin:ALS1 \
              red-script-dot-stdin:ALS1 red-script-eval:ALS1; do
              name=''${red%%:*} code=''${red#*:}
              if scan ${fixtures}/$name.sh > "$name.out" 2> "$name.err"; then
                fail "$name.sh was NOT refused"
              fi
              grep -qF -- "$code ${fixtures}/$name.sh: the script" "$name.err" || { cat "$name.err" >&2; fail "$name.sh: not refused with $code"; }
              [ "$(grep -c '^ALS' "$name.err")" = 1 ] || { cat "$name.err" >&2; fail "$name.sh: expected 1 finding"; }
            done
            # A `local -a` client array left unscoped: one finding per command.
            if scan ${fixtures}/red-script-local-array.sh > local-array.out 2> local-array.err; then
              fail "red-script-local-array.sh was NOT refused"
            fi
            for want in "ALS1 ${fixtures}/red-script-local-array.sh: the script runs \`attic login\`" \
              "ALS2 ${fixtures}/red-script-local-array.sh: the script runs \`attic push\`"; do
              grep -qF -- "$want" local-array.err || { cat local-array.err >&2; fail "red-script-local-array.sh: not refused: $want"; }
            done
            [ "$(grep -c '^ALS' local-array.err)" = 2 ] || fail "red-script-local-array.sh: expected 2 findings"
            # Here-documents: a shift or a here-string opens none, one with no
            # closing line is reported and the rest is checked, and one that is
            # not handed to a text command is checked as commands (the four
            # single-finding fixtures above: "$SHELL", `source /dev/stdin`,
            # `. /dev/stdin` and `eval`).
            reds() {
              local name=$1 count=$2; shift 2
              if scan ${fixtures}/$name.sh > "$name.out" 2> "$name.err"; then
                fail "$name.sh was NOT refused"
              fi
              for want in "$@"; do
                grep -qF -- "$want ${fixtures}/$name.sh: the script" "$name.err" || { cat "$name.err" >&2; fail "$name.sh: not refused: $want"; }
              done
              [ "$(grep -c '^ALS' "$name.err")" = "$count" ] || { cat "$name.err" >&2; fail "$name.sh: expected $count findings"; }
            }
            reds red-script-arithmetic 2 ALS1 ALS2
            reds red-script-unterminated 2 ALS4 ALS1
            grep -qF 'opens a here-document `<<USAGE` that no line closes' red-script-unterminated.err \
              || fail "red-script-unterminated.sh: the open here-document is not named"
            reds red-script-shell-heredoc 3 ALS1 ALS2
            for cmd in push use; do
              grep -qF "runs \`attic $cmd\`" red-script-shell-heredoc.err || fail "red-script-shell-heredoc.sh: attic $cmd not refused"
            done
            for green in green-script.sh green-script-exported.sh green-script-heredocs.sh; do
              scan ${fixtures}/$green || fail "$green was wrongly refused"
            done

            cp -r ${github} github
            cp -r ${modules} modules
            cp -r ${scripts} scripts
            chmod -R u+w github modules scripts
            scan github modules scripts || fail "the repository's workflows, actions and scripts were refused"

            # Each mutation undoes one site and must be refused, once per
            # Attic client command it leaves unscoped.
            mutate() {
              local name=$1 count=$2 file=$3 from=$4 to=$5 want=$6
              rm -rf "m-$name"; mkdir "m-$name"; cp -r github modules "m-$name/"
              python3 - "m-$name/$file" "$from" "$to" <<'PY'
            import sys
            path, old, new = sys.argv[1:]
            text = open(path).read()
            assert text.count(old) == 1, (path, text.count(old), old)
            open(path, "w").write(text.replace(old, new))
            PY
              if scan "m-$name/github" "m-$name/modules" > "m-$name.out" 2> "m-$name.err"; then
                fail "mutation $name was NOT refused"
              fi
              grep -qF -- "$want" "m-$name.err" || { cat "m-$name.err" >&2; fail "mutation $name: not refused: $want"; }
              [ "$(grep -c '^ALS' "m-$name.err")" = "$count" ] || { cat "m-$name.err" >&2; fail "mutation $name: expected $count findings"; }
            }
            mutate setup-nix 2 github/setup-nix/action.yml \
              'attic-client" -c env "XDG_CONFIG_HOME=$attic_config" attic)' 'attic-client" -c attic)' \
              "step \`Start Attic watch-store\` runs \`attic login\`"
            mutate check-push 2 github/workflows/reusable-flake-checks-ci-matrix.yml \
              'attic-client -c env "XDG_CONFIG_HOME=$attic_config" attic)' 'attic-client -c attic)' \
              "step \`Push check outputs to the Attic cache\` runs \`attic login\`"
            mutate deployment-login 1 github/workflows/reusable-flake-checks-ci-matrix.yml \
              'env XDG_CONFIG_HOME="$attic_config" nix shell nixpkgs#attic-client' 'nix shell nixpkgs#attic-client' \
              "runs \`attic login\`"
            mutate deployment-netrc 1 github/workflows/reusable-flake-checks-ci-matrix.yml \
              'nix_netrc="''${MCL_JOB_CREDENTIALS_DIR:-$attic_config}/netrc"' 'nix_netrc="$HOME/.config/nix/netrc"' \
              "writes \`\$HOME/.config/nix/netrc\` under \$HOME"
            mutate flake-outputs-push 1 modules/attic-push-flake-outputs/action.yml \
              'XDG_CONFIG_HOME="$attic_config" attic push' 'attic push' \
              "step \`Push flake outputs to Attic\` runs \`attic push\`"

            # mcl-devops runs `attic push` with the configuration the login
            # wrote, so it must be given the same XDG_CONFIG_HOME.
            python3 - github/workflows/reusable-flake-checks-ci-matrix.yml <<'PY'
            import sys
            text = open(sys.argv[1]).read()
            want = (
                'env XDG_CONFIG_HOME="$attic_config" \\\n'
                "              ''${{ needs.compute-mcl-ref.outputs.mcl_flake_cmd }} -- cache push-closure"
            )
            assert want in text, "mcl-devops cache push-closure runs without the step's Attic configuration"
            PY
            touch $out
          '';
    };
}
