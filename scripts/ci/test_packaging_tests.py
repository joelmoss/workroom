"""A packaging test is left out only when it has passed on exactly the same inputs."""

from contextlib import redirect_stdout
from io import StringIO
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from changed_areas import ARCHIVES_TEST, DAEMON_TEST, PACKAGING
from makevars import ROOT
import packaging_tests

TEST = "macapp/Scripts/a_test.sh"


class PackagingTests(unittest.TestCase):
    """A throwaway repository whose one test script logs that it ran, then sources `do`."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / "repo"
        self.root.mkdir()
        self.runs = self.home / "runs"
        self.do = self.home / "do"
        self.do.touch()
        self.write(TEST, f'echo ran >> "{self.runs}"\n. "{self.do}"\n')
        self.write("vcs/src/main.rs", "fn main() {}\n")
        self.write("mk/vcs.mk", "VCS_RUST := 1.0.0\n")
        self.git("init", "-q")
        self.git("add", ".")
        self.git("commit", "-qm", "base")
        self.tools = [b"rustc 1.0.0"]

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.org",
                        "-c", "commit.gpgsign=false", *args], cwd=self.root, check=True)

    def write(self, name, text):
        file = self.root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        return file

    def check(self, *, root=None, **env):
        """(whether the script ran, the exit code)"""
        before = self.ran()
        inherited = {key: value for key, value in os.environ.items()
                     if key not in ("PRE_PUSH_FULL", "BUILD_DAEMON_TEST_DEBUG_ONLY", "CARGO_HOME")}
        with patch.dict(os.environ, {**inherited, "HOME": str(self.home), **env}, clear=True), \
                patch("packaging_tests.tools", side_effect=lambda *_: self.tools), \
                redirect_stdout(StringIO()) as self.log:
            code = packaging_tests.main([TEST], root or self.root)
        return self.ran() > before, code

    def ran(self):
        return len(self.runs.read_text().split()) if self.runs.exists() else 0

    def test_a_pass_is_left_out_until_an_input_changes(self):
        self.assertEqual(self.check(), (True, 0))
        self.assertEqual(self.check(), (False, 0))
        self.assertIn("not run", self.log.getvalue())
        main = self.root / "vcs/src/main.rs"
        before = main.read_text()
        for name, change, undo in (
            ("an edit", lambda: main.write_text("changed"), lambda: main.write_text(before)),
            ("a new file", lambda: self.write("vcs/src/new.rs", ""),
             lambda: (self.root / "vcs/src/new.rs").unlink()),
            ("a deleted file", main.unlink, lambda: main.write_text(before)),
            ("a mode", lambda: main.chmod(0o755), lambda: main.chmod(0o644)),
            ("a script", lambda: self.write("macapp/Scripts/new.sh", ""),
             lambda: (self.root / "macapp/Scripts/new.sh").unlink()),
            ("cargo's config", lambda: self.write("../.cargo/config.toml", "[build]"),
             lambda: (self.home / ".cargo/config.toml").unlink()),
            ("a tool", lambda: self.tools.append(b"new"), self.tools.pop),
        ):
            with self.subTest(name):
                change()
                self.assertEqual(self.check(), (True, 0))
                undo()
                self.assertEqual(self.check(), (False, 0))

    def test_a_commit_or_a_change_to_something_else_keeps_the_pass(self):
        self.write("vcs/src/main.rs", "edited")
        self.check()
        self.git("commit", "-qam", "the same files, committed")
        self.write("macapp/App.swift", "")
        self.write("vcs/crates/workroomd/tests/one.rs", "")
        self.assertEqual(self.check(), (False, 0))

    def test_debug_cases_alone_do_not_stand_for_the_whole_test(self):
        self.check(BUILD_DAEMON_TEST_DEBUG_ONLY="1")
        self.assertEqual(self.check(BUILD_DAEMON_TEST_DEBUG_ONLY="1"), (False, 0))
        self.assertEqual(self.check(), (True, 0))

    def test_a_failure_or_a_skip_fails_and_is_never_remembered(self):
        for body in ("exit 3", "echo 'a_test: SKIP (cargo-zigbuild not installed)'"):
            with self.subTest(body):
                self.do.write_text(body)
                self.assertEqual(self.check(), (True, 1))
                self.assertEqual(self.check(), (True, 1))

    def test_a_forced_run_ignores_the_pass_and_withdraws_it_on_failure(self):
        self.check()
        self.assertEqual(self.check(PRE_PUSH_FULL="1"), (True, 0))
        self.do.write_text("exit 1")
        self.assertEqual(self.check(), (False, 0))
        self.assertEqual(self.check(PRE_PUSH_FULL="1"), (True, 1))
        self.assertEqual(self.check(), (True, 1))

    def test_an_edit_during_the_run_is_not_remembered_for_either_version(self):
        main = self.root / "vcs/src/main.rs"
        before = main.read_text()
        self.do.write_text(f'echo edited > "{main}"')
        self.assertEqual(self.check(), (True, 0))
        self.do.write_text("")
        self.assertEqual(self.check(), (True, 0))
        main.write_text(before)
        self.assertEqual(self.check(), (True, 0))

    def test_inputs_that_cannot_be_read_mean_the_test_runs(self):
        self.check()
        with patch.object(self, "tools", None):
            self.assertEqual(self.check(), (True, 0))
            self.assertEqual(self.check(), (True, 0))

    def test_the_callers_variables_do_not_reach_the_test(self):
        self.do.write_text('[ -z "${WR_GHOSTTY_SRC+set}${RUSTFLAGS+set}${CI+set}" ]')
        self.assertEqual(self.check(WR_GHOSTTY_SRC="/x", RUSTFLAGS="-g", CI="1"), (True, 0))

    def test_another_worktree_has_the_pass(self):
        self.check()
        other = self.home / "other"
        self.git("worktree", "add", "-q", str(other))
        self.assertEqual(self.check(root=other), (False, 0))

    def test_every_repository_file_the_scripts_name_is_an_input(self):
        named = set()
        for script in (DAEMON_TEST, ARCHIVES_TEST, *PACKAGING):
            text = (ROOT / script).read_text()
            for pattern, prefix in ((r"\$REPO/([\w./-]+)", ""), (r"\$DIR/\.\./\.\./([\w./-]+)", ""),
                                    (r"\$\{SRCROOT\}/\.\./([\w./-]+)", ""),
                                    (r"\$MACAPP_DIR/(\w[\w./-]+)", "macapp/"),
                                    (r"\$\{SRCROOT\}/(\w[\w./-]+)", "macapp/")):
                named |= {prefix + path for path in re.findall(pattern, text)}
        self.assertIn("third-party/about.toml", named)
        # build-daemon.sh's SRCROOT, which names the folder and reads nothing.
        missed = {path for path in named - {"macapp"} if not any(
            path == listed or path.startswith(f"{listed}/") for listed in packaging_tests.INPUTS)}
        self.assertEqual(missed, set())


if __name__ == "__main__":
    unittest.main()
