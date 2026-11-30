#!/usr/bin/env python3
"""The InstallAssistant fetcher and the macOS release table name the same
major version for every release.

`docs/virtualisation/vm-images.md`, "macOS Release Names", is the one
mapping between release names and major versions. The fetcher
(`vm-images/lib/fetch-installassistant.py`, `VERSION_NAMES`) selects an
installer from Apple's catalog by the major version of its ProductVersion,
so a release it maps to the wrong number is either fetched as another
release or not fetched at all.

STATUS: expected failure. The fetcher maps Tahoe to 16; Apple numbers
Tahoe 26, and no macOS 16 exists. The defect case carries
`unittest.expectedFailure`, which reports an unexpected success as a
failure, so this check turns red once the fetcher is fixed: remove the
decorator then. Reading the table and the fetcher, and the control (every
release other than Tahoe agrees), are checked in `setUpClass`, where a
failure is an error rather than an expected failure.

Usage: VM_IMAGES_DOC=<vm-images.md> INSTALLASSISTANT_FETCHER=<fetch-installassistant.py>
python3 test_macos_release_mapping.py
"""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import re
import unittest

HERE = Path(__file__).resolve().parent
DOC = Path(
    os.environ.get("VM_IMAGES_DOC")
    or HERE.parents[2] / "docs" / "virtualisation" / "vm-images.md"
)
FETCHER = Path(
    os.environ.get("INSTALLASSISTANT_FETCHER")
    or HERE.parent / "fetch-installassistant.py"
)


def documented_releases(markdown: str) -> dict[str, int]:
    """The rows of the "macOS Release Names" table, as name -> major."""
    section = markdown.split("### macOS Release Names", 1)[1].split("\n## ", 1)[0]
    rows = re.findall(
        r"^\|\s*([A-Za-z][A-Za-z ]*?)\s*\|\s*(\d+)\s*\|\s*$", section, re.MULTILINE
    )
    return {name: int(major) for name, major in rows}


def fetcher_releases(path: Path) -> dict[str, int]:
    spec = importlib.util.spec_from_file_location("fetch_installassistant", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return {name: major for major, name in module.VERSION_NAMES.items()}


class FetcherFollowsTheReleaseTable(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.documented = documented_releases(DOC.read_text(encoding="utf-8"))
        cls.fetched = fetcher_releases(FETCHER)
        assert "Tahoe" in cls.documented and "Tahoe" in cls.fetched, (
            cls.documented,
            cls.fetched,
        )
        # Control: every other release the table and the fetcher both name agrees.
        for name in set(cls.documented) & set(cls.fetched) - {"Tahoe"}:
            assert cls.documented[name] == cls.fetched[name], (
                name,
                cls.documented[name],
                cls.fetched[name],
            )

    def test_every_documented_release_is_fetchable(self) -> None:
        self.assertLessEqual(set(self.documented), set(self.fetched))

    @unittest.expectedFailure
    def test_tahoe_is_fetched_by_its_major_version(self) -> None:
        self.assertEqual(self.fetched["Tahoe"], self.documented["Tahoe"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
