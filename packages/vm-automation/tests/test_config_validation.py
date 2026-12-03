#!/usr/bin/env python3
"""The runner refuses a command field or a modifier the schema does not define.

`packages/vm-automation/configs/YAML-AUTOMATION-SCHEMA.md`, "Schema
Validation", requires the runner to refuse a config in which a command
carries a field its type does not define, or a hotkey names a modifier
outside the schema's list ("Hotkeys", "Modifier names"). Today
`UnattendedSetup.parse_command` (`packages/vm-automation/automation_engine.py`)
ignores unknown fields, so `click: {text: ..., xoffset: 50}` clicks the text
centre with no offset and nothing fails, and it passes any modifier name on
to the VNC client.

STATUS: expected failure. Both defect cases carry
`unittest.expectedFailure`, which reports an unexpected success as a
failure, so the suite turns red once the runner validates: remove the
decorators then. The control (the schema's own forms parse) is checked in
`setUpClass`, where a failure is an error rather than an expected failure.

Not covered: that validation happens for the whole config before the first
command runs (it needs a VNC server to observe the first command).

Usage: AUTOMATION_ENGINE=<automation_engine.py> python3 test_config_validation.py
"""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ENGINE = Path(
    os.environ.get("AUTOMATION_ENGINE") or HERE.parent / "automation_engine.py"
)


def load_engine():
    spec = importlib.util.spec_from_file_location("automation_engine", ENGINE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RunnerRefusesWhatTheSchemaDoesNotDefine(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        engine = load_engine()
        cls._temp = tempfile.TemporaryDirectory(prefix="vm-automation-validation-")
        config = Path(cls._temp.name) / "config.yml"
        config.write_text("boot_wait: 1\nboot_commands: []\n", encoding="utf-8")
        cls.setup = engine.UnattendedSetup(str(config), "localhost", 5900)
        # Control: the schema's own forms parse, with their values carried through.
        click = cls.setup.parse_command(
            {"click": {"text": "Agree", "index": -1, "offset": {"x": 50, "y": 0}}}
        )
        assert (click["xoffset"], click["yoffset"]) == (50, 0), click
        hotkey = cls.setup.parse_command(
            {"hotkey": {"modifiers": ["super"], "key": "r"}}
        )
        assert hotkey["modifiers"] == ["super"], hotkey

    @classmethod
    def tearDownClass(cls) -> None:
        cls._temp.cleanup()

    @unittest.expectedFailure
    def test_a_field_the_command_does_not_define_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            self.setup.parse_command(
                {"click": {"text": "Agree", "xoffset": 50, "yoffset": 0}}
            )

    @unittest.expectedFailure
    def test_a_modifier_outside_the_schema_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            self.setup.parse_command({"hotkey": {"modifiers": ["win"], "key": "r"}})


if __name__ == "__main__":
    unittest.main(verbosity=2)
