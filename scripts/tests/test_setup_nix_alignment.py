#!/usr/bin/env python3
"""Contract tests for scripts/check-setup-nix-alignment.py.

The fixture `fixtures/setup-nix-alignment/metacraft-github-actions-setup-nix-action.yml`
is a whole copy of metacraft-labs/metacraft-github-actions
`setup-nix/action.yml` at dev a4276c79 (2026-12-27).

It is compared against THIS repository's real action, so the first test also
works as an offline drift guard from this side: change a nix.conf setting or
the preflight here and it fails until metacraft-github-actions is changed the
same way and the fixture is refreshed from it. The cross-repository check
against the other repository's live mainline runs in the
`setup-nix alignment` workflow.

Every other test mutates one thing and asserts the checker names it, so a
checker that passes everything cannot pass this suite.
"""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CHECKER = REPO_ROOT / "scripts/check-setup-nix-alignment.py"
INSTALLER_ACTION = "DeterminateSystems/nix-installer-action@ef8a148080ab6020fd15196c2084a2eea5ff2d25 # v22"
FIXTURE = REPO_ROOT / "scripts/tests/fixtures/setup-nix-alignment/metacraft-github-actions-setup-nix-action.yml"
DEVOPS_SETUP_NIX = REPO_ROOT / ".github/setup-nix"


def make_mga(root: Path) -> Path:
    setup_nix = root / "setup-nix"
    (setup_nix / "tests").mkdir(parents=True)
    shutil.copyfile(FIXTURE, setup_nix / "action.yml")
    shutil.copyfile(DEVOPS_SETUP_NIX / "probe-substituters.sh", setup_nix / "probe-substituters.sh")
    shutil.copyfile(DEVOPS_SETUP_NIX / "tests/probe-substituters-test.sh", setup_nix / "tests/probe-substituters-test.sh")
    shutil.copyfile(DEVOPS_SETUP_NIX / "install-nix-resilience.sh", setup_nix / "install-nix-resilience.sh")
    shutil.copyfile(DEVOPS_SETUP_NIX / "tests/install-nix-resilience-test.sh", setup_nix / "tests/install-nix-resilience-test.sh")
    shutil.copyfile(DEVOPS_SETUP_NIX / "pinned-nix.sh", setup_nix / "pinned-nix.sh")
    shutil.copyfile(DEVOPS_SETUP_NIX / "tests/pinned-nix-test.sh", setup_nix / "tests/pinned-nix-test.sh")
    return setup_nix


def run(mga_root: Path, devops_root: Path = REPO_ROOT) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(CHECKER), "--devops-root", str(devops_root), "--mga-root", str(mga_root)],
        capture_output=True,
        text=True,
        check=False,
    )


def edit(path: Path, old: str, new: str) -> None:
    text = path.read_text()
    assert text.count(old) == 1, f"fixture edit anchor {old!r} not unique in {path}"
    path.write_text(text.replace(old, new))


def expect_drift(name: str, mutate, needle: str) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        setup_nix = make_mga(root)
        mutate(setup_nix)
        result = run(root)
        assert result.returncode == 1, f"{name}: expected drift, got rc={result.returncode}\n{result.stdout}{result.stderr}"
        assert needle in result.stdout, f"{name}: expected {needle!r} in:\n{result.stdout}"
        print(f"ok   {name}")


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        make_mga(Path(tmp))
        result = run(Path(tmp))
        assert result.returncode == 0, (
            "this repository's setup-nix no longer matches metacraft-github-actions "
            "(as of the fixture). Change both actions and refresh the fixture:\n" + result.stdout + result.stderr
        )
        print("ok   aligned: this repo's action agrees with the metacraft-github-actions fixture")

    ttl = "narinfo-cache-negative-ttl = 0\n"
    expect_drift("negative TTL value", lambda d: edit(d / "action.yml", ttl, "narinfo-cache-negative-ttl = 120\n"), "narinfo-cache-negative-ttl differs")
    expect_drift("http2 removed", lambda d: edit(d / "action.yml", "          http2 = false\n", ""), "http2 = false is set only in devops-modules")
    expect_drift("key added on one side", lambda d: edit(d / "action.yml", ttl, ttl + "          max-jobs = 4\n"), "max-jobs = 4 is set only in metacraft-github-actions")
    expect_drift("fallback flipped", lambda d: edit(d / "action.yml", "          fallback = true\n", "          fallback = false\n"), "fallback differs")
    expect_drift(
        "substituter base changed",
        lambda d: edit(d / "action.yml", "substituters = https://cache.nixos.org $EXTRA_SUBSTITUTERS", "substituters = https://example.invalid $EXTRA_SUBSTITUTERS"),
        "substituters differs",
    )
    expect_drift("preflight default", lambda d: edit(d / "action.yml", '    default: "warn"\n', '    default: "fail"\n'), "substituter-preflight default differs")
    expect_drift("probe step removed", lambda d: edit(d / "action.yml", "    - name: Probe binary caches\n", "    - name: Probe caches later\n"), "expected exactly one 'Probe binary caches' step")
    expect_drift(
        "probe script diverged",
        lambda d: (d / "probe-substituters.sh").write_text((d / "probe-substituters.sh").read_text() + "# local tweak\n"),
        "probe-substituters.sh differs",
    )
    expect_drift("probe suite missing", lambda d: (d / "tests/probe-substituters-test.sh").unlink(), "missing setup-nix/tests/probe-substituters-test.sh")

    # The Nix install retry.
    retry_if = "    - name: Install Nix (second attempt)\n      if: steps.nix_check.outputs.preinstalled != 'true' && steps.install-nix.outcome == 'failure'\n"
    expect_drift(
        "install retry removed",
        lambda d: edit(d / "action.yml", retry_if + f"      uses: {INSTALLER_ACTION}\n", retry_if + "      uses: ./no-installer\n"),
        "expected two nix-installer-action steps",
    )
    expect_drift(
        "retry runs on the wrong condition",
        lambda d: edit(d / "action.yml", retry_if, retry_if.replace("== 'failure'", "== 'success'")),
        "the retry step does not run only when the first install failed",
    )
    expect_drift(
        "first install fails the job",
        lambda d: edit(d / "action.yml", "      continue-on-error: true\n", ""),
        "lacks continue-on-error: true",
    )
    expect_drift(
        "no revert before the retry",
        lambda d: edit(d / "action.yml", 'install-nix-resilience.sh" recover', 'true" recover'),
        "no install-nix-resilience.sh recover step",
    )
    expect_drift(
        "no DNS wait before the install",
        lambda d: edit(d / "action.yml", 'install-nix-resilience.sh" wait', 'true" wait'),
        "no install-nix-resilience.sh wait step before the Nix install",
    )
    expect_drift(
        "installer version differs",
        lambda d: (d / "action.yml").write_text((d / "action.yml").read_text().replace(INSTALLER_ACTION, "DeterminateSystems/nix-installer-action@v99")),
        "installer action differs",
    )
    expect_drift(
        "install script diverged",
        lambda d: (d / "install-nix-resilience.sh").write_text((d / "install-nix-resilience.sh").read_text() + "# local tweak\n"),
        "install-nix-resilience.sh differs",
    )
    expect_drift("install suite missing", lambda d: (d / "tests/install-nix-resilience-test.sh").unlink(), "missing setup-nix/tests/install-nix-resilience-test.sh")

    # The pinned Nix.
    local_root = "        local-root: ${{ steps.pinned-installer.outputs.root }}\n"
    package = "        nix-package-url: ${{ steps.pinned-nix.outputs.path }}\n"
    retry_with = retry_if + f"      uses: {INSTALLER_ACTION}\n      with:\n        determinate: false\n"
    expect_drift(
        "the retry installs the bundled Nix",
        lambda d: edit(d / "action.yml", retry_with + local_root + package, retry_with + local_root),
        "the retry step does not install the pinned tarball",
    )
    fetch_run = '      run: bash "${{ github.action_path }}/pinned-nix.sh" fetch\n'
    expect_drift(
        "the pinned tarball is not downloaded",
        lambda d: edit(d / "action.yml", fetch_run, fetch_run.replace('pinned-nix.sh"', 'true"')),
        "expected exactly one pinned-nix.sh fetch step, found 0",
    )
    another = "\n    - name: Another download\n      shell: bash\n"
    expect_drift(
        "the pinned tarball is downloaded twice",
        lambda d: edit(d / "action.yml", fetch_run, fetch_run + another + fetch_run),
        "expected exactly one pinned-nix.sh fetch step, found 2",
    )
    # The pinned installer binary. `fetch-installer` is another mode of the
    # script, not a second `fetch`: the aligned case above has one of each.
    fetch_installer = fetch_run.replace(" fetch\n", " fetch-installer\n")
    expect_drift(
        "the installer binary is not downloaded",
        lambda d: edit(d / "action.yml", fetch_installer, fetch_installer.replace('pinned-nix.sh"', 'true"')),
        "metacraft-github-actions: expected exactly one pinned-nix.sh fetch-installer step, found 0",
    )
    expect_drift(
        "the installer binary is downloaded twice",
        lambda d: edit(d / "action.yml", fetch_installer, fetch_installer + another + fetch_installer),
        "metacraft-github-actions: expected exactly one pinned-nix.sh fetch-installer step, found 2",
    )
    expect_drift(
        "the installer download has no id",
        lambda d: edit(d / "action.yml", "      id: pinned-installer\n", ""),
        "metacraft-github-actions: the pinned-nix.sh fetch-installer step has no id for the install to read",
    )
    expect_drift(
        "the retry runs an installer of the action's choosing",
        lambda d: edit(d / "action.yml", retry_with + local_root, retry_with),
        "metacraft-github-actions: the retry step does not run the pinned nix-installer",
    )
    for key, output in (("SETUP_NIX_INSTALLER", "installer"), ("SETUP_NIX_INSTALLER_SHA256", "installer-sha256")):
        given = f"        {key}: ${{{{ steps.pinned-installer.outputs.{output} }}}}\n"
        expect_drift(
            f"the revert is not given {key}",
            lambda d, given=given: edit(d / "action.yml", given, ""),
            f"metacraft-github-actions: the recover step is not given the pinned nix-installer ({key}: ",
        )

    def installer_after_install(setup_nix: Path) -> None:
        action = setup_nix / "action.yml"
        head, *rest = action.read_text().split("\n    - name: ")
        moved = [s for s in rest if fetch_installer.strip() in s]
        after = [i for i, s in enumerate(rest) if s.startswith("Install Nix\n")]
        assert len(moved) == 1 and len(after) == 1, "expected one fetch-installer step and one first install"
        rest.insert(after[0] + 1, moved[0])
        rest.remove(moved[0])
        action.write_text("\n    - name: ".join([head, *rest]))

    expect_drift(
        "the installer comes from another pin",
        lambda d: edit(
            d / "action.yml",
            "        SETUP_NIX_NIX_PIN: ${{ github.action_path }}/../pins/nix.json\n" + fetch_installer,
            "        SETUP_NIX_NIX_PIN: other.json\n" + fetch_installer,
        ),
        "the pinned-nix.sh steps read different pins",
    )
    expect_drift(
        "the installer binary is downloaded after the install",
        installer_after_install,
        "metacraft-github-actions: the pinned nix-installer is downloaded after the install",
    )
    # A step that is there, but whose failure or absence would not be noticed.
    # With an empty `local-root` the installer action downloads its own.
    not_exact = "metacraft-github-actions: the pinned-nix.sh fetch-installer step does not run exactly"
    unless_nix = "      if: steps.nix_check.outputs.preinstalled != 'true'\n"
    installer_head = "    - name: Download the pinned nix-installer\n      id: pinned-installer\n"
    recover_run = '      run: bash "${{ github.action_path }}/install-nix-resilience.sh" recover\n'
    recover_head = "    - name: Revert the failed Nix install before retrying\n"
    for name, old, new, needle in (
        ("the installer download may fail", installer_head, installer_head + "      continue-on-error: true\n",
         "metacraft-github-actions: the pinned-nix.sh fetch-installer step sets continue-on-error"),
        ("the installer download's failure is ignored", fetch_installer, fetch_installer.replace("\n", " || true\n"), not_exact),
        ("the installer download is a comment", fetch_installer, fetch_installer.replace("run: ", 'run: "true" # '), not_exact),
        ("the installer download never runs", installer_head + unless_nix, installer_head + "      if: false\n",
         "metacraft-github-actions: the pinned-nix.sh fetch-installer step's condition is 'false'"),
        ("the installer download runs only with Nix", installer_head + unless_nix, installer_head + unless_nix.replace("!=", "=="),
         "metacraft-github-actions: the pinned-nix.sh fetch-installer step's condition is"),
        ("the revert is a comment line", recover_run, "      # " + recover_run.strip() + "\n      run: 'true'\n",
         "metacraft-github-actions: no install-nix-resilience.sh recover step"),
        ("the revert may fail", recover_head, recover_head + "      continue-on-error: true\n",
         "metacraft-github-actions: the recover step sets continue-on-error"),
        ("the revert's command replaces the hash", recover_run, recover_run.replace("bash", "SETUP_NIX_INSTALLER_SHA256=x bash"),
         "metacraft-github-actions: the recover step does not run exactly"),
        ("a second revert", recover_run, recover_run + "\n    - run: bash $GITHUB_ACTION_PATH/install-nix-resilience.sh recover\n      shell: bash\n",
         "metacraft-github-actions: install-nix-resilience.sh must run in two steps"),
        ("a third installer step without a name", recover_run, recover_run + "\n    - uses: DeterminateSystems/nix-installer-action@main\n",
         "metacraft-github-actions: a step besides the install and its retry names the installer action"),
        ("an input after a blank line", retry_with + local_root, retry_with + local_root + "\n        reinstall: true\n",
         "installer retry step: reinstall differs"),
        ("a token in extra-conf", retry_with, retry_with + "        extra-conf: access-tokens = github.com=${{ github.token }}\n",
         "metacraft-github-actions: an installer step names a token"),
        ("a token in an extra-conf block", retry_with, retry_with + "        extra-conf: |\n          access-tokens = github.com=${{ github.token }}\n",
         "metacraft-github-actions: an installer step names a token"),
        ("an installer input that is a block", retry_with, retry_with + "        extra-conf: |\n          cores = 2\n",
         "metacraft-github-actions: an installer step's extra-conf is a block"),
        ("the first install has no condition", "      id: install-nix\n" + unless_nix, "      id: install-nix\n",
         "metacraft-github-actions: the first install step has no condition"),
        ("the DNS wait is a comment", 'run: bash "${{ github.action_path }}/install-nix-resilience.sh" wait',
         'run: "true" # bash "${{ github.action_path }}/install-nix-resilience.sh" wait',
         "metacraft-github-actions: the wait step does not run exactly"),
        ("the Attic client comes from a branch", '"$nixpkgs#attic-client"', '"github:NixOS/nixpkgs/nixos-unstable#attic-client"',
         "metacraft-github-actions: a package comes from an unlocked nixpkgs"),
        ("the Attic client comes from a ref", '"$nixpkgs#attic-client"', '"github:NixOS/nixpkgs?ref=nixos-unstable#attic-client"',
         "metacraft-github-actions: a package comes from an unlocked nixpkgs"),
        ("the Attic client comes from a registry branch", '"$nixpkgs#attic-client"', "nixpkgs/nixos-unstable#attic-client",
         "metacraft-github-actions: a package comes from an unlocked nixpkgs"),
        ("nixpkgs is not read from the pin", 'nixpkgs="$(bash "${{ github.action_path }}/pinned-nix.sh" nixpkgs)"', "nixpkgs=nixpkgs",
         "metacraft-github-actions: nixpkgs is not the pin's locked one"),
        ("the Attic client comes from the registry", '"$nixpkgs#attic-client"', '"nixpkgs#attic-client"',
         "metacraft-github-actions: a package comes from an unlocked nixpkgs"),
    ):
        expect_drift(name, lambda d, old=old, new=new: edit(d / "action.yml", old, new), needle)
    expect_drift(
        "the installed version is not checked",
        lambda d: edit(d / "action.yml", 'pinned-nix.sh" check', 'true" check'),
        "no single pinned-nix.sh check step after the install and its retry",
    )
    expect_drift(
        "a preinstalled Nix is not reported",
        lambda d: edit(d / "action.yml", 'pinned-nix.sh" report', 'true" report'),
        "no single pinned-nix.sh report step",
    )
    expect_drift(
        "metacraft-github-actions reads another pin",
        lambda d: (d / "action.yml").write_text((d / "action.yml").read_text().replace("/../pins/nix.json", "/nix.json")),
        "the pinned-nix.sh steps read the pin from",
    )
    expect_drift(
        "an installer input differs",
        lambda d: (d / "action.yml").write_text((d / "action.yml").read_text().replace("        determinate: false\n", "        determinate: true\n")),
        "determinate differs",
    )
    # This side writes the empty token as `''`, the other as `""`: the aligned
    # case above is that pair. A token, and an input left without a value, are
    # not the empty string.
    empty_token = '        github-token: ""\n'
    for value in (" ${{ github.token }}", ""):
        expect_drift(
            f"the installer's github-token is {value.strip() or 'left without a value'}",
            lambda d, value=value: (d / "action.yml").write_text(
                (d / "action.yml").read_text().replace(empty_token, f"        github-token:{value}\n")
            ),
            "installer install step: github-token differs",
        )
    expect_drift(
        "pinned-nix.sh diverged",
        lambda d: (d / "pinned-nix.sh").write_text((d / "pinned-nix.sh").read_text() + "# local tweak\n"),
        "pinned-nix.sh differs",
    )
    expect_drift("pinned-nix suite missing", lambda d: (d / "tests/pinned-nix-test.sh").unlink(), "missing setup-nix/tests/pinned-nix-test.sh")

    # This side must read the pin through its locked metacraft-github-actions
    # input, never from a copy of its own.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        make_mga(root)
        devops = root / "devops"
        shutil.copytree(DEVOPS_SETUP_NIX, devops / ".github/setup-nix", copy_function=shutil.copyfile)
        edit(devops / ".github/setup-nix/action.yml", 'read-locked-nix-pin.sh"', 'true"')
        result = run(root, devops)
        assert result.returncode == 1 and "which does not run read-locked-nix-pin.sh" in result.stdout, result.stdout
        print("ok   devops-modules reads the pin through read-locked-nix-pin.sh")

        shutil.copyfile(DEVOPS_SETUP_NIX / "action.yml", devops / ".github/setup-nix/action.yml")
        head, *rest = (devops / ".github/setup-nix/action.yml").read_text().split("\n    - name: ")
        reader = next(s for s in rest if s.startswith("Read the pinned Nix\n"))
        rest.remove(reader)
        rest.insert(next(i for i, s in enumerate(rest) if fetch_installer.strip() in s) + 1, reader)
        (devops / ".github/setup-nix/action.yml").write_text("\n    - name: ".join([head, *rest]))
        result = run(root, devops)
        assert result.returncode == 1 and "the pin is read after a download that needs it" in result.stdout, result.stdout
        print("ok   the pin is read before both downloads")
        # Read between the two, with the installer's download first.
        rest.remove(reader)
        fetch_step = next(s for s in rest if fetch_run in s + "\n")
        rest.remove(fetch_step)
        at = next(i for i, s in enumerate(rest) if fetch_installer.strip() in s) + 1
        rest[at:at] = [reader, fetch_step]
        (devops / ".github/setup-nix/action.yml").write_text("\n    - name: ".join([head, *rest]))
        result = run(root, devops)
        assert result.returncode == 1 and "the pin is read after a download that needs it" in result.stdout, result.stdout
        print("ok   the pin is read before the installer's download alone")

    # `--inputs-from` is no lock: without a `nixpkgs` input it is the registry.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        make_mga(root)
        devops = root / "devops"
        shutil.copytree(DEVOPS_SETUP_NIX, devops / ".github/setup-nix", copy_function=shutil.copyfile)
        edit(devops / ".github/setup-nix/action.yml", 'nix run "$nixpkgs#direnv"', 'nix run --inputs-from . "nixpkgs#direnv"')
        result = run(root, devops)
        assert result.returncode == 1 and "devops-modules: a package comes from an unlocked nixpkgs" in result.stdout, result.stdout
        print("ok   direnv through --inputs-from is refused")

    # The installer action pinned by commit, as `@<commit> # v22` on both
    # sides. Each case below rewrites this side's two install steps.
    pinned = INSTALLER_ACTION

    def devops_installer(new: str, needle: str | None, name: str) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            make_mga(root)
            devops = root / "devops"
            shutil.copytree(DEVOPS_SETUP_NIX, devops / ".github/setup-nix", copy_function=shutil.copyfile)
            action = devops / ".github/setup-nix/action.yml"
            text = action.read_text()
            assert text.count(pinned) == 2, f"{name}: expected this side to pin the installer as {pinned!r} twice"
            action.write_text(text.replace(pinned, new))
            result = run(root, devops)
            if needle is None:
                assert result.returncode == 0, f"{name}: expected aligned, got:\n{result.stdout}{result.stderr}"
            else:
                assert result.returncode == 1 and needle in result.stdout, f"{name}: expected {needle!r} in:\n{result.stdout}"
            print(f"ok   {name}")

    devops_installer(pinned, None, "the right commit with `# v22` is aligned")
    devops_installer(
        "DeterminateSystems/nix-installer-action@0000000000000000000000000000000000000000 # v22",
        "but v22 is recorded as ef8a148080ab6020fd15196c2084a2eea5ff2d25",
        "a wrong commit under the right `# v22` comment is refused",
    )
    devops_installer(
        "DeterminateSystems/nix-installer-action@ef8a148080ab6020fd15196c2084a2eea5ff2d25",
        "with no `# <tag>` comment",
        "a commit with no tag comment is refused",
    )
    devops_installer(
        "DeterminateSystems/nix-installer-action@ef8a148080ab6020fd15196c2084a2eea5ff2d25 # v21",
        "which has no recorded commit",
        "a comment naming a tag with no recorded commit is refused",
    )
    devops_installer("DeterminateSystems/nix-installer-action@v22", None, "the tag itself is aligned with the other side's commit")
    devops_installer("DeterminateSystems/nix-installer-action@v21", "installer action differs", "a different tag still differs")

    # An input the two sides may set differently must still be the same on a
    # side's install and its retry.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        make_mga(root)
        devops = root / "devops"
        shutil.copytree(DEVOPS_SETUP_NIX, devops / ".github/setup-nix", copy_function=shutil.copyfile)
        action = devops / ".github/setup-nix/action.yml"
        text = action.read_text()
        extra = "        extra-conf: "
        assert text.count(extra) == 2, "expected this side's install and retry to set extra-conf"
        head, retry = text.rsplit(extra, 1)
        action.write_text(head + "        extra-conf: other # " + retry)
        result = run(root, devops)
        assert result.returncode == 1 and "the install and its retry set extra-conf differently" in result.stdout, result.stdout
        print("ok   the install and its retry set extra-conf alike")

    # Both sides run the pinned installer binary (`local-root`); a release tag
    # set on one side only is drift again, not an intentional difference.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        make_mga(root)
        devops = root / "devops"
        shutil.copytree(DEVOPS_SETUP_NIX, devops / ".github/setup-nix", copy_function=shutil.copyfile)
        action = devops / ".github/setup-nix/action.yml"
        text = action.read_text()
        anchor = "        local-root: ${{ steps.pinned-installer.outputs.root }}\n"
        assert text.count(anchor) == 2, "expected this side's install and retry to set local-root"
        action.write_text(text.replace(anchor, anchor + "        source-tag: v3.25.0\n"))
        result = run(root, devops)
        assert result.returncode == 1 and "installer install step: source-tag differs" in result.stdout, result.stdout
        print("ok   a source-tag on one side only is drift")

    # Caller-supplied extras are interpolated differently on each side
    # (`${{ inputs.substituters }}` vs `$EXTRA_SUBSTITUTERS`); that alone is
    # not drift, which the aligned case above already proves.

    # The devops-modules fallback is a `${{ ... }}` ternary over its input: the
    # checker must resolve it against the input default, not compare the text.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        make_mga(root)
        devops = root / "devops"
        shutil.copytree(DEVOPS_SETUP_NIX, devops / ".github/setup-nix", copy_function=shutil.copyfile)
        edit(devops / ".github/setup-nix/action.yml", "    default: 'true'\n  substituter-preflight:", "    default: 'false'\n  substituter-preflight:")
        result = run(root, devops)
        assert result.returncode == 1 and "fallback differs" in result.stdout, result.stdout
        print("ok   fallback input default resolved through the ternary")

    print("setup-nix alignment checker: all contracts hold.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
