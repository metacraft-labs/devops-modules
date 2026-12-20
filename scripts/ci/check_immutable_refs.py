#!/usr/bin/env python3
"""Fail when a workflow, composite action or action script names a moving ref.

Everything a job runs or fetches must be named by an immutable ref, so the
same commit of a workflow always runs the same code. A branch or a tag can be
moved by whoever can push to it, and the next run then executes the new code
with the job's secrets and on the job's runner.

SCOPE: every `*.yml`, `*.yaml` and `*.sh` file under the directories given
(default: this repository's `.github/`): the reusable and repository
workflows, the composite actions and the scripts those actions run. Comment
lines are ignored.

RULES (each finding names its rule):

  uses-not-pinned       a `uses:` that is neither a local path (`./…`) nor
                        `OWNER/REPO[/PATH]@<40-hex commit>`: a branch (`@dev`,
                        `@main`), a tag (`@v7`), a short sha, or no ref.
  uses-pin-unlabelled   a sha-pinned `uses:` without a trailing `# <tag>`
                        comment naming what the sha was resolved from. The
                        setup-nix alignment checker compares installer steps
                        by that tag, and a reviewer needs it to read a bump.
  flake-ref-not-pinned  a `github:` / `gitlab:` flake ref whose ref is not a
                        40-hex commit (`…/dev`, `…/nixos-unstable`, or none,
                        which is the default branch).
  raw-url-not-pinned    a raw.githubusercontent.com URL on a ref that is not a
                        40-hex commit.
  registry-ref          a flake-registry ref (`nixpkgs#jq`, `builtins.getFlake
                        "nixpkgs"`) in a command without `--inputs-from`: the
                        registry resolves it to a moving branch. With
                        `--inputs-from <flake>` it resolves through that
                        flake's lock, which pins it.
  pipe-to-shell         `curl … | sh` / `wget … | bash`: a remote script run
                        without a pinned ref or checksum.

A ref may also be one of ALLOWED_REF_EXPRESSIONS: the `devops-modules-ref`
input, which the workflows that take it refuse unless it is a 40-hex sha, the
shell variable compute-mcl-ref sets from it, and a revision read from a
flake.lock.

NOT COVERED: `actions/checkout` of another repository's branch (`ref: dev`).
That checks out data; the one such step (setup-nix-alignment.yml) compares
files and executes nothing from the checkout.

Usage: check_immutable_refs.py [DIR_OR_FILE ...]
Exit 0 when clean, 1 with one line per finding.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

SHA = re.compile(r"[0-9a-f]{40}")
ALLOWED_REF_EXPRESSIONS = {
    "${DEVOPS_MODULES_REF}",
    "${{ inputs.devops-modules-ref }}",
    r"\($locked.rev)",
    # reusable-flake-checks-ci-matrix.yml compute-mcl-ref: set only from a
    # value that step has just checked is a 40-hex sha.
    "${mcl_ref}",
}

USES = re.compile(r"""^\s*(?:-\s+)?uses:\s*(['"]?)([^\s'"#]+)\1\s*(?:#\s*(\S.*?))?\s*$""")
USES_PINNED = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[^@\s]+)?@([0-9a-f]{40})$")
FLAKE_REF = re.compile(
    r"""(?<![A-Za-z0-9_])(github|gitlab):([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)"""
    r"""(?:/((?:\$\{\{[^}]*\}\}|\$\{[A-Za-z0-9_]+\}|\\\([^)]*\)|[^#?\s"'\]\)/])+))?"""
)
RAW_URL = re.compile(
    r"""raw\.githubusercontent\.com/([^/\s"']+)/([^/\s"']+)/((?:\$\{\{[^}]*\}\}|\$\{[A-Za-z0-9_]+\}|[^/\s"'])+)"""
)
REGISTRY_REF = re.compile(r"""(?<![A-Za-z0-9_./:${}%-])([A-Za-z][A-Za-z0-9_-]*)#[A-Za-z_]""")
GET_FLAKE = re.compile(r"""getFlake\s*\(?\s*"([^"]+)\"""")
NIX_COMMAND = re.compile(r"(?<![A-Za-z0-9_.-])nix(?![A-Za-z0-9_-])")
PIPE_TO_SHELL = re.compile(r"\b(?:curl|wget)\b[^|]*\|\s*(?:sudo\s+(?:-\S+\s+)*)?(?:ba|z|da)?sh\b")


def logical_lines(text: str) -> list[tuple[int, str]]:
    """(first line number, line) with comment-only lines dropped and `\\` continuations joined."""
    out: list[tuple[int, str]] = []
    pending: tuple[int, str] | None = None
    for number, raw in enumerate(text.splitlines(), 1):
        if raw.lstrip().startswith("#"):
            continue
        if pending is not None:
            start, acc = pending
            raw = acc + " " + raw.strip()
            number = start
        if raw.rstrip().endswith("\\"):
            pending = (number, raw.rstrip()[:-1])
            continue
        pending = None
        out.append((number, raw))
    if pending is not None:
        out.append(pending)
    return out


def ref_ok(ref: str | None) -> bool:
    return ref is not None and (SHA.fullmatch(ref) is not None or ref in ALLOWED_REF_EXPRESSIONS)


def scan_text(label: str, text: str) -> list[str]:
    findings: list[str] = []

    def find(number: int, rule: str, message: str) -> None:
        findings.append(f"{label}:{number}: [{rule}] {message}")

    for number, line in logical_lines(text):
        uses = USES.match(line)
        if uses:
            target, comment = uses.group(2), uses.group(3)
            if not target.startswith("./"):
                pinned = USES_PINNED.match(target)
                if not pinned:
                    find(number, "uses-not-pinned", f"`uses: {target}` is not pinned to a 40-hex commit sha")
                elif not comment:
                    find(number, "uses-pin-unlabelled", f"`uses: {target}` has no `# <tag>` comment naming the ref it was resolved from")
            continue

        # Drop a trailing comment (whitespace, then `#`) before looking at code.
        code = re.sub(r"\s#\s.*$", "", line)

        for match in FLAKE_REF.finditer(code):
            if not ref_ok(match.group(4)):
                find(number, "flake-ref-not-pinned", f"`{match.group(0)}` does not name a 40-hex commit")
        for match in RAW_URL.finditer(code):
            if not ref_ok(match.group(3)):
                find(number, "raw-url-not-pinned", f"raw.githubusercontent.com URL on ref `{match.group(3)}`, not a 40-hex commit")
        if "--inputs-from" not in code:
            for match in GET_FLAKE.finditer(code):
                if ":" not in match.group(1) and not match.group(1).startswith(("/", ".")):
                    find(number, "registry-ref", f'`builtins.getFlake "{match.group(1)}"` resolves through the flake registry')
            if NIX_COMMAND.search(code):
                for match in REGISTRY_REF.finditer(code):
                    if "${{" in code[max(0, match.start() - 4) : match.start()]:
                        continue
                    find(number, "registry-ref", f"`{match.group(0)}…` resolves `{match.group(1)}` through the flake registry; pin it or add --inputs-from")
        if PIPE_TO_SHELL.search(code):
            find(number, "pipe-to-shell", "a remote script is piped into a shell")
    return findings


def scan_paths(paths: list[Path]) -> tuple[list[str], int]:
    files: list[Path] = []
    for path in paths:
        if path.is_dir():
            files += sorted(p for p in path.rglob("*") if p.is_file() and p.suffix in {".yml", ".yaml", ".sh"})
        else:
            files.append(path)
    findings: list[str] = []
    for f in files:
        findings += scan_text(str(f), f.read_text(errors="replace"))
    return findings, len(files)


def main(argv: list[str]) -> int:
    roots = [Path(a) for a in argv] or [Path(__file__).resolve().parents[2] / ".github"]
    findings, scanned = scan_paths(roots)
    for finding in findings:
        print(finding)
    if findings:
        print(f"immutable refs: {len(findings)} finding(s) in {scanned} file(s)")
        return 1
    print(f"immutable refs: {scanned} file(s) clean")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
