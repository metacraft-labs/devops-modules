#!/usr/bin/env python3
"""Lint: PR-gating workflows cover ``agents``, and fork PRs never reach a self-hosted runner.

Why this exists
---------------
Pull requests land in ``agents`` first, and ``agents`` is promoted to ``dev``
later. A workflow whose ``pull_request.branches`` lists ``dev`` but not
``agents`` runs on the promotion PR only, so a PR into ``agents`` shows no
failing checks simply because none ran (issue #888).

Adding ``agents`` to those triggers also makes those jobs run for every PR into
``agents``. On a public repository a PR can come from a fork, and a fork's
code must not run on a self-hosted runner. So every job a ``pull_request`` can
start on a self-hosted runner needs a same-repository guard in its ``if:``::

    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository

What it flags
-------------
1. **Missing branch.** A workflow triggered by ``pull_request`` with a
   ``branches`` filter that names the mainline (``--mainline``, default
   ``dev``) but not ``--branch`` (default ``agents``). A ``pull_request``
   trigger with no ``branches`` filter already covers every base branch and
   passes.

2. **Unguarded self-hosted job.** In a workflow triggered by
   ``pull_request``, a job whose ``runs-on`` can resolve to a self-hosted
   runner (the same rule as ``check_self_hosted_timeouts.py``: a
   ``self-hosted`` or ``eph-*`` label, or an expression), or a job that calls
   a reusable workflow (its jobs may run self-hosted), lacks the guard above.

3. **Heavy job on agents.** PRs into ``agents`` get the light set only; the
   heavy jobs run for PRs into ``dev``/``main`` (and on every other trigger).
   A job is heavy when it calls ``reusable-flake-checks-ci-matrix.yml``, runs
   self-hosted with a ``timeout-minutes`` above ``--light-max-minutes``
   (default 30), or has a macOS leg. A heavy job must skip agents PRs: its
   ``if:`` contains ``github.base_ref != 'agents'``, or, for a macOS matrix
   leg, its ``strategy.matrix`` drops that leg when
   ``github.base_ref == 'agents'``.

4. **Light job skipped on agents, or anything skipped on dev/main.** A light
   job's ``if:`` must not test ``github.base_ref``, and the only accepted
   ``base_ref`` test anywhere is the agents exclusion above, so ``dev`` and
   ``main`` PRs always run the full set.

No mock objects: a pure YAML/text checker over real workflow files.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path
from typing import Iterable

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_self_hosted_timeouts import _is_self_hosted, iter_workflows  # noqa: E402

HEAVY_REUSABLE = "reusable-flake-checks-ci-matrix.yml"
BASE_REF_TEST = re.compile(r"github\.base_ref\s*(==|!=)\s*'([^']*)'")
DEFAULT_LIGHT_MAX_MINUTES = 30
GUARD = re.compile(
    r"github\.event\.pull_request\.head\.repo\.full_name\s*==\s*github\.repository"
)


def _triggers(doc: dict) -> dict:
    # PyYAML reads the bare key `on` as the boolean True.
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {name: None for name in on}
    return on if isinstance(on, dict) else {}


def _text(value) -> str:
    """Every string scalar in a YAML value, joined: expressions stay verbatim."""
    if isinstance(value, dict):
        return "\n".join(_text(k) + "\n" + _text(v) for k, v in value.items())
    if isinstance(value, list):
        return "\n".join(_text(v) for v in value)
    return "" if value is None else str(value)


def _heavy_reason(job: dict, light_max: int) -> str | None:
    if HEAVY_REUSABLE in str(job.get("uses", "")):
        return "calls the flake-check matrix"
    if "macos" in (_text(job.get("runs-on")) + _text((job.get("strategy") or {}).get("matrix"))).lower():
        return "has a macOS leg"
    timeout = job.get("timeout-minutes")
    if isinstance(timeout, int) and timeout > light_max and _is_self_hosted(job):
        return f"runs self-hosted for up to {timeout} minutes"
    return None


def _skips_agents(job: dict, branch: str) -> bool:
    """The job-level if: skips PRs into branch, or the matrix drops its legs for them."""
    if ("!=", branch) in BASE_REF_TEST.findall(str(job.get("if", ""))):
        return True
    matrix = _text((job.get("strategy") or {}).get("matrix"))
    return ("==", branch) in BASE_REF_TEST.findall(matrix)


def check_workflow(path: Path, branch: str, mainline: str, light_max: int = DEFAULT_LIGHT_MAX_MINUTES) -> list[str]:
    doc = yaml.safe_load(path.read_text(encoding="utf-8"))
    if not isinstance(doc, dict):
        return []
    triggers = _triggers(doc)
    if "pull_request" not in triggers:
        return []
    violations: list[str] = []
    pr = triggers["pull_request"] or {}
    branches = pr.get("branches") if isinstance(pr, dict) else None
    names = None
    if branches is not None:
        names = [str(b) for b in (branches if isinstance(branches, list) else [branches])]
        if mainline in names and branch not in names:
            violations.append(
                f"{path} :: pull_request.branches names '{mainline}' but not '{branch}'"
            )
    covers_branch = names is None or branch in names
    for job_id, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        tests = BASE_REF_TEST.findall(str(job.get("if", ""))) + BASE_REF_TEST.findall(
            _text((job.get("strategy") or {}).get("matrix"))
        )
        for op, value in tests:
            if value != branch:
                violations.append(
                    f"{path} :: job '{job_id}' :: tests github.base_ref {op} '{value}'; only the '{branch}' exclusion is allowed"
                )
        if covers_branch:
            reason = _heavy_reason(job, light_max)
            if reason and not _skips_agents(job, branch):
                violations.append(f"{path} :: job '{job_id}' :: heavy job ({reason}) runs for PRs into '{branch}'")
            elif not reason and any(value == branch for _, value in tests):
                violations.append(f"{path} :: job '{job_id}' :: light job is skipped for PRs into '{branch}'")
        if "uses" not in job and not _is_self_hosted(job):
            continue
        if not GUARD.search(str(job.get("if", ""))):
            kind = "reusable-workflow call" if "uses" in job else "self-hosted job"
            violations.append(
                f"{path} :: job '{job_id}' :: {kind} has no same-repository guard for fork pull requests"
            )
    return violations


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "paths",
        nargs="*",
        default=[".github/workflows"],
        help="workflow files or directories (default: .github/workflows)",
    )
    parser.add_argument("--branch", default="agents", help="branch every PR-gating workflow must cover")
    parser.add_argument("--mainline", default="dev", help="branch that marks a workflow as PR-gating")
    parser.add_argument(
        "--light-max-minutes",
        type=int,
        default=DEFAULT_LIGHT_MAX_MINUTES,
        help=f"longest self-hosted timeout-minutes a light job may have (default {DEFAULT_LIGHT_MAX_MINUTES})",
    )
    args = parser.parse_args(list(argv) if argv is not None else None)

    violations: list[str] = []
    for wf in iter_workflows([Path(p) for p in args.paths]):
        violations.extend(check_workflow(wf, args.branch, args.mainline, args.light_max_minutes))
    for v in violations:
        print(v, file=sys.stderr)
    if violations:
        print(f"check-pr-gating-branches: {len(violations)} violation(s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
