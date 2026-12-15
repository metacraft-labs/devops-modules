#!/usr/bin/env python3
"""max_install_time bounds the whole run.

`packages/vm-automation/configs/YAML-AUTOMATION-SCHEMA.md`, "Execution":
`max_install_time` bounds the whole run, from the VNC connection through the
last health-check attempt, including `boot_wait`, delays, OCR and the health
check's retries, and a run that exceeds it ends the same way as a failed
command: `UnattendedSetup.run` raises and `main` exits non-zero.

Each case runs the real engine with the VNC connection replaced by a stub, so
no VM or VNC server is needed. The overrun cases give the run a 2 s budget and
work that takes 5 s or more (a delay, an OCR wait whose text never appears,
SSH health-check retries); the run must fail within about 2 s. The control
gives the same delay a 10 s budget and must complete.

Not covered: a single blocking call (the VNC connect, one screen capture or
OCR pass) cannot be interrupted part-way; the run ends at the next step.

Usage: AUTOMATION_ENGINE=<automation_engine.py> python3 test_max_install_time.py
"""

from __future__ import annotations

import asyncio
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
ENGINE = Path(
    os.environ.get("AUTOMATION_ENGINE") or HERE.parent / "automation_engine.py"
)

BUDGET = 2
# Slack over the budget for interpreter and event-loop overhead; well under the
# 5 s of work each overrun config asks for.
SLACK = 1.5


def load_engine():
    spec = importlib.util.spec_from_file_location("automation_engine", ENGINE)
    module = importlib.util.module_from_spec(spec)
    with contextlib.redirect_stdout(io.StringIO()):
        spec.loader.exec_module(module)
    return module


class StubVnc:
    """Stands in for the vncdotool client: a blank screen, inputs ignored."""

    def __init__(self, screenshot: Path) -> None:
        self.screenshot = screenshot
        self.disconnected = False

    def captureScreen(self, path: str) -> None:
        Path(path).write_bytes(self.screenshot.read_bytes())

    def disconnect(self) -> None:
        self.disconnected = True


class MaxInstallTimeBoundsTheRun(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.engine = load_engine()

    def setUp(self) -> None:
        self._temp = tempfile.TemporaryDirectory(prefix="vm-automation-deadline-")
        self.addCleanup(self._temp.cleanup)
        self.dir = Path(self._temp.name)
        screenshot = self.dir / "blank.png"
        self.engine.Image.new("RGB", (64, 48), "black").save(screenshot)
        self.vnc = StubVnc(screenshot)

        def connect_vnc(setup) -> None:
            setup.vnc = self.vnc

        patcher = mock.patch.object(
            self.engine.UnattendedSetup, "connect_vnc", connect_vnc
        )
        patcher.start()
        self.addCleanup(patcher.stop)

    def config(self, text: str) -> str:
        path = self.dir / "config.yml"
        path.write_text(text, encoding="utf-8")
        return str(path)

    def run_setup(self, config: str) -> float:
        setup = self.engine.UnattendedSetup(config, "localhost", 5900)
        start = time.monotonic()
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(
                io.StringIO()
            ):
                asyncio.run(setup.run())
        finally:
            self.elapsed = time.monotonic() - start
        return self.elapsed

    def run_main(self, config: str) -> int:
        argv = ["yaml-automation-runner", "--config", config]
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(
            io.StringIO()
        ), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as exit:
                self.engine.main()
        return exit.exception.code

    def assert_overrun_fails(self, config: str) -> None:
        with self.assertRaises(TimeoutError):
            self.run_setup(config)
        self.assertLess(
            self.elapsed,
            BUDGET + SLACK,
            f"run took {self.elapsed:.1f}s with max_install_time: {BUDGET}",
        )
        self.assertTrue(self.vnc.disconnected, "VNC connection was not closed")

    def test_a_delay_past_the_budget_ends_the_run(self) -> None:
        self.assert_overrun_fails(
            self.config(
                f"max_install_time: {BUDGET}\nboot_wait: 0\n"
                "boot_commands:\n  - delay: 5\n"
            )
        )

    def test_main_exits_non_zero_on_an_overrun(self) -> None:
        config = self.config(
            f"max_install_time: {BUDGET}\nboot_wait: 0\n"
            "boot_commands:\n  - delay: 5\n"
        )
        start = time.monotonic()
        self.assertNotEqual(self.run_main(config), 0)
        self.assertLess(time.monotonic() - start, BUDGET + SLACK)

    def test_an_ocr_wait_past_the_budget_ends_the_run(self) -> None:
        config = self.config(
            f"max_install_time: {BUDGET}\nboot_wait: 0\n"
            "boot_commands:\n"
            "  - wait:\n      text: 'Never shown'\n      timeout: 60\n"
        )
        # OCR finds nothing on the stub's blank screen; the subject is the
        # deadline, not Tesseract, so the OCR pass is stubbed too.
        with mock.patch.object(
            self.engine.UnattendedSetup, "recognize_text", lambda setup, path: []
        ):
            self.assert_overrun_fails(config)

    def test_health_check_retries_past_the_budget_end_the_run(self) -> None:
        class RefusingSsh:
            def set_missing_host_key_policy(self, policy) -> None:
                pass

            def connect(self, **kwargs) -> None:
                raise OSError("connection refused")

        config = self.config(
            f"max_install_time: {BUDGET}\nboot_wait: 0\nboot_commands: []\n"
            "health_check:\n  type: ssh\n  user: admin\n  password: admin\n"
            "  timeout: 30\n  retries: 10\n  retry_delay: 5\n"
        )
        with mock.patch.object(self.engine.paramiko, "SSHClient", RefusingSsh):
            self.assert_overrun_fails(config)

    def test_control_a_run_within_the_budget_completes(self) -> None:
        config = self.config(
            "max_install_time: 10\nboot_wait: 0\nboot_commands:\n  - delay: 5\n"
        )
        self.run_setup(config)
        self.assertGreaterEqual(self.elapsed, 5)
        self.assertEqual(self.run_main(config), 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
