#!/usr/bin/env python3
"""Contract test: every step that runs the Nix installer action gives it an empty token.

DeterminateSystems/nix-installer-action writes a non-empty `github-token` as
`access-tokens` to /etc/nix/nix.conf, where every later step of the job can
read it. The input defaults to the job's token, so a step has to set it to the
empty string. The action itself is named by commit.

Usage: test_nix_installer_token.py [GITHUB_DIR]
Without GITHUB_DIR it reads this repository's .github. After the files pass,
each negative control weakens setup-nix/action.yml in memory and must be
refused.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

INSTALLER = "determinatesystems/nix-installer-action@"
EMPTY = "        github-token: ''\n"
RETRY = "    - name: Install Nix (second attempt)\n"


def steps_of(document: object) -> list[dict]:
    """Every step of an action or a workflow."""
    if not isinstance(document, dict):
        return []
    jobs = document.get("jobs") or {}
    lists = [(document.get("runs") or {}).get("steps"), *((job or {}).get("steps") for job in jobs.values())]
    return [step for steps in lists for step in steps or []]


def check(text: str) -> tuple[int, list[str]]:
    """The number of installer steps in a file, and what is wrong with them."""
    installs = [s for s in steps_of(yaml.safe_load(text)) if str(s.get("uses", "")).lower().startswith(INSTALLER)]
    errors: list[str] = []
    for step in installs:
        name = step.get("name", step["uses"])
        token = (step.get("with") or {}).get("github-token")
        if token != "":
            errors.append(f"{name!r}: github-token is {token!r}, not the empty string")
        if not re.fullmatch(r"[0-9a-f]{40}", step["uses"].split("@", 1)[1]):
            errors.append(f"{name!r}: the action is not named by commit: {step['uses']}")
    return len(installs), errors


def main() -> int:
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2] / ".github"
    action = root / "setup-nix/action.yml"
    failures: list[str] = []
    found = {}
    for path in sorted(p for p in root.rglob("*") if p.suffix in (".yml", ".yaml") and p.is_file()):
        found[path], errors = check(path.read_text(encoding="utf-8"))
        failures += [f"{path.relative_to(root)}: {error}" for error in errors]
    if found.get(action) != 2:
        failures.append(f"setup-nix has {found.get(action)} installer steps, expected the install and its retry")

    if not failures:
        text = action.read_text(encoding="utf-8")
        head, tail = text.split(RETRY, 1)
        planted = "\n    - name: Planted\n      uses: DeterminateSystems/Nix-Installer-Action@v22\n"
        controls = {
            "an install without the input": head.replace(EMPTY, "") + RETRY + tail,
            "a retry without the input": head + RETRY + tail.replace(EMPTY, ""),
            "the job's token": text.replace(EMPTY, "        github-token: ${{ github.token }}\n", 1),
            "the input as a comment": text.replace(EMPTY, "        # github-token: ''\n", 1),
            "another installer step": text.rstrip("\n") + planted,
            "the action by tag": re.sub(r"(nix-installer-action@)[0-9a-f]{40}", r"\1v22", text, count=1),
        }
        for name, weakened in controls.items():
            if weakened == text or not check(weakened)[1]:
                failures.append(f"control {name!r} was accepted")
    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    if not failures:
        print(f"PASS: {sum(found.values())} installer steps in {len(found)} files, {len(controls)} weakened versions refused")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
