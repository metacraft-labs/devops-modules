{ ... }:
{
  # t_ci_pr_gating_branches: the PR-gating linter
  # (scripts/ci/check_pr_gating_branches.py) FIRES on a PR-gating workflow
  # that omits `agents` and on every fork-reachable self-hosted or
  # reusable-call job without a same-repository guard, on a heavy job (the
  # flake-check matrix, a long self-hosted job, a macOS leg) that runs for
  # PRs into agents, on a light job skipped for agents and on any job skipped
  # for dev; names each one, PASSES a covered, guarded, light-on-agents
  # workflow, and passes this repository's own workflows. Why: the linter's
  # docstring and issue #888.
  perSystem =
    { pkgs, ... }:
    let
      py = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      scripts = ../scripts/ci;
      linter = "${scripts}/check_pr_gating_branches.py";
      fixtures = ../scripts/tests/fixtures/ci-runners;
      workflows = ../.github/workflows;
    in
    {
      checks.t_ci_pr_gating_branches =
        pkgs.runCommand "t_ci_pr_gating_branches" { nativeBuildInputs = [ py ]; }
          ''
            set -euo pipefail
            fail() { echo "[t_ci_pr_gating_branches][FAIL] $1" >&2; exit 1; }

            if python3 ${linter} ${fixtures}/pr-gating-missing.yml 2>missing.err; then
              cat missing.err >&2
              fail "a PR-gating workflow without agents and unguarded jobs was NOT flagged"
            fi
            grep -q "pull_request.branches names 'dev' but not 'agents'" missing.err \
              || { cat missing.err >&2; fail "the missing agents branch was not named"; }
            for job in unguarded-self-hosted unguarded-dynamic unguarded-reusable; do
              grep -q "job '$job' :: .* has no same-repository guard" missing.err \
                || { cat missing.err >&2; fail "the linter did not name $job"; }
            done
            ! grep -q "job 'hosted'" missing.err || fail "a GitHub-hosted job was flagged"
            [ "$(grep -c ' :: ' missing.err)" -eq 4 ] \
              || { cat missing.err >&2; fail "the linter flagged an unexpected number of items"; }

            if python3 ${linter} ${fixtures}/pr-gating-heavy-on-agents.yml 2>heavy.err; then
              cat heavy.err >&2
              fail "heavy jobs on agents PRs were NOT flagged"
            fi
            for job in heavy-flake-matrix heavy-long heavy-macos-leg; do
              grep -q "job '$job' :: heavy job (.*) runs for PRs into 'agents'" heavy.err \
                || { cat heavy.err >&2; fail "the linter did not name heavy job $job"; }
            done
            grep -q "job 'light-skipped' :: light job is skipped for PRs into 'agents'" heavy.err \
              || { cat heavy.err >&2; fail "a light job skipped on agents was not named"; }
            grep -q "job 'dev-skipped' :: tests github.base_ref != 'dev'" heavy.err \
              || { cat heavy.err >&2; fail "a job skipped for dev was not named"; }
            [ "$(grep -c ' :: ' heavy.err)" -eq 5 ] \
              || { cat heavy.err >&2; fail "the linter flagged an unexpected number of heavy-fixture items"; }

            python3 ${linter} ${fixtures}/pr-gating-ok.yml \
              || fail "a covered, guarded, light-on-agents workflow was wrongly flagged"

            python3 ${linter} ${workflows} \
              || fail "this repository's own workflows fail the PR-gating policy"

            echo "[t_ci_pr_gating_branches][PASS]"
            touch $out
          '';
    };
}
