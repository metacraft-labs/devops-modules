#!/usr/bin/env python3
"""Contract suite for scripts/ci/check_immutable_refs.py.

  * POSITIVE: the real .github/ tree, and the files its workflows run from
    this repository, are clean.
  * NEGATIVE: one mutated copy of the real tree per way a moving ref can come
    back. Each must be rejected, and by the rule that names it (a rejection
    for some other reason would make the control vacuous).
  * VACUITY: the real tree has the constructs each rule reads (sha-pinned
    `uses:`, pinned `github:` refs, pinned raw URLs, `--inputs-from` registry
    refs, validated ref inputs, checkouts at a validated commit, a data-only
    checkout, followed scripts), so a rule that silently stopped matching
    would be noticed.

Usage: test_immutable_refs.py [GITHUB_DIR] [CHECKER]
(defaults: this repository's .github/ and scripts/ci/check_immutable_refs.py;
the copies also take scripts/ and terraform/ from GITHUB_DIR's parent, for the
files the workflows run)
"""

from __future__ import annotations

import importlib.util
import re
import shutil
import sys
import tempfile
from pathlib import Path

SHA_V7 = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7"
SELF_SETUP_NIX = re.compile(r"metacraft-labs/devops-modules/\.github/setup-nix@[0-9a-f]{40} # composites pinned to immutable refs")
NIXPKGS_PIN = "github:NixOS/nixpkgs/b25309931cfda5f0b8805f462a29897eeae50168"
VALIDATE_LINT_REF = '''          if ! [[ "$DEVOPS_MODULES_REF" =~ ^[0-9a-f]{40}$ ]]; then
            echo "::error title=devops-modules-ref::devops-modules-ref must be a 40-hex commit sha, got '$DEVOPS_MODULES_REF'"
            exit 1
          fi
'''
TOOLING_CHECKOUT = '''          repository: metacraft-labs/devops-modules
          ref: ${{ steps.tooling-ref.outputs.sha }}
'''
TOOLING_VALIDATE = '''          if ! [[ "$tooling_ref" =~ ^[0-9a-f]{40}$ ]]; then'''
ALIGNMENT_CHECKOUT = '''          path: .alignment/metacraft-github-actions
          persist-credentials: false
'''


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
    followed = set()
    import yaml

    for wf in github.glob("workflows/*.y*ml"):
        followed |= checker.followed_files(yaml.safe_load(wf.read_text()), github.parent)
    for name, present in (
        ("sha-pinned third-party uses", SHA_V7 in text),
        ("sha-pinned devops-modules composite", SELF_SETUP_NIX.search(text) is not None),
        ("pinned github: nixpkgs ref", NIXPKGS_PIN in text),
        ("pinned raw.githubusercontent URL", "raw.githubusercontent.com/metacraft-labs/devops-modules/${DEVOPS_MODULES_REF}/" in text),
        ("--inputs-from registry ref", re.search(r"--inputs-from \S+ nixpkgs#", text) is not None),
        ("a validated devops-modules-ref input", VALIDATE_LINT_REF in text),
        ("a cross-repository checkout at a validated step output", TOOLING_CHECKOUT in text),
        ("a cross-repository checkout at job.workflow_sha", "ref: ${{ job.workflow_sha }}" in text),
        ("a data-only checkout", ALIGNMENT_CHECKOUT in text),
        ("a hash-pinned pip install", "--require-hashes" in text),
        ("followed scripts (run from a self-checkout or fetched by raw URL)", len(followed) >= 8),
    ):
        (ok if present else lambda n: bad(n, "construct missing; the matching rule is untested"))(f"vacuity: {name}")

    def control(name: str, rel: str, old: str | re.Pattern, new: str, rule: str, root_rel: bool = False) -> None:
        """Mutate one file of a copy of the tree; the checker must refuse it by `rule`.

        `rel` is relative to .github/, or to the repository root with `root_rel`.
        """
        with tempfile.TemporaryDirectory() as tmp:
            copy = Path(tmp) / ".github"
            shutil.copytree(github, copy, symlinks=True)
            for extra in ("scripts", "terraform"):
                if (github.parent / extra).is_dir():
                    shutil.copytree(github.parent / extra, Path(tmp) / extra, symlinks=True)
            for path in [Path(tmp), *Path(tmp).rglob("*")]:
                if not path.is_symlink():
                    path.chmod(path.stat().st_mode | 0o200)
            target = (Path(tmp) if root_rel else copy) / rel
            body = target.read_text() if target.exists() else ""
            if isinstance(old, re.Pattern):
                mutated, count = old.subn(new, body, count=1)
            elif old == "":
                mutated, count = new, 1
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
    cloudflare = "workflows/reusable-cloudflare-import.yml"
    guard = "workflows/reusable-public-runner-guard.yml"
    alignment = "workflows/setup-nix-alignment.yml"
    terraform_ci = "workflows/reusable-terraform-ci.yml"
    netrc = "workflows/setup-nix-netrc.yml"

    # uses: every spelling.
    control("composite on @dev", matrix, SELF_SETUP_NIX, "metacraft-labs/devops-modules/.github/setup-nix@dev", "uses-not-pinned")
    control("third-party action on a tag", lint, SHA_V7, "actions/checkout@v7", "uses-not-pinned")
    control("third-party action on main", setup, re.compile(r"nix-community/cache-nix-action@[0-9a-f]{40} # v7"), "nix-community/cache-nix-action@main", "uses-not-pinned")
    control("short sha", lint, SHA_V7, "actions/checkout@3d3c42e5 # v7", "uses-not-pinned")
    control("action with no ref", lint, SHA_V7, "actions/checkout", "uses-not-pinned")
    control("quoted action on a tag", lint, SHA_V7, "'actions/checkout@v7'", "uses-not-pinned")
    control("sha pin without its tag comment", lint, SHA_V7, "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1", "uses-pin-unlabelled")
    control("flow-mapping step on a tag", netrc, "      - name: Checkout\n        uses: " + SHA_V7 + "\n", "      - { name: Checkout, uses: actions/checkout@v7 }\n", "uses-not-pinned")
    control("quoted uses key", lint, "      - uses: " + SHA_V7, '      - "uses": actions/checkout@v7', "uses-not-pinned")
    control("space before the uses colon", lint, "      - uses: " + SHA_V7, "      - uses : actions/checkout@v7", "uses-not-pinned")
    # Every job: one that holds no secret and runs on a hosted runner.
    control("a job with no secrets on a tag", netrc, SHA_V7, "actions/checkout@v7", "uses-not-pinned")

    # Fetches.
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

    # Scope: any file under .github/, and the files a workflow runs from here.
    control("a Python file under .github/", "setup-nix/tests/fetch_pin.py", "", 'URL = "github:metacraft-labs/devops-modules/dev"\n', "flake-ref-not-pinned")
    control("an extension-less script under .github/", "setup-nix/fetch-pin", "", "#!/bin/sh\nnix run github:metacraft-labs/devops-modules/dev#mcl-devops\n", "flake-ref-not-pinned")
    control(
        "a script the cloudflare import runs from its checkout",
        "terraform/cloudflare/cloudflare-import-ci",
        "set -euo pipefail\n",
        "set -euo pipefail\nnix run github:metacraft-labs/devops-modules/dev#mcl-devops -- version\n",
        "flake-ref-not-pinned",
        root_rel=True,
    )
    control(
        "a script lint fetches by raw URL",
        "scripts/ci/check_public_repo_runners.py",
        "import yaml\n",
        'import yaml\nMCL = "github:metacraft-labs/devops-modules/dev#mcl-devops"\n',
        "flake-ref-not-pinned",
        root_rel=True,
    )

    # Package installs.
    control("pip install without hashes", guard, "--require-hashes --only-binary=:all: \\", "--only-binary=:all: \\", "package-install-unpinned")
    control("npx", guard, "          set -euo pipefail\n          python3 -m pip", "          set -euo pipefail\n          npx some-tool\n          python3 -m pip", "package-install-unpinned")

    # Checkouts of another repository.
    control("tooling checkout on a branch", cloudflare, "ref: ${{ steps.tooling-ref.outputs.sha }}", "ref: dev", "checkout-ref-not-pinned")
    control("tooling checkout with no ref (default branch)", cloudflare, "          ref: ${{ steps.tooling-ref.outputs.sha }}\n", "", "checkout-ref-not-pinned")
    control(
        "tooling checkout on the raw input (an earlier step validates another variable)",
        cloudflare,
        "ref: ${{ steps.tooling-ref.outputs.sha }}",
        "ref: ${{ inputs.nixos_modules_ref }}",
        "checkout-ref-not-pinned",
    )
    control("tooling checkout on an input default", cloudflare, "ref: ${{ steps.tooling-ref.outputs.sha }}", "ref: ${{ inputs.nixos_modules_ref || 'dev' }}", "checkout-ref-not-pinned")
    control("validating step no longer checks the value", cloudflare, TOOLING_VALIDATE, '          if ! [[ -n "$tooling_ref" ]]; then', "checkout-ref-not-pinned")
    control(
        "validating step does not fail closed",
        cloudflare,
        re.compile(r"(nixos_modules_ref must be empty or a 40-hex commit sha, got '\$tooling_ref'\"\n)\s*exit 1\n"),
        r"\1",
        "checkout-ref-not-pinned",
    )
    control(
        "validating step may be skipped",
        cloudflare,
        "        id: tooling-ref\n",
        "        id: tooling-ref\n        continue-on-error: true\n",
        "checkout-ref-not-pinned",
    )
    control("checker checkout on a branch", guard, "ref: ${{ steps.checker-ref.outputs.sha }}", "ref: dev", "checkout-ref-not-pinned")
    control(
        "called-workflow checkout off job.workflow_sha",
        terraform_ci,
        "          repository: ${{ job.workflow_repository }}\n          ref: ${{ job.workflow_sha }}\n",
        "          repository: ${{ job.workflow_repository }}\n          ref: dev\n",
        "checkout-ref-not-pinned",
    )
    control("data-only checkout keeps credentials", alignment, ALIGNMENT_CHECKOUT, "          path: .alignment/metacraft-github-actions\n", "checkout-ref-not-pinned")
    control(
        "data-only checkout's job reads a secret",
        alignment,
        "      - name: Compare the two setup-nix actions\n        shell: bash\n",
        "      - name: Compare the two setup-nix actions\n        shell: bash\n        env:\n          T: ${{ secrets.SOME_TOKEN }}\n",
        "checkout-ref-not-pinned",
    )
    control(
        "data-only checkout executed",
        alignment,
        "          python3 scripts/check-setup-nix-alignment.py \\",
        "          bash .alignment/metacraft-github-actions/setup.sh\n          python3 scripts/check-setup-nix-alignment.py \\",
        "checkout-ref-not-pinned",
    )
    control("data-only checkout under write permissions", alignment, "permissions:\n  contents: read\n", "permissions:\n  contents: write\n", "checkout-ref-not-pinned")
    control(
        "another repository's branch outside the data-only list",
        netrc,
        "        uses: " + SHA_V7 + "\n",
        "        uses: " + SHA_V7 + "\n        with:\n          repository: metacraft-labs/metacraft-github-actions\n          ref: dev\n",
        "checkout-ref-not-pinned",
    )

    # Inputs and variables that become a ref.
    control("devops-modules-ref no longer validated", lint, VALIDATE_LINT_REF, "          true\n", "ref-input-not-validated")
    control(
        "validation of devops-modules-ref may be skipped",
        lint,
        "      - name: Check the devops-modules ref\n        shell: bash\n",
        "      - name: Check the devops-modules ref\n        continue-on-error: true\n        shell: bash\n",
        "ref-input-not-validated",
    )
    control(
        "a ref input bound in the job env",
        lint,
        "    runs-on: ${{ fromJSON(inputs.runner) }}\n    env:\n",
        "    runs-on: ${{ fromJSON(inputs.runner) }}\n    env:\n      EARLY_FLAKE: github:metacraft-labs/devops-modules/${{ inputs.devops-modules-ref }}\n",
        "ref-input-not-validated",
    )
    control(
        "compute-mcl-ref without its sha check",
        matrix,
        re.compile(r'if ! is_commit_sha "\$\{DEVOPS_MODULES_REF:-\}"; then\n(.*\n){2}\s*fi\n'),
        "",
        "ref-input-not-validated",
    )

    if failures:
        print(f"immutable-refs contract: {failures} failure(s)")
        return 1
    print("immutable-refs contract: all controls hold")
    return 0


if __name__ == "__main__":
    sys.exit(main())
