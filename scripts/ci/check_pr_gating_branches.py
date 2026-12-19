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


def check_workflow(path: Path, branch: str, mainline: str) -> list[str]:
    doc = yaml.safe_load(path.read_text(encoding="utf-8"))
    if not isinstance(doc, dict):
        return []
    triggers = _triggers(doc)
    if "pull_request" not in triggers:
        return []
    violations: list[str] = []
    pr = triggers["pull_request"] or {}
    branches = pr.get("branches") if isinstance(pr, dict) else None
    if branches is not None:
        names = [str(b) for b in (branches if isinstance(branches, list) else [branches])]
        if mainline in names and branch not in names:
            violations.append(
                f"{path} :: pull_request.branches names '{mainline}' but not '{branch}'"
            )
    for job_id, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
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
    args = parser.parse_args(list(argv) if argv is not None else None)

    violations: list[str] = []
    for wf in iter_workflows([Path(p) for p in args.paths]):
        violations.extend(check_workflow(wf, args.branch, args.mainline))
    for v in violations:
        print(v, file=sys.stderr)
    if violations:
        print(f"check-pr-gating-branches: {len(violations)} violation(s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
