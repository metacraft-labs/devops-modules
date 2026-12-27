#!/usr/bin/env python3
"""Refuse a GARM password passed to garm-cli or garm on the command line.

A process's argv is world-readable through /proc/<pid>/cmdline and ps(1) for
as long as the process runs. `garm-cli init|profile add|profile login
--password "$pw"`, and `garm admin password-reset --new-password "$pw"`,
therefore hand the GARM admin password to every local user on the host that
runs them. garm-cli takes the password from a file
(`--password-file`, upstream since cloudbase/garm 982e361b) or from its prompt
on stdin, and the tooling here can also log in through the REST API with the
request body on stdin, as the garm module's reconcile does.

Only files that mention GARM are in scope (`garm`, any case). In those:

    GPA1 `--password` or `--new-password` as a whole flag (not
        `--password-file`, `--new-password-file` or `--password-stdin`)
        anywhere on a line that is not a comment. The flag is matched
        without requiring `garm-cli` on the same line, so a command split
        over several lines, or over adjacent Python string literals, is
        still caught.
    GPA2 garm-cli's short form `-p` after a garm-cli invocation on the same
        logical line (backslash continuations joined).

A line that must name the flag for another reason (a test that checks a
mock refuses it, say) carries the marker `garm-argv-gate: allow`.

Usage: check_garm_password_argv.py [--list] PATH...
Exits 1 when it finds anything, and names each finding as path:line.
"""

import os
import re
import sys

MARKER = "garm-argv-gate: allow"
EXTENSIONS = {".nix", ".sh", ".bash", ".py", ".ps1", ".yml", ".yaml", ".just"}
NAMES = {"Justfile", "justfile"}
# This file spells the patterns out, so it would refuse itself.
EXEMPT = {"check_garm_password_argv.py"}

LONG_FLAG = re.compile(r"(?<![\w-])--(?:new-)?password(?![\w-])")
# garm-cli as a command, not as a path component such as
# `$HOME/.local/share/garm-cli` or `${pkg}/bin/garm-cli` in an assignment.
CLI = re.compile(r"(?<![\w./-])garm-cli(?![\w./-])|GARM_CLI|\bprofile\s+(?:login|add)\b")
SHORT_FLAG = re.compile(r"(?<![\w-])-p(?=[\s=\"']|$)")


def in_scope(path):
    name = os.path.basename(path)
    if name in EXEMPT:
        return False
    return name in NAMES or os.path.splitext(name)[1] in EXTENSIONS


def candidate_files(roots):
    for root in roots:
        if os.path.isfile(root):
            yield root
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d != ".git")
            for name in sorted(filenames):
                path = os.path.join(dirpath, name)
                if in_scope(path):
                    yield path


def is_comment(line):
    return line.lstrip().startswith("#")


def logical_lines(lines):
    """Yield (first line number, joined text) over backslash continuations."""
    start, parts = None, []
    for number, line in enumerate(lines, 1):
        if start is None:
            start = number
        if line.rstrip().endswith("\\"):
            parts.append(line.rstrip()[:-1])
            continue
        parts.append(line)
        yield start, " ".join(parts)
        start, parts = None, []
    if parts:
        yield start, " ".join(parts)


def scan_file(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError as error:
        return [f"{path}: cannot read: {error}"], False
    if not re.search(r"garm", text, re.IGNORECASE):
        return [], False
    lines = text.splitlines()
    findings = []
    for number, line in enumerate(lines, 1):
        if MARKER in line or is_comment(line):
            continue
        if LONG_FLAG.search(line):
            findings.append(f"{path}:{number}: GPA1 a GARM password flag on a command line: {line.strip()}")
    for number, line in logical_lines(lines):
        if MARKER in line or is_comment(line):
            continue
        cli = CLI.search(line)
        if cli and SHORT_FLAG.search(line, cli.end()) and not LONG_FLAG.search(line):
            findings.append(f"{path}:{number}: GPA2 garm-cli -p (the password) on a command line: {line.strip()}")
    return findings, True


def main(argv):
    listing = "--list" in argv
    roots = [arg for arg in argv if arg != "--list"]
    if not roots:
        print(__doc__, file=sys.stderr)
        return 2
    findings, scanned = [], 0
    for path in candidate_files(roots):
        file_findings, garm_file = scan_file(path)
        findings.extend(file_findings)
        if garm_file:
            scanned += 1
            if listing:
                print(f"scanned {path}")
    for finding in findings:
        print(finding, file=sys.stderr)
    print(f"garm-password-argv: {scanned} GARM file(s) scanned, {len(findings)} finding(s)")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
