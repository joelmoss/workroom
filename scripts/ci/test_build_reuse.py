"""Exercise the real make recipes with an isolated git history and a recording Swift tool."""

import os
import re
import shlex
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch
from xml.etree import ElementTree as ET

import pre_push
from changed_areas import areas
from makevars import INHERITED, ROOT
from test_changed_areas import jobs_of


def git(tmp, *args):
    subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                    "-c", "commit.gpgsign=false", *args], cwd=tmp, check=True)


def plan(*paths):
    return {name: args for name, *args in pre_push.gates(paths)}


class PrePushTests(unittest.TestCase):
    def test_unrelated_changes_avoid_rust_and_packaging(self):
        app = plan("macapp/WorkroomApp/Core/Terminal/Pane.swift")
        self.assertIn("app-lint", app)
        self.assertNotIn("vcs-test", app)
        self.assertNotIn("app-package-test", app)
        skips = " ".join(app["app-test-scripts"])
        self.assertIn("build-daemon_test.sh", skips)
        self.assertIn("cli-archives_test.sh", skips)
        self.assertEqual(set(plan("docs/design.md")), {"ci-scripts-test", "docs-site-check"})

    def test_selectors_reach_the_gates_and_mixed_inputs_widen_them(self):
        test = "vcs/crates/workroomd/tests/run_session.rs"
        package = "macapp/Packages/HostDrivers/Tests/Example.swift"
        selected = plan(test, package)
        self.assertEqual(selected["app-package-test"], ["CI_PACKAGE_PATHS=macapp/Packages/HostDrivers/"])
        self.assertEqual(selected["vcs-test"], [
            "VCS_TEST_FLAGS=--test=guarded_commands_run_outside --test=run_session"])
        self.assertEqual(plan(test, "site/docs/nav.yml")["vcs-test"], ["VCS_TEST_FLAGS="])
        self.assertEqual(plan("site/docs/nav.yml")["docs-check"], ["SITE_TEST_FLAGS="])
        mixed = plan("vcs/crates/workroomd/src/main.rs", package, "site/docs/nav.yml")
        self.assertIn("BUILD_DAEMON_TEST_DEBUG_ONLY=1", mixed["app-test-scripts"])

    def test_archive_consistency_checks_run_for_notice_targets_and_features(self):
        for path in ("third-party/about.toml", "scripts/third_party_notices.py",
                     "macapp/Scripts/cli-archives_test.sh", "macapp/Scripts/build-daemon.sh"):
            with self.subTest(path=path):
                self.assertEqual(plan(path)["app-test-scripts"], [])

    def test_no_diff_unknown_path_and_full_override_keep_every_gate(self):
        full = plan()
        self.assertEqual(set(full), {
            "app-test-scripts", "ci-scripts-test", "docs-check", "docs-site-check", "site-js-test",
            "vcs-lint", "vcs-lint-linux", "vcs-test", "notices-check", "app-lint", "app-package-test",
        })
        self.assertEqual(full["app-test-scripts"], [])
        self.assertEqual(full, plan("unclassified", "macapp/Packages/TextEngine/Tests/A.swift"))
        with patch.dict(os.environ, PRE_PUSH_FULL="1"), patch("pre_push.changed_paths") as diff, \
                patch("pre_push.subprocess.run") as run, redirect_stdout(StringIO()) as log:
            run.return_value.returncode = 1
            self.assertEqual(pre_push.main("make", "0"), 1)
            diff.assert_not_called()
            self.assertEqual(run.call_count, len(full))
            self.assertIn("pre-push: FAILED:", log.getvalue())

    def test_a_local_revert_cannot_hide_a_commit_and_both_sides_of_a_move_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            git(tmp, "init", "-q")
            Path(tmp, "old.swift").write_text("before")
            git(tmp, "add", ".")
            git(tmp, "commit", "-qm", "base")
            git(tmp, "update-ref", "refs/remotes/origin/master", "HEAD")
            git(tmp, "mv", "old.swift", "new.swift")
            git(tmp, "commit", "-qm", "move")
            git(tmp, "mv", "new.swift", "old.swift")
            Path(tmp, "note with spaces").touch()
            self.assertEqual(set(pre_push.changed_paths(tmp)),
                             {"old.swift", "new.swift", "note with spaces"})


class CacheTests(unittest.TestCase):
    def test_docs_reuse_both_builds_and_source_changes_refresh_the_right_snapshot(self):
        workflow = (ROOT / ".github/workflows/ci-app.yml").read_text()
        jobs = jobs_of(workflow)

        def inputs(job):
            return re.search(r"inputs=\$\((git ls-tree .*?)\)", jobs[job])[1]

        app = re.search(r"tree=\$\((git rev-parse .*?)\)", workflow)[1]
        commands = (inputs("app"), app, inputs("build-daemon"))
        with tempfile.TemporaryDirectory() as tmp:
            git(tmp, "init", "-q")

            def change(path):
                file = Path(tmp, path)
                file.parent.mkdir(parents=True, exist_ok=True)
                file.touch()
                git(tmp, "add", ".")
                git(tmp, "commit", "-qm", path)
                return tuple(subprocess.check_output(["bash", "-eo", "pipefail", "-c", command],
                                                     cwd=tmp) for command in commands)

            initial = change("macapp/App.swift")
            self.assertEqual(change("docs/guide.md"), initial)
            swift = change("macapp/Other.swift")
            self.assertEqual(swift[0], initial[0])
            self.assertNotEqual(swift[1], initial[1])
            self.assertEqual(swift[2], initial[2])
            rust = change("vcs/crates/main.rs")
            self.assertNotEqual(rust[0], swift[0])
            self.assertEqual(rust[1], swift[1])
            self.assertNotEqual(rust[2], swift[2])
            fixture = change("testdata/fixture")
            self.assertNotEqual(fixture[0], rust[0])
            self.assertEqual(fixture[2], rust[2])
            self.assertNotEqual(change("macapp/Scripts/build-daemon.sh")[2], fixture[2])

    def test_only_full_packaging_runs_publish_the_target_and_its_source_index(self):
        jobs = jobs_of((ROOT / ".github/workflows/ci-app.yml").read_text())
        daemon = jobs["build-daemon"]
        self.assertIn("github.event_name == 'pull_request' && '1' || '0'", daemon)
        self.assertIn('WORKROOMD_BUILD: "1"', daemon)
        self.assertIn("fetch-depth: 0", daemon)
        snapshot = "vcs/build-daemon-target/.built-from"
        order = [daemon.index(token) for token in (
            "id: packaging\n", f"restore-mtime.py --fresh {snapshot} vcs",
            "\n          sh macapp/Scripts/build-daemon_test.sh |", f"git ls-files -s -z > {snapshot}",
            "path: *packaging-paths")]
        self.assertEqual(sorted(order), order)
        self.assertIn("if: &save-packaging github.event_name == 'push' && "
                      "github.ref == 'refs/heads/master'", daemon)
        self.assertIn("if: *save-packaging", daemon)
        self.assertIn("- *packaging-restore", jobs["cli-archives"])
        self.assertNotIn("actions/cache/save", jobs["cli-archives"])


class AppBuildTests(unittest.TestCase):
    def run_app(self, single, *, fail="", selection=""):
        # Exercise the make recipe in an empty checkout. Neither the app nor Xcode runs here.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "macapp/Scripts"
            scripts.mkdir(parents=True)
            (scripts / "sweep-dev-orphans.sh").touch()
            (scripts / "test-summary.sh").write_text('test -f "$3" && echo summary\n')
            (root / "xcodegen").write_text("#!/bin/sh\nmkdir -p DerivedData\n")
            (root / "xcodebuild").write_text("""#!/bin/sh
echo "$TEST_RUNNER_CI $*" >> "$RECORD"
for arg in "$@"; do
  if [ "$arg" = "$FAIL_ACTION" ]; then exit 65; fi
done
exit 0
""")
            for tool in ("xcodegen", "xcodebuild"):
                (root / tool).chmod(0o755)
            record = root / "calls"
            env = {k: v for k, v in os.environ.items() if k not in INHERITED}
            env.update(PATH=f"{root}:{env['PATH']}", CI="true", RECORD=str(record),
                       CI_SINGLE_PASS=str(int(single)), FAIL_ACTION=fail, CI_APP_TESTS=selection)
            cmd = ["make", "-s", "-f", str(ROOT / "mk/app.mk"), "app-test", "SHELL=/bin/sh",
                   "APP_DEV_ID_SUFFIX=.fixture", "WR_GUI_LOCK=off", "APP_SIGN_FLAGS=SIGN=fixture",
                   "APP_TEST_FLAGS=-parallel-testing-enabled YES"]
            result = subprocess.run(cmd, cwd=root, env=env, capture_output=True, text=True)
            self.assertTrue(record.exists(), result.stderr)
            return result, [shlex.split(line) for line in record.read_text().splitlines()]

    def test_ci_invokes_xcode_once_and_keeps_the_test_selection_and_failure_status(self):
        job = jobs_of((ROOT / ".github/workflows/ci-app.yml").read_text())["app"]
        self.assertIn('CI_SINGLE_PASS: "1"', job)
        self.assertIn("WORKROOM_CI_TEST_HOST=YES", job)
        only = "-only-testing:WorkroomAppTests/PaneTests"
        result, (call,) = self.run_app(True, fail="test", selection=only)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("summary", result.stdout)
        self.assertEqual(call[0], "true")
        for flag in (only, "test", "SIGN=fixture", "WORKROOM_DEV_ID_SUFFIX=.fixture",
                     "-parallel-testing-enabled", "-test-timeouts-enabled", "-retry-tests-on-failure"):
            self.assertIn(flag, call)
        result, (full,) = self.run_app(True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(full, [arg for arg in call if arg != only])

    def test_local_tests_still_build_separately_and_stop_on_build_failure(self):
        result, (build, test) = self.run_app(False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("build-for-testing", build)
        self.assertIn("SIGN=fixture", build)
        self.assertIn("test-without-building", test)
        self.assertNotIn("SIGN=fixture", test)
        result, calls = self.run_app(False, fail="build-for-testing")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [build])


class PackageBuildTests(unittest.TestCase):
    def test_builder_edits_run_packages(self):
        self.assertTrue(areas(["scripts/ci/build_packages.py"])["packages"])

    def test_shared_build_runs_selected_suites_and_propagates_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            tool = Path(tmp) / "swift"
            tool.write_text("""#!/bin/sh
set -eu
echo "$*" >> "$RECORD"
step=$1
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --multiroot-data-file)
      cp "$2/contents.xcworkspacedata" "$RECORD.xml"
      cp "$2/xcshareddata/swiftpm/Package.resolved" "$RECORD.pins" ;;
    --scratch-path) scratch=$2 ;;
  esac
  shift
done
if [ "$step" = build ]; then
  if [ "${MISSING_PRODUCTS:-}" = 1 ]; then exit 0; fi
  mkdir -p "$scratch/out/Products"
  touch "$scratch/out/Products/built"
elif [ "$step" = test ]; then
  test -f "$scratch/out/Products/built"
fi
""")
            tool.chmod(0o755)
            record = Path(tmp) / "commands"
            env = {k: v for k, v in os.environ.items() if k not in INHERITED}
            selected = ["EditorRules", "HostDrivers", "SyntaxHighlighting"]
            paths = [f"macapp/Packages/{name}/" for name in selected]
            env.update(PATH=f"{tmp}:{env['PATH']}", RECORD=str(record),
                       CI_PACKAGE_PATHS=" ".join(paths), CI_SHARED_BUILD="1")
            cmd = ["make", "-s", "app-package-test"]
            result = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            refs = ET.parse(str(record) + ".xml").findall("FileRef")
            self.assertEqual([r.get("location") for r in refs],
                             [f"absolute:{ROOT / path}" for path in paths])
            self.assertEqual(Path(str(record) + ".pins").read_bytes(),
                             (ROOT / paths[-1] / "Package.resolved").read_bytes())
            lines = record.read_text().splitlines()
            self.assertEqual(sum(line.startswith("build ") for line in lines), 1)
            tests = [line for line in lines if line.startswith("test ")]
            self.assertEqual(len(tests), 3)
            for path in paths:
                line, = [line for line in tests if path in line]
                self.assertIn("--skip-build", line)

            missing = subprocess.run(cmd, cwd=ROOT, env={**env, "MISSING_PRODUCTS": "1"},
                                     capture_output=True)
            self.assertIn(b"no shared test products", missing.stderr)
            self.assertNotEqual(missing.returncode, 0)
            tool.write_text(tool.read_text() + '\ncase "$step" in test) exit 1;; esac\n')
            result = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True)
            self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
