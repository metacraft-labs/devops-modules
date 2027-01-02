#!/usr/bin/env python3
"""Refuse the Attic push token in any job that is not limited to a protected push.

`secrets.ATTIC_TOKEN` can upload to the Attic cache. A job that holds it can
write what every later build substitutes, so it may only run on a push to a
protected branch. A job counts as limited to that when either:

  (a) its workflow has no trigger but `push`, filtered to `branches` that are
      all in PROTECTED_BRANCHES (exact names, no globs, no tags), or
  (b) the job's own `if:` is a conjunction (`&&` at the top level, no `||`)
      with the conjunct `github.event_name == 'push'` and a conjunct that pins
      `github.ref` to protected branches: `github.ref == 'refs/heads/<b>'`, a
      parenthesised `||` of such comparisons, or
      `contains(fromJSON('[...]'), github.ref)` over such refs.

Everything else is refused: pull_request, merge_group, workflow_dispatch,
schedule, tag pushes, unfiltered pushes, a reusable workflow's jobs (their
caller decides the event), and a guard on a step only. A step guard is not
enough because the runner receives every secret its job's expressions name
when the job starts, before any step `if:` is evaluated.

A job references the token when any value in it names `secrets.ATTIC_TOKEN`
or `toJSON(secrets)`, when the workflow-level `env` does, or when it calls a
reusable workflow with `secrets: inherit` and that workflow (local, followed
here; remote, assumed) references it.

CALLER_GATED lists the reusable-workflow jobs that cannot be split: the push
steps must run in the job that built the store paths. Such a job is accepted
only if every step that names the token carries guard (b) in its own `if:`,
and nothing else in the job names it. That keeps the push off pull requests,
but the job still receives the token whenever its caller passes it, so its
callers must pass ATTIC_TOKEN only on a protected push. Each acceptance is
printed as a NOTE.

Usage: check_attic_push_token_scope.py [PATH ...]   (files or directories;
default .github/workflows). Exit 1 on any finding.
"""

import json
import re
import sys
from pathlib import Path

import yaml

PROTECTED_BRANCHES = frozenset({"dev", "agents", "main", "live"})
CALLER_GATED = {"reusable-flake-checks-ci-matrix.yml": frozenset({"build"})}

TOKEN_RE = re.compile(
    r"secrets\s*\.\s*ATTIC_TOKEN\b|secrets\s*\[\s*'ATTIC_TOKEN'\s*\]|toJSON\s*\(\s*secrets\s*\)"
)
EVENT_PUSH_RE = re.compile(r"^(github\.event_name\s*==\s*'push'|'push'\s*==\s*github\.event_name)$")
REF_EQ_RE = re.compile(r"^(?:github\.ref\s*==\s*'([^']*)'|'([^']*)'\s*==\s*github\.ref)$")
CONTAINS_RE = re.compile(r"^contains\(\s*fromJSON\(\s*'(\[.*\])'\s*\)\s*,\s*github\.ref\s*\)$")


def strings(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for key, value in node.items():
            yield from strings(key)
            yield from strings(value)
    elif isinstance(node, list):
        for item in node:
            yield from strings(item)


def names_token(node):
    return any(TOKEN_RE.search(text) for text in strings(node))


def triggers(doc):
    on = doc.get(True, doc.get("on"))
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {name: None for name in on}
    return dict(on or {})


def split_top(expr, op):
    parts, depth, quote, start, i = [], 0, False, 0, 0
    while i < len(expr):
        ch = expr[i]
        if ch == "'":
            quote = not quote
        elif not quote and ch == "(":
            depth += 1
        elif not quote and ch == ")":
            depth -= 1
        elif not quote and depth == 0 and expr.startswith(op, i):
            parts.append(expr[start:i].strip())
            start = i + len(op)
            i += len(op)
            continue
        i += 1
    parts.append(expr[start:].strip())
    return parts


def strip_parens(expr):
    expr = expr.strip()
    while expr.startswith("(") and expr.endswith(")"):
        depth = 0
        for i, ch in enumerate(expr):
            depth += ch == "("
            depth -= ch == ")"
            if depth == 0 and i != len(expr) - 1:
                return expr
        expr = expr[1:-1].strip()
    return expr


def protected_ref(ref):
    return ref.startswith("refs/heads/") and ref[len("refs/heads/") :] in PROTECTED_BRANCHES


def pins_protected_ref(term):
    term = strip_parens(term)
    m = CONTAINS_RE.match(term)
    if m:
        try:
            refs = json.loads(m.group(1))
        except ValueError:
            return False
        return bool(refs) and all(isinstance(r, str) and protected_ref(r) for r in refs)
    alternatives = split_top(term, "||")
    for alt in alternatives:
        m = REF_EQ_RE.match(strip_parens(alt))
        if not m or not protected_ref(m.group(1) or m.group(2)):
            return False
    return True


def guard_ok(condition):
    """True when `condition` is guard (b): push AND a protected github.ref."""
    if not isinstance(condition, str):
        return False
    expr = " ".join(condition.split())
    if expr.startswith("${{") and expr.endswith("}}"):
        expr = expr[3:-2].strip()
    if "${{" in expr:
        return False
    expr = strip_parens(expr)
    if len(split_top(expr, "||")) != 1:
        return False
    conjuncts = split_top(expr, "&&")
    return any(EVENT_PUSH_RE.match(c) for c in conjuncts) and any(
        not c.startswith("!") and pins_protected_ref(c) for c in conjuncts
    )


def triggers_ok(on):
    if set(on) != {"push"}:
        return False
    push = on["push"]
    if not isinstance(push, dict):
        return False
    if any(key in push for key in ("branches-ignore", "tags", "tags-ignore")):
        return False
    branches = push.get("branches")
    return (
        isinstance(branches, list)
        and bool(branches)
        and all(isinstance(b, str) and b in PROTECTED_BRANCHES for b in branches)
    )


def load(path):
    return yaml.safe_load(path.read_text()) or {}


def callee_names_token(uses, workflow_path, seen):
    if not uses.startswith("./"):
        return True  # remote reusable workflow: assume it reads what it inherits
    callee = workflow_path.parent / Path(uses).name
    if callee in seen:
        return False
    if not callee.is_file():
        return True
    doc = load(callee)
    seen = seen | {callee}
    if names_token(doc.get("env")):
        return True
    for job in (doc.get("jobs") or {}).values():
        if names_token(job):
            return True
        if job.get("secrets") == "inherit" and callee_names_token(str(job.get("uses", "")), callee, seen):
            return True
    return False


def job_references(job, workflow_env_names, path):
    if workflow_env_names or names_token(job):
        return True
    uses = job.get("uses")
    return bool(uses) and job.get("secrets") == "inherit" and callee_names_token(str(uses), path, {path})


def check_caller_gated(path, name, job, findings, notes):
    for key, value in job.items():
        if key != "steps" and names_token(value):
            findings.append(f"APT2 {path}: job `{name}` names the push token in `{key}`; only guarded steps may")
    guarded = 0
    for index, step in enumerate(job.get("steps") or [], 1):
        if not names_token(step):
            continue
        label = step.get("name", step.get("uses", ""))
        if not guard_ok(step.get("if")):
            findings.append(
                f"APT2 {path}: job `{name}` step {index} ({label}) names the push token "
                "without a protected-push `if:`"
            )
        else:
            guarded += 1
    notes.append(
        f"NOTE {path}: job `{name}` is caller-gated: {guarded} guarded step(s) read the push token; "
        "its callers must pass ATTIC_TOKEN only on a protected push"
    )


def check_file(path, findings, notes):
    doc = load(path)
    on = triggers(doc)
    workflow_env_names = names_token(doc.get("env"))
    for name, job in (doc.get("jobs") or {}).items():
        job = job or {}
        if not job_references(job, workflow_env_names, path):
            continue
        if triggers_ok(on) or guard_ok(job.get("if")):
            continue
        if name in CALLER_GATED.get(path.name, ()) and set(on) == {"workflow_call"} and not workflow_env_names:
            check_caller_gated(path, name, job, findings, notes)
            continue
        findings.append(
            f"APT1 {path}: job `{name}` can see secrets.ATTIC_TOKEN but is not limited to a push to "
            f"{', '.join(sorted(PROTECTED_BRANCHES))} (triggers: {', '.join(map(str, on)) or 'none'})"
        )


def main(argv):
    paths = [Path(p) for p in argv] or [Path(".github/workflows")]
    files = []
    for p in paths:
        files.extend(sorted(p.glob("*.y*ml")) if p.is_dir() else [p])
    findings, notes = [], []
    for f in files:
        check_file(f, findings, notes)
    for line in notes:
        print(line)
    for line in findings:
        print(line, file=sys.stderr)
    if findings:
        print(
            "The Attic push token may only reach a job limited to a protected-branch push. "
            "Use secrets.ATTIC_PULL_TOKEN to read the cache; without it, use no cache.",
            file=sys.stderr,
        )
        return 1
    print(f"OK: {len(files)} workflow file(s); no job outside a protected push can see secrets.ATTIC_TOKEN")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
