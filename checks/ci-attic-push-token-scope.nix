{ self, ... }:
{
  # t_ci_attic_push_token_scope: scripts/ci/check_attic_push_token_scope.py
  # refuses `secrets.ATTIC_TOKEN` (the Attic push token) in every job that is
  # not limited to a push to a protected branch in the `attic-push`
  # environment, and this repository's own workflows pass it.
  #
  # REDs: each refused shape in the fixtures is named; the caller-gated job in
  # the real reusable-flake-checks-ci-matrix.yml is refused once either push
  # step loses its protected-push guard, once its environment goes, and on or
  # after the exception's expiry date. GREENs: a push-only workflow, job-level
  # guards in each accepted form, a reusable workflow that gates its own job,
  # a caller that maps the token only on a protected push, and the
  # repository's workflows.
  #
  # The repository scan is judged as of `self.lastModified`, the commit time
  # of the evaluated tree (the last commit's for a dirty checkout), so the
  # verdict is pure and the same for one commit on every day. The fixtures
  # use fixed dates.
  perSystem =
    { pkgs, ... }:
    let
      py = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      checker = ../scripts/ci/check_attic_push_token_scope.py;
      fixtures = ../scripts/tests/fixtures/attic-push-token-scope;
      workflowsDir = ../.github/workflows;
      commitTime = toString self.lastModified;
    in
    {
      checks.t_ci_attic_push_token_scope =
        pkgs.runCommand "t_ci_attic_push_token_scope" { nativeBuildInputs = [ py ]; }
          ''
            set -euo pipefail
            fail() { echo "[t_ci_attic_push_token_scope][FAIL] $1" >&2; exit 1; }
            # 2027-01-01T00:00:00Z: before the exception expires.
            before=1798761600
            scan() { python3 ${checker} --today "$before" "$@"; }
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
            red red-inherit-caller.yml 1 "job \`call\` passes secrets.ATTIC_TOKEN"
            red red-guarded-caller.yml 1 "job \`call\` passes secrets.ATTIC_TOKEN"
            red red-environment.yml 3 "APT3 $fx/red-environment.yml: job \`no-environment\`" \
              "job \`other-environment\` can see" "job \`unguarded-conditional\` can see"

            for green in green-push-only.yml green-job-if-gated.yml green-reusable-gated.yml green-guarded-caller.yml; do
              scan "$fx/$green" || fail "$green was wrongly refused"
            done

            # The caller-gated job: mutate the real workflow.
            matrix=reusable-flake-checks-ci-matrix.yml
            mutate() {
              python3 - "$1" "$2" <<'PY'
            import sys
            from pathlib import Path
            src, which = sys.argv[1], int(sys.argv[2])
            text = Path(src).read_text()
            guard = "github.event_name == 'push' && contains(fromJSON('[\"refs/heads/dev\",\"refs/heads/agents\",\"refs/heads/main\",\"refs/heads/live\"]'), github.ref) &&"
            # Occurrences 1 and 2 are the two push steps' guards (in file
            # order: check outputs, deployment closures); 0 is the
            # environment's.
            starts = [i for i in range(len(text)) if text.startswith(guard, i)]
            assert len(starts) == 3, len(starts)
            if which == 3:
                start = text.index("    environment: >-\n")
                end = text.index("\n", text.index("'attic-push' ||", start)) + 1
                text = text[:start] + text[end:]
            else:
                at = starts[which]
                text = text[:at] + text[at + len(guard):]
            Path("mut.yml").write_text(text)
            PY
            }
            for which in 1 2 3; do
              mutate ${workflowsDir}/$matrix "$which"
              mkdir -p "m$which" && mv mut.yml "m$which/$matrix"
              if scan "m$which/$matrix" 2> "m$which.err"; then
                fail "mutation $which of the caller-gated job was NOT refused"
              fi
              cat "m$which.err"
              [ "$(grep -c '^APT' "m$which.err")" = 1 ] || fail "mutation $which: expected exactly one finding"
            done
            grep -qF "step 7 (Push check outputs to the Attic cache)" m1.err || fail "mutation 1 refused for the wrong reason"
            grep -qF "step 8 (Push deployment closure caches" m2.err || fail "mutation 2 refused for the wrong reason"
            grep -qF "APT3" m3.err || fail "mutation 3 refused for the wrong reason"

            # The exception expires on 2027-01-11 (1799625600): accepted the
            # second before, refused from then on.
            python3 ${checker} --today 1799625599 ${workflowsDir}/$matrix || fail "exception refused before its expiry"
            if python3 ${checker} --today 1799625600 ${workflowsDir}/$matrix 2> exp.err; then
              fail "exception still accepted at its expiry"
            fi
            cat exp.err
            grep -qF "APT5" exp.err || fail "expiry refused for the wrong reason"
            # The date string and its epoch must agree.
            sed 's/^CALLER_GATED_EXPIRES_EPOCH = 1799625600$/CALLER_GATED_EXPIRES_EPOCH = 1799712000/' ${checker} > skew.py
            ! cmp -s ${checker} skew.py || fail "could not plant the date skew"
            rc=0; python3 skew.py --today "$before" ${workflowsDir} 2> skew.err || rc=$?
            [ "$rc" = 2 ] && grep -qF "disagree" skew.err || { cat skew.err >&2; fail "a date/epoch skew was not refused"; }

            python3 ${checker} --today ${commitTime} ${workflowsDir} > repo.out \
              || fail "a devops-modules job outside a protected push can see the Attic push token (judged at commit time ${commitTime})"
            cat repo.out
            echo "[t_ci_attic_push_token_scope][PASS]"
            touch $out
          '';
    };
}
