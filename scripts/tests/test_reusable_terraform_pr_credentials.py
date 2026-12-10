#!/usr/bin/env python3
"""Contract: a pull-request run of reusable-terraform-ci never holds a write credential.

A pull_request run executes code the pull request controls on the runner: its
flake and dev shell, its Terranix configuration, its provider pins. So whatever
the run is handed, whoever can push a branch can read, with no review and no
workflow edit. Before this contract the credentialed PR plan wrote the
caller's CI age identity (AGENIX_CI_PRIVATE_KEY) to $RUNNER_TEMP and ran
`age -d` inside the PR's own `nix develop`, and minted a governance-App token,
on every same-repository pull request.

The contract, each clause with a hostile mutation below that must fail it:

  1. offline-checks and credentialed-plan refuse AGENIX_CI_PRIVATE_KEY, the
     GitHub App id and key (under either name) and the ATTIC_TOKEN push token,
     and apply/drift modes, on pull-request events, in a step placed right
     after Setup Nix: before any of the caller's code runs. They name those
     secrets only as presence booleans in that step, and never fall back to
     ATTIC_TOKEN on a pull-request event. offline-checks, which a pull request
     always reaches, gets no OIDC token (`id-token`), so the PR's dev shell
     cannot mint one for a cloud role that trusts pull requests.
  2. credentialed-plan never runs on a pull request or a merge group: such a
     run executes the PR's own dev shell and provider configuration, so even a
     read-only credential would be the PR author's (a provider endpoint or
     `domain` pointed elsewhere sends it there). It never decrypts and never
     mints an App token either.
  3. apply and drift-check never run on pull-request events, and both run in
     `environment: ${{ inputs.environment_name }}`, the credential boundary.
  4. Every decrypt uses `age` from the called workflow's own flake.lock (the
     verified job.workflow_sha checkout, re-checked right before), never from
     the caller's `nix develop`.

The guard and the apply decrypt step are also EXECUTED (bash; a real `age` and
`ssh-keygen` when on PATH, with a throwaway key and a dummy token; `nix` is
stubbed to run the command it is given, and fails on `nix develop`).

Usage: test_reusable_terraform_pr_credentials.py [WORKFLOW]
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github/workflows/reusable-terraform-ci.yml"

WRITE_SECRETS = (
    "AGENIX_CI_PRIVATE_KEY",
    "GH_APP_ID",
    "GH_APP_PRIVATE_KEY",
    "GH_GOVERNANCE_APP_ID",
    "GH_GOVERNANCE_APP_PRIVATE_KEY",
    "ATTIC_TOKEN",
)
PR_JOBS = ("offline-checks", "credentialed-plan")
CREDENTIAL_JOBS = ("apply", "drift-check")
GUARD = "Refuse write credentials on pull-request events"
SETUP = "Setup Nix"
NOT_PR = ("!startsWith(github.event_name, 'pull_request')", "github.event_name != 'merge_group'")
ENVIRONMENT = "${{ inputs.environment_name }}"
TRUSTED_AGE = 'nix shell --inputs-from "$WORKFLOW_SOURCE" nixpkgs#age --command'
REVERIFY = (
    "rev-parse --verify 'HEAD^{commit}')\" != \"$EXPECTED_WORKFLOW_SHA\"",
    "status --porcelain=v1 --untracked-files=all",
)
ATTIC_PR_SAFE = (
    "${{ secrets.ATTIC_PULL_TOKEN || (!startsWith(github.event_name, 'pull_request') "
    "&& github.event_name != 'merge_group' && secrets.ATTIC_TOKEN || '') }}"
)
SECRET_REF = re.compile(r"secrets\.(" + "|".join(WRITE_SECRETS) + r")\b(\s*!=\s*'')?")
DECRYPT = re.compile(r"\b(r?age)\s+(-d|--decrypt)\b|\bagenix\s+(-d|--decrypt)\b")


def jobs_of(workflow: str) -> dict:
    return yaml.safe_load(workflow)["jobs"]


def step_text(step: dict) -> str:
    return yaml.safe_dump(step, sort_keys=False, width=10_000)


def step_names(job: dict) -> list[str]:
    return [str(step.get("name", step.get("uses", "?"))) for step in job.get("steps") or []]


def validate(workflow: str) -> None:
    jobs = jobs_of(workflow)
    for name in PR_JOBS + CREDENTIAL_JOBS:
        assert name in jobs, f"job {name!r} is missing"

    # 1. The pull-request jobs: the guard, its position, and presence-only references.
    for name in PR_JOBS:
        job = jobs[name]
        names = step_names(job)
        assert names.count(GUARD) == 1, f"{name}: expected one {GUARD!r} step"
        assert names.count(SETUP) == 1, f"{name}: expected one {SETUP!r} step"
        assert names.index(GUARD) == names.index(SETUP) + 1, (
            f"{name}: {GUARD!r} must follow Setup Nix directly, before any caller code runs"
        )
        guard = job["steps"][names.index(GUARD)]
        env = guard.get("env") or {}
        for secret in WRITE_SECRETS:
            assert env.get(f"HAS_{secret}") == f"${{{{ secrets.{secret} != '' }}}}", (
                f"{name}: the guard must test for {secret}"
            )
        assert env.get("EVENT_NAME") == "${{ github.event_name }}", f"{name}: guard event"
        assert env.get("MODE") == "${{ inputs.mode }}", f"{name}: guard mode"
        script = guard.get("run") or ""
        for event in ("pull_request", "pull_request_target", "merge_group"):
            assert re.search(rf"(^|[\s|(]){event}(\s|\||\))", script), (
                f"{name}: the guard must treat {event} as untrusted"
            )
        for index, step in enumerate(job["steps"]):
            text = step_text(step)
            for match in SECRET_REF.finditer(text):
                secret, presence = match.group(1), match.group(2)
                if index == names.index(GUARD) and presence:
                    continue
                if (
                    name == "offline-checks"
                    and step.get("name") == SETUP
                    and secret == "ATTIC_TOKEN"
                    and (step.get("with") or {}).get("attic-token") == ATTIC_PR_SAFE
                ):
                    continue
                raise AssertionError(
                    f"{name}: write secret {secret} is referenced in step "
                    f"{step.get('name')!r}; a pull-request job may only test it for presence"
                )
        setup = job["steps"][names.index(SETUP)]
        attic = (setup.get("with") or {}).get("attic-token")
        expected = "${{ secrets.ATTIC_PULL_TOKEN }}" if name == "credentialed-plan" else ATTIC_PR_SAFE
        assert attic == expected, f"{name}: Setup Nix attic-token must be {expected!r}, got {attic!r}"

    # The job every pull request reaches gets no OIDC token.
    perms = jobs["offline-checks"].get("permissions")
    assert isinstance(perms, dict), "offline-checks: must declare its own permissions (no inherited id-token)"
    assert "id-token" not in perms, "offline-checks: a pull-request job must not get an OIDC token"

    # 2. The credentialed plan never runs on a pull request and holds no stored credential.
    plan = jobs["credentialed-plan"]
    plan_if = " ".join(str(plan.get("if", "")).split())
    for clause in NOT_PR + ("inputs.agenix_plan_secret_path == ''", "inputs.github_app_owner == ''"):
        assert clause in plan_if, f"credentialed-plan: its `if` must require {clause}"
    for step in plan.get("steps") or []:
        text = step_text(step)
        assert "create-github-app-token" not in text, "credentialed-plan: it must not mint an App token"
        assert not DECRYPT.search(text), "credentialed-plan: it must not decrypt anything"
        assert "ci-key" not in text, "credentialed-plan: it must not write a CI identity"
    assert "environment" not in plan, "credentialed-plan: a pull-request job must not enter the environment"

    # 3. Apply and drift: never on pull requests, always inside the environment.
    for name in CREDENTIAL_JOBS:
        job = jobs[name]
        job_if = " ".join(str(job.get("if", "")).split())
        for clause in NOT_PR:
            assert clause in job_if, f"{name}: must not run on pull-request events ({clause})"
        assert job.get("environment") == ENVIRONMENT, (
            f"{name}: must run in environment {ENVIRONMENT}, got {job.get('environment')!r}"
        )

    # Write credentials are used (by value) only inside the credential jobs.
    for name, job in jobs.items():
        for step in job.get("steps") or []:
            text = step_text(step)
            uses_value = any(not m.group(2) for m in SECRET_REF.finditer(text)
                             if m.group(1) != "ATTIC_TOKEN")
            if uses_value or "create-github-app-token" in text:
                assert name in CREDENTIAL_JOBS, (
                    f"{name}: step {step.get('name')!r} uses a write credential outside apply/drift"
                )

    # 4. Every decrypt uses the called workflow's pinned `age`, re-verified, never `nix develop`.
    decrypts = 0
    for name, job in jobs.items():
        for step in job.get("steps") or []:
            run = step.get("run") or ""
            code = "\n".join(l for l in run.splitlines() if not l.lstrip().startswith("#"))
            if not DECRYPT.search(code):
                continue
            decrypts += 1
            where = f"{name}: step {step.get('name')!r}"
            assert "nix develop" not in code, f"{where}: decrypt inside the caller's nix develop"
            assert TRUSTED_AGE in run, f"{where}: decrypt must use {TRUSTED_AGE!r}"
            env = step.get("env") or {}
            assert env.get("EXPECTED_WORKFLOW_SHA") == "${{ job.workflow_sha }}", f"{where}: expected SHA"
            assert env.get("WORKFLOW_SOURCE") == "${{ github.workspace }}/.mcl/reusable-terraform-ci", (
                f"{where}: workflow source"
            )
            for fragment in REVERIFY:
                assert fragment in run, f"{where}: decrypt must re-verify the called source ({fragment})"
            assert run.index(REVERIFY[0]) < run.index(TRUSTED_AGE), f"{where}: re-verify before decrypt"
    assert decrypts == 2, f"expected the apply and drift decrypt steps, found {decrypts}"


# --------------------------------------------------------------------------
# Execution: the guard script and the apply decrypt step, as GitHub runs them.
# --------------------------------------------------------------------------

def run_guard(workflow: str, **env: str) -> int:
    guard = next(s for s in jobs_of(workflow)["offline-checks"]["steps"] if s.get("name") == GUARD)
    base = {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}
    full = {"EVENT_NAME": "pull_request", "MODE": "pr", "ENVIRONMENT_NAME": "production",
            **{f"HAS_{s}": "false" for s in WRITE_SECRETS}}
    full.update(env)
    result = subprocess.run(["bash", "-c", guard["run"]], env={**base, **full},
                            capture_output=True, text=True)
    return result.returncode


def check_guard(workflow: str) -> None:
    cases = [
        ({}, 0),
        ({"HAS_AGENIX_CI_PRIVATE_KEY": "true"}, 1),
        ({"HAS_GH_APP_ID": "true"}, 1),
        ({"HAS_GH_APP_PRIVATE_KEY": "true"}, 1),
        ({"HAS_GH_GOVERNANCE_APP_ID": "true"}, 1),
        ({"HAS_GH_GOVERNANCE_APP_PRIVATE_KEY": "true"}, 1),
        ({"HAS_ATTIC_TOKEN": "true"}, 1),
        ({"MODE": "apply"}, 1),
        ({"MODE": "drift"}, 1),
        ({"EVENT_NAME": "pull_request_target", "HAS_AGENIX_CI_PRIVATE_KEY": "true"}, 1),
        ({"EVENT_NAME": "merge_group", "HAS_GH_APP_PRIVATE_KEY": "true"}, 1),
        ({"EVENT_NAME": "push", "MODE": "apply", "ENVIRONMENT_NAME": "terraform-apply",
          "HAS_AGENIX_CI_PRIVATE_KEY": "true", "HAS_GH_APP_PRIVATE_KEY": "true",
          "HAS_GH_APP_ID": "true", "HAS_ATTIC_TOKEN": "true"}, 0),
        ({"EVENT_NAME": "push", "MODE": "apply", "ENVIRONMENT_NAME": "",
          "HAS_AGENIX_CI_PRIVATE_KEY": "true"}, 1),
        ({"EVENT_NAME": "schedule", "MODE": "drift", "ENVIRONMENT_NAME": "",
          "HAS_GH_APP_PRIVATE_KEY": "true"}, 1),
        ({"EVENT_NAME": "schedule", "MODE": "drift", "ENVIRONMENT_NAME": "",
          "HAS_GH_GOVERNANCE_APP_PRIVATE_KEY": "true"}, 1),
        ({"EVENT_NAME": "schedule", "MODE": "drift", "ENVIRONMENT_NAME": "production",
          "HAS_GH_GOVERNANCE_APP_ID": "true", "HAS_GH_GOVERNANCE_APP_PRIVATE_KEY": "true"}, 0),
        ({"EVENT_NAME": "schedule", "MODE": "drift", "ENVIRONMENT_NAME": ""}, 0),
        ({"EVENT_NAME": "workflow_dispatch", "MODE": "pr"}, 0),
    ]
    for env, expected in cases:
        got = run_guard(workflow, **env)
        assert got == expected, f"guard with {env}: exit {got}, expected {expected}"


# `nix` stub, as an exported bash function (bash prefers a function to any
# PATH entry, so the real nix can never be reached): refuse `nix develop`; for
# `nix shell ... --command CMD...` record the arguments and run CMD from PATH
# (the real `age`).
NIX_STUB = (
    "() { printf '%s\\n' \"$*\" >> \"$NIX_STUB_LOG\"; "
    "if [ \"${1:-}\" = develop ]; then echo 'nix develop is not allowed here' >&2; return 97; fi; "
    "if [ \"${1:-}\" != shell ]; then echo \"unexpected nix ${1:-}\" >&2; return 98; fi; "
    "while [ $# -gt 0 ] && [ \"$1\" != --command ]; do shift; done; shift; \"$@\"; }"
)


def check_decrypt(workflow: str) -> str:
    for tool in ("age", "age-keygen", "ssh-keygen", "git"):
        if shutil.which(tool) is None:
            return f"decrypt execution skipped: {tool} is not on PATH"
    apply = jobs_of(workflow)["apply"]
    step = next(s for s in apply["steps"] if s.get("name") == "Decrypt provider credentials")
    with tempfile.TemporaryDirectory() as temp:
        t = Path(temp)
        source = t / "workspace/.mcl/reusable-terraform-ci"
        source.mkdir(parents=True)
        git = ["git", "-C", str(source), "-c", "user.name=t", "-c", "user.email=t@t"]
        subprocess.run(["git", "init", "-q", str(source)], check=True)
        (source / "flake.lock").write_text("{}\n")
        subprocess.run(git + ["add", "."], check=True)
        subprocess.run(git + ["commit", "-qm", "pinned"], check=True)
        sha = subprocess.run(git + ["rev-parse", "HEAD"], check=True, capture_output=True,
                             text=True).stdout.strip()
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(t / "id")], check=True)
        secret = t / "workspace/token.age"
        token = "dummy-provider-token-not-a-secret"
        subprocess.run(["age", "-R", str(t / "id.pub"), "-o", str(secret)], input=token,
                       text=True, check=True)
        script = step["run"].replace("${{ secrets.AGENIX_CI_PRIVATE_KEY }}", (t / "id").read_text())
        assert "${{" not in script, "decrypt step has an unexpanded expression"

        def attempt(expected_sha: str) -> tuple[int, str, str]:
            runner_temp = Path(tempfile.mkdtemp(dir=temp))
            github_env = runner_temp / "github_env"
            github_env.write_text("")
            log = runner_temp / "nix.log"
            env = {
                "PATH": os.environ["PATH"],
                "BASH_FUNC_nix%%": NIX_STUB,
                "HOME": str(t),
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_ENV": str(github_env),
                "NIX_STUB_LOG": str(log),
                "AGENIX_SECRET_PATH": str(secret),
                "CREDENTIALS_ENV_NAME": "PROVIDER_TOKEN",
                "EXPECTED_WORKFLOW_SHA": expected_sha,
                "WORKFLOW_SOURCE": str(source),
            }
            result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True,
                                    cwd=t / "workspace")
            return result.returncode, github_env.read_text(), (log.read_text() if log.exists() else "")

        rc, exported, calls = attempt(sha)
        assert rc == 0, f"decrypt failed on a clean pinned source (exit {rc})"
        assert f"PROVIDER_TOKEN<<__MCL_TERRAFORM_SECRET__\n{token}\n" in exported, "token not exported"
        assert calls.startswith(f"shell --inputs-from {source} nixpkgs#age --command age -d"), calls
        assert "develop" not in calls, "decrypt reached nix develop"

        rc, exported, calls = attempt("0" * 40)
        assert rc != 0 and token not in exported and not calls, "decrypt ran against the wrong SHA"

        (source / "flake.lock").write_text('{"tampered": true}\n')
        rc, exported, calls = attempt(sha)
        assert rc != 0 and token not in exported and not calls, "decrypt ran against a modified source"
    return "decrypt execution: PASS (pinned age, refused on wrong SHA and on a modified source)"


# --------------------------------------------------------------------------
# Hostile mutations: each must be rejected.
# --------------------------------------------------------------------------

def replace_once(text: str, old: str, new: str) -> str:
    assert text.count(old) >= 1, f"mutation target missing: {old[:80]!r}"
    return text.replace(old, new, 1)


def job_block(workflow: str, name: str) -> str:
    match = re.search(rf"(?ms)^  {re.escape(name)}:\n.*?(?=^  \S|\Z)", workflow)
    assert match, name
    return match.group(0)


def mutate_job(workflow: str, name: str, old: str, new: str) -> str:
    block = job_block(workflow, name)
    return workflow.replace(block, replace_once(block, old, new), 1)


STEP_START = re.compile(r"(?m)^(?:      # [^\n]*\n)*      - name: ")


def step_blocks(job: str) -> list[str]:
    starts = [m.start() for m in STEP_START.finditer(job)]
    return [job[a:b] for a, b in zip(starts, starts[1:] + [len(job)])]


def find_step(job: str, name: str) -> str:
    found = [b for b in step_blocks(job) if f"      - name: {name}\n" in b]
    assert len(found) == 1, f"step {name!r}: {len(found)} found"
    return found[0]


def drop_step(workflow: str, job_name: str, step: str) -> str:
    block = job_block(workflow, job_name)
    return workflow.replace(block, block.replace(find_step(block, step), "", 1), 1)


def move_step_to_end(workflow: str, job_name: str, step: str) -> str:
    block = job_block(workflow, job_name)
    moved = find_step(block, step)
    rest = block.replace(moved, "", 1).rstrip("\n") + "\n\n"
    return workflow.replace(block, rest + moved.rstrip("\n") + "\n\n", 1)


def expect_rejected(name: str, mutated: str, original: str, check) -> None:
    assert mutated != original, f"{name}: mutation did not change the workflow"
    try:
        check(mutated)
    except AssertionError:
        return
    raise AssertionError(f"mutation {name!r} was accepted")


def mutations(workflow: str) -> dict[str, tuple[str, object]]:
    plan_setup_attic = "attic-token: ${{ secrets.ATTIC_PULL_TOKEN }}"
    return {
        "hand the age key to the PR plan": (
            mutate_job(workflow, "credentialed-plan", "      - name: Plan\n",
                       "      - name: Leak\n        env:\n          K: ${{ secrets.AGENIX_CI_PRIVATE_KEY }}\n"
                       "        run: 'true'\n\n      - name: Plan\n"),
            validate),
        "mint the App token in the PR plan": (
            mutate_job(workflow, "credentialed-plan", "      - name: Plan\n",
                       "      - name: Mint\n        uses: actions/create-github-app-token@x\n"
                       "        with:\n          app-id: ${{ secrets.GH_APP_ID }}\n\n      - name: Plan\n"),
            validate),
        "PR plan falls back to the push token": (
            mutate_job(workflow, "credentialed-plan", plan_setup_attic,
                       "attic-token: ${{ secrets.ATTIC_PULL_TOKEN || secrets.ATTIC_TOKEN }}"),
            validate),
        "PR plan for agenix roots again": (
            mutate_job(workflow, "credentialed-plan", "      && inputs.agenix_plan_secret_path == ''\n", ""),
            validate),
        "credentialed plan on pull requests again": (
            mutate_job(workflow, "credentialed-plan",
                       "      && !startsWith(github.event_name, 'pull_request')\n", ""),
            validate),
        "OIDC token for the PR's dev shell": (
            mutate_job(workflow, "offline-checks", "    permissions:\n      contents: read\n",
                       "    permissions:\n      contents: read\n      id-token: write\n"),
            validate),
        "PR plan reads the App key under the organisation's name": (
            mutate_job(workflow, "credentialed-plan", "      - name: Plan\n",
                       "      - name: Leak\n        env:\n"
                       "          K: ${{ secrets.GH_GOVERNANCE_APP_PRIVATE_KEY }}\n"
                       "        run: 'true'\n\n      - name: Plan\n"),
            validate),
        "guard after caller code": (move_step_to_end(workflow, "offline-checks", GUARD), validate),
        "no guard in the PR plan": (drop_step(workflow, "credentialed-plan", GUARD), validate),
        "apply on pull requests": (
            mutate_job(workflow, "apply", "      && !startsWith(github.event_name, 'pull_request')\n", ""),
            validate),
        "drift outside the environment": (
            mutate_job(workflow, "drift-check", "    environment: ${{ inputs.environment_name }}\n", ""),
            validate),
        "decrypt in the caller dev shell": (
            mutate_job(workflow, "apply", TRUSTED_AGE,
                       'nix develop ${TF_DEVSHELL_FLAKE:+"$TF_DEVSHELL_FLAKE"} --accept-flake-config --command'),
            validate),
        "decrypt without re-verification": (
            mutate_job(workflow, "drift-check",
                       '            || [ -n "$(git -C "$WORKFLOW_SOURCE" status --porcelain=v1 --untracked-files=all)" ]; then\n',
                       "            ; then\n"),
            validate),
        "guard lets the governance App key through": (
            replace_once(workflow,
                         '            [ "$HAS_GH_GOVERNANCE_APP_PRIVATE_KEY" != true ] || refused+=("secret GH_GOVERNANCE_APP_PRIVATE_KEY")\n',
                         ""),
            check_guard),
        "guard lets the push token through": (
            replace_once(workflow,
                         '            [ "$HAS_ATTIC_TOKEN" != true ] || refused+=("secret ATTIC_TOKEN (cache reads take ATTIC_PULL_TOKEN)")\n',
                         ""),
            check_guard),
        "guard lets apply run on a pull request": (
            replace_once(workflow,
                         '            [ "$MODE" = pr ] || refused+=("mode=$MODE: apply and drift never run on $EVENT_NAME")\n',
                         ""),
            check_guard),
    }


def main() -> int:
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else WORKFLOW_PATH
    workflow = path.read_text()
    validate(workflow)
    check_guard(workflow)
    note = check_decrypt(workflow)
    for name, (mutated, check) in mutations(workflow).items():
        expect_rejected(name, mutated, workflow, check)
        print(f"mutation {name!r}: rejected, as expected")
    print(note)
    print("reusable Terraform pull-request credential contract: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
