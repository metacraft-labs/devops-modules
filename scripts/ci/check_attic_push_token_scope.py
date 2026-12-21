#!/usr/bin/env python3
"""Refuse the Attic push token in any job that is not limited to a protected push.

`secrets.ATTIC_TOKEN` can upload to the Attic cache. A job that holds it can
write what every later build substitutes, so it may only run on a push to a
protected branch, in the PUSH_ENVIRONMENT environment. The token lives only in
that environment, whose deployment branches are the protected ones.

A job that names the token must declare `environment: attic-push`, either
literally (or as `name:`) or as `${{ <guard> && 'attic-push' || '' }}` where
<guard> is guard (b) below, so the environment applies only on a protected
push and a pull request runs the job without it. A job counts as limited to a
protected push when either:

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

A job that calls a reusable workflow cannot declare an environment. It is
accepted when it is limited to a protected push as above, or when it maps the
token only on one: `ATTIC_TOKEN: ${{ <guard> && secrets.ATTIC_TOKEN || '' }}`
with guard (b), naming it nowhere else. The callee job must then run in the
environment; a NOTE says so.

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
printed as a NOTE. It too must declare the environment, in the conditional
form.

The exception EXPIRES: from CALLER_GATED_EXPIRES on, a caller-gated job is
refused like any other, so the push must have moved into a job of its own.
"Now" is `--today EPOCH`. The flake check passes `self.lastModified`, the
commit time of the evaluated tree, so one commit always gets the same verdict
and the check turns red for the first commit made on or after the date. The
date is kept as both a string and an epoch, and the two must agree.

Usage: check_attic_push_token_scope.py [--today EPOCH] [PATH ...]   (files or
directories; default .github/workflows; EPOCH defaults to the current time).
Exit 1 on any finding, 2 on a usage or internal-consistency error.
"""

import json
import re
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import yaml

PROTECTED_BRANCHES = frozenset({"dev", "agents", "main", "live"})
CALLER_GATED = {"reusable-flake-checks-ci-matrix.yml": frozenset({"build"})}
# The date by which the caller-gated push must move into its own job.
CALLER_GATED_EXPIRES = "2027-01-11"
CALLER_GATED_EXPIRES_EPOCH = 1799625600
PUSH_ENVIRONMENT = "attic-push"

TOKEN_RE = re.compile(
    r"secrets\s*\.\s*ATTIC_TOKEN\b|secrets\s*\[\s*'ATTIC_TOKEN'\s*\]|toJSON\s*\(\s*secrets\s*\)"
)
EVENT_PUSH_RE = re.compile(r"^(github\.event_name\s*==\s*'push'|'push'\s*==\s*github\.event_name)$")
REF_EQ_RE = re.compile(r"^(?:github\.ref\s*==\s*'([^']*)'|'([^']*)'\s*==\s*github\.ref)$")
CONTAINS_RE = re.compile(r"^contains\(\s*fromJSON\(\s*'(\[.*\])'\s*\)\s*,\s*github\.ref\s*\)$")
GUARDED_MAPPING_RE = re.compile(r"^(.*)&&\s*secrets\.ATTIC_TOKEN\s*\|\|\s*''$")
CONDITIONAL_ENV_RE = re.compile(r"^(.*)&&\s*'([^']*)'\s*\|\|\s*''$")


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


def unwrap(expr):
    expr = " ".join(expr.split())
    if expr.startswith("${{") and expr.endswith("}}"):
        expr = expr[3:-2].strip()
    return expr


def environment_ok(job):
    """'literal' for `environment: attic-push`, 'conditional' for the guarded
    form, None otherwise."""
    env = job.get("environment")
    if isinstance(env, dict):
        env = env.get("name")
    if not isinstance(env, str):
        return None
    if env.strip() == PUSH_ENVIRONMENT:
        return "literal"
    if "${{" not in env:
        return None
    m = CONDITIONAL_ENV_RE.match(unwrap(env))
    if m and m.group(2) == PUSH_ENVIRONMENT and guard_ok(m.group(1).strip()):
        return "conditional"
    return None


def guarded_mapping(job):
    """A reusable-workflow call that maps the token only on a protected push:
    `ATTIC_TOKEN: ${{ <guard> && secrets.ATTIC_TOKEN || '' }}`, and names it
    nowhere else."""
    secrets = job.get("secrets")
    if not isinstance(secrets, dict):
        return False
    if names_token({k: v for k, v in job.items() if k != "secrets"}):
        return False
    for value in secrets.values():
        if not names_token(value):
            continue
        m = GUARDED_MAPPING_RE.match(unwrap(str(value)))
        if not m or not guard_ok(m.group(1).strip()):
            return False
    return True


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
    if environment_ok(job) != "conditional":
        findings.append(
            f"APT3 {path}: job `{name}` must declare `environment: ${{{{ <protected push> && "
            f"'{PUSH_ENVIRONMENT}' || '' }}}}`"
        )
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
        f"its callers must pass ATTIC_TOKEN only on a protected push; the exception expires on "
        f"{CALLER_GATED_EXPIRES}"
    )


def check_file(path, findings, notes, today):
    doc = load(path)
    on = triggers(doc)
    workflow_env_names = names_token(doc.get("env"))
    for name, job in (doc.get("jobs") or {}).items():
        job = job or {}
        if not job_references(job, workflow_env_names, path):
            continue
        if job.get("uses"):
            if triggers_ok(on) or guard_ok(job.get("if")) or guarded_mapping(job):
                notes.append(
                    f"NOTE {path}: job `{name}` passes ATTIC_TOKEN to {job['uses']} on a protected push only; "
                    f"the callee job that uses it must run in environment {PUSH_ENVIRONMENT}"
                )
            else:
                findings.append(
                    f"APT1 {path}: job `{name}` passes secrets.ATTIC_TOKEN to {job['uses']} outside a push to "
                    f"{', '.join(sorted(PROTECTED_BRANCHES))}: map it as "
                    "`ATTIC_TOKEN: ${{ <protected push> && secrets.ATTIC_TOKEN || '' }}`"
                )
            continue
        if triggers_ok(on) or guard_ok(job.get("if")):
            if not environment_ok(job):
                findings.append(
                    f"APT3 {path}: job `{name}` can see secrets.ATTIC_TOKEN without "
                    f"`environment: {PUSH_ENVIRONMENT}`"
                )
            continue
        if name in CALLER_GATED.get(path.name, ()) and set(on) == {"workflow_call"} and not workflow_env_names:
            if today >= CALLER_GATED_EXPIRES_EPOCH:
                findings.append(
                    f"APT5 {path}: job `{name}`: the caller-gated exception expired on "
                    f"{CALLER_GATED_EXPIRES}; move the cache push into a job of its own"
                )
            else:
                check_caller_gated(path, name, job, findings, notes)
            continue
        findings.append(
            f"APT1 {path}: job `{name}` can see secrets.ATTIC_TOKEN but is not limited to a push to "
            f"{', '.join(sorted(PROTECTED_BRANCHES))} (triggers: {', '.join(map(str, on)) or 'none'})"
        )


def main(argv):
    derived = datetime.fromtimestamp(CALLER_GATED_EXPIRES_EPOCH, tz=timezone.utc).strftime("%Y-%m-%d")
    if derived != CALLER_GATED_EXPIRES or CALLER_GATED_EXPIRES_EPOCH % 86400:
        print(
            f"CALLER_GATED_EXPIRES ({CALLER_GATED_EXPIRES}) and its epoch "
            f"({CALLER_GATED_EXPIRES_EPOCH} = {derived}) disagree",
            file=sys.stderr,
        )
        return 2
    today = int(time.time())
    if argv[:1] == ["--today"]:
        if len(argv) < 2 or not argv[1].isdigit():
            print("--today needs an integer epoch", file=sys.stderr)
            return 2
        today, argv = int(argv[1]), argv[2:]
    paths = [Path(p) for p in argv] or [Path(".github/workflows")]
    files = []
    for p in paths:
        files.extend(sorted(p.glob("*.y*ml")) if p.is_dir() else [p])
    findings, notes = [], []
    for f in files:
        check_file(f, findings, notes, today)
    for line in notes:
        print(line)
    for line in findings:
        print(line, file=sys.stderr)
    if findings:
        print(
            "The Attic push token may only reach a job limited to a protected-branch push. "
            f"It needs `environment: {PUSH_ENVIRONMENT}`. "
            "Use secrets.ATTIC_PULL_TOKEN to read the cache; without it, use no cache.",
            file=sys.stderr,
        )
        return 1
    print(f"OK: {len(files)} workflow file(s); no job outside a protected push can see secrets.ATTIC_TOKEN")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
