#!/usr/bin/env python3
"""Refuse an `attic login` whose configuration can outlive the job.

`attic login` writes the token it is given into the Attic client's
configuration, `$XDG_CONFIG_HOME/attic/config.toml`, which defaults to
`$HOME/.config/attic/config.toml`. On a persistent self-hosted runner $HOME
outlives the job, so the token would be left for every later job on the host.

Every `run:` script in the workflows and actions given, and every shell script
(`*.sh`), that runs `attic login` must therefore run it, and every other Attic client command of that script,
with `XDG_CONFIG_HOME` set to a directory the script creates with
`mktemp -d` (or a path inside one) that is either under RUNNER_TEMP, which
the runner empties between jobs, or removed by an EXIT trap of the script.
`XDG_CONFIG_HOME` may be set as a prefix assignment, through `env`, or inside
the array a `"${attic[@]}" ...` call expands, or inside the body of a shell
function named `attic` that the script calls. A client run through a variable
(`attic=".../bin/attic"`, then `"$attic" login`) is checked the same way.

ALS1  an `attic login` without such a configuration directory.
ALS2  another Attic client command, in a script that logs in, without it.
ALS3  a script that logs in and names a netrc or an Attic configuration
      under $HOME, other than to read it: a variable holding such a path may
      only be tested (`-f`, `-e`, `-s`, `-r`) or read with `<`.

A line that only prints (`echo`, `printf` to the terminal) is not a command
of the client, so a hint that spells one out is not checked.

Usage: check_attic_login_scope.py [PATH ...]   (files or directories;
default .github, modules and scripts). Exit 1 on any finding.
"""

import re
import sys
from pathlib import Path

import yaml

# Not inside a quoted label such as `"attic login"`.
ATTIC_RE = re.compile(r"(?<![\w./\"'-])attic\s+(login|push|watch-store|use|cache)\b")
ARRAY_CALL_RE = re.compile(r'"\$\{(\w+)\[@\]\}"\s+(login|push|watch-store|use|cache)\b')
XDG_RE = re.compile(r'XDG_CONFIG_HOME="?\$\{?(\w+)\}?')
SCALAR_CALL_RE = re.compile(r'"\$\{?(\w+)\}?"\s+(login|push|watch-store|use|cache)\b')
PRINT_RE = re.compile(r"^\s*(echo|printf)\b")
HOME_SECRET_RE = re.compile(r"(?:\$\{?HOME\b\}?|~)/[^\s\"';|)]*(?:netrc|\.config/attic)")
FUNCTION_RE = re.compile(r"^\s*(?:function\s+)?attic\s*\(\)\s*\{?\s*$")


HEREDOC_RE = re.compile(r"<<(-?)\s*(['\"]?)(\w+)\2")


def logical_lines(script):
    """Lines with backslash continuations joined, without comments and
    without the bodies of here-documents, which are text, not commands."""
    out, cur, until = [], "", None
    for line in script.splitlines():
        if until is not None:
            if line.strip() == until:
                until = None
            continue
        m = HEREDOC_RE.search(line)
        if m and not line.lstrip().startswith("#"):
            until = m.group(3)
        if line.rstrip().endswith("\\"):
            cur += line.rstrip()[:-1] + " "
            continue
        out.append(cur + line)
        cur = ""
    if cur:
        out.append(cur)
    return [l for l in out if not l.lstrip().startswith("#")]


def scoped_dirs(lines):
    """Variables naming a private directory that cannot outlive the job."""
    made, under_temp, trapped, parent = set(), set(), set(), {}
    for line in lines:
        m = re.match(
            r'\s*(?:if\s+!\s+)?(?:local\s+)?(\w+)="?\$\(mktemp -d\b([^)]*)\)"?\s*(?:\|\|.*|;\s*then)?$', line
        )
        if m:
            made.add(m.group(1))
            if "RUNNER_TEMP" in m.group(2):
                under_temp.add(m.group(1))
            continue
        m = re.match(r'\s*(?:local\s+)?(\w+)="\$\{?(\w+)\}?/[^"$]+"\s*$', line)
        if m:
            if m.group(2) == "RUNNER_TEMP":
                # A fixed path under RUNNER_TEMP, which the runner empties.
                made.add(m.group(1))
                under_temp.add(m.group(1))
            else:
                parent[m.group(1)] = m.group(2)
        for t in re.finditer(r"trap\s+'([^']*)'\s+EXIT", line):
            for v in re.findall(r'rm -rf (?:-- )?"?\$\{?(\w+)', t.group(1)):
                trapped.add(v)

    def ok(var, depth=0):
        if depth > 4:
            return False
        if var in made:
            return var in under_temp or var in trapped
        if var in parent:
            return ok(parent[var], depth + 1)
        return False

    return ok


def runs(node):
    """(label, script) for every `run:` script in a workflow or action."""
    if isinstance(node, dict):
        if isinstance(node.get("run"), str):
            name = node.get("name")
            yield (f"step `{name}`" if isinstance(name, str) else "a step"), node["run"]
        for value in node.values():
            yield from runs(value)
    elif isinstance(node, list):
        for item in node:
            yield from runs(item)


def attic_function_body(lines):
    """The body of a shell function named `attic`, or None."""
    for i, line in enumerate(lines):
        if FUNCTION_RE.match(line):
            body = []
            for inner in lines[i + 1 :]:
                if re.match(r"^\s*\}\s*$", inner):
                    return "\n".join(body)
                body.append(inner)
            return "\n".join(body)
    return None


def home_path_written(lines):
    """Each $HOME netrc or Attic configuration the script does more than read.
    A variable holding one may only be tested or read with `<`."""
    found = []
    held = {}
    for line in lines:
        m = re.match(r'\s*(?:local\s+)?(\w+)="?([^"\s]*)"?\s*$', line)
        if m and HOME_SECRET_RE.search(m.group(2)):
            held[m.group(1)] = HOME_SECRET_RE.search(m.group(2)).group(0)
            continue
        m = HOME_SECRET_RE.search(line)
        if m and not re.search(r'<\s*"?' + re.escape(m.group(0)), line):
            found.append(m.group(0))
    for var, named in held.items():
        use = re.compile(r"\$\{?" + var + r"\b")
        read = re.compile(r'(?:<|-[fesr])\s*"?\$\{?' + var + r"\b")
        for line in lines:
            if re.match(r'\s*(?:local\s+)?' + var + r'=', line):
                continue
            uses = len(use.findall(line))
            if uses and uses != len(read.findall(line)):
                found.append(named)
                break
    return found


def check_script(path, where, script, findings):
    lines = logical_lines(script)
    arrays, scalars = {}, set()
    for line in lines:
        m = re.match(r"\s*(?:(?:local|declare|typeset)\s+(?:-a\s+)?)?(\w+)=\((.*)\)\s*$", line)
        if m:
            arrays[m.group(1)] = m.group(2)
        m = re.match(r"\s*(?:local\s+)?(\w+)=(.*)$", line)
        if m and re.search(r"\battic\b", m.group(2)) and not m.group(2).startswith("("):
            scalars.add(m.group(1))
    ok = scoped_dirs(lines)

    def scoped(text):
        return any(ok(v) for v in XDG_RE.findall(text))

    body = attic_function_body(lines)
    function_scoped = body is not None and scoped(body)
    calls = []
    exported = False  # XDG_CONFIG_HOME set for the rest of the script
    for line in lines:
        if re.match(r'\s*(?:export\s+)?XDG_CONFIG_HOME=("[^"]*"|\S*)\s*$', line):
            exported = scoped(line)
            continue
        if PRINT_RE.match(line) or FUNCTION_RE.match(line):
            continue
        if body is not None and line in body.splitlines():
            continue
        for m in ATTIC_RE.finditer(line):
            calls.append(
                (m.group(1), exported or scoped(line[: m.start()]) or (body is not None and function_scoped))
            )
        for m in ARRAY_CALL_RE.finditer(line):
            calls.append(
                (m.group(2), exported or scoped(line[: m.start()]) or scoped(arrays.get(m.group(1), "")))
            )
        for m in SCALAR_CALL_RE.finditer(line):
            if m.group(1) in scalars:
                calls.append((m.group(2), exported or scoped(line[: m.start()])))
    logs_in = any(cmd == "login" for cmd, _ in calls)
    for cmd, is_scoped in calls:
        if is_scoped or not logs_in:
            continue
        code = "ALS1" if cmd == "login" else "ALS2"
        findings.append(
            f"{code} {path}: {where} runs `attic {cmd}` without XDG_CONFIG_HOME set to a private "
            f"directory under RUNNER_TEMP or removed by an EXIT trap"
        )
    if logs_in:
        for named in home_path_written(lines):
            findings.append(
                f"ALS3 {path}: {where} handles the Attic token and writes `{named}` under $HOME, "
                f"which outlives the job on a persistent runner"
            )


def files(args):
    for arg in args:
        p = Path(arg)
        if p.is_dir():
            # Test fixtures are checked by the test that names them.
            yield from sorted(
                q
                for q in p.rglob("*")
                if q.suffix in (".yml", ".yaml", ".sh") and q.is_file() and "fixtures" not in q.parts
            )
        else:
            yield p


def main(argv):
    args = argv[1:] or [".github", "modules", "scripts"]
    findings, count = [], 0
    for path in files(args):
        if path.suffix == ".sh":
            count += 1
            check_script(path, "the script", path.read_text(errors="replace"), findings)
            continue
        try:
            doc = yaml.safe_load(path.read_text())
        except yaml.YAMLError:
            continue
        count += 1
        for where, script in runs(doc):
            check_script(path, where, script, findings)
    findings = list(dict.fromkeys(findings))  # a YAML alias repeats a step
    for f in findings:
        print(f, file=sys.stderr)
    if findings:
        print(
            "`attic login` writes its token into the client configuration; give every Attic client command "
            'XDG_CONFIG_HOME="$dir" with dir="$(mktemp -d "$RUNNER_TEMP/attic-config.XXXXXXXX")".',
            file=sys.stderr,
        )
        return 1
    print(f"OK: {count} file(s); every attic login keeps its configuration in a private job directory")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
