"""`make verify` in a throwaway repository, with a make that records what it is asked to run."""

from pathlib import Path
import os
import subprocess
import tempfile
import unittest

from makevars import ROOT
from verify import Times

SWIFT = "macapp/WorkroomApp/Core/Terminal/Pane.swift"
RUST = "vcs/crates/workroomd/src/main.rs"


class VerifyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name, "repo")
        self.root.mkdir()
        self.calls = Path(tmp.name, "calls")
        self.make = Path(tmp.name, "make")
        self.make.write_text('#!/bin/sh\nshift; echo "$1" >> "$CALLS"; eval "${ON_MAKE:-:}"\n')
        self.make.chmod(0o755)
        self.git("init", "-q", "-b", "work")
        self.write("base")
        self.commit()
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.org",
                        "-c", "commit.gpgsign=false", *args], cwd=self.root, check=True)

    def write(self, name, text="text\n"):
        file = self.root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def commit(self):
        self.git("add", ".")
        self.git("commit", "-qm", "change")

    def verify(self, since="origin/master", **env):
        """(what make was asked for, the exit code, what was printed)"""
        self.calls.write_text("")
        result = subprocess.run(
            ["python3", str(ROOT / "scripts/ci/verify.py"), str(self.make), since], cwd=self.root,
            text=True, capture_output=True, env={**os.environ, "CALLS": str(self.calls), **env})
        self.assertEqual(result.stderr, "")
        return self.calls.read_text().split(), result.returncode, result.stdout

    def test_swift_and_rust_changes_run_their_own_steps_soonest_failure_first(self):
        self.write(SWIFT)
        ran, code, said = self.verify()
        self.assertEqual((ran, code), (["app-format", "app-lint", "app-test-gate"], 0))
        self.assertIn("Left to make pre-push: app-test-scripts, ci-scripts-test", said)
        (self.root / SWIFT).unlink()
        self.write(RUST)
        ran, code, _ = self.verify()
        self.assertEqual((ran, code), (
            ["vcs-format", "app-lint", "vcs-lint", "vcs-test", "app-test-gate"], 0))

    def test_the_first_failure_ends_the_run_and_shows_its_error(self):
        self.write(RUST)
        noise = "i=0; while [ $i -lt 99 ]; do i=$((i+1)); echo noise; done"
        ran, code, said = self.verify(
            ON_MAKE=f'[ "$1" != vcs-lint ] || {{ echo "a.rs:1: error: broken"; {noise}; exit 2; }}')
        self.assertEqual((ran[-1], code), ("vcs-lint", 1))
        self.assertIn("a.rs:1: error: broken", said)
        self.assertLess(said.count("noise"), 50)
        self.assertIn("FAILED: vcs-lint. Not run: vcs-test, app-test-gate.", said)
        log = self.root / ".git/verify/vcs-lint.log"
        self.assertEqual(log.read_text().count("noise"), 99)

    def test_a_format_that_fails_ends_the_run(self):
        self.write(SWIFT)
        ran, code, said = self.verify(ON_MAKE="echo 'no swift-format'; exit 1")
        self.assertEqual((ran, code), (["app-format"], 1))
        self.assertIn("no swift-format", said)
        self.assertIn("FAILED: format", said)

    def test_since_narrows_to_what_is_uncommitted(self):
        self.write(RUST)
        self.commit()
        self.assertIn("vcs-test", self.verify()[0])
        self.assertEqual(self.verify("HEAD")[:2], ([], 0))
        self.write("macapp/Packages/HostDrivers/Tests/A.swift")
        self.assertEqual(self.verify("HEAD")[0], ["app-format", "app-lint", "app-package-test"])

    def test_what_landed_on_master_since_the_branch_is_not_the_branchs(self):
        self.write(SWIFT)
        self.commit()
        self.git("checkout", "-q", "-b", "master", "origin/master")
        self.write(RUST)
        self.commit()
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")
        self.git("checkout", "-q", "work")
        self.assertNotIn("vcs-test", self.verify()[0])

    def test_a_change_with_nothing_to_run_here_says_what_checks_it(self):
        self.write("docs/design.md")
        ran, code, said = self.verify()
        self.assertEqual((ran, code), ([], 0))
        self.assertIn("Left to make pre-push: ci-scripts-test, docs-site-check", said)

    def test_an_unknown_commit_is_an_error(self):
        self.write(SWIFT)
        ran, code, said = self.verify("nonsense")
        self.assertEqual((ran, code), ([], 1))
        self.assertIn("no commit in common with nonsense", said)

    def test_a_pre_push_pass_is_neither_made_nor_withdrawn(self):
        record = self.root / ".git/pre-push-passed"
        self.write(SWIFT)
        self.verify()
        self.assertFalse(record.exists())
        record.write_text("a commit")
        self.verify(ON_MAKE="exit 1")
        self.assertEqual(record.read_text(), "a commit")

    def test_results_warnings_and_rewritten_files_are_shown_and_noise_is_not(self):
        self.write(SWIFT, "badly  formatted")
        _, code, said = self.verify(ON_MAKE=f"""
            case "$1" in
              app-format) echo formatted > {SWIFT} ;;
              app-test-gate) echo compiling; echo '** TEST BUILD SUCCEEDED **'
                echo 'gui-lock: waiting for another workroom'
                echo 'Tests: Passed - 5 passed, 0 failed, 0 skipped (of 5)'
                echo '  FLAKY A/b: passed on retry' ;;
            esac""")
        self.assertEqual(code, 0)
        self.assertIn(f"reformatted {SWIFT}", said)
        self.assertRegex(said, r"app-test-gate +[\s\S]*build 0s, tests 0s  Tests: Passed - 5 passed")
        self.assertIn("FLAKY A/b", said)
        self.assertIn("gui-lock: waiting for another workroom", said)
        self.assertNotIn("compiling", said)

    def test_a_step_far_above_its_usual_time_says_so(self):
        file = Path(self.root, "times.tsv")
        times = Times(file)
        for _ in range(3):
            self.assertEqual(times.add("vcs-test", 20), "20s")
        times.save()
        times = Times(file)
        self.assertEqual(times.add("vcs-test", 30), "30s")
        self.assertEqual(times.add("vcs-test", 60), "60s (usually 20s)")
        self.assertEqual(times.add("vcs-test --test=one", 60), "60s")


if __name__ == "__main__":
    unittest.main()
