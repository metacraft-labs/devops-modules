#!/usr/bin/env python3
"""Contract test: reusable-cloudflare-import.yml applies only in a listed environment.

The apply job's first step refuses an environment_name outside ACCEPTED, so no
checkout, secret or OIDC request comes before the refusal, and only the token
clean-up may run after it. The step's own script is run against each name.

Usage: test_reusable_cloudflare_import_environment.py [WORKFLOW]
Without WORKFLOW it checks this repository's file. After the file passes, each
negative control weakens the guard in memory and must be refused.
"""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github/workflows/reusable-cloudflare-import.yml"
GUARD = "Refuse an unlisted environment"
CLEANUP = {"name": "Cleanup token", "if": "always()", "run": 'rm -f "$RUNNER_TEMP/ci-key" "$RUNNER_TEMP/cloudflare-token"'}
NAME_EXPR = "${{ inputs.environment_name }}"
ACCEPTED = ("production", "terraform-apply")
REFUSED = (
    "",
    "staging",
    "Production",
    "production ",
    " production",
    "production-2",
    "my-production",
    "terraform-apply2",
    "production\nterraform-apply",
    "production | terraform-apply",
    "*",
)


def run_guard(script: str, name: str) -> tuple[int, str]:
    env = {"PATH": os.environ.get("PATH", ""), "ENVIRONMENT_NAME": name}
    run = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)
    return run.returncode, run.stdout + run.stderr


def validate(text: str) -> list[str]:
    try:
        workflow = yaml.safe_load(text)
    except yaml.YAMLError as error:
        return [f"not YAML: {error}"]
    errors: list[str] = []
    jobs = workflow["jobs"]
    with_environment = [name for name, job in jobs.items() if "environment" in job]
    if with_environment != ["apply"]:
        errors.append(f"jobs with an environment: {with_environment}, expected only apply")
    apply = jobs["apply"]
    if apply.get("environment") != NAME_EXPR:
        errors.append(f"apply runs in {apply.get('environment')!r}, not in the guarded input")
    default = (workflow.get(True) or workflow["on"])["workflow_call"]["inputs"]["environment_name"].get("default")
    if default not in ACCEPTED:
        errors.append(f"the default environment {default!r} would be refused")

    step = apply["steps"][0]
    if step.get("name") != GUARD:
        return errors + [f"the first apply step is {step.get('name', step.get('uses'))!r}, not {GUARD!r}"]
    # Any other key could skip the step, ignore its failure or change its shell.
    if set(step) != {"name", "shell", "env", "run"} or step["shell"] != "bash":
        errors.append(f"unexpected guard step keys: {sorted(step)}")
    if step.get("env") != {"ENVIRONMENT_NAME": NAME_EXPR}:
        errors.append(f"the guard reads {step.get('env')!r}")
    script = str(step.get("run", ""))
    if "${{" in script:
        errors.append("the guard interpolates an expression into its script")
    for name in ACCEPTED:
        code, out = run_guard(script, name)
        if code != 0:
            errors.append(f"refuses the listed name {name!r}: rc={code} {out.strip()[:160]!r}")
    for name in REFUSED:
        code, out = run_guard(script, name)
        if code == 0:
            errors.append(f"accepts the unlisted name {name!r}")
        elif "::error::environment_name must be" not in out:
            errors.append(f"refuses {name!r} without saying why: rc={code} {out.strip()[:160]!r}")
    # Without an `if`, a step runs only when every step before it succeeded.
    for later in apply["steps"][1:]:
        if "if" in later and later != CLEANUP:
            errors.append(f"may run after a refusal: {later.get('name', later.get('uses'))!r}")
    if "env" in apply or "env" in workflow:
        errors.append("the guard step would see the environment of its job or workflow")
    return errors


LIST = "            production | terraform-apply) ;;\n"
STEP = f"      - name: {GUARD}\n        shell: bash\n"
NEGATIVE_CONTROLS = (
    ("guard step missing", f"- name: {GUARD}", "- name: Something else"),
    ("a step before the guard", STEP, "      - run: 'true'\n" + STEP),
    ("a guard that can be skipped", STEP, STEP + "        if: inputs.scope == 'all'\n"),
    ("a guard whose failure is ignored", STEP, STEP + "        continue-on-error: true\n"),
    ("an unlisted name accepted", LIST, "            production | terraform-apply | staging) ;;\n"),
    ("a listed name dropped", LIST, "            production) ;;\n"),
    ("a prefix match", LIST, "            production* | terraform-apply) ;;\n"),
    ("a refusal that does not fail", "              exit 1\n              ;;\n", "              ;;\n"),
    ("a guard that reads another input", f"ENVIRONMENT_NAME: {NAME_EXPR}", "ENVIRONMENT_NAME: ${{ inputs.scope }}"),
    ("an environment the guard does not see", f"    environment: {NAME_EXPR}", "    environment: ${{ inputs.scope }}"),
    ("a default outside the list", "        default: production\n", "        default: staging\n"),
    ("a step that runs after a refusal", "      - name: Configure AWS credentials for apply\n",
     "      - name: Configure AWS credentials for apply\n        if: ${{ !success() }}\n"),
    ("a job environment", "    environment: ${{ inputs.environment_name }}\n",
     "    environment: ${{ inputs.environment_name }}\n    env:\n      KEY: ${{ secrets.AGENIX_CI_PRIVATE_KEY }}\n"),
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
    print(f"  accepted: {list(ACCEPTED)}")
    print(f"  refused: {list(REFUSED)}")
    refused = 0
    for label, old, new in NEGATIVE_CONTROLS:
        if text.count(old) != 1:
            print(f"  control {label!r}: fragment found {text.count(old)} times, cannot run")
            return 1
        found = validate(text.replace(old, new))
        print(f"  control {label!r}: {'refused' if found else 'ACCEPTED'}" + (f" ({found[0]})" if found else ""))
        refused += bool(found)
    print(f"negative controls: {refused}/{len(NEGATIVE_CONTROLS)} refused")
    return 0 if refused == len(NEGATIVE_CONTROLS) else 1


if __name__ == "__main__":
    sys.exit(main())
