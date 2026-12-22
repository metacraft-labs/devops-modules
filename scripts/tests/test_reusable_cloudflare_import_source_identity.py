#!/usr/bin/env python3
"""Contract test: reusable-cloudflare-import.yml runs only code fixed by a commit.

Every remote action is named by a full commit. Setup Nix runs from a checkout
of the commit this workflow was called at (job.workflow_sha) after that
checkout is verified, as in reusable-terraform-ci.yml. The import tooling
defaults to the same commit, so no branch or tag decides what runs. When a
caller passes nixos_modules_ref, the verifier refuses anything but a full
lowercase 40-hex commit; that is tested by running the step's own script.

Usage: test_reusable_cloudflare_import_source_identity.py [WORKFLOW]
Without WORKFLOW it checks this repository's file. After the file passes,
each negative control rewrites one property of it in memory (a branch, a tag,
a mutable default, a missing check) and must be refused.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github/workflows/reusable-cloudflare-import.yml"
SOURCE_PATH = ".mcl/reusable-cloudflare-import"
LOCAL_SETUP_ACTION = f"./{SOURCE_PATH}/.github/setup-nix"
JOBS = ("offline", "plan", "apply")
FULL_SHA = re.compile(r"[0-9a-f]{40}")
REMOTE_USES = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@(?P<ref>[^\s]+)")
SHA_EXPR = "${{ job.workflow_sha }}"
REF_EXPR = "${{ inputs.nixos_modules_ref }}"
COMMIT = "d23a2edd79e82d5812a1a161e88fa3c46dddb00b"
# nixos_modules_ref values the verifier must accept, and must refuse.
REF_ACCEPTED = ("", COMMIT)
REF_REFUSED = (
    "dev",
    "v1",
    COMMIT[:12],
    "g" * 40,
    COMMIT.upper(),
    COMMIT + "0",
)


def verifier_on_ref(script: str, ref: str) -> tuple[int, str]:
    """Run the verify step's script with valid identity inputs and the given
    nixos_modules_ref. WORKFLOW_SOURCE does not exist, so a script that accepts
    the ref stops at the next check ("not a standalone Git checkout")."""
    env = {
        "PATH": os.environ.get("PATH", ""),
        "EXPECTED_WORKFLOW_REPOSITORY": "metacraft-labs/devops-modules",
        "EXPECTED_WORKFLOW_SHA": COMMIT,
        "EXPECTED_WORKFLOW_SERVER_URL": "https://github.com",
        "WORKFLOW_SOURCE": "/nonexistent/reusable-cloudflare-import-source",
        "NIXOS_MODULES_REF": ref,
    }
    run = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)
    return run.returncode, run.stdout + run.stderr


def validate(text: str) -> list[str]:
    errors: list[str] = []
    try:
        workflow = yaml.safe_load(text)
    except yaml.YAMLError as error:
        return [f"not YAML: {error}"]

    inputs = (workflow.get(True) or workflow.get("on") or {}).get("workflow_call", {}).get("inputs", {})
    for name, spec in inputs.items():
        if name.endswith("_ref"):
            default = str((spec or {}).get("default", ""))
            if default and not FULL_SHA.fullmatch(default):
                errors.append(f"input {name}: default {default!r} is a branch or tag")

    setup_uses = 0
    for job_name, job in (workflow.get("jobs") or {}).items():
        for index, step in enumerate(job.get("steps") or []):
            where = f"{job_name} step {index + 1} ({step.get('name', step.get('uses'))})"
            uses = step.get("uses")
            if uses and not uses.startswith("./"):
                match = REMOTE_USES.fullmatch(uses)
                if not match or not FULL_SHA.fullmatch(match.group("ref")):
                    errors.append(f"{where}: uses {uses!r} is not pinned to a full commit")
            if uses and "setup-nix" in uses:
                setup_uses += 1
                if uses != LOCAL_SETUP_ACTION:
                    errors.append(f"{where}: Setup Nix is {uses!r}, not {LOCAL_SETUP_ACTION!r}")
            ref = (step.get("with") or {}).get("ref")
            if ref is not None:
                ref = str(ref)
                if not (FULL_SHA.fullmatch(ref) or "job.workflow_sha" in ref):
                    errors.append(f"{where}: checkout ref {ref!r} is not a commit or job.workflow_sha")
                elif "job.workflow_sha" in ref and ref != SHA_EXPR and not ref.rstrip().endswith("|| job.workflow_sha }}"):
                    errors.append(f"{where}: checkout ref {ref!r} does not fall back to job.workflow_sha")

    for job_name in JOBS:
        steps = ((workflow.get("jobs") or {}).get(job_name) or {}).get("steps")
        if not steps:
            errors.append(f"{job_name}: job missing")
            continue
        names = [step.get("name") for step in steps]
        try:
            at = names.index("Checkout called workflow source")
        except ValueError:
            errors.append(f"{job_name}: no 'Checkout called workflow source' step")
            continue
        if names[at : at + 3] != ["Checkout called workflow source", "Verify called workflow source", "Setup Nix"]:
            errors.append(f"{job_name}: checkout, verification and Setup Nix are not adjacent and in order: {names[at:at + 3]}")
            continue
        checkout, verify, setup = steps[at : at + 3]
        want = {
            "repository": "${{ job.workflow_repository }}",
            "ref": SHA_EXPR,
            "path": SOURCE_PATH,
            "persist-credentials": False,
        }
        if (checkout.get("with") or {}) != want:
            errors.append(f"{job_name}: called-source checkout is {checkout.get('with')!r}, want {want!r}")
        env = verify.get("env") or {}
        if env.get("EXPECTED_WORKFLOW_SHA") != SHA_EXPR or env.get("WORKFLOW_SOURCE") != "${{ github.workspace }}/" + SOURCE_PATH:
            errors.append(f"{job_name}: verifier does not check {SOURCE_PATH} against job.workflow_sha")
        script = verify.get("run") or ""
        for fragment in ("rev-parse --verify 'HEAD^{commit}'", '!= "$EXPECTED_WORKFLOW_SHA"', "status --porcelain", "hash-object --no-filters", "-- .github/setup-nix)"):
            if fragment not in script:
                errors.append(f"{job_name}: verifier lacks {fragment!r}")
        if setup.get("uses") != LOCAL_SETUP_ACTION:
            errors.append(f"{job_name}: Setup Nix is {setup.get('uses')!r}")
        if env.get("NIXOS_MODULES_REF") != REF_EXPR:
            errors.append(f"{job_name}: verifier does not receive nixos_modules_ref as NIXOS_MODULES_REF")
            continue
        for ref in REF_ACCEPTED:
            code, out = verifier_on_ref(script, ref)
            if "nixos_modules_ref" in out or "not a standalone Git checkout" not in out:
                errors.append(f"{job_name}: verifier does not accept nixos_modules_ref {ref!r}: rc={code} {out.strip()[:160]!r}")
        for ref in REF_REFUSED:
            code, out = verifier_on_ref(script, ref)
            if code == 0 or "nixos_modules_ref must be" not in out:
                errors.append(f"{job_name}: verifier does not refuse nixos_modules_ref {ref!r}: rc={code} {out.strip()[:160]!r}")

    if setup_uses != len(JOBS):
        errors.append(f"expected {len(JOBS)} Setup Nix steps, found {setup_uses}")
    return errors


NEGATIVE_CONTROLS = (
    ("Setup Nix from the dev branch", LOCAL_SETUP_ACTION, "metacraft-labs/devops-modules/.github/setup-nix@dev"),
    ("Setup Nix from a tag", LOCAL_SETUP_ACTION, "metacraft-labs/devops-modules/.github/setup-nix@v1"),
    ("an action by tag", "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1", "actions/checkout@v7"),
    ("an action by branch", "aws-actions/configure-aws-credentials@e1253824e5c10ff9df46874f81ed3ec929e19cfd # v6.3.0", "aws-actions/configure-aws-credentials@main"),
    ("tooling default on a branch", "        default: ''\n", "        default: 'dev'\n"),
    ("tooling checkout without the job.workflow_sha fallback", "ref: ${{ inputs.nixos_modules_ref != '' && inputs.nixos_modules_ref || job.workflow_sha }}", "ref: ${{ inputs.nixos_modules_ref }}"),
    ("called source on a branch", "          ref: ${{ job.workflow_sha }}\n          path: " + SOURCE_PATH, "          ref: dev\n          path: " + SOURCE_PATH),
    ("verification step removed", "      - name: Verify called workflow source\n", "      - name: Verify something else\n"),
    ("verifier that skips the commit comparison", '!= "$EXPECTED_WORKFLOW_SHA"', '= "$EXPECTED_WORKFLOW_SHA"'),
    ("nixos_modules_ref check removed", '[ -n "$NIXOS_MODULES_REF" ] && [[ ! "$NIXOS_MODULES_REF" =~ ^[0-9a-f]{40}$ ]]', "false"),
    ("nixos_modules_ref check loosened to 7-40 hex", '[[ ! "$NIXOS_MODULES_REF" =~ ^[0-9a-f]{40}$ ]]', '[[ ! "$NIXOS_MODULES_REF" =~ ^[0-9a-f]{7,40}$ ]]'),
    ("nixos_modules_ref check unanchored", '[[ ! "$NIXOS_MODULES_REF" =~ ^[0-9a-f]{40}$ ]]', '[[ ! "$NIXOS_MODULES_REF" =~ [0-9a-f]{40} ]]'),
    ("nixos_modules_ref check also refuses empty", '[ -n "$NIXOS_MODULES_REF" ] && [[', '[['),
    ("verifier reads another input", "NIXOS_MODULES_REF: ${{ inputs.nixos_modules_ref }}", "NIXOS_MODULES_REF: ${{ inputs.root_config }}"),
)


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else WORKFLOW_PATH
    text = path.read_text()
    errors = validate(text)
    if errors:
        print(f"FAIL {path}: {len(errors)} problem(s)")
        for error in errors:
            print(f"  - {error}")
        return 1
    print(f"PASS {path}")
    print(f"  nixos_modules_ref accepted in every job: {list(REF_ACCEPTED)}")
    print(f"  nixos_modules_ref refused in every job: {list(REF_REFUSED)}")
    refused = 0
    for label, old, new in NEGATIVE_CONTROLS:
        if old not in text:
            print(f"  control {label!r}: fragment not found, cannot run")
            return 1
        found = validate(text.replace(old, new))
        print(f"  control {label!r}: {'refused' if found else 'ACCEPTED'}" + (f" ({found[0]})" if found else ""))
        refused += bool(found)
    print(f"negative controls: {refused}/{len(NEGATIVE_CONTROLS)} refused")
    return 0 if refused == len(NEGATIVE_CONTROLS) else 1


if __name__ == "__main__":
    sys.exit(main())
