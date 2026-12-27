#!/usr/bin/env python3
"""Contract test: reusable-recorder-ci.yml mints a scoped, read-only token and can install repro.

Newer versions of setup-dev-env refuse a gh-token that comes without
`repositories`, reads anything outside that list, or can write. So the token is
minted for exactly the list that setup-dev-env is given, with `contents: read`
alone, and an empty list, which would mint a token for every repository, is
refused first.

A caller whose `just` recipes call `repro` asks for the install. It is off by
default, comes before the first recipe that needs it, and cannot fail
unnoticed. `just test` is the only step that builds and tests the recorder; the
prepare recipe may build what it needs. Lint and Test always run, and their
failure fails the job.

The token action and every action of metacraft-github-actions are named by a
full commit.

Linux arm64 is a job of its own for a public calling repository. It names no
secret, its own token can only read, and its steps are those of `lint-and-test`
without the token and the log mirror.

Usage: test_reusable_recorder_ci_token.py [WORKFLOW]
Without WORKFLOW it checks this repository's file. After the file passes, each
negative control weakens it in memory and must be refused.
"""

from __future__ import annotations

import copy
import os
import re
import subprocess
import sys
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github/workflows/reusable-recorder-ci.yml"
GUARD = "Refuse an empty repository list"
LIST_EXPR = "${{ inputs.repositories }}"
TOKEN_EXPR = "${{ steps.app-token.outputs.token }}"
MINT = "actions/create-github-app-token@"
SETUP = "metacraft-labs/metacraft-github-actions/setup-dev-env@"
REPRO = "metacraft-labs/metacraft-github-actions/setup-reprobuild@"
PINNED = ("actions/", "metacraft-labs/")
RECIPES = ("dev-exec just lint", "dev-exec just test")
MIRROR = "metacraft-labs/metacraft-github-actions/mirror-artifacts-s3@"
MAIN = "lint-and-test"
ARM = "lint-and-test-linux-arm64"
CHOOSE = "choose-linux-arm64"
PUBLIC = "github.event.repository.visibility == 'public'"
CHOOSER = {
    "if": PUBLIC,
    "permissions": {"contents": "read"},
    "uses": "metacraft-labs/devops-modules/.github/workflows/reusable-choose-runner.yml",
    "with": {"preferred": "ubuntu-24.04-arm", "fallback": '["self-hosted","linux","arm64"]'},
}
EMPTY = ("", " ", "\n", ",", " ,\n, ")


def run_guard(script: str, repositories: str) -> tuple[int, str]:
    env = {"PATH": os.environ.get("PATH", ""), "REPOSITORIES": repositories}
    run = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)
    return run.returncode, run.stdout + run.stderr


def minted_names(text: str) -> list[str]:
    """How create-github-app-token splits `repositories`: newlines and commas, not spaces."""
    return [name.strip() for name in re.split(r"[\n,]", text) if name.strip()]


def accepted_names(text: str) -> list[str]:
    """How setup-dev-env splits it: any whitespace and commas."""
    return [name for name in re.split(r"[\s,]+", text) if name]


def repro_errors(workflow: dict) -> list[str]:
    errors: list[str] = []
    switch = (workflow.get(True) or workflow["on"])["workflow_call"]["inputs"].get("install-repro", {})
    if switch.get("type") != "boolean" or switch.get("default") is not False:
        errors.append(f"install-repro defaults to {switch.get('default')!r}")
    steps = [step for spec in workflow["jobs"].values() for step in spec.get("steps", [])]
    runs = [str(step.get("run", "")).strip() for step in steps]
    installs = [i for i, step in enumerate(steps) if str(step.get("uses", "")).startswith(REPRO)]
    if len(installs) != 1:
        return errors + [f"expected one setup-reprobuild, found {len(installs)}"]
    install = steps[installs[0]]
    if install.get("if") != "inputs.install-repro" or install.get("continue-on-error"):
        errors.append("the repro install can be skipped or fail unnoticed")
    if install["with"].get("gh-token") != TOKEN_EXPR:
        errors.append("setup-reprobuild does not get the token minted here")
    for name, spec in workflow["jobs"].items():
        if "if" in spec or "continue-on-error" in spec:
            errors.append(f"job {name!r} can be skipped or fail unnoticed")
    for step, run in zip(steps, runs):
        if run in RECIPES and set(step) != {"name", "run"}:
            errors.append(f"{run!r} has more than a name and a command: {sorted(step)}")
    for recipe in RECIPES:
        if runs.count(recipe) != 1:
            errors.append(f"{recipe!r} is not run exactly once")
        elif runs.index(recipe) < installs[0]:
            errors.append(f"{recipe!r} runs before repro is installed")
    for run in runs:
        if re.search(r"\bcargo\b|\bjust build\b|\brepro (build|test)\b", run):
            errors.append(f"a step builds or tests beside `just test`: {run!r}")
    return errors


def arm_steps(steps: list[dict]) -> list[dict]:
    """The steps of `lint-and-test` as the Linux arm64 job runs them."""
    expected = []
    for step in copy.deepcopy(steps):
        uses = str(step.get("uses", ""))
        if step.get("name") == GUARD or uses.startswith((MINT, MIRROR)):
            continue
        if uses.startswith(SETUP):
            step["with"] = {key: step["with"][key] for key in ("env-flavor", "token-owner")}
        elif uses.startswith(REPRO):
            del step["with"]
        elif uses.startswith("actions/upload-artifact@"):
            step["with"]["name"] = "test-logs-linux-arm64"
        expected.append(step)
    return expected


def arm_errors(workflow: dict) -> list[str]:
    errors: list[str] = []
    jobs = workflow["jobs"]
    if set(jobs) != {MAIN, CHOOSE, ARM}:
        return [f"unexpected jobs: {sorted(jobs)}"]
    default = (workflow.get(True) or workflow["on"])["workflow_call"]["inputs"]["runners"]["default"]
    if any({"linux", "arm64"} <= set(labels) for labels in yaml.safe_load(default)):
        errors.append("the default runners name Linux arm64, which has its own job")
    # `env`, `defaults` or `permissions` of the workflow would reach every job.
    if {"on" if key is True else key for key in workflow} != {"name", "on", "jobs"}:
        errors.append(f"unexpected keys in the workflow: {sorted(map(str, workflow))}")
    path, _, commit = str(jobs[CHOOSE].get("uses", "")).partition("@")
    if {**jobs[CHOOSE], "uses": path} != CHOOSER or not re.fullmatch(r"[0-9a-f]{40}", commit):
        errors.append(f"the runner is chosen by {jobs[CHOOSE]}")
    arm = jobs[ARM]
    if arm.get("if") != PUBLIC:
        errors.append(f"job {ARM!r} is not limited to public repositories")
    if arm.get("permissions") != {"contents": "read"}:
        errors.append(f"job {ARM!r} has the permissions {arm.get('permissions')}")
    if re.search(r"\bsecrets\b|github\.token|app-token", str(arm)):
        errors.append(f"job {ARM!r} names a secret or a token")
    if set(arm) != {"name", "if", "needs", "permissions", "runs-on", "timeout-minutes", "steps"}:
        errors.append(f"unexpected keys in job {ARM!r}: {sorted(arm)}")
    if arm.get("needs") != CHOOSE or arm.get("runs-on") != "${{ fromJSON(needs.choose-linux-arm64.outputs.runs_on) }}":
        errors.append(f"job {ARM!r} does not run on the chosen runner")
    if arm.get("steps") != arm_steps(jobs[MAIN]["steps"]):
        errors.append(f"the steps of {ARM!r} are not those of {MAIN!r}")
    return errors


def validate(text: str) -> list[str]:
    """The rules of `lint-and-test`; `arm_errors` holds those of Linux arm64."""
    try:
        workflow = yaml.safe_load(text)
    except yaml.YAMLError as error:
        return [f"not YAML: {error}"]
    workflow["jobs"] = {name: spec for name, spec in workflow["jobs"].items() if name not in (CHOOSE, ARM)}
    errors = repro_errors(workflow)
    default = str(
        (workflow.get(True) or workflow["on"])["workflow_call"]["inputs"].get("repositories", {}).get("default", "")
    )
    if not minted_names(default):
        errors.append("the default repository list is empty")
    if minted_names(default) != accepted_names(default):
        errors.append(f"the token and setup-dev-env read the default differently: {default!r}")

    steps = [(job, step) for job, spec in workflow["jobs"].items() for step in spec.get("steps", [])]
    for uses in (str(step.get("uses", "")) for _, step in steps):
        if uses.startswith(PINNED) and not re.fullmatch(r"[^@]+@[0-9a-f]{40}", uses):
            errors.append(f"not named by a full commit: {uses}")
    mints = [i for i, (_, step) in enumerate(steps) if str(step.get("uses", "")).startswith(MINT)]
    setups = [i for i, (_, step) in enumerate(steps) if str(step.get("uses", "")).startswith(SETUP)]
    if len(mints) != 1 or len(setups) != 1:
        return errors + [f"expected one token and one setup-dev-env, found {len(mints)} and {len(setups)}"]
    mint, setup = steps[mints[0]][1], steps[setups[0]][1]

    given = mint["with"]
    if given.get("repositories") != LIST_EXPR:
        errors.append(f"the token is minted for {given.get('repositories')!r}")
    if given.get("owner") != "metacraft-labs":
        errors.append(f"the token is minted under {given.get('owner')!r}")
    permissions = {key: value for key, value in given.items() if key.startswith("permission-")}
    if permissions != {"permission-contents": "read"}:
        errors.append(f"the token's permissions are {permissions}")
    if mint.get("id") != "app-token" or setup["with"].get("gh-token") != TOKEN_EXPR:
        errors.append("setup-dev-env does not get the token minted here")
    if setup["with"].get("repositories") != LIST_EXPR:
        errors.append(f"setup-dev-env is told {setup['with'].get('repositories')!r}")

    job, guard = steps[mints[0] - 1] if mints[0] else ("", {})
    if guard.get("name") != GUARD or job != steps[mints[0]][0]:
        return errors + ["the step before the token does not refuse an empty list"]
    if set(guard) != {"name", "shell", "env", "run"} or guard["shell"] != "bash":
        errors.append(f"unexpected guard step keys: {sorted(guard)}")
    if guard.get("env") != {"REPOSITORIES": LIST_EXPR} or "${{" in guard["run"]:
        errors.append("the guard does not read the list through its environment")
    for value in EMPTY:
        code, out = run_guard(guard["run"], value)
        if code == 0 or "::error::" not in out:
            errors.append(f"accepts the empty list {value!r}: rc={code} {out.strip()[:120]!r}")
    for value in (default, "a", "a,b"):
        code, out = run_guard(guard["run"], value)
        if code != 0:
            errors.append(f"refuses the list {value!r}: rc={code} {out.strip()[:120]!r}")
    return errors


CONTROLS = (
    ("token for every repository", f"          repositories: {LIST_EXPR}\n          permission-contents: read\n",
     "          permission-contents: read\n"),
    ("token that can write", "permission-contents: read", "permission-contents: write"),
    ("token with all permissions", "          permission-contents: read\n", ""),
    ("a second permission", "          permission-contents: read\n",
     "          permission-contents: read\n          permission-actions: read\n"),
    ("setup-dev-env without the list", f"          repositories: {LIST_EXPR}\n          token-owner:",
     "          token-owner:"),
    ("setup-dev-env with another list", f"          repositories: {LIST_EXPR}\n          token-owner:",
     "          repositories: codetracer\n          token-owner:"),
    ("space-separated default", "          codetracer-trace-format\n          codetracer-trace-format-nim\n",
     "          codetracer-trace-format codetracer-trace-format-nim\n"),
    ("empty default", "        default: |\n          codetracer-trace-format\n          codetracer-trace-format-nim\n",
     "        default: ''\n"),
    ("guard that passes everything", "            exit 1\n", "            exit 0\n"),
    ("guard that can be skipped", f"      - name: {GUARD}\n", f"      - name: {GUARD}\n        if: false\n"),
    ("repro on by default", "        type: boolean\n        default: false\n", "        type: boolean\n        default: true\n"),
    ("repro install that never runs", "        if: inputs.install-repro\n", "        if: false\n"),
    ("repro install that may fail", "        if: inputs.install-repro\n",
     "        if: inputs.install-repro\n        continue-on-error: true\n"),
    ("a test step that never runs", "        run: dev-exec just test\n", "        if: false\n        run: dev-exec just test\n"),
    ("a lint step whose failure is ignored", "        run: dev-exec just lint\n",
     "        continue-on-error: true\n        run: dev-exec just lint\n"),
    ("a job whose failure is ignored", "    runs-on: ${{ matrix.runner }}\n",
     "    runs-on: ${{ matrix.runner }}\n    continue-on-error: true\n"),
    ("a direct build beside just test", "      - name: Lint\n",
     "      - name: Build\n        run: dev-exec just build\n\n      - name: Lint\n"),
    ("setup-dev-env by branch", f"{SETUP}34504b1dd1d8f5d67dee2c3c24026960e754d591", f"{SETUP}dev"),
    ("setup-reprobuild by branch", f"{REPRO}34504b1dd1d8f5d67dee2c3c24026960e754d591", f"{REPRO}dev"),
    ("mirror-artifacts-s3 by a short commit", "mirror-artifacts-s3@24155c68b2084a6fc60767c203e3d1d8505198ca",
     "mirror-artifacts-s3@24155c68"),
    ("the token action by tag", f"{MINT}acaece7d8da19e4b5d04e168913c70a76932682e", f"{MINT}v3"),
    ("checkout by tag", "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1", "actions/checkout@v7"),
    ("upload-artifact by tag", "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9", "actions/upload-artifact@v7"),
    ("no test step", "        run: dev-exec just test\n", "        run: dev-exec just t\n"),
)


# Each weakens only the Linux arm64 jobs, or what they take over from the default.
ARM_CONTROLS = (
    ("arm64 back in the default runners", '["self-hosted","linux","x64"], ', '["self-hosted","linux","arm64"], '),
    ("a chooser by branch", "@146ea35853f859bcf78cc5da7fa53705a825da30", "@dev"),
    ("a job token that can write", "    needs: choose-linux-arm64\n    permissions:\n      contents: read\n",
     "    needs: choose-linux-arm64\n    permissions:\n      contents: write\n"),
    ("the default job token", "    needs: choose-linux-arm64\n    permissions:\n      contents: read\n",
     "    needs: choose-linux-arm64\n"),
    ("private repositories too", f"    if: {PUBLIC}\n    needs:", "    needs:"),
    ("a cache token", "          token-owner: ${{ inputs.token-owner }}\n\n",
     "          token-owner: ${{ inputs.token-owner }}\n          attic-token: ${{ secrets.ATTIC_PULL_TOKEN }}\n\n"),
    ("every secret in the environment", "    needs: choose-linux-arm64\n",
     "    needs: choose-linux-arm64\n    env:\n      ALL: ${{ toJSON(secrets) }}\n"),
    ("a fixed runner", "    runs-on: ${{ fromJSON(needs.choose-linux-arm64.outputs.runs_on) }}\n",
     "    runs-on: [self-hosted, linux, arm64]\n"),
    ("no test step", "      - name: Test\n        run: dev-exec just test\n\n", ""),
    ("every secret in the workflow's environment", "\njobs:\n", "\nenv:\n  ALL: ${{ toJSON(secrets) }}\n\njobs:\n"),
    ("a workflow shell that hides failures", "\njobs:\n",
     "\ndefaults:\n  run:\n    shell: bash {0} || true\n\njobs:\n"),
    ("workflow permissions", "\njobs:\n", "\npermissions: write-all\n\njobs:\n"),
    ("a chooser for x64", "      preferred: ubuntu-24.04-arm\n", "      preferred: ubuntu-24.04\n"),
    ("a chooser of another owner", "uses: metacraft-labs/devops-modules/", "uses: example/devops-modules/"),
    ("a chooser given the secrets", "    with:\n      preferred:", "    secrets: inherit\n    with:\n      preferred:"),
)


LINT = "      - name: Lint\n        run: dev-exec just lint\n\n"
INSTALL = "      - name: Install the repro CLI\n"
TOO_EARLY = "'dev-exec just lint' runs before repro is installed"


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else WORKFLOW_PATH
    text = path.read_text(encoding="utf-8")
    failures = validate(text) + arm_errors(yaml.safe_load(text))
    if not failures:
        # The two jobs share step texts: a control changes only its own part.
        main_part, arm_part = text[: text.index(f"  {CHOOSE}:\n")], text[text.index(f"  {CHOOSE}:\n") :]
        for name, old, new in CONTROLS:
            if main_part.count(old) != 1:
                failures.append(f"control {name!r}: its text occurs {main_part.count(old)} times")
            elif not validate(main_part.replace(old, new) + arm_part):
                failures.append(f"control {name!r} was accepted")
        for name, old, new in ARM_CONTROLS:
            head, part = (main_part, arm_part) if old in arm_part else ("", text)
            if part.count(old) != 1:
                failures.append(f"arm64 control {name!r}: its text occurs {part.count(old)} times")
            elif not arm_errors(yaml.safe_load(head + part.replace(old, new))):
                failures.append(f"arm64 control {name!r} was accepted")
        moved = main_part.replace(LINT, "").replace(INSTALL, LINT + INSTALL) + arm_part
        if (main_part.count(LINT), main_part.count(INSTALL)) != (1, 1) or validate(moved) != [TOO_EARLY]:
            failures.append(f"control 'lint before repro': {validate(moved)}")
    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if not failures:
        print(f"PASS: {path.name}, {len(CONTROLS) + len(ARM_CONTROLS) + 1} weakened versions refused")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
