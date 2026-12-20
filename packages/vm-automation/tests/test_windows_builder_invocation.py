#!/usr/bin/env python3
"""The Windows image builder's call to the YAML automation runner.

`vm-images/windows/default.nix` builds the post-install automation command
(`automationCmd`, run by `scripts/build-vm.sh` through `bash -c`) as a Nix
string concatenation:

    "${yaml-automation-runner}/bin/yaml-automation-runner"
    + " --config ${automationConfig}"
    + " --vnc-host localhost"
    + " --vnc-port ${toString vncPort}"
    + " --debug"

The runner (`packages/vm-automation/automation_engine.py`, `main`) defines
`--vnc-host` and `--vnc-port` and no `--vnc`; argparse treats a bare `--vnc`
as an ambiguous prefix of both and exits 2, so the automation never runs.

The command is read from the builder's source, so the test follows whatever
the builder calls, and run through the runner's real command line. Finding
the command, the runner starting at all, and a control parse with the
runner's documented flags are checked in `setUpClass`, where a failure is
an error.

Not covered: `build-vm.sh` runs the command as `bash -c "$AUTOMATION_CMD"
|| echo ...`, which discards the runner's status (the same open question as
the darwin builder's fallback); that the automation reaches a Windows guest
(it needs a VM).

Usage: AUTOMATION_ENGINE=<automation_engine.py> WINDOWS_BUILDER=<default.nix>
python3 test_windows_builder_invocation.py
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ENGINE = Path(os.environ.get("AUTOMATION_ENGINE") or HERE.parent / "automation_engine.py")
BUILDER = Path(
    os.environ.get("WINDOWS_BUILDER") or HERE.parent.parent.parent / "vm-images" / "windows" / "default.nix"
)
ARGPARSE_REFUSAL = 2
RUNNER_STRING = '"${yaml-automation-runner}/bin/yaml-automation-runner"'
CONTINUATION = re.compile(r'^\s*\+\s*"((?:[^"\\]|\\.)*)"\s*$')


def builder_invocations(source: str) -> list[str]:
    """Every Nix string concatenation in `source` that starts with the
    runner, joined into the command line it evaluates to."""
    lines = source.splitlines()
    found = []
    for index, line in enumerate(lines):
        if RUNNER_STRING not in line:
            continue
        command = line.strip().strip('"')
        for following in lines[index + 1 :]:
            match = CONTINUATION.match(following)
            if not match:
                break
            command += match.group(1)
        found.append(command)
    return found


def substitute(command: str, config: Path) -> str:
    """The command as `bash -c` would see it, with each Nix interpolation
    replaced by a value of its kind."""
    command = re.sub(r"\$\{yaml-automation-runner\}/bin/yaml-automation-runner", "RUNNER", command)
    command = re.sub(r"\$\{automationConfig\}", shlex.quote(str(config)), command)
    command = re.sub(r"\$\{toString [A-Za-z]*[Pp]ort\}", "5902", command)
    leftover = re.search(r"\$\{[^}]*\}", command)
    if leftover:
        raise AssertionError(f"unknown interpolation in the builder's call: {leftover.group(0)}")
    return command


def run_runner(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(ENGINE), *args],
        check=False,
        capture_output=True,
        text=True,
        timeout=120,
    )


class WindowsBuilderCallsTheRunner(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._temp = tempfile.TemporaryDirectory(prefix="vm-automation-invocation-")
        # A config the runner loads and rejects at once: the test is about the
        # command line, not about an OOBE run.
        cls.config = Path(cls._temp.name) / "missing.yml"

        invocations = builder_invocations(BUILDER.read_text(encoding="utf-8"))
        assert len(invocations) == 1, f"expected one runner call in {BUILDER}: {invocations}"
        cls.command = substitute(invocations[0], cls.config)
        words = shlex.split(cls.command)
        assert words[0] == "RUNNER", cls.command
        assert "--config" in words and "--debug" in words, cls.command
        cls.builder_run = run_runner(words[1:])

        # Control: the runner's own documented flags get past its command
        # line (and then stop on the missing config, not with exit 2).
        control = run_runner(
            ["--config", str(cls.config), "--vnc-host", "localhost", "--vnc-port", "5902", "--debug"]
        )
        assert control.returncode not in (0, ARGPARSE_REFUSAL), control
        assert "usage:" not in control.stderr, control.stderr
        print(
            f"\n  builder call: {cls.command}"
            f"\n  exit={cls.builder_run.returncode} stderr={cls.builder_run.stderr.strip()[-200:]!r}",
            file=sys.stderr,
        )

    @classmethod
    def tearDownClass(cls) -> None:
        cls._temp.cleanup()

    def test_the_runner_accepts_the_builders_command_line(self) -> None:
        self.assertNotEqual(self.builder_run.returncode, ARGPARSE_REFUSAL, self.builder_run.stderr)
        self.assertNotIn("usage:", self.builder_run.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
