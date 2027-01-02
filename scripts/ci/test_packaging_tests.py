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
                     if key not in ("PRE_PUSH_FULL", "BUILD_DAEMON_TEST_DEBUG_ONLY")}
        env = {"HOME": str(self.home), "CARGO_HOME": str(self.home / "cargo-home"), **env}
        with patch.dict(os.environ, {**inherited, **env}, clear=True), \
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
            ("cargo's config", lambda: self.write("../cargo-home/config.toml", "[build]"),
             lambda: (self.home / "cargo-home/config.toml").unlink()),
            ("a config at the root", lambda: self.write(".cargo/config.toml", "[build]"),
             lambda: (self.root / ".cargo/config.toml").unlink()),
            ("a config above the checkout", lambda: self.write("../.cargo/config", "[build]"),
             lambda: (self.home / ".cargo/config").unlink()),
            ("a tool", lambda: self.tools.append(b"new"), self.tools.pop),
        ):
            with self.subTest(name):
                change()
                self.assertEqual(self.check(), (True, 0))
                undo()
                self.assertEqual(self.check(), (False, 0))

    def test_an_edit_behind_a_linked_config_runs_the_test_again(self):
        real = self.write("../dotfiles/cargo.toml", "[build]")
        (self.home / "cargo-home").mkdir()
        (self.home / "cargo-home/config.toml").symlink_to(real)
        self.assertEqual(self.check(), (True, 0))
        self.assertEqual(self.check(), (False, 0))
        real.write_text("[profile.release]")
        self.assertEqual(self.check(), (True, 0))

    def test_a_config_that_includes_others_is_never_enough_to_leave_the_test_out(self):
        self.write("../cargo-home/config.toml", 'include = ["other.toml"]\n')
        self.assertEqual(self.check(), (True, 0))
        self.assertEqual(self.check(), (True, 0))

    def test_a_tool_only_on_the_callers_path_is_found_and_the_path_alone_changes_nothing(self):
        tool = self.write("../extra/only-here", "#!/bin/sh\n")
        tool.chmod(0o755)
        self.do.write_text("only-here")
        path = os.environ["PATH"]
        self.assertEqual(self.check(PATH=f"{path}:{tool.parent}"), (True, 0))
        self.assertEqual(self.check(PATH=path), (False, 0))

    def test_zig_is_the_one_the_packaging_scripts_would_use(self):
        bin = self.home / "bin"
        self.write("vcs/scripts/build-ghostty-vt.sh", 'ZIG_VERSION="0.1"\n')

        def tool(name, body):
            file = self.write(f"../{name}", f"#!/bin/sh\n{body}\n")
            file.chmod(0o755)
            return file

        for name in ("sw_vers", "xcodebuild", "rustup", "cargo-zigbuild", "python3", "sccache"):
            tool(f"bin/{name}", f"echo {name}")
        env = {"PATH": f"{bin}:/usr/bin:/bin"}
        with self.assertRaises(subprocess.CalledProcessError):
            packaging_tests.tools(self.root, env)
        zig = tool("bin/zig", "echo 0.1")
        on_path = packaging_tests.tools(self.root, env)
        zig.write_text("#!/bin/sh\necho 0.2\n")
        self.assertNotEqual(packaging_tests.tools(self.root, env), on_path)
        tool("mise/bin/zig", "echo 0.1")
        tool("bin/mise", f'[ "$*" = "where zig@0.1" ] && echo "{self.home}/mise"')
        self.assertEqual(packaging_tests.tools(self.root, env), on_path)
        (bin / "sccache").unlink()
        self.assertNotEqual(packaging_tests.tools(self.root, env), on_path)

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
