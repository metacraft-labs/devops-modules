_: {
  # t_ci_attic_push_token_scope: scripts/ci/check_attic_push_token_scope.py
  # refuses `secrets.ATTIC_TOKEN` (the Attic push token) in every job that is
  # not limited to a push to a protected branch in the `attic-push`
  # environment, and this repository's own workflows pass it.
  #
  # REDs: each refused shape in the fixtures is named, and seven mutations of
  # the real reusable-flake-checks-ci-matrix.yml are each refused: its
  # `build-push` job without the environment, with an expression-valued
  # environment, without `github.ref_protected` in its `if:` or without its
  # protected-push `if:` at all, a push step moved into `build`, the token
  # named in lower case in `build`, and a computed secret name in
  # `build-push`. The fixtures cover every letter-case and computed or
  # whole-object form of reaching a secret. GREENs: a push-only workflow, job-level guards in each
  # accepted form, a reusable workflow that gates its own job, a caller that
  # maps the token only on a protected push, and the repository's workflows.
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

            # Tag publishers: accepted only for a listed repository and prefix.
            scan --repo metacraft-labs/reprobuild "$fx/tag-guard.yml" || fail "tag-guard.yml was refused for reprobuild"
            for repo in example-org/example-repo example-org/reprobuild; do
              if scan --repo "$repo" "$fx/tag-guard.yml" 2> tag-guard.err; then
                fail "tag-guard.yml was accepted for $repo"
              fi
              grep -qF "job \`publish\` can see secrets.ATTIC_TOKEN" tag-guard.err || fail "tag-guard.yml: $repo: not refused"
            done
            if GITHUB_REPOSITORY= scan "$fx/tag-guard.yml" 2> /dev/null; then
              fail "tag-guard.yml was accepted with no repository named"
            fi
            if scan --repo metacraft-labs/reprobuild "$fx/red-tag-guards.yml" 2> red-tag-guards.err; then
              fail "red-tag-guards.yml was NOT refused"
            fi
            for want in "job \`broad-prefix\`" "job \`no-ref-protected\`"; do
              grep -qF -- "$want" red-tag-guards.err || fail "red-tag-guards.yml: not refused: $want"
            done
            [ "$(grep -c '^APT' red-tag-guards.err)" = 2 ] || fail "red-tag-guards.yml: expected 2 findings"
            red red-guards.yml 8 "job \`disjunction\`" "job \`unprotected-ref\`" "job \`ref-only\`" \
              "job \`glob-list\`" "job \`step-guard-only\`" "job \`all-secrets\`" \
              "job \`no-ref-protected\`" "job \`negated-ref-protected\`"
            red red-inherit-caller.yml 1 "job \`call\` passes secrets.ATTIC_TOKEN"
            red red-guarded-caller.yml 2 "job \`call\` passes secrets.ATTIC_TOKEN" \
              "job \`call-unprotected\` passes secrets.ATTIC_TOKEN"
            red red-environment.yml 5 "APT3 $fx/red-environment.yml: job \`no-environment\`" \
              "job \`other-environment\` can see secrets.ATTIC_TOKEN without" \
              "job \`unguarded-conditional\` can see secrets.ATTIC_TOKEN and its environment is an expression" \
              "job \`expression-guarded\` can see secrets.ATTIC_TOKEN and its environment is an expression" \
              "job \`expression-name\` can see secrets.ATTIC_TOKEN and its environment is an expression"
            red red-secret-forms.yml 11 \
              "APT1 $fx/red-secret-forms.yml: job \`lower-case-name\`" \
              "APT1 $fx/red-secret-forms.yml: job \`mixed-case-context\`" \
              "APT1 $fx/red-secret-forms.yml: job \`mixed-case-index\`" \
              "APT4 $fx/red-secret-forms.yml: job \`computed-format\`" \
              "APT4 $fx/red-secret-forms.yml: job \`computed-matrix\`" \
              "APT4 $fx/red-secret-forms.yml: job \`to-json\`" \
              "APT4 $fx/red-secret-forms.yml: job \`from-json-to-json\`" \
              "APT4 $fx/red-secret-forms.yml: job \`bare-object\`" \
              "APT4 $fx/red-secret-forms.yml: job \`in-if\`" \
              "APT4 $fx/red-secret-forms.yml: job \`quoted-close\`" \
              "APT4 $fx/red-secret-forms.yml: job \`quoted-close-escaped-quote\`"
            red red-secret-forms-env.yml 1 "APT4 $fx/red-secret-forms-env.yml: the workflow \`env\`"

            for green in green-push-only.yml green-job-if-gated.yml green-reusable-gated.yml green-guarded-caller.yml \
              green-secret-words.yml; do
              scan "$fx/$green" || fail "$green was wrongly refused"
            done

            # Mutations of the real matrix workflow, each refused once.
            matrix=reusable-flake-checks-ci-matrix.yml
            mutate() {
              python3 - ${workflowsDir}/$matrix "$1" <<'PY'
            import sys
            from pathlib import Path

            import yaml

            src, which = sys.argv[1], sys.argv[2]
            doc = yaml.safe_load(Path(src).read_text())
            jobs = doc["jobs"]
            push = jobs["build-push"]
            if which == "no-environment":
                del push["environment"]
            elif which == "expression-environment":
                push["environment"] = "$" + "{{ github.event_name == 'push' && 'attic-push' || ''' }}"
            elif which == "no-ref-protected":
                guard = push["if"].replace("github.ref_protected &&", "")
                assert guard != push["if"], "build-push no longer requires github.ref_protected"
                push["if"] = guard
            elif which == "no-push-guard":
                push["if"] = "$" + "{{ !cancelled() }}"
            elif which == "lower-case-token-in-build":
                step = next(s for s in jobs["build"]["steps"] if str(s.get("name", "")).startswith("Build "))
                step.setdefault("env", {})["PLANTED"] = "$" + "{{ secrets.attic_token }}"
            elif which == "computed-secret-in-build-push":
                step = next(s for s in push["steps"] if str(s.get("name", "")).startswith("Build "))
                step.setdefault("env", {})["PLANTED"] = "$" + "{{ secrets[matrix.name] }}"
            elif which == "push-step-in-build":
                step = next(s for s in push["steps"] if str(s.get("name", "")).startswith("Push deployment closure caches"))
                jobs["build"]["steps"].append(step)
            else:
                raise SystemExit(which)
            Path("mut.yml").write_text(yaml.safe_dump(doc, sort_keys=False))
            PY
            }
            refused() {
              local which=$1 want=$2
              mutate "$which"
              mkdir -p "$which" && mv mut.yml "$which/$matrix"
              if scan "$which/$matrix" 2> "$which.err"; then
                fail "mutation $which was NOT refused"
              fi
              cat "$which.err"
              [ "$(grep -c '^APT' "$which.err")" = 1 ] || fail "mutation $which: expected exactly one finding"
              grep -qF -- "$want" "$which.err" || fail "mutation $which refused for the wrong reason"
            }
            refused no-environment "APT3 no-environment/$matrix: job \`build-push\` can see secrets.ATTIC_TOKEN without"
            refused expression-environment "job \`build-push\` can see secrets.ATTIC_TOKEN and its environment is an expression"
            refused no-ref-protected "APT1 no-ref-protected/$matrix: job \`build-push\` can see secrets.ATTIC_TOKEN but is not limited"
            refused no-push-guard "APT1 no-push-guard/$matrix: job \`build-push\` can see secrets.ATTIC_TOKEN but is not limited"
            refused lower-case-token-in-build "APT1 lower-case-token-in-build/$matrix: job \`build\` can see secrets.ATTIC_TOKEN but is not limited"
            refused computed-secret-in-build-push "APT4 computed-secret-in-build-push/$matrix: job \`build-push\` reads secrets by a computed name"
            refused push-step-in-build "APT1 push-step-in-build/$matrix: job \`build\` can see secrets.ATTIC_TOKEN but is not limited"

            scan ${workflowsDir} > repo.out \
              || fail "a devops-modules job outside a protected push can see the Attic push token"
            cat repo.out
            echo "[t_ci_attic_push_token_scope][PASS]"
            touch $out
          '';
    };
}
