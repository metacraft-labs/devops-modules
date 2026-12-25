#!/usr/bin/env python3
"""Refuse a GARM module shell script that calls a command its own PATH
does not provide.

A script built with `pkgs.writeShellApplication` starts with
`export PATH="<runtimeInputs>:$PATH"`. Anything else the script calls comes
from whatever PATH it inherits: a systemd unit's default path carries
coreutils, findutils, gnugrep, gnused and systemd, an operator's shell
carries anything, and neither is declared. A command missing from both
returns 127, which a condition reads as "false"; a missing awk once made the
reconcile's failure ledger look empty and decided its exit code.

Usage: check_garm_script_tools.py SHFMT SCRIPT...

Each script is parsed with shfmt's JSON syntax tree
(https://github.com/mvdan/sh, `shfmt --to-json`). Every simple command
whose first word is a literal (bare, single- or double-quoted) is checked
against the directories of the script's `export PATH=` line, including those
in `$(...)`, `<(...)`, functions and conditions. Functions the script defines
and bash builtins and keywords are skipped; a word with an expansion in it
cannot be resolved statically and is skipped too, as is an absolute path that
exists.

The command behind a wrapper is checked as well (`env A=b cmd`, `exec cmd`,
`command cmd`, `timeout 5 cmd`, `nice`, `nohup`, `setsid`, `xargs cmd`), and
the body of a `trap '...'` is parsed as script text; `command -v` is a
probe, not a requirement. A shell given a string to run (`bash -c`,
`sh -c`), and a wrapper this check does not unwrap (`sudo`, `sg`, `flock`,
`systemd-run`, ...), hide the command from this check, so they are refused.

Prints one line per script (`OK n` or `MISSING n: a b`, n = the number of
distinct commands checked) and exits 1 if any script misses a command.
"""

import json
import os
import re
import subprocess
import sys

BUILTINS = set(
    """alias bg bind break builtin caller cd command compgen complete compopt
    continue declare dirs disown echo enable eval exec exit export false fc fg
    getopts hash help history jobs kill let local logout mapfile popd printf
    pushd pwd read readarray readonly return set shift shopt source suspend test
    times trap true type typeset ulimit umask unalias unset wait [ [[ . :
    coproc time""".split()
)


# Wrappers whose operand is the command to check, and how many operands of
# their own come first (timeout's duration).
WRAPPERS = {"env": 0, "exec": 0, "command": 0, "nice": 0, "nohup": 0,
            "setsid": 0, "xargs": 0, "timeout": 1}
# Wrapper options that take a separate value (`timeout -s KILL 5 cmd`).
VALUED_OPTIONS = {"timeout": {"-s", "--signal", "-k", "--kill-after"},
                  "xargs": {"-a", "-d", "-E", "-I", "-L", "-n", "-P", "-s"},
                  "nice": {"-n"}, "env": {"-u", "--unset", "-C", "--chdir"}}
INLINE_SHELLS = {"bash", "sh"}
# Wrappers this check does not unwrap; refused, like a command string.
OPAQUE_WRAPPERS = {"sg", "sudo", "runuser", "setpriv", "flock", "systemd-run",
                   "stdbuf", "ionice", "taskset", "chroot", "unshare"}


def literal(word):
    """The text of a word without expansions, or None."""
    parts = word.get("Parts", [])
    if len(parts) != 1:
        return None
    part = parts[0]
    if part.get("Type") in ("Lit", "SglQuoted"):
        return part.get("Value", "")
    if part.get("Type") == "DblQuoted":
        inner = part.get("Parts", [])
        if len(inner) == 1 and inner[0].get("Type") == "Lit":
            return inner[0]["Value"]
        if not inner:
            return ""
    return None


def parse(shfmt, text):
    return json.loads(
        subprocess.run(
            [shfmt, "--to-json"], input=text, capture_output=True, text=True, check=True
        ).stdout
    )


def call_commands(shfmt, args, commands, functions, refused):
    """Record the command(s) one simple command runs."""
    words = [literal(w) for w in args]
    i = 0
    while i < len(words):
        name = words[i]
        if name is None:
            return
        # `trap - SIG` and `trap '' SIG` reset or ignore; they run nothing.
        if name == "trap" and i + 1 < len(words) and words[i + 1] not in (None, "", "-"):
            collect(shfmt, parse(shfmt, words[i + 1]), commands, functions, refused)
            return
        # `command -v tool` probes for a tool; it is not a requirement.
        if name == "command" and i + 1 < len(words) and words[i + 1] in ("-v", "-V"):
            return
        if name in WRAPPERS:
            commands.add(name)
            skip = WRAPPERS[name]
            i += 1
            while i < len(words) and words[i] is not None and (
                words[i].startswith("-") or (name == "env" and "=" in words[i])
            ):
                i += 2 if words[i] in VALUED_OPTIONS.get(name, ()) else 1
            i += skip
            continue
        if name in OPAQUE_WRAPPERS:
            refused.add(f"{name} (runs a command this check does not unwrap)")
        elif name in INLINE_SHELLS and "-c" in words[i + 1 :]:
            refused.add(f"{name} (runs a command string this check cannot see)")
        commands.add(name)
        return


def collect(shfmt, node, commands, functions, refused):
    """Walk shfmt's tree: commands of calls, and declared functions."""
    if isinstance(node, dict):
        kind = node.get("Type")
        if kind == "FuncDecl":
            functions.add(node["Name"]["Value"])
        if kind == "CallExpr" and node.get("Args"):
            call_commands(shfmt, node["Args"], commands, functions, refused)
        for value in node.values():
            collect(shfmt, value, commands, functions, refused)
    elif isinstance(node, list):
        for value in node:
            collect(shfmt, value, commands, functions, refused)


def check(shfmt, script):
    with open(script, encoding="utf-8") as handle:
        text = handle.read()
    match = re.search(r'^export PATH="([^"]*)"', text, re.M)
    path = [d for d in (match.group(1).split(":") if match else []) if d and d != "$PATH"]
    commands, functions, refused = set(), set(), set()
    collect(shfmt, parse(shfmt, text), commands, functions, refused)
    checked, missing = [], sorted(refused)
    for command in sorted(commands - functions - BUILTINS):
        if "$" in command or "=" in command:
            continue
        checked.append(command)
        if command.startswith("/"):
            if not os.path.exists(command):
                missing.append(command)
        elif not any(os.access(os.path.join(d, command), os.X_OK) for d in path):
            missing.append(command)
    return checked, missing


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    shfmt, scripts = argv[1], argv[2:]
    failed = False
    for script in scripts:
        checked, missing = check(shfmt, script)
        name = os.path.basename(script)
        if missing:
            failed = True
            print(f"{name}: MISSING {len(checked)}: {' '.join(missing)}")
        else:
            print(f"{name}: OK {len(checked)}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
