#!/usr/bin/env python3
"""Contract test: reusable-recorder-ci.yml hands setup-dev-env a scoped, read-only token.

Newer versions of setup-dev-env refuse a gh-token that comes without
`repositories`, reads anything outside that list, or can write. So the token is
minted for exactly the list that setup-dev-env is given, with `contents: read`
alone, and an empty list, which would mint a token for every repository, is
refused first.

Usage: test_reusable_recorder_ci_token.py [WORKFLOW]
Without WORKFLOW it checks this repository's file. After the file passes, each
negative control weakens it in memory and must be refused.
"""

from __future__ import annotations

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


def validate(text: str) -> list[str]:
    try:
        workflow = yaml.safe_load(text)
    except yaml.YAMLError as error:
        return [f"not YAML: {error}"]
    errors: list[str] = []
    default = str(
        (workflow.get(True) or workflow["on"])["workflow_call"]["inputs"].get("repositories", {}).get("default", "")
    )
    if not minted_names(default):
        errors.append("the default repository list is empty")
    if minted_names(default) != accepted_names(default):
        errors.append(f"the token and setup-dev-env read the default differently: {default!r}")

    steps = [(job, step) for job, spec in workflow["jobs"].items() for step in spec.get("steps", [])]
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
)


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else WORKFLOW_PATH
    text = path.read_text(encoding="utf-8")
    failures = validate(text)
    if not failures:
        for name, old, new in CONTROLS:
            if text.count(old) != 1:
                failures.append(f"control {name!r}: its text occurs {text.count(old)} times")
            elif not validate(text.replace(old, new)):
                failures.append(f"control {name!r} was accepted")
    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if not failures:
        print(f"PASS: {path.name}, {len(CONTROLS)} weakened versions refused")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
