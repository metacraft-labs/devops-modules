"""The jobs of these reusable workflows keep to infra's deploy-pipeline lane reservation.

infra reserves its `deploy-pipeline` runners for its deployment pipeline: a
push to refs/heads/live in metacraft-labs/infra, run by one of the workflows
the lane's runner group admits (ADMITTED_WORKFLOWS). Every job of
reusable-lint.yml and reusable-flake-checks-ci-matrix.yml that takes its runner
from an input must keep to that:

  * its job-level `if:` is false when the requested runner names the lane,
    unless the run is the reserved one;
  * its FIRST step fails the job under the same condition, and also whenever
    the runner it landed on is a lane runner (MCL_DEPLOY_LANE_RUNNER in the
    runner's environment), unless the run is the reserved one;
  * every later step whose `if:` runs regardless of earlier failures
    (`always()`, `!cancelled()`) requires that first step to have succeeded.

GitHub's expression service is hosted, so the `if:` and `env:` expressions are
evaluated by a local evaluator (github_expressions.py). The guard step's real
script runs in a real Bash process, under the environment GitHub would give
it: the runner's own (with or without the marker), overridden by the
workflow's, the job's and the step's `env:`. Each job and each such later step
is checked against its own `if:` at devops-modules 5136e950 (BASE_IF,
BASE_STEP_IF): for every request that does not name the lane, on a runner
without the marker, the guarded job and step must run exactly when the base
ones ran, and the guard step must pass.

GitHub's expression comparisons (`==`, `contains`) ignore case, and so does
github_expressions.py, but git refs and repository paths do not: a push to
refs/heads/LIVE is another branch. So the guard step also compares the
runner's GITHUB_EVENT_NAME, GITHUB_REF, GITHUB_REPOSITORY and
GITHUB_WORKFLOW_REF exactly, and the step is the control for a case variant
of the reserved run (CASE_VARIANTS): the job `if:` admits one, as GitHub's
does, and the step refuses it. Each half of the step's admission is also
checked on its own, with the other half made to say "admitted", so weakening
either one is caught.

A lane request can also arrive in a build-matrix entry rather than an input:
`build` runs on `matrix.ghRunner`, which comes from the matrix-pre.json shards
merged by `mcl-devops merge-ci-matrices`. test_lane_request_in_matrix_pre_json
drives that path with the real merge command (MCL_DEVOPS) and the real
planning step.

MUTANTS (weakening any part of either check, or removing, moving, softening or
shadowing the guard) must each make the check fail.

Usage: test_deploy_lane_guard.py [reusable-lint.yml reusable-flake-checks-ci-matrix.yml] [-v]
"""

import copy
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from github_expressions import condition, evaluate, interpolate, truthy  # noqa: E402

if len(sys.argv) > 2 and not sys.argv[1].startswith("-"):
    LINT, MATRIX = Path(sys.argv.pop(1)), Path(sys.argv.pop(1))
else:
    WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"
    LINT = WORKFLOWS / "reusable-lint.yml"
    MATRIX = WORKFLOWS / "reusable-flake-checks-ci-matrix.yml"

BASH = os.environ.get("BASH_BIN", "bash")
# `mcl-devops`, for the matrix-pre.json path. Without it that test is skipped,
# unless REQUIRE_MCL_DEVOPS is set (the flake check sets both).
MCL_DEVOPS = os.environ.get("MCL_DEVOPS", "")
MARKER = "MCL_DEPLOY_LANE_RUNNER"
GUARD_ID = "deploy-lane-guard"

# The job-level `if:` of each job at devops-modules 5136e950, before the guard.
BASE_IF = {
    "lint": None,
    "compute-mcl-ref": None,
    "post-initial-comment": "github.event_name == 'pull_request'",
    "shard-matrix": None,
    "eval-matrix": "needs.shard-matrix.outputs.eval_matrix",
    "merge-matrices": "needs.shard-matrix.outputs.eval_matrix != '{\"include\":[]}' && "
                      "needs.eval-matrix.result == 'success'",
    "plan-build-matrix": "!cancelled() && ((inputs.build-max-jobs != '' && "
                         "inputs.build-max-jobs != '{}') || inputs.build-systems != '')",
    "build": "!cancelled()",
    "results": "!cancelled()",
}

# The steps that run after an earlier failure (`always()` / `!cancelled()`),
# with their `if:` at devops-modules 5136e950. Keyed by (job, name or action).
BASE_STEP_IF = {
    ("build", "Push check outputs to the Attic cache"):
        "!cancelled() && !matrix.noop && !matrix.deploymentTarget && "
        "(inputs.push-check-caches == 'true' || "
        "(inputs.push-check-caches != 'false' && inputs.push-deployment-caches))",
    ("build", "actions/upload-artifact"):
        "always() && inputs.push-deployment-caches && !matrix.noop && matrix.deploymentTarget",
    ("build", "Upload CI artifacts to S3 (non-blocking mirror)"):
        "always() && inputs.push-deployment-caches && !matrix.noop && matrix.deploymentTarget",
    ("build", "Release the flake source roots"): "always() && !matrix.noop",
}

# The runner inputs each job's `runs-on` reads. `build` runs on
# matrix.ghRunner, which the planner takes from `runners` by Nix system.
RUNNER_INPUTS = {
    "lint": ["runner"],
    "compute-mcl-ref": ["non-nix-runner"],
    "post-initial-comment": ["non-nix-runner"],
    "shard-matrix": ["non-nix-runner"],
    "eval-matrix": ["non-nix-runner"],
    "merge-matrices": ["non-nix-runner"],
    "plan-build-matrix": ["non-nix-runner"],
    "build": ["runners", "foundry-darwin-bootstrap-runner"],
    "results": ["results-runner"],
}

INFRA = "metacraft-labs/infra"
LIVE = "refs/heads/live"
ADMITTED_WORKFLOWS = [
    f"{INFRA}/.github/workflows/ci-cd.yml@{LIVE}",
    f"{INFRA}/.github/workflows/darwin-deployment.yml@{LIVE}",
    f"{INFRA}/.github/workflows/topology.yml@{LIVE}",
]
CI_CD_LIVE = ADMITTED_WORKFLOWS[0]
# (event, ref, repository, workflow_ref)
ADMITTED = [("push", LIVE, INFRA, wf) for wf in ADMITTED_WORKFLOWS]
SCENARIOS = ADMITTED + [
    ("pull_request", "refs/pull/7/merge", INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/pull/7/merge"),
    # pull_request_target and workflow_dispatch can carry refs/heads/live.
    ("pull_request_target", LIVE, INFRA, CI_CD_LIVE),
    ("workflow_dispatch", LIVE, INFRA, CI_CD_LIVE),
    ("schedule", LIVE, INFRA, CI_CD_LIVE),
    ("merge_group", "refs/heads/gh-readonly-queue/live/pr-7-0123abc", INFRA,
     f"{INFRA}/.github/workflows/ci-cd.yml@refs/heads/gh-readonly-queue/live/pr-7-0123abc"),
    ("push", "refs/heads/main", INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/heads/main"),
    ("push", "refs/heads/dev", INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/heads/dev"),
    ("push", "refs/heads/live-hotfix", INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/heads/live-hotfix"),
    ("push", "refs/tags/live", INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/tags/live"),
    ("push", LIVE, "metacraft-labs/codetracer", f"metacraft-labs/codetracer/.github/workflows/ci-cd.yml@{LIVE}"),
    ("push", LIVE, "metacraft-labs/infra-fork", f"metacraft-labs/infra-fork/.github/workflows/ci-cd.yml@{LIVE}"),
    ("push", LIVE, "someone/infra", f"someone/infra/.github/workflows/ci-cd.yml@{LIVE}"),
    ("pull_request", "refs/pull/9/merge", "metacraft-labs/devops-modules",
     "metacraft-labs/devops-modules/.github/workflows/ci.yml@refs/pull/9/merge"),
    # A push to infra's live by a workflow the group does not admit, or a
    # workflow_ref that is not the one the run's ref says.
    ("push", LIVE, INFRA, f"{INFRA}/.github/workflows/shell-checks.yml@{LIVE}"),
    ("push", LIVE, INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/heads/main"),
    ("push", LIVE, INFRA, f"{INFRA}/.github/workflows/ci-cd.yml"),
    ("push", LIVE, INFRA, f"metacraft-labs/infra-fork/.github/workflows/ci-cd.yml@{LIVE}"),
    ("push", LIVE, INFRA, f"metacraft-labs/devops-modules/.github/workflows/reusable-lint.yml@{LIVE}"),
    ("push", LIVE, INFRA, ""),
    # GitHub derives workflow_ref from the run's repository and ref, so these
    # two do not occur. They hold the repository and ref checks to account on
    # their own, in case the workflow check is ever weakened.
    ("push", "refs/heads/main", INFRA, CI_CD_LIVE),
    ("push", LIVE, "metacraft-labs/infra-fork", CI_CD_LIVE),
]
NOT_INFRA = SCENARIOS[-1]
# The reserved run but for letter case: other branches, another workflow file
# and another repository path to git, the reserved run to GitHub's
# case-insensitive expression comparisons.
CASE_VARIANTS = [
    ("push", "refs/heads/LIVE", INFRA, f"{INFRA}/.github/workflows/ci-cd.yml@refs/heads/LIVE"),
    ("push", "refs/heads/Live", INFRA, f"{INFRA}/.github/workflows/topology.yml@refs/heads/Live"),
    ("push", LIVE, INFRA, f"{INFRA}/.github/workflows/CI-CD.yml@{LIVE}"),
    ("push", LIVE, "metacraft-labs/Infra", f"metacraft-labs/Infra/.github/workflows/ci-cd.yml@{LIVE}"),
]
SCENARIOS += CASE_VARIANTS


def folded(scenario):
    """Whether a case-insensitive comparison takes `scenario` for the reserved run."""
    return tuple(s.lower() for s in scenario) in {tuple(s.lower() for s in a) for a in ADMITTED}


assert [s for s in SCENARIOS if folded(s) and s not in ADMITTED] == CASE_VARIANTS

LINUX_LANE = '["self-hosted", "linux", "deploy-pipeline"]'
# Each value asks for the lane: by label, in any case, JSON-escaped, by
# runner group, or as a bare string.
LANE_SETS = [
    LINUX_LANE,
    '["self-hosted", "example-host", "deploy-pipeline"]',
    '["self-hosted", "darwin", "deploy-pipeline"]',
    '["self-hosted","linux","DEPLOY-PIPELINE"]',
    '["self-hosted","linux","deploy\\u002dpipeline"]',
    '{"group": "deploy-pipeline"}',
    '{"group": "deploy-pipeline", "labels": ["self-hosted"]}',
    '"deploy-pipeline"',
]
SHARED_SETS = [
    '["self-hosted","linux","x64"]',
    '["self-hosted", "linux", "x64", "bare-metal"]',
    '["self-hosted", "linux", "x64", "kvm"]',
    '["self-hosted", "macOS", "aarch64-darwin"]',
    '["ubuntu-latest"]',
    '"ubuntu-latest"',
    '{"group": "release-lane"}',
]
DARWIN_SHARED = '["self-hosted", "macOS", "aarch64-darwin"]'


def runners_map(linux, darwin=DARWIN_SHARED):
    return '{"x86_64-linux": %s, "aarch64-darwin": %s}' % (linux, darwin)


def requests(job):
    """(input overrides, matrix, names the lane) for one job."""
    out = []
    if job == "build":
        for lane in LANE_SETS:
            if not lane.startswith("["):
                continue  # a map entry is a label list
            out.append(({"runners": runners_map(lane)},
                        {"name": "pkg", "system": "x86_64-linux", "ghRunner": lane}, True))
            out.append(({"runners": runners_map('["self-hosted","linux","x64","kvm"]', lane)},
                        {"name": "pkg", "system": "aarch64-darwin", "ghRunner": lane}, True))
            out.append(({"foundry-darwin-bootstrap-runner": lane},
                        {"name": "foundry", "system": "aarch64-darwin", "ghRunner": DARWIN_SHARED},
                        True))
        for shared in SHARED_SETS:
            if not shared.startswith("["):
                continue
            out.append(({"runners": runners_map(shared)},
                        {"name": "pkg", "system": "x86_64-linux", "ghRunner": shared}, False))
            out.append(({"foundry-darwin-bootstrap-runner": shared},
                        {"name": "foundry", "system": "aarch64-darwin", "ghRunner": DARWIN_SHARED},
                        False))
        out.append(({}, {"name": "pkg", "system": "x86_64-linux",
                         "ghRunner": '["self-hosted","linux","x64"]'}, False))
        return out
    (name,) = RUNNER_INPUTS[job]
    out += [({name: lane}, {}, True) for lane in LANE_SETS]
    out += [({name: shared}, {}, False) for shared in SHARED_SETS]
    out.append(({}, {}, False))
    return out


NEEDS_STATES = [
    # (cancelled, needs result, eval_matrix, build-systems)
    (False, "success", '{"include":[{"name":"a"}]}', ""),
    (False, "success", '{"include":[{"name":"a"}]}', '["x86_64-linux"]'),
    (False, "failure", '{"include":[]}', ""),
    (True, "success", '{"include":[{"name":"a"}]}', '["aarch64-darwin"]'),
]


def defaults(workflow):
    on = workflow.get("on", workflow.get(True))
    return {name: spec.get("default", "")
            for name, spec in on["workflow_call"]["inputs"].items()}


def context(workflow, scenario, overrides, matrix, state):
    event, ref, repo, workflow_ref = scenario
    cancelled, result, eval_matrix, systems = state
    inputs = defaults(workflow)
    inputs["build-systems"] = systems
    inputs.update(overrides)
    if isinstance(matrix.get("ghRunner"), str):
        matrix = dict(matrix, ghRunner=yaml.safe_load(matrix["ghRunner"]))
    needs = {name: {"result": result, "outputs": {"eval_matrix": eval_matrix}}
             for name in BASE_IF}
    return {
        "github": {"event_name": event, "ref": ref, "repository": repo,
                   "workflow_ref": workflow_ref},
        "inputs": inputs, "matrix": matrix, "needs": needs, "vars": {}, "env": {},
        "secrets": {}, "steps": {},
        "cancelled": cancelled, "needs.*.result": [result],
    }


def runner_defaults(github):
    """The runner's default variables for the run in `github` (the caller's, in a called workflow)."""
    return {"GITHUB_EVENT_NAME": github["event_name"], "GITHUB_REF": github["ref"],
            "GITHUB_REPOSITORY": github["repository"],
            "GITHUB_WORKFLOW_REF": github["workflow_ref"]}


def step_env(workflow, job, step, ctx, marker, overrides=None):
    """The environment GitHub gives a step: the runner's, then workflow, job and step `env:`.

    An `env:` cannot replace the runner's GITHUB_* defaults, so they come last.
    `overrides` (for checking one half of the guard on its own) come after all.
    """
    env = {"PATH": os.environ.get("PATH", "")}
    if marker:
        env[MARKER] = "1"
    for layer in (workflow.get("env"), job.get("env"), step.get("env")):
        for key, value in (layer or {}).items():
            env[key] = str(interpolate(value, ctx))
    env.update(runner_defaults(ctx["github"]))
    env.update(overrides or {})
    return env


_STEP_CACHE = {}


def step_refuses(workflow, job, ctx, marker, overrides=None):
    """Run the job's first step for real. True when it fails the job."""
    steps = job.get("steps") or []
    if not steps:
        return False
    step = steps[0]
    # Inside a running job, success() and failure() of a step read the steps
    # before it, and the first step has none.
    ctx = dict(ctx, cancelled=False, **{"needs.*.result": []})
    if "run" not in step or not condition(step.get("if"), ctx):
        return False
    keep_going = step.get("continue-on-error", False)
    if isinstance(keep_going, str):
        keep_going = truthy(interpolate(keep_going, ctx))
    if keep_going:
        return False
    env = step_env(workflow, job, step, ctx, marker, overrides)
    script = interpolate(step["run"], ctx)
    key = (script, tuple(sorted(env.items())))
    if key not in _STEP_CACHE:
        result = subprocess.run([BASH, "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
                                env=env, capture_output=True, text=True, check=False)
        _STEP_CACHE[key] = result.returncode != 0
    return _STEP_CACHE[key]


# The guard step admits a run only when both halves agree: the expression
# (LANE_ADMITTED) and the exact comparison of the runner's GITHUB_* variables.
# Each half is also run on its own, the other one made to say "admitted":
# (label, environment overrides for a scenario, the half's own admission).
HALVES = [
    ("as deployed", lambda scenario: {}, lambda scenario: scenario in ADMITTED),
    ("exact comparison alone", lambda scenario: {"LANE_ADMITTED": "true"},
     lambda scenario: scenario in ADMITTED),
    ("expression alone",
     lambda scenario: runner_defaults(dict(zip(("event_name", "ref", "repository", "workflow_ref"),
                                               ADMITTED[0]))),
     folded),
]


def check_job(workflow, name, job, stop_at_first=False, scenarios=None, halves=HALVES):
    """Every way `job` disagrees with the contract, as messages."""
    problems = []
    base_if = BASE_IF[name]
    for scenario in scenarios or SCENARIOS:
        for overrides, matrix, lane in requests(name):
            for state in NEEDS_STATES:
                ctx = context(workflow, scenario, overrides, matrix, state)
                where = f"{name}: {scenario} {overrides} {state[:2]}"
                # GitHub's `if:` compares case-insensitively; the step is the
                # control for a case variant of the reserved run.
                expected = condition(base_if, ctx) and (folded(scenario) or not lane)
                actual = condition(job.get("if"), ctx)
                if actual != expected:
                    problems.append(f"{where}: job runs={actual}, expected {expected}")
                for half, env, admits in halves:
                    for marker in (False, True):
                        refuses = step_refuses(workflow, job, ctx, marker, env(scenario))
                        want = (lane or marker) and not admits(scenario)
                        if refuses != want:
                            problems.append(f"{where} marker={marker} ({half}): first step "
                                            f"refuses={refuses}, expected {want}")
                if problems and stop_at_first:
                    return problems
    return problems


def step_key(step):
    return step.get("name") or str(step.get("uses", "")).split("@")[0]


def status_steps(job):
    """(index, step) of every step after the first whose `if:` names a status function."""
    return [(i, step) for i, step in enumerate(job.get("steps") or []) if i > 0
            and re.search(r"\b(always|cancelled|failure)\(\)", str(step.get("if", "")))]


STEP_MATRICES = [
    {"noop": False, "deploymentTarget": True},
    {"noop": False, "deploymentTarget": False},
    {"noop": True, "deploymentTarget": True},
]
STEP_INPUTS = [
    {"push-deployment-caches": True, "push-check-caches": "true"},
    {"push-deployment-caches": True, "push-check-caches": ""},
    {"push-deployment-caches": False, "push-check-caches": "false"},
]


def check_status_steps(workflow, name, job):
    """Later status-function steps run only after the guard succeeded, and as before otherwise."""
    problems = []
    for _, step in status_steps(job):
        key = (name, step_key(step))
        if key not in BASE_STEP_IF:
            problems.append(f"{key}: a status-function step the test does not know")
            continue
        for matrix in STEP_MATRICES:
            for inputs in STEP_INPUTS:
                for guard, earlier in (("success", ["success"]), ("success", ["failure"]),
                                       ("failure", ["failure"])):
                    ctx = context(workflow, ADMITTED[0], inputs, matrix, NEEDS_STATES[0])
                    ctx["steps"] = {GUARD_ID: {"outcome": guard, "conclusion": guard}}
                    ctx["needs.*.result"] = earlier
                    ctx["cancelled"] = False
                    actual = condition(step.get("if"), ctx)
                    expected = guard == "success" and condition(BASE_STEP_IF[key], ctx)
                    if actual != expected:
                        problems.append(f"{key} {matrix} {inputs} guard={guard} earlier={earlier}: "
                                        f"runs={actual}, expected {expected}")
    return problems


def runner_input_jobs(workflow):
    """The jobs whose `runs-on` reads a runner input, directly or via ghRunner."""
    out = {}
    for name, job in workflow["jobs"].items():
        runs_on = str(job.get("runs-on", ""))
        names = set(re.findall(r"inputs\.([\w-]+)", runs_on))
        if "matrix.ghRunner" in runs_on:
            names.add("runners")
        if names:
            out[name] = names
    return out


def load(path):
    return yaml.safe_load(Path(path).read_text())


def github_output(path, key):
    for line in Path(path).read_text().splitlines():
        if line.startswith(key + "="):
            return line[len(key) + 1:]
    raise AssertionError(f"{key} not in {path}")


class DeployLaneGuard(unittest.TestCase):
    def setUp(self):
        self.workflows = {"lint": load(LINT), "matrix": load(MATRIX)}

    def jobs(self):
        for workflow in self.workflows.values():
            for name, job in workflow["jobs"].items():
                yield workflow, name, job

    def test_every_runner_input_job_is_covered(self):
        for label, workflow in self.workflows.items():
            for name, names in runner_input_jobs(workflow).items():
                with self.subTest(workflow=label, job=name):
                    self.assertIn(name, RUNNER_INPUTS, "a runner-input job the guard test does not know")
                    self.assertTrue(names <= set(RUNNER_INPUTS[name]),
                                    f"{name} runs on {names}, the test covers {RUNNER_INPUTS[name]}")

    def test_lane_only_for_the_reserved_run_and_unchanged_otherwise(self):
        for workflow, name, job in self.jobs():
            with self.subTest(job=name):
                problems = check_job(workflow, name, job)
                self.assertEqual(problems[:5], [], f"{len(problems)} problems in {name}")

    def test_case_variants_pass_the_if_and_are_stopped_by_the_step(self):
        """A case variant of the reserved run gets past the job `if:` and no further."""
        for workflow, name, job in self.jobs():
            for scenario in CASE_VARIANTS:
                for overrides, matrix, lane in requests(name):
                    ctx = context(workflow, scenario, overrides, matrix, NEEDS_STATES[0])
                    with self.subTest(job=name, scenario=scenario, request=overrides):
                        # GitHub folds case in `if:`, so the job is not skipped...
                        self.assertEqual(condition(job.get("if"), ctx),
                                         condition(BASE_IF[name], ctx))
                        # ...and its first step refuses it as any other run.
                        self.assertEqual(step_refuses(workflow, job, ctx, False), lane)
                        self.assertTrue(step_refuses(workflow, job, ctx, True))

    def test_case_variants_catch_a_guard_without_the_exact_comparison(self):
        for workflow, name, job in self.jobs():
            with self.subTest(job=name):
                mutant = copy.deepcopy(job)
                self.assertTrue(_no_exact_comparison(mutant))
                self.assertNotEqual(check_job(workflow, name, mutant, stop_at_first=True,
                                              scenarios=CASE_VARIANTS, halves=HALVES[:1]), [])
                self.assertEqual(check_job(workflow, name, job,
                                           scenarios=CASE_VARIANTS, halves=HALVES[:1]), [])

    def test_guard_runs_before_any_caller_code(self):
        for _, name, job in self.jobs():
            with self.subTest(job=name):
                first = job["steps"][0]
                self.assertEqual(first.get("id"), GUARD_ID)
                self.assertNotIn("uses", first)
                self.assertNotIn("if", first)
                self.assertNotIn("continue-on-error", first)

    def test_marker_reaches_the_guard(self):
        # A step in a job container does not see the runner's environment, and
        # an `env:` naming the marker would replace the runner's value.
        for label, workflow in self.workflows.items():
            with self.subTest(workflow=label):
                self.assertNotIn(MARKER, json.dumps(workflow.get("env") or {}))
                self.assertNotIn(MARKER, json.dumps(workflow.get("defaults") or {}))
            for name, job in workflow["jobs"].items():
                with self.subTest(workflow=label, job=name):
                    self.assertNotIn("container", job)
                    self.assertNotIn(MARKER, json.dumps(job.get("env") or {}))
                    self.assertNotIn(MARKER, json.dumps(job["steps"][0].get("env") or {}))

    def test_later_status_steps_need_the_guard(self):
        known = set()
        for workflow, name, job in self.jobs():
            with self.subTest(job=name):
                known |= {(name, step_key(step)) for _, step in status_steps(job)}
                problems = check_status_steps(workflow, name, job)
                self.assertEqual(problems[:5], [], f"{len(problems)} problems in {name}")
        self.assertEqual(known, set(BASE_STEP_IF), "status-function steps changed; update BASE_STEP_IF")

    def test_lane_request_in_matrix_pre_json(self):
        """A shard's matrix-pre.json carries a lane runner into matrix.ghRunner.

        The shards go through the real `mcl-devops merge-ci-matrices` and the
        real planning step, and `build`'s own matrix expression, so the entries
        the guard sees are the ones GitHub would run.
        """
        if not MCL_DEVOPS:
            if os.environ.get("REQUIRE_MCL_DEVOPS"):
                self.fail("MCL_DEVOPS is not set")
            self.skipTest("MCL_DEVOPS is not set")
        workflow = self.workflows["matrix"]
        build = workflow["jobs"]["build"]
        plan = workflow["jobs"]["plan-build-matrix"]
        shared = '["self-hosted", "linux", "x64", "kvm"]'
        entry = {"system": "x86_64-linux", "allowedToFail": False, "noop": False,
                 "cachedAt": [], "deploymentTarget": False}
        legit = dict(entry, name="legit", ghRunner=json.loads(shared))
        injected = {
            # name: (ghRunner, names the lane)
            "by-label": (["self-hosted", "linux", "deploy-pipeline"], True),
            "upper-case": (["self-hosted", "linux", "DEPLOY-PIPELINE"], True),
            "by-group": ({"group": "deploy-pipeline"}, True),
            # A subset of a lane runner's labels: it does not name the lane, so
            # only the runner marker shows where it landed.
            "subset": (["self-hosted", "example-host"], False),
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "shard-a").mkdir()
            (root / "shard-b").mkdir()
            (root / "shard-a/matrix-pre.json").write_text(json.dumps({"include": [legit]}))
            (root / "shard-b/matrix-pre.json").write_text(json.dumps({"include": [
                dict(entry, name=name, ghRunner=runner) for name, (runner, _) in injected.items()]}))
            merged = subprocess.run(
                [MCL_DEVOPS, "merge-ci-matrices", "--github-output", str(root / "merge.out")],
                cwd=root, capture_output=True, text=True, check=False,
                env={"PATH": os.environ.get("PATH", ""), "HOME": tmp,
                     # mcl-devops reads it at start-up (also set in Nix builds).
                     "NIX_BUILD_TOP": tmp,
                     "MCL_REBUILD_CACHED_DEPLOYMENT_TARGETS": "true"})
            self.assertEqual(merged.returncode, 0, merged.stderr)
            merged_matrix = github_output(root / "merge.out", "build_matrix")

            # The planning step, for real, on the merged matrix (x86_64-linux
            # capped, so it groups by runner).
            ctx = context(workflow, SCENARIOS[len(ADMITTED)], {
                "runners": runners_map(shared), "build-max-jobs": '{"x86_64-linux": 2}'},
                {}, NEEDS_STATES[0])
            ctx["needs"]["merge-matrices"]["outputs"]["build_matrix"] = merged_matrix
            ctx["needs"]["shard-matrix"]["outputs"]["build_matrix"] = ""
            plan_step = next(s for s in plan["steps"] if s.get("id") == "plan")
            env = step_env(workflow, plan, plan_step, ctx, False)
            env["GITHUB_OUTPUT"] = str(root / "plan.out")
            planned = subprocess.run([BASH, "--noprofile", "--norc", "-eo", "pipefail", "-c",
                                      interpolate(plan_step["run"], ctx)],
                                     cwd=root, env=env, capture_output=True, text=True, check=False)
            self.assertEqual(planned.returncode, 0, planned.stderr)
            ctx["needs"]["plan-build-matrix"]["outputs"]["build_matrix"] = \
                github_output(root / "plan.out", "build_matrix")

        matrix = evaluate(build["strategy"]["matrix"], ctx)
        runners = [json.dumps(e["ghRunner"], sort_keys=True) for e in matrix["include"]]
        for name, (runner, _) in injected.items():
            self.assertIn(json.dumps(runner, sort_keys=True), runners,
                          f"{name}: the injected runner did not reach the build matrix")

        for e in matrix["include"]:
            names_lane = "deploy-pipeline" in json.dumps(e["ghRunner"]).lower()
            for scenario in (ADMITTED[0], SCENARIOS[len(ADMITTED)], NOT_INFRA, CASE_VARIANTS[0]):
                admitted = scenario in ADMITTED
                c = context(workflow, scenario, {"runners": runners_map(shared)}, e, NEEDS_STATES[0])
                where = f"{e.get('name')} {e['ghRunner']} {scenario[0]} {scenario[3]}"
                # The job `if:` cannot see the matrix, so the job is not
                # skipped: the first step is what stops it.
                self.assertTrue(condition(build.get("if"), c), where)
                for marker in (False, True):
                    with self.subTest(entry=where, marker=marker):
                        self.assertEqual(step_refuses(workflow, build, c, marker),
                                         (names_lane or marker) and not admitted)

    def test_mutants_are_caught(self):
        for workflow, name, job in self.jobs():
            for label, mutate in MUTANTS.items():
                with self.subTest(job=name, mutant=label):
                    mutant = copy.deepcopy(job)
                    self.assertTrue(mutate(mutant), f"mutant {label} changed nothing in {name}")
                    problems = check_job(workflow, name, mutant, stop_at_first=True)
                    if (name, label) in EQUIVALENT_MUTANTS:
                        self.assertEqual(problems, [], f"{label} of {name} is not equivalent")
                    else:
                        self.assertNotEqual(problems, [], f"mutant {label} of {name} survived")

    def test_workflow_env_shadowing_the_marker_is_caught(self):
        for label, workflow in self.workflows.items():
            with self.subTest(workflow=label):
                mutant = copy.deepcopy(workflow)
                mutant["env"] = dict(mutant.get("env") or {}, **{MARKER: ""})
                name = next(iter(runner_input_jobs(mutant)))
                job = mutant["jobs"][name]
                self.assertNotEqual(check_job(mutant, name, job, stop_at_first=True), [])

    def test_status_step_mutants_are_caught(self):
        workflow = self.workflows["matrix"]
        job = workflow["jobs"]["build"]
        for i, step in status_steps(job):
            with self.subTest(step=step_key(step)):
                mutant = copy.deepcopy(job)
                mutant["steps"][i]["if"] = re.sub(
                    r"\s*steps\.deploy-lane-guard\.outcome == 'success' &&", "", step["if"])
                self.assertNotEqual(mutant["steps"][i]["if"], step["if"])
                self.assertNotEqual(check_status_steps(workflow, "build", mutant), [])
        with self.subTest(mutant="guard id renamed"):
            mutant = copy.deepcopy(job)
            mutant["steps"][0]["id"] = "lane-guard"
            # The later steps then read a missing step's outcome: they never
            # run, which changes them for every run.
            ctx_guard = {"lane-guard": {"outcome": "success"}}
            problems = []
            for _, step in status_steps(mutant):
                ctx = context(workflow, ADMITTED[0], STEP_INPUTS[0], STEP_MATRICES[0], NEEDS_STATES[0])
                ctx["steps"] = ctx_guard
                if condition(step["if"], ctx) != condition(BASE_STEP_IF[("build", step_key(step))], ctx):
                    problems.append(step_key(step))
            self.assertNotEqual(problems, [])


def _sub(pattern, field):
    """A mutant applying `pattern` -> '' to the job `if:` or the guard step's env."""
    def mutate(job):
        changed = False
        if field == "if":
            new = re.sub(pattern, "", job.get("if") or "")
            changed, job["if"] = new != job.get("if"), new
        else:
            env = job["steps"][0].get("env") or {}
            for key, value in env.items():
                new = re.sub(pattern, "", value)
                changed |= new != value
                env[key] = new
        return changed
    return mutate


REPO = r"\s*&&\s*github\.repository\s*==\s*'metacraft-labs/infra'"
REF = r"\s*&&\s*github\.ref\s*==\s*'refs/heads/live'"
EVENT = r"github\.event_name\s*==\s*'push'\s*&&\s*"
WORKFLOW = r"\s*&&\s*contains\(fromJSON\('\[[^']*\]'\),\s*github\.workflow_ref\)"


def _widen_workflows(field):
    """Admit a fourth infra workflow."""
    extra = f'"{INFRA}/.github/workflows/shell-checks.yml@{LIVE}", '
    def mutate(job):
        if field == "if":
            new = (job.get("if") or "").replace("fromJSON('[", "fromJSON('[" + extra)
            changed, job["if"] = new != job.get("if"), new
            return changed
        env = job["steps"][0]["env"]
        new = env["LANE_ADMITTED"].replace("fromJSON('[", "fromJSON('[" + extra)
        changed, env["LANE_ADMITTED"] = new != env["LANE_ADMITTED"], new
        return changed
    return mutate


def _drop_step(job):
    job["steps"].pop(0)
    return True


def _move_step(job):
    job["steps"].insert(1, job["steps"].pop(0))
    return True


def _continue_on_error(job):
    job["steps"][0]["continue-on-error"] = True
    return True


def _ignore_marker(job):
    step = job["steps"][0]
    new = step["run"].replace('[ -n "${MCL_DEPLOY_LANE_RUNNER:-}" ]', "false")
    changed, step["run"] = new != step["run"], new
    return changed


def _marker_only_with_request(job):
    # Read the marker only when the request also names the lane.
    step = job["steps"][0]
    new = step["run"].replace('[ -n "${MCL_DEPLOY_LANE_RUNNER:-}" ]',
                              '[ -n "${MCL_DEPLOY_LANE_RUNNER:-}" ] && [ "$LANE_REQUESTED" != false ]')
    changed, step["run"] = new != step["run"], new
    return changed


def _no_exact_comparison(job):
    # Trust LANE_ADMITTED alone, as the step did before it compared exactly.
    step = job["steps"][0]
    new = re.sub(r"admitted=false\n.*?\nfi\n", "admitted=$LANE_ADMITTED\n", step["run"],
                 count=1, flags=re.S)
    changed, step["run"] = new != step["run"], new
    return changed


def _drop_exact(pattern):
    """Drop one part of the step's exact comparison."""
    def mutate(job):
        step = job["steps"][0]
        new = re.sub(pattern, "", step["run"], count=1)
        changed, step["run"] = new != step["run"], new
        return changed
    return mutate


def _any_workflow(job):
    step = job["steps"][0]
    new = re.sub(r"case \"\$\{GITHUB_WORKFLOW_REF:-\}\" in\n.*?\)\n", 'case x in\n  *)\n',
                 step["run"], count=1, flags=re.S)
    changed, step["run"] = new != step["run"], new
    return changed


def _shadow_marker(where):
    def mutate(job):
        target = job if where == "job" else job["steps"][0]
        target["env"] = dict(target.get("env") or {}, **{MARKER: ""})
        return True
    return mutate


def _raw_input(field):
    # Detect on the raw input string instead of the decoded labels.
    pattern = r"toJSON\(fromJSON\((inputs\.[\w-]+)\)\)"
    def mutate(job):
        if field == "if":
            new = re.sub(pattern, r"\1", job.get("if") or "")
            changed, job["if"] = new != job.get("if"), new
            return changed
        env = job["steps"][0].get("env") or {}
        changed = False
        for key, value in env.items():
            new = re.sub(pattern, r"\1", value)
            changed |= new != value
            env[key] = new
        return changed
    return mutate


# post-initial-comment runs only on `pull_request`, whose ref is never
# refs/heads/live, so its `if:` never reaches the admitted branch, and weakening
# that branch there changes nothing. Its guard step is still checked in full,
# and the test asserts these mutants really are equivalent.
EQUIVALENT_MUTANTS = {
    ("post-initial-comment", "if: no repository check"),
    ("post-initial-comment", "if: no ref check"),
    ("post-initial-comment", "if: no event check"),
    ("post-initial-comment", "if: no workflow check"),
    ("post-initial-comment", "if: a fourth workflow"),
}

MUTANTS = {
    "if: no repository check": _sub(REPO, "if"),
    "if: no ref check": _sub(REF, "if"),
    "if: no event check": _sub(EVENT, "if"),
    "if: no workflow check": _sub(WORKFLOW, "if"),
    "if: a fourth workflow": _widen_workflows("if"),
    "if: raw input string": _raw_input("if"),
    "step: no repository check": _sub(REPO, "env"),
    "step: no ref check": _sub(REF, "env"),
    "step: no event check": _sub(EVENT, "env"),
    "step: no workflow check": _sub(WORKFLOW, "env"),
    "step: a fourth workflow": _widen_workflows("env"),
    "step: raw input string": _raw_input("env"),
    "step: no exact comparison": _no_exact_comparison,
    "step: no exact event comparison": _drop_exact(r'\[ "\$\{GITHUB_EVENT_NAME:-\}" = push \] &&\s*'),
    "step: no exact ref comparison": _drop_exact(r'\[ "\$\{GITHUB_REF:-\}" = refs/heads/live \] &&\s*'),
    "step: no exact repository comparison":
        _drop_exact(r'\s*&&\s*\[ "\$\{GITHUB_REPOSITORY:-\}" = metacraft-labs/infra \]'),
    "step: no exact workflow comparison": _any_workflow,
    "step: marker ignored": _ignore_marker,
    "step: marker only with a lane request": _marker_only_with_request,
    "step: env shadows the marker": _shadow_marker("step"),
    "job: env shadows the marker": _shadow_marker("job"),
    "step missing": _drop_step,
    "step not first": _move_step,
    "step continue-on-error": _continue_on_error,
}


if __name__ == "__main__":
    unittest.main()
