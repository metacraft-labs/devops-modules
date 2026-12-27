#!/usr/bin/env python3
"""Tests for the `ban-added-ct-recordings` mechanism.

NO MOCKS.  Every case builds a real git repository in a temporary directory and
runs the real script against the real index.  The thing under test is precisely
which staged paths git counts as newly introduced (adds, and the destinations
of renames and copies), so a fake git would be testing the fake.

BOTH DIRECTIONS FOR EVERY RULE.  A ban that never fires satisfies every
"must not commit" requirement ever written, so each rule here has a planted
defect that MUST be refused and a legitimate case that MUST be accepted.  The
pair is the test; either half alone is not.

    python3 git-hooks/test_ban_added_paths.py
"""

import os
import re
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))

from mcl_git_hooks import ban_added_paths  # noqa: E402


def git(repo, *args):
    subprocess.run(
        ["git", "-C", repo] + list(args),
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


class BanAddedPathsTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = self._tmp.name
        git(self.repo, "init", "-q", ".")
        git(self.repo, "config", "user.email", "t@example.invalid")
        git(self.repo, "config", "user.name", "t")
        self._cwd = os.getcwd()
        os.chdir(self.repo)

    def tearDown(self):
        os.chdir(self._cwd)
        self._tmp.cleanup()

    def write(self, rel, content=b"x"):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as fh:
            fh.write(content)
        return rel

    def run_hook(self, *paths):
        return ban_added_paths.main(["--preset", "ct-recordings", "--"] + list(paths))

    # -- the defect that must be refused ---------------------------------
    def test_added_recording_is_refused(self):
        rel = self.write("rec/fresh.ct")
        git(self.repo, "add", rel)
        self.assertEqual(self.run_hook(rel), 1)

    def test_recording_with_an_unusual_name_is_refused(self):
        """Git C-quotes these names in line output; the ban must still match.

        Non-ASCII is quoted by default (core.quotePath), and so are a tab, a
        newline, `"` and `\\`; a leading space was lost to line stripping.
        Each one let the recording through.  Windows cannot name most of these,
        so only the non-ASCII case runs there.
        """
        names = ["rec/\u00e9t\u00e9.ct"]
        if os.name != "nt":
            names += [
                "rec/tab\there.ct",
                "rec/new\nline.ct",
                'rec/quote".ct',
                "rec/back\\slash.ct",
                " rec/leading-space.ct",
            ]
        git(self.repo, "config", "core.quotePath", "true")
        for rel in names:
            with self.subTest(path=rel):
                self.write(rel)
                git(self.repo, "add", "--", rel)
                self.assertEqual(self.run_hook(rel), 1)

    def test_recording_renamed_into_a_ct_path_is_refused(self):
        """`git mv` onto a `*.ct` path introduces a recording at that path.

        Rename detection stages it as `R100`, not `A`, so a plain
        `--diff-filter=A` never lists the destination.  `diff.renames=true` is
        git's default, pinned here so a user's global `false` cannot make this
        case pass for the wrong reason.
        """
        git(self.repo, "config", "diff.renames", "true")
        rel = self.write("rec/fresh.txt")
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        git(self.repo, "mv", rel, "rec/fresh.ct")
        self.assertEqual(self.run_hook("rec/fresh.ct"), 1)

    def test_recording_copied_into_a_ct_path_is_refused(self):
        """A copy onto a `*.ct` path introduces a recording at that path.

        With `diff.renames=copies`, a new path that copies a file also modified
        in the same commit is staged as `C`, not `A`, once the two clear git's
        50% similarity threshold (a one-byte file does not, hence the body).
        """
        git(self.repo, "config", "diff.renames", "copies")
        body = b"a" * 200 + b"\n"
        rel = self.write("rec/fresh.txt", body)
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        edited = body + b"z\n"
        self.write(rel, edited)
        copied = self.write("rec/fresh.ct", edited)
        git(self.repo, "add", "-A")
        self.assertEqual(self.run_hook(copied), 1)

    def test_copy_of_an_existing_recording_is_refused(self):
        """A second copy of a recording is a new recording.

        With `diff.renames=copies` and the original also edited in the same
        commit, git would stage the new path as `C`.  The hook pins rename-only
        detection (`-M`), so it is an `A`, and the move exemption below cannot
        apply to it.
        """
        git(self.repo, "config", "diff.renames", "copies")
        body = b"a" * 200 + b"\n"
        rel = self.write("rec/existing.ct", body)
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        edited = body + b"z\n"
        self.write(rel, edited)
        copied = self.write("rec/second.ct", edited)
        git(self.repo, "add", "-A")
        self.assertEqual(self.run_hook(rel, copied), 1)

    def test_generic_hook_refuses_every_rename_destination(self):
        """Without a preset the script cannot see the ban's pattern.

        So it cannot tell a move of an already-banned path from anything else
        renamed onto it, and refuses the destination.
        """
        git(self.repo, "config", "diff.renames", "true")
        rel = self.write("rec/existing.ct")
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        git(self.repo, "mv", rel, "rec/moved.ct")
        self.assertEqual(ban_added_paths.main(["--", "rec/moved.ct"]), 1)

    # -- the legitimate cases that must be accepted ----------------------
    def test_modified_preexisting_recording_is_accepted(self):
        """The property that makes this adoptable without a flag day.

        blocktracer carries 55 committed recordings, codetracer-wasm-recorder
        26, codetracer 20.  If this case failed, enabling the hook would make
        every subsequent commit in those repos unlandable.
        """
        rel = self.write("rec/existing.ct")
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        self.write(rel, b"changed")
        git(self.repo, "add", rel)
        self.assertEqual(self.run_hook(rel), 0)

    def test_moved_existing_recording_is_accepted(self):
        """Moving a recording the repo already carries adds nothing new.

        Refusing it would act on existing content, the same flag-day hazard as
        refusing a modification: reorganising the fixtures of a repo that
        carries 55 recordings would need the hook bypassed.  Both shapes, file
        and directory.
        """
        git(self.repo, "config", "diff.renames", "true")
        self.write("rec/existing.ct", b"a" * 200)
        self.write("rec/dir.ct/payload", b"b" * 200)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "base")
        os.makedirs(os.path.join(self.repo, "moved"))
        git(self.repo, "mv", "rec/existing.ct", "moved/existing.ct")
        git(self.repo, "mv", "rec/dir.ct", "moved/dir.ct")
        self.assertEqual(
            self.run_hook("moved/existing.ct", "moved/dir.ct/payload"), 0
        )

    def test_deleted_recording_is_accepted(self):
        rel = self.write("rec/existing.ct")
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        os.remove(os.path.join(self.repo, rel))
        git(self.repo, "add", "-A")
        self.assertEqual(self.run_hook(rel), 0)

    def test_nothing_staged_is_accepted(self):
        rel = self.write("rec/untracked.ct")
        # Written but never `git add`ed: not in the index, so not "added".
        self.assertEqual(self.run_hook(rel), 0)

    # -- the escape hatch, and its default --------------------------------
    def test_all_staged_flag_also_catches_modifications(self):
        rel = self.write("rec/existing.ct")
        git(self.repo, "add", rel)
        git(self.repo, "commit", "-qm", "base")
        self.write(rel, b"changed")
        git(self.repo, "add", rel)
        self.assertEqual(
            ban_added_paths.main(["--all-staged", "--preset", "ct-recordings", "--", rel]),
            1,
            "--all-staged must be the flag-day behaviour, so that the default "
            "is demonstrably NOT it",
        )

    # -- one regex in three places ---------------------------------------
    def test_preset_pattern_matches_both_hook_declarations(self):
        """The preset's path regex decides which renames are moves.

        It must be the regex the hook frameworks select files with, or a
        rename the hook is handed is judged against a different rule.
        """
        here = os.path.dirname(os.path.abspath(__file__))
        preset = ban_added_paths.PRESETS["ct-recordings"][2]
        with open(os.path.join(here, "..", ".pre-commit-hooks.yaml")) as fh:
            yaml_text = fh.read()
        block = yaml_text.split("\n- id: ban-added-ct-recordings\n", 1)[1]
        block = block.split("\n- id:", 1)[0]
        yaml_files = re.search(r"^  files: (.*)$", block, re.M).group(1)
        with open(os.path.join(here, "hooks.nix")) as fh:
            nix_text = fh.read()
        block = nix_text.split("ban-added-ct-recordings = {", 1)[1]
        nix_files = re.search(r'files = "(.*)";', block).group(1)
        self.assertEqual(yaml_files, preset)
        self.assertEqual(nix_files.replace("\\\\", "\\"), preset)

    # -- fail open, not closed --------------------------------------------
    def test_outside_a_git_repo_accepts(self):
        with tempfile.TemporaryDirectory() as nogit:
            os.chdir(nogit)
            open(os.path.join(nogit, "x.ct"), "w").close()
            self.assertEqual(self.run_hook("x.ct"), 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
