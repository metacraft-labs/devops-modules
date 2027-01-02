{ ... }:
{
  # t_ci_attic_push_token_scope: scripts/ci/check_attic_push_token_scope.py
  # refuses `secrets.ATTIC_TOKEN` (the Attic push token) in every job that is
  # not limited to a push to a protected branch, and this repository's own
  # workflows pass it.
  #
  # REDs: each refused shape in the fixtures is named; the caller-gated job in
  # the real reusable-flake-checks-ci-matrix.yml is refused once one push step
  # loses its protected-push guard. GREENs: a push-only workflow, job-level
  # guards in each accepted form, a reusable workflow that gates its own job,
  # and the repository's workflows.
  perSystem =
    { pkgs, ... }:
    let
      py = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      checker = ../scripts/ci/check_attic_push_token_scope.py;
      fixtures = ../scripts/tests/fixtures/attic-push-token-scope;
      workflowsDir = ../.github/workflows;
    in
    {
      checks.t_ci_attic_push_token_scope =
        pkgs.runCommand "t_ci_attic_push_token_scope" { nativeBuildInputs = [ py ]; }
          ''
            set -euo pipefail
            fail() { echo "[t_ci_attic_push_token_scope][FAIL] $1" >&2; exit 1; }
            scan() { python3 ${checker} "$@"; }
            mkdir -p fx/.github/workflows
            cp ${fixtures}/*.yml fx/.github/workflows/
            fx=fx/.github/workflows

            red() {
              local file=$1 count=$2; shift 2
              if scan "$fx/$file" > "$file.out" 2> "$file.err"; then
                cat "$file.out" "$file.err" >&2; fail "$file was NOT refused"
              fi
              cat "$file.err"
              for want in "$@"; do
                grep -qF -- "$want" "$file.err" || fail "$file: not refused: $want"
              done
              [ "$(grep -c '^APT' "$file.err")" = "$count" ] || fail "$file: expected $count findings"
            }
            red red-pull-request-job.yml 1 "job \`build\` can see secrets.ATTIC_TOKEN"
            red red-triggers.yml 1 "job \`unfiltered-push-and-dispatch\`"
            red red-tag-push.yml 1 "job \`release\`"
            red red-guards.yml 6 "job \`disjunction\`" "job \`unprotected-ref\`" "job \`ref-only\`" \
              "job \`glob-list\`" "job \`step-guard-only\`" "job \`all-secrets\`"
            red red-inherit-caller.yml 1 "job \`call\`"

            for green in green-push-only.yml green-job-if-gated.yml green-reusable-gated.yml; do
              scan "$fx/$green" || fail "$green was wrongly refused"
            done

            # The caller-gated job: drop the guard from one push step of the
            # real workflow and it must be refused.
            cp ${workflowsDir}/reusable-flake-checks-ci-matrix.yml .
            chmod u+w reusable-flake-checks-ci-matrix.yml
            python3 - <<'PY'
            from pathlib import Path
            p = Path("reusable-flake-checks-ci-matrix.yml")
            guard = "github.event_name == 'push' && contains(fromJSON('[\"refs/heads/dev\",\"refs/heads/agents\",\"refs/heads/main\",\"refs/heads/live\"]'), github.ref) &&"
            text = p.read_text()
            assert text.count(guard) == 2, text.count(guard)
            p.write_text(text.replace(guard, "", 1))
            PY
            if scan reusable-flake-checks-ci-matrix.yml 2> mut.err; then
              fail "an unguarded push step in the caller-gated job was NOT refused"
            fi
            cat mut.err
            grep -qF "APT2" mut.err || fail "the unguarded push step was refused for the wrong reason"
            [ "$(grep -c '^APT' mut.err)" = 1 ] || fail "expected exactly one finding for the mutated workflow"

            scan ${workflowsDir} > repo.out || fail "a devops-modules job outside a protected push can see the Attic push token"
            cat repo.out
            echo "[t_ci_attic_push_token_scope][PASS]"
            touch $out
          '';
    };
}
