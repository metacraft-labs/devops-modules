#!/usr/bin/env python3
"""The darwin image builder's call to the YAML automation runner.

`vm-images/darwin/default.nix` runs the OOBE automation, and with it the
SSH health check, as

    ${yaml-automation-runner}/bin/yaml-automation-runner \
      --config ${automationConfig} \
      --vnc localhost:${toString vncPort} \
      --debug \
      || echo "Automation completed or VM rebooted"

The runner (`packages/vm-automation/automation_engine.py`, `main`) defines
`--vnc-host` and `--vnc-port` and no `--vnc`, so argparse refuses the
abbreviation as ambiguous and exits 2; the `||` fallback then discards that
status. `docs/virtualisation/vm-images.md` says the credentials there are
"used by automation and health check", so the runner must run, and the
health check's result must decide the build.

The invocation is read from the builder's source, so the test follows
whatever the builder calls, and run through the runner's real command line.

STATUS: expected failure. Both defect cases carry `unittest.expectedFailure`,
which reports an unexpected success as a failure, so the suite turns red once
the builder is fixed: remove the decorators then. Everything that is not the
defect (finding the invocation, the runner starting at all, the control
parse) is checked in `setUpClass`, where a failure is an error rather than
an expected failure.

Not covered: that the health check reaches the guest through the port the
builder forwards, with the builder's credentials (it needs a macOS guest).

Usage: AUTOMATION_ENGINE=<automation_engine.py> DARWIN_BUILDER=<default.nix>
python3 test_darwin_builder_invocation.py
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
    os.environ.get("DARWIN_BUILDER") or HERE.parent.parent.parent / "vm-images" / "darwin" / "default.nix"
)
ARGPARSE_REFUSAL = 2


def builder_invocations(source: str) -> list[str]:
    """Every shell command line in `source` that runs the runner, with its
    backslash continuations joined."""
    lines = source.splitlines()
    found = []
    for index, line in enumerate(lines):
        if "/bin/yaml-automation-runner" not in line:
            continue
        command = line
        while command.rstrip().endswith("\\") and index + 1 < len(lines):
            index += 1
            command = command.rstrip()[:-1] + " " + lines[index].strip()
        found.append(command.strip())
    return found


def substitute(command: str, config: Path) -> str:
    """The command as the builder's shell would see it, with each Nix
    interpolation replaced by a value of its kind."""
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


class DarwinBuilderCallsTheRunner(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._temp = tempfile.TemporaryDirectory(prefix="vm-automation-invocation-")
        # A config the runner loads and rejects at once: the test is about the
        # command line, not about an OOBE run.
        cls.config = Path(cls._temp.name) / "missing.yml"

        invocations = builder_invocations(BUILDER.read_text(encoding="utf-8"))
        assert len(invocations) == 1, f"expected one runner call in {BUILDER}: {invocations}"
        cls.command = substitute(invocations[0], cls.config)
        runner_part, _, cls.fallback = cls.command.partition("||")
        words = shlex.split(runner_part)
        assert words[0] == "RUNNER", cls.command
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

    @unittest.expectedFailure
    def test_the_runner_accepts_the_builders_command_line(self) -> None:
        self.assertNotEqual(self.builder_run.returncode, ARGPARSE_REFUSAL, self.builder_run.stderr)
        self.assertNotIn("usage:", self.builder_run.stderr)

    @unittest.expectedFailure
    def test_a_failing_runner_fails_the_build(self) -> None:
        self.assertEqual(self.fallback.strip(), "", f"the builder discards the runner's status: {self.command}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
