{ ... }:
{
  # Runner-Fleet-Capability-Pools-And-Remote-Driving RC4 gate:
  # t_ci_runs_on_capability.
  #
  # Proves — WITHOUT the infra repo — that RC4's two deliverables hold:
  #
  #   1. REWRITE: the reusable CI workflows (.github/workflows/reusable-*) express
  #      `runs-on` as MINIMAL capability LABEL SETS (RC1 taxonomy), not the legacy
  #      single-name `eph-<os>-<arch>` classes. The parametric `runner`/`runners`
  #      input DEFAULTS are asserted to be `[self-hosted, …]` label sets with no
  #      bare `eph-*` name surviving.
  #
  #   2. LINT: the over-constrained-runs-on linter (scripts/ci) FIRES on a
  #      too-narrow `runs-on` (a bare ephemeral class name; an unjustified gpu /
  #      x86-64-v3 capability — the starvation-amplifier) and PASSES a minimal /
  #      justified one. A representative matrix (v3-only / gpu / generic-linux /
  #      windows) resolves to the right label sets.
  #
  # The linter reuses the RD2 guard's runs-on resolution, so the two can never
  # disagree on how a `runs-on` (incl. `${{ matrix.* }}`) resolves.
  perSystem =
    { pkgs, ... }:
    let
      py = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      ciDir = ../scripts/ci;
      linter = "${ciDir}/check_over_constrained_runs_on.py";
      fixtures = ../scripts/tests/fixtures/ci-runners;
      workflowsDir = ../.github/workflows;
    in
    {
      checks.t_ci_runs_on_capability =
        pkgs.runCommand "t_ci_runs_on_capability"
          {
            nativeBuildInputs = [
              py
              pkgs.jq
            ];
          }
          ''
            set -euo pipefail
            fail() { echo "[t_ci_runs_on_capability][FAIL] $1" >&2; exit 1; }
            lint() { python3 ${linter} "$@"; }

            # ---- 1. REWRITE: reusable-workflow runs-on defaults are label sets ----
            echo "[t_ci_runs_on_capability] reusable workflows default runs-on to capability label sets"
            python3 - <<'PY' || fail "a reusable workflow still defaults runs-on to a bare eph-* class"
            import json, re, sys, yaml
            from pathlib import Path

            wfdir = Path("${workflowsDir}")
            # input name -> the reusable workflow(s) whose runner input it is.
            targets = {
                "reusable-lint.yml": "runner",
                "reusable-merge.yml": "runner",
                "reusable-nix-diff.yml": "runner",
                "reusable-recorder-ci.yml": "runners",
                # flake-checks matrix carries three runner inputs.
                "reusable-flake-checks-ci-matrix.yml": ["runners", "non-nix-runner", "results-runner"],
            }
            EPH = re.compile(r"^eph-")

            def leaves(v):
                if isinstance(v, str):
                    yield v
                elif isinstance(v, list):
                    for x in v:
                        yield from leaves(x)
                elif isinstance(v, dict):
                    for x in v.values():
                        yield from leaves(x)

            bad = []
            for fname, keys in targets.items():
                keys = [keys] if isinstance(keys, str) else keys
                wf = yaml.safe_load((wfdir / fname).read_text())
                # PyYAML parses the `on:` key as boolean True (YAML 1.1).
                on = wf.get("on", wf.get(True))
                inputs = on["workflow_call"]["inputs"]
                for key in keys:
                    default = inputs[key]["default"]
                    parsed = json.loads(default)
                    labels = list(leaves(parsed))
                    if not labels:
                        bad.append(f"{fname}:{key} default has no labels")
                        continue
                    if any(EPH.match(l) for l in labels):
                        bad.append(f"{fname}:{key} still names a bare eph-* class: {labels}")
                    if "self-hosted" not in labels:
                        bad.append(f"{fname}:{key} default is not a [self-hosted, …] label set: {labels}")
            if bad:
                print("\n".join(bad), file=sys.stderr)
                sys.exit(1)
            print("[ok] all reusable-workflow runner defaults are capability label sets")

            # Planning evaluates metadata; it must not inherit VM-build labels.
            # These are structural routing controls, not a GitHub scheduler mock.
            flake = yaml.safe_load((wfdir / "reusable-flake-checks-ci-matrix.yml").read_text())
            jobs = flake["jobs"]
            helper_route = "fromJSON(inputs.non-nix-runner)"
            for name in ("shard-matrix", "eval-matrix", "merge-matrices", "plan-build-matrix"):
                route = jobs[name]["runs-on"].replace(" ", "")
                assert route == "''${{" + helper_route + "}}", (name, route)
            # The build route has a deliberate Foundry override before the
            # ordinary matrix.ghRunner fallback. Keep both original routes.
            build_route = re.sub(r"\s+", "", jobs["build"]["runs-on"])
            assert build_route.endswith("||matrix.ghRunner}}")
            assert "matrix.name=='foundry'" in build_route
            assert "matrix.system=='aarch64-darwin'" in build_route
            assert "fromJSON(inputs.foundry-darwin-bootstrap-runner)" in build_route
            assert "toJSON(fromJSON(inputs.runners).x86_64-linux)" in jobs["build"]["strategy"]["matrix"]

            # The initial PR comment only runs the sticky-comment action, which
            # calls the GitHub API from actions/github-script: no Nix, host
            # store, kernel or topology need. A caller may restrict
            # `non-nix-runner` for its reference-compute and planning jobs;
            # that restriction must not reach the comment job, which stays on
            # the general self-hosted Linux class.
            comment = jobs["post-initial-comment"]
            assert comment["runs-on"] == ["self-hosted", "linux", "x64"], (
                "post-initial-comment must use the general [self-hosted, linux, x64] class",
                comment["runs-on"],
            )
            comment_steps = [s for s in comment["steps"] if "sticky-comment" in s.get("uses", "")]
            assert len(comment_steps) == 1, comment["steps"]
            # Each split call keeps its own comment.
            assert comment_steps[0]["with"]["key"] == "''${{ inputs.build-systems }}", comment_steps[0]
            assert comment["if"] == "github.event_name == 'pull_request'", comment["if"]
            assert comment["permissions"] == {
                "contents": "read", "issues": "write", "pull-requests": "write"
            }, comment["permissions"]
            # The caller's helper input still places the compute job.
            assert re.sub(r"\s+", "", jobs["compute-mcl-ref"]["runs-on"]) == "''${{" + helper_route + "}}"
            on = flake.get("on", flake.get(True))
            assert json.loads(on["workflow_call"]["inputs"]["non-nix-runner"]["default"]) == [
                "self-hosted", "linux", "x64"
            ]

            PY

            # ---- 2a. LINT FIRES on the over-constrained fixture ------------------
            echo "[t_ci_runs_on_capability] linter FAILS an over-constrained workflow"
            if lint ${fixtures}/over-constrained-runs-on.yml 2>oc.err; then
              cat oc.err >&2
              fail "over-constrained runs-on (bare class + unjustified gpu/v3) was NOT flagged"
            fi
            # It must name each offending job/label, not fail generically.
            grep -q "eph-linux-x64" oc.err   || fail "linter did not flag the bare eph-linux-x64 class"
            grep -q "legacy-class"  oc.err   || fail "linter did not name the legacy-class job"
            grep -q "gpu"           oc.err   || fail "linter did not flag the needless gpu capability"
            grep -q "x86-64-v3"     oc.err   || fail "linter did not flag the needless x86-64-v3 capability"
            grep -q "needless-bare-metal" oc.err || fail "linter did not name the needless-bare-metal job"
            grep -qF "'bare-metal', 'nixos'" oc.err || fail "linter did not flag the needless bare-metal/nixos pin"
            # And it suggests the migration-table label set for the bare class.
            grep -q "self-hosted" oc.err     || fail "linter did not suggest the capability label set"

            # ---- 2b. LINT PASSES the minimal/justified representative matrix -----
            echo "[t_ci_runs_on_capability] linter PASSES a minimal + justified workflow"
            lint ${fixtures}/representative-matrix.yml \
              || fail "a minimal/justified representative matrix was wrongly flagged"

            # ---- 2c. ROUTING: representative matrix resolves to the right sets ---
            echo "[t_ci_runs_on_capability] representative matrix routes correctly (v3/gpu/linux/windows)"
            lint --print-resolved ${fixtures}/representative-matrix.yml > resolved.json
            check_route() { # job -> expected JSON label set (order-insensitive)
              local want="$2"
              jq -e --argjson want "$want" \
                '(($want | sort) as $w | ."representative-matrix.yml" | any(.[]; (sort) == $w))' \
                resolved.json >/dev/null \
                || { cat resolved.json >&2; fail "$1 did not route to $want"; }
            }
            check_route "generic-linux" '["self-hosted","linux","x64"]'
            check_route "v3-only"       '["self-hosted","linux","x64","x86-64-v3"]'
            check_route "gpu"           '["self-hosted","linux","x64","gpu"]'
            check_route "windows"       '["self-hosted","windows","x64"]'
            check_route "kvm"           '["self-hosted","linux","x64","bare-metal"]'

            # ---- 2d. the repo's OWN reusable workflows pass the lint -------------
            # Their runs-on is parameterised (fromJSON(inputs.*)) -> dynamic ->
            # trusted/skipped, so none is over-constrained. (The non-reusable
            # workflows in this repo — ci.yml etc. — still carry bare eph-*
            # classes and are a separate consumer-style migration, out of RC4's
            # reusable-* scope.)
            echo "[t_ci_runs_on_capability] the reusable workflows themselves are clean"
            lint ${workflowsDir}/reusable-*.yml \
              || fail "a nixos-modules reusable workflow has an over-constrained static runs-on"

            # ---- 3. ci.yml test-act asks for an ephemeral nested-capable pool ---
            # The act step needs nested Docker. Only the ephemeral pools offer
            # it (`nested`), and only they carry `ephemeral`. A bare RC4 triple
            # or a retired single-name class must not satisfy this.
            echo "[t_ci_runs_on_capability] ci.yml test-act runs-on includes ephemeral and nested"
            cat > test_act_runs_on.py <<'PY'
            import json, sys, yaml

            REQUIRED = ["self-hosted", "linux", "x64", "ephemeral", "nested"]

            def problems(runs_on):
                labels = [runs_on] if isinstance(runs_on, str) else runs_on
                if not isinstance(labels, list) or not all(isinstance(l, str) for l in labels):
                    return [f"runs-on is not a label list: {runs_on!r}"]
                missing = [l for l in REQUIRED if l not in labels]
                return [f"runs-on {labels} lacks {missing}"] if missing else []

            if sys.argv[1] == "--runs-on":
                found = problems(json.loads(sys.argv[2]))
            else:
                wf = yaml.safe_load(open(sys.argv[1]))
                found = problems(wf["jobs"]["test-act"].get("runs-on"))
            for line in found:
                print(f"test-act: {line}", file=sys.stderr)
            sys.exit(1 if found else 0)
            PY
            python3 test_act_runs_on.py ${workflowsDir}/ci.yml \
              || fail "ci.yml test-act runs-on must include ephemeral and nested"
            python3 test_act_runs_on.py --runs-on '["self-hosted","linux","x64","ephemeral","nested"]' \
              || fail "the required label set itself was refused"
            red() { # name runs-on-json -> must be refused, naming the missing label
              if python3 test_act_runs_on.py --runs-on "$2" 2>red.err; then
                fail "RED '$1' ($2) was accepted"
              fi
              grep -q "lacks" red.err || { cat red.err >&2; fail "RED '$1' was refused for the wrong reason"; }
              echo "[ok] RED $1 refused: $(cat red.err)"
            }
            red "bare RC4 triple" '["self-hosted","linux","x64"]'
            red "retired single-name class" '"eph-linux-x64"'
            red "ephemeral missing" '["self-hosted","linux","x64","nested"]'
            red "nested missing" '["self-hosted","linux","x64","ephemeral"]'

            echo "[t_ci_runs_on_capability][PASS] reusable runs-on are minimal label sets; lint fires on too-narrow, passes minimal; matrix routes right"
            touch $out
          '';
    };
}
