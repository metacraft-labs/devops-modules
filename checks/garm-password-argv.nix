{ ... }:
{
  # t_garm_password_argv: scripts/ci/check_garm_password_argv.py refuses a
  # GARM password handed to garm-cli (or to garm's own admin password-reset)
  # on a command line, where ps(1) and /proc/<pid>/cmdline show it to every
  # local user. It covers this repository's GARM tooling: the garm module and
  # its reconcile, the VM tests and the host gate scripts.
  #
  # REDs: each refused shape in the fixtures is named, and a mutant of the
  # real modules/garm/default.nix that logs the reconcile in through
  # garm-cli's password flag is refused. GREENs: the accepted shapes (a
  # password file, stdin, a comment, an unrelated tool's password-stdin, a
  # file that is not GARM tooling) and the whole repository, which must
  # include modules/garm/default.nix among the files scanned.
  perSystem =
    { pkgs, ... }:
    let
      inherit (pkgs) lib;
      checker = ../scripts/ci/check_garm_password_argv.py;
      fixtures = ../scripts/tests/fixtures/garm-password-argv;
      # Only the file types the checker reads, so unrelated edits elsewhere
      # do not rebuild the check.
      repo = lib.fileset.toSource {
        root = ../.;
        fileset = lib.fileset.fileFilter (
          f:
          lib.any f.hasExt [
            "nix"
            "sh"
            "bash"
            "py"
            "ps1"
            "yml"
            "yaml"
            "just"
          ]
          || f.name == "Justfile"
        ) ../.;
      };
    in
    {
      checks.t_garm_password_argv =
        pkgs.runCommand "t_garm_password_argv" { nativeBuildInputs = [ pkgs.python3 ]; }
          ''
            set -euo pipefail
            fail() { echo "[t_garm_password_argv][FAIL] $1" >&2; exit 1; }
            scan() { python3 ${checker} "$@"; }
            mkdir fx
            for f in ${fixtures}/*.fixture; do
              name="$(basename "$f" .fixture)"
              cp "$f" "fx/$name"
            done

            red() {
              local file=$1 rule=$2 line=$3
              if scan "fx/$file" > "$file.out" 2> "$file.err"; then
                cat "$file.out" "$file.err" >&2; fail "$file was NOT refused"
              fi
              cat "$file.err"
              [ "$(grep -c ': GPA' "$file.err")" = 1 ] || fail "$file: expected exactly one finding"
              grep -qF "fx/$file:$line: $rule " "$file.err" || fail "$file: not refused as $rule at line $line"
            }
            red red-profile-login.sh GPA1 3
            red red-continuation.sh GPA1 4
            red red-equals.sh GPA1 2
            red red-short-flag.sh GPA2 2
            red red-python-split.py GPA1 5
            red red-admin-reset.sh GPA1 2

            for green in green.sh green-not-garm.sh; do
              scan "fx/$green" || fail "$green was wrongly refused"
            done

            # The real reconcile, mutated to log in through garm-cli with the
            # password on its command line, must be refused.
            cp ${../modules/garm/default.nix} default.nix
            chmod u+w default.nix
            python3 - <<'PY'
            from pathlib import Path
            p = Path("default.nix")
            anchor = 'gcli() { garm-cli --format json "$@"; }\n'
            text = p.read_text()
            assert text.count(anchor) == 1, text.count(anchor)
            flag = "--pass" + "word"
            login = f'          garm-cli profile login reconcile --username "$admin_user" {flag} "$(head -n1 "$admin_pw_file")"\n'
            p.write_text(text.replace(anchor, anchor + login))
            PY
            if scan default.nix 2> mut.err; then
              fail "a reconcile that passes the admin password to garm-cli on argv was NOT refused"
            fi
            cat mut.err
            [ "$(grep -c ': GPA1 ' mut.err)" = 1 ] || fail "expected exactly one GPA1 finding for the mutated reconcile"

            scan --list ${repo} > repo.out 2> repo.err || {
              cat repo.err >&2
              fail "a GARM password reaches a garm-cli command line in devops-modules"
            }
            cat repo.out
            grep -qF "/modules/garm/default.nix" repo.out || fail "the repository scan did not read modules/garm/default.nix"
            echo "[t_garm_password_argv][PASS]"
            touch $out
          '';
    };
}
