#!/usr/bin/env python3
"""Contract suite for scripts/ci/check_immutable_refs.py.

  * POSITIVE: the real .github/ tree is clean.
  * NEGATIVE: one mutated copy of the real tree per way a moving ref can come
    back. Each must be rejected, and by the rule that names it (a rejection
    for some other reason would make the control vacuous).
  * VACUITY: the real tree has the constructs each rule reads (sha-pinned
    `uses:`, pinned `github:` refs, pinned raw URLs, `--inputs-from` registry
    refs), so a rule that silently stopped matching would be noticed.

Usage: test_immutable_refs.py [GITHUB_DIR] [CHECKER]
(defaults: this repository's .github/ and scripts/ci/check_immutable_refs.py)
"""

from __future__ import annotations

import importlib.util
import re
import shutil
import sys
import tempfile
from pathlib import Path

SHA_V7 = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7"
D1_SETUP_NIX = re.compile(r"metacraft-labs/devops-modules/\.github/setup-nix@[0-9a-f]{40} # D1")
NIXPKGS_PIN = "github:NixOS/nixpkgs/b25309931cfda5f0b8805f462a29897eeae50168"


def load_checker(path: Path):
    spec = importlib.util.spec_from_file_location("check_immutable_refs", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main() -> int:
    here = Path(__file__).resolve()
    args = [a for a in sys.argv[1:] if not a.startswith("-")]
    github = Path(args[0]) if args else here.parents[2] / ".github"
    checker = load_checker(Path(args[1]) if len(args) > 1 else here.parents[1] / "ci" / "check_immutable_refs.py")
    failures = 0

    def ok(name: str) -> None:
        print(f"ok   {name}")

    def bad(name: str, detail: str) -> None:
        nonlocal failures
        failures += 1
        print(f"FAIL {name}: {detail}")

    findings, scanned = checker.scan_paths([github])
    if findings:
        bad("positive control: the real tree is clean", "\n  " + "\n  ".join(findings))
    else:
        ok(f"positive control: the real tree is clean ({scanned} files)")

    # Vacuity: the constructs each rule reads are present in the real tree.
    text = "\n".join(p.read_text(errors="replace") for p in github.rglob("*") if p.is_file() and p.suffix in {".yml", ".yaml", ".sh"})
    for name, present in (
        ("sha-pinned third-party uses", SHA_V7 in text),
        ("sha-pinned devops-modules composite (D1)", D1_SETUP_NIX.search(text) is not None),
        ("pinned github: nixpkgs ref", NIXPKGS_PIN in text),
        ("pinned raw.githubusercontent URL", "raw.githubusercontent.com/metacraft-labs/devops-modules/${DEVOPS_MODULES_REF}/" in text),
        ("--inputs-from registry ref", re.search(r"--inputs-from \S+ nixpkgs#", text) is not None),
    ):
        (ok if present else lambda n: bad(n, "construct missing; the matching rule is untested"))(f"vacuity: {name}")

    def control(name: str, rel: str, old: str | re.Pattern, new: str, rule: str) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            copy = Path(tmp) / ".github"
            shutil.copytree(github, copy, symlinks=True)
            for path in [copy, *copy.rglob("*")]:
                if not path.is_symlink():
                    path.chmod(path.stat().st_mode | 0o200)
            target = copy / rel
            body = target.read_text()
            if isinstance(old, re.Pattern):
                mutated, count = old.subn(new, body, count=1)
            else:
                count = body.count(old)
                mutated = body.replace(old, new, 1)
            if count < 1:
                bad(name, f"mutation anchor {old!r} not found in {rel}")
                return
            target.write_text(mutated)
            found, _ = checker.scan_paths([copy])
            if not found:
                bad(name, "the checker PASSED a mutated tree")
            elif any(f"[{rule}]" in f for f in found):
                ok(f"control [{name}]: rejected by {rule}")
            else:
                bad(name, f"rejected, but not by {rule}: {found}")

    lint = "workflows/reusable-lint.yml"
    matrix = "workflows/reusable-flake-checks-ci-matrix.yml"
    setup = "setup-nix/action.yml"
    control("composite on @dev", matrix, D1_SETUP_NIX, "metacraft-labs/devops-modules/.github/setup-nix@dev", "uses-not-pinned")
    control("third-party action on a tag", lint, SHA_V7, "actions/checkout@v7", "uses-not-pinned")
    control("third-party action on main", setup, re.compile(r"nix-community/cache-nix-action@[0-9a-f]{40} # v7"), "nix-community/cache-nix-action@main", "uses-not-pinned")
    control("short sha", lint, SHA_V7, "actions/checkout@3d3c42e5 # v7", "uses-not-pinned")
    control("action with no ref", lint, SHA_V7, "actions/checkout", "uses-not-pinned")
    control("quoted action on a tag", lint, SHA_V7, "'actions/checkout@v7'", "uses-not-pinned")
    control("sha pin without its tag comment", lint, SHA_V7, "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1", "uses-pin-unlabelled")
    control(
        "flake ref on a branch",
        lint,
        'nix run --no-write-lock-file "github:metacraft-labs/devops-modules/${DEVOPS_MODULES_REF}#check-nixos-runner-hazards"',
        'nix run --no-write-lock-file "github:metacraft-labs/devops-modules/dev#check-nixos-runner-hazards"',
        "flake-ref-not-pinned",
    )
    control(
        "flake ref with no ref (default branch)",
        lint,
        "LINT_REPRO_FLAKE: github:metacraft-labs/devops-modules/${{ inputs.devops-modules-ref }}",
        "LINT_REPRO_FLAKE: github:metacraft-labs/devops-modules",
        "flake-ref-not-pinned",
    )
    control("nixpkgs on a channel", setup, NIXPKGS_PIN + "#attic-client", "github:NixOS/nixpkgs/nixos-unstable#attic-client", "flake-ref-not-pinned")
    control(
        "raw URL on a branch",
        lint,
        "raw.githubusercontent.com/metacraft-labs/devops-modules/${DEVOPS_MODULES_REF}/scripts/ci",
        "raw.githubusercontent.com/metacraft-labs/devops-modules/dev/scripts/ci",
        "raw-url-not-pinned",
    )
    control("registry ref", setup, NIXPKGS_PIN + "#attic-client", "nixpkgs#attic-client", "registry-ref")
    control(
        "registry ref on a continued line",
        matrix,
        re.compile(r"(\\\n\s*)" + re.escape("shell " + NIXPKGS_PIN + "#python3")),
        r"\1shell nixpkgs#python3",
        "registry-ref",
    )
    control("registry getFlake", lint, f'(builtins.getFlake "{NIXPKGS_PIN}")', '(builtins.getFlake "nixpkgs")', "registry-ref")
    control(
        "remote script piped into a shell",
        setup,
        'sudo install -m 0755 "$netbird_tmp/netbird" /usr/local/bin/netbird',
        "curl -fsSL https://pkgs.netbird.io/install.sh | sh",
        "pipe-to-shell",
    )
    control(
        "remote script piped into sudo bash",
        setup,
        'sudo install -m 0755 "$netbird_tmp/netbird" /usr/local/bin/netbird',
        "wget -qO- https://example.invalid/i.sh | sudo -E bash",
        "pipe-to-shell",
    )

    if failures:
        print(f"immutable-refs contract: {failures} failure(s)")
        return 1
    print("immutable-refs contract: all controls hold")
    return 0


if __name__ == "__main__":
    sys.exit(main())
