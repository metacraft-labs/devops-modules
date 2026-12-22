#!/usr/bin/env python3
"""Refuse the Attic push token in any job that is not limited to a protected push.

`secrets.ATTIC_TOKEN` can upload to the Attic cache. A job that holds it can
write what every later build substitutes, so it may only run on a push to a
protected branch, in the PUSH_ENVIRONMENT environment. The token lives only in
that environment, whose deployment branches are the protected ones.

A job that names the token must declare `environment: attic-push` as a
literal (or as a literal `name:`). An expression-valued environment is
refused: GitHub does not document what an expression that evaluates to an
empty string does, so "no environment on a pull request" cannot rest on one.
A job that must run both on pull requests and on protected pushes is split
into two jobs instead, one without the token and one in the environment. A
job counts as limited to a protected push when either:

  (a) its workflow has no trigger but `push`, filtered to `branches` that are
      all in PROTECTED_BRANCHES (exact names, no globs, no tags), or
  (b) the job's own `if:` is a conjunction (`&&` at the top level, no `||`)
      with the conjunct `github.event_name == 'push'`, a conjunct that pins
      `github.ref` to protected branches (`github.ref == 'refs/heads/<b>'`, a
      parenthesised `||` of such comparisons, or
      `contains(fromJSON('[...]'), github.ref)` over such refs), and the
      conjunct `github.ref_protected`. The branch list says which branches
      are meant; `github.ref_protected` says the one pushed to is actually
      protected right now, so a list that outlives a branch's protection
      does not let its pushes through.

Everything else is refused: pull_request, merge_group, workflow_dispatch,
schedule, tag pushes, unfiltered pushes, a reusable workflow's job without
guard (b) (its caller decides the event), and a guard on a step only. A step guard is not
enough because the runner receives every secret its job's expressions name
when the job starts, before any step `if:` is evaluated.

A job that calls a reusable workflow cannot declare an environment. It is
accepted when it is limited to a protected push as above, or when it maps the
token only on one: `ATTIC_TOKEN: ${{ <guard> && secrets.ATTIC_TOKEN || '' }}`
with guard (b), naming it nowhere else. The callee job must then run in the
environment; a NOTE says so.

A job references the token when any value in it names `secrets.ATTIC_TOKEN`
or `secrets['ATTIC_TOKEN']` in any letter case (GitHub matches context and
secret names case-insensitively), when the workflow-level `env` does, or when
it calls a reusable workflow with `secrets: inherit` and that workflow
(local, followed here; remote, assumed) references it.

A secret whose name is computed (`secrets[format(...)]`, `secrets[matrix.x]`)
and any use of the whole `secrets` object (`toJSON(secrets)`,
`fromJSON(toJSON(secrets))`, `secrets` passed bare) is refused in every job
and in the workflow-level `env`, whatever the trigger: no reader can tell
which secrets such an expression reaches. Only `${{ }}` expressions and
`if:` values are searched, so the word in a shell script or a comment is not
a use.

Usage: check_attic_push_token_scope.py [PATH ...]   (files or directories;
default .github/workflows). Exit 1 on any finding.
"""

import json
import os
import re
import sys
from pathlib import Path

import yaml

PROTECTED_BRANCHES = frozenset({"dev", "agents", "main", "live"})
# The repositories that publish from a release tag, and the one prefix each
# may publish from. A tag guard is accepted only here, only for that prefix,
# and, like a branch guard, only together with github.ref_protected, which a
# tag ruleset over the prefix makes true. Every other tag is refused.
PROTECTED_TAG_PREFIXES = {
    "metacraft-labs/reprobuild": frozenset({"refs/tags/v"}),
    "agent-harbor/agent-harbor": frozenset({"refs/tags/v"}),
}
# The repository being checked (`--repo owner/name`, else GITHUB_REPOSITORY).
REPOSITORY = ""
PUSH_ENVIRONMENT = "attic-push"

TOKEN_RE = re.compile(
    r"(?<![\w.-])secrets\s*\.\s*ATTIC_TOKEN\b|(?<![\w.-])secrets\s*\[\s*'ATTIC_TOKEN'\s*\]",
    re.IGNORECASE,
)
STRING_LITERAL_RE = re.compile(r"'(?:[^']|'')*'")
# A use of the `secrets` context; group 1 is what follows it.
SECRETS_USE_RE = re.compile(r"(?<![\w.-])secrets\b(\s*(?:\.\s*[A-Za-z_][\w-]*|\[\s*'[^']*'\s*\]))?", re.IGNORECASE)
REF_PROTECTED_RE = re.compile(r"^(github\.ref_protected|github\.ref_protected\s*==\s*true)$")
EVENT_PUSH_RE = re.compile(r"^(github\.event_name\s*==\s*'push'|'push'\s*==\s*github\.event_name)$")
REF_EQ_RE = re.compile(r"^(?:github\.ref\s*==\s*'([^']*)'|'([^']*)'\s*==\s*github\.ref)$")
STARTS_WITH_RE = re.compile(r"^startsWith\(\s*github\.ref\s*,\s*'([^']*)'\s*\)$")
CONTAINS_RE = re.compile(r"^contains\(\s*fromJSON\(\s*'(\[.*\])'\s*\)\s*,\s*github\.ref\s*\)$")
GUARDED_MAPPING_RE = re.compile(r"^(.*)&&\s*secrets\s*\.\s*ATTIC_TOKEN\s*\|\|\s*''$", re.IGNORECASE)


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


def expression_bodies(text):
    """Every `${{ }}` body in `text`. A `}}` inside a string literal does not
    end the expression: `format('}}{0}', toJSON(secrets))` is one expression,
    and a split at the first `}}` would leave `toJSON(secrets)` outside it.
    Literals are single-quoted, with `''` for a quote. An expression left open
    runs to the end of the text."""
    bodies = []
    start = text.find("${{")
    while start >= 0:
        i = start + 3
        quoted = False
        while i < len(text):
            if quoted:
                if text[i] == "'":
                    if text[i + 1 : i + 2] == "'":
                        i += 2
                        continue
                    quoted = False
            elif text[i] == "'":
                quoted = True
            elif text.startswith("}}", i):
                break
            i += 1
        bodies.append(text[start + 3 : i])
        start = text.find("${{", i + 2)
    return bodies


def expressions(node, key=None):
    """The expression texts in `node`: every `${{ }}` body, and an `if:`
    value written without one."""
    if isinstance(node, str):
        bodies = expression_bodies(node)
        if key == "if" and "${{" not in node:
            bodies.append(node)
        yield from bodies
    elif isinstance(node, dict):
        for k, value in node.items():
            yield from expressions(value, k)
    elif isinstance(node, list):
        for item in node:
            yield from expressions(item, key if key == "if" else None)


def opaque_secrets(node):
    """Expressions that read a computed secret name or the whole object."""
    found = []
    for expr in expressions(node):
        # Blank out string literals, so a quoted word is never a use.
        masked = STRING_LITERAL_RE.sub("'x'", expr)
        for m in SECRETS_USE_RE.finditer(masked):
            if not m.group(1):
                found.append(" ".join(expr.split()))
                break
    return found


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
        alt = strip_parens(alt)
        m = STARTS_WITH_RE.match(alt)
        if m:
            if m.group(1) not in PROTECTED_TAG_PREFIXES.get(REPOSITORY, ()):
                return False
            continue
        m = REF_EQ_RE.match(alt)
        if not m or not protected_ref(m.group(1) or m.group(2)):
            return False
    return True


def guard_ok(condition):
    """True when `condition` is guard (b): push AND a listed protected
    github.ref AND github.ref_protected."""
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
    return (
        any(EVENT_PUSH_RE.match(c) for c in conjuncts)
        and any(not c.startswith("!") and pins_protected_ref(c) for c in conjuncts)
        and any(REF_PROTECTED_RE.match(strip_parens(c)) for c in conjuncts)
    )


def unwrap(expr):
    expr = " ".join(expr.split())
    if expr.startswith("${{") and expr.endswith("}}"):
        expr = expr[3:-2].strip()
    return expr


def environment_ok(job):
    """'literal' for `environment: attic-push` (or a literal `name:`),
    'expression' for any `${{ }}` value, None otherwise."""
    env = job.get("environment")
    if isinstance(env, dict):
        env = env.get("name")
    if not isinstance(env, str):
        return None
    if "${{" in env:
        return "expression"
    if env.strip() == PUSH_ENVIRONMENT:
        return "literal"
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


def check_file(path, findings, notes):
    doc = load(path)
    on = triggers(doc)
    for expr in opaque_secrets(doc.get("env")):
        findings.append(
            f"APT4 {path}: the workflow `env` reads secrets by a computed name or as a whole object "
            f"(`{expr}`); name each secret literally"
        )
    workflow_env_names = names_token(doc.get("env"))
    for name, job in (doc.get("jobs") or {}).items():
        job = job or {}
        opaque = opaque_secrets(job)
        if opaque:
            findings.append(
                f"APT4 {path}: job `{name}` reads secrets by a computed name or as a whole object "
                f"(`{opaque[0]}`); name each secret literally"
            )
            continue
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
            env = environment_ok(job)
            if env == "expression":
                findings.append(
                    f"APT3 {path}: job `{name}` can see secrets.ATTIC_TOKEN and its environment is an "
                    f"expression; declare `environment: {PUSH_ENVIRONMENT}` literally, splitting the job "
                    "if it also runs where it must not push"
                )
            elif env != "literal":
                findings.append(
                    f"APT3 {path}: job `{name}` can see secrets.ATTIC_TOKEN without "
                    f"`environment: {PUSH_ENVIRONMENT}`"
                )
            continue
        findings.append(
            f"APT1 {path}: job `{name}` can see secrets.ATTIC_TOKEN but is not limited to a push to "
            f"{', '.join(sorted(PROTECTED_BRANCHES))} (triggers: {', '.join(map(str, on)) or 'none'})"
        )


def main(argv):
    global REPOSITORY
    REPOSITORY = os.environ.get("GITHUB_REPOSITORY", "")
    if argv[:1] == ["--repo"]:
        if len(argv) < 2:
            print("usage: check_attic_push_token_scope.py [--repo owner/name] [PATH ...]", file=sys.stderr)
            return 2
        REPOSITORY, argv = argv[1], argv[2:]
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
            f"It needs `environment: {PUSH_ENVIRONMENT}`. "
            "Use secrets.ATTIC_PULL_TOKEN to read the cache; without it, use no cache.",
            file=sys.stderr,
        )
        return 1
    print(f"OK: {len(files)} workflow file(s); no job outside a protected push can see secrets.ATTIC_TOKEN")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
