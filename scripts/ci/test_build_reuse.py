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
from changed_areas import app_tests, areas
from makevars import INHERITED, ROOT
from test_changed_areas import jobs_of


def git(tmp, *args):
    subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.org",
                    "-c", "commit.gpgsign=false", *args], cwd=tmp, check=True)


BOTH_PACKAGING_TESTS = [
    "PACKAGING_TESTS=macapp/Scripts/build-daemon_test.sh macapp/Scripts/cli-archives_test.sh"]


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
        self.assertNotIn("app-test-packaging", app)
        self.assertEqual(set(plan("docs/design.md")), {"ci-scripts-test", "docs-site-check"})

    def test_app_changes_run_the_app_tests_ci_would_select(self):
        path = "macapp/WorkroomApp/Core/Terminal/Pane.swift"
        app = plan(path)
        self.assertEqual(app["app-test-gate"], [f"CI_APP_TESTS={app_tests([path])}"])
        self.assertIn("DaemonHandOffTests", app["app-test-gate"][0])
        self.assertNotIn("app-test-supervisor", app)
        shared = plan("macapp/project.yml")
        self.assertEqual(shared["app-test-gate"], ["CI_APP_TESTS="])
        self.assertIn("app-test-supervisor", shared)

    def test_ui_test_changes_are_linted_without_running_the_unit_tests(self):
        ui = plan("macapp/WorkroomAppUITests/FlatTabsUITests.swift")
        self.assertEqual(set(ui), {"app-test-scripts", "ci-scripts-test", "docs-site-check", "app-lint"})

    def test_guidance_changes_run_instruction_checks_without_builds(self):
        for path in ("AGENTS.md", "macapp/AGENTS.md", ".claude/skills",
                     ".agents/skills/building-macapp/SKILL.md", "docs/agents/domain.md",
                     "docs/macapp/ui.md", "docs/adr/0100-example.md"):
            with self.subTest(path=path):
                self.assertEqual(set(plan(path)), {"ci-scripts-test", "docs-site-check"})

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
        self.assertEqual(mixed["app-test-packaging"], [
            "PACKAGING_TESTS=macapp/Scripts/build-daemon_test.sh", "BUILD_DAEMON_TEST_DEBUG_ONLY=1"])

    def test_archive_consistency_checks_run_for_notice_targets_and_features(self):
        for path in ("third-party/about.toml", "scripts/third_party_notices.py",
                     "macapp/Scripts/cli-archives_test.sh", "macapp/Scripts/build-daemon.sh"):
            with self.subTest(path=path):
                self.assertEqual(plan(path)["app-test-packaging"], BOTH_PACKAGING_TESTS)

    def test_no_diff_unknown_path_and_full_override_keep_every_gate(self):
        full = plan()
        self.assertEqual(set(full), {
            "app-test-scripts", "ci-scripts-test", "docs-check", "docs-site-check", "site-js-test",
            "vcs-lint", "vcs-lint-linux", "vcs-test", "notices-check", "app-lint", "app-package-test",
            "app-test-packaging", "app-test-supervisor", "app-test-gate",
        })
        self.assertEqual(full["app-test-packaging"], BOTH_PACKAGING_TESTS)
        self.assertEqual(full, plan("unclassified", "macapp/Packages/TextEngine/Tests/A.swift"))
        with patch.dict(os.environ, PRE_PUSH_FULL="1"), patch("pre_push.changed_paths") as diff, \
                patch("pre_push.record_file"), patch("pre_push.clean_head"), \
                patch("pre_push.subprocess.run") as run, redirect_stdout(StringIO()) as log:
            run.return_value.returncode = 1
            run.return_value.stdout = ""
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


class BehindMasterTests(unittest.TestCase):
    """The Makefile's own checks, with a git that says how far behind the branch is and a python3
    that records the run it would start."""

    def pre_push(self, behind="0", fetch="0", **env):
        with tempfile.TemporaryDirectory() as tmp:
            started = Path(tmp, "started")
            for name, body in (
                ("git", f'case "$*" in "fetch "*) exit {fetch} ;; *HEAD..origin/master*) '
                        f'echo {behind} ;; *) echo 0 ;; esac'),
                ("python3", f'echo "$PRE_PUSH_FULL $PRE_PUSH_RECORD $*" >> "{started}"'),
            ):
                tool = Path(tmp, name)
                tool.write_text(f"#!/bin/sh\n{body}\n")
                tool.chmod(0o755)
            inherited = {key: value for key, value in os.environ.items()
                         if key not in INHERITED and not key.startswith("PRE_PUSH_")}
            result = subprocess.run(
                ["make", "--no-print-directory", "-C", str(ROOT), "pre-push"], text=True,
                capture_output=True,
                env={**inherited, "PATH": f"{tmp}:{os.environ['PATH']}", **env})
            return result, started.read_text() if started.exists() else ""

    def test_a_branch_behind_master_stops_before_any_gate(self):
        for env in ({}, {"PRE_PUSH_FULL": "1"}):
            with self.subTest(env=env):
                result, started = self.pre_push(behind="3", **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("3 commit(s) behind origin/master", result.stdout)
                self.assertIn("git rebase origin/master", result.stdout)
                self.assertEqual(started, "")

    def test_an_up_to_date_branch_runs_and_offline_runs_everything_unrecorded(self):
        for fetch, flags in (("0", "0 1 "), ("1", "1 0 ")):
            with self.subTest(fetch=fetch):
                result, started = self.pre_push(fetch=fetch)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(started.startswith(flags), started)
                self.assertIn("scripts/ci/pre_push.py", started)


class RecordedPassTests(unittest.TestCase):
    """Runs the script itself in a throwaway repository, with recording make and gh tools."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name, "repo")
        self.root.mkdir()
        self.bin = Path(tmp.name, "bin")
        self.bin.mkdir()
        self.calls = Path(tmp.name, "calls")
        for name, body in (("make", 'eval "${ON_MAKE:-:}"'), ("sw_vers", "echo 27.3"),
                           ("xcodebuild", "echo Xcode 27.3"),
                           ("gh", 'echo "$*" >> "$CALLS"; exit "${GH_EXIT:-0}"')):
            tool = self.bin / name
            tool.write_text(f"#!/bin/sh\n{body}\n")
            tool.chmod(0o755)
        git(self.root, "init", "-q", "-b", "work")
        self.commit("base")
        self.origin = Path(tmp.name, "origin")
        git(self.root, "init", "-q", "--bare", str(self.origin))
        git(self.root, "remote", "add", "origin", str(self.origin))
        git(self.root, "push", "-q", "origin", "HEAD:master")
        self.commit("change.md")

    def commit(self, name):
        (self.root / name).touch()
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", name)

    def script(self, *args, **env):
        return subprocess.run(
            ["python3", str(ROOT / "scripts/ci/pre_push.py"), *args], cwd=self.root, text=True,
            capture_output=True, env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}",
                                      "CALLS": str(self.calls), "PRE_PUSH_RECORD": "1",
                                      "PRE_PUSH_FULL": "0", **env})

    def push(self, merges="0", **env):
        return self.script("make", merges, **env)

    def test_a_clean_pass_is_reported_for_exactly_its_commit(self):
        self.assertEqual(self.push().returncode, 0)
        result = self.script("--status")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        head = pre_push.git("rev-parse", "HEAD", cwd=self.root)
        self.assertIn(f"/statuses/{head} -f state=success -f context=local / macos",
                      self.calls.read_text())
        self.calls.unlink()
        self.commit("later.md")
        self.assertEqual(self.script("--status").returncode, 1)
        self.assertFalse(self.calls.exists())

    def test_a_pass_that_does_not_describe_the_commit_is_not_recorded(self):
        for name, env in (("fetch failed", {"PRE_PUSH_RECORD": "0"}),
                          # The light gates run together, so one's commit may find another's lock.
                          ("HEAD moved", {"ON_MAKE": "git -c user.name=t -c user.email=t@example.org "
                                          "-c commit.gpgsign=false commit -q --allow-empty -m moved "
                                          "|| :"}),
                          ("edited during the run", {"ON_MAKE": "touch untracked"})):
            with self.subTest(name):
                self.assertEqual(self.push(**env).returncode, 0)
                self.assertEqual(self.script("--status").returncode, 1)
        # "untracked" is still there, so this run starts dirty.
        self.assertEqual(self.push().returncode, 0)
        self.assertEqual(self.script("--status").returncode, 1)
        self.assertFalse(self.calls.exists())

    def test_a_failure_or_a_merge_commit_withdraws_an_earlier_pass(self):
        for args, env in ((("0",), {"ON_MAKE": "exit 2"}), (("1",), {})):
            with self.subTest(args=args):
                self.assertEqual(self.push().returncode, 0)
                self.assertEqual(self.push(*args, **env).returncode, 1)
                self.assertEqual(self.script("--status").returncode, 1)

    def test_a_pass_is_not_reported_once_the_checkout_or_master_has_moved_on(self):
        self.push()
        edit = self.root / "edit"
        edit.touch()
        self.assertIn("uncommitted", self.script("--status").stdout)
        edit.unlink()
        git(self.root, "checkout", "-q", "-b", "other", "HEAD~1")
        self.commit("landed.md")
        git(self.root, "push", "-q", "origin", "HEAD:master")
        git(self.root, "checkout", "-q", "work")
        result = self.script("--status")
        self.assertEqual(result.returncode, 1)
        self.assertIn("moved on", result.stdout)
        self.origin.rename(self.origin.with_name("gone"))
        result = self.script("--status")
        self.assertEqual(result.returncode, 1)
        self.assertIn("couldn't fetch", result.stdout)
        self.assertFalse(self.calls.exists())

    def test_the_gates_do_not_see_the_terminal_they_run_in(self):
        result = self.push(ON_MAKE='test -z "${WORKROOM_AGENT_PID+set}"', WORKROOM_AGENT_PID="1")
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_light_checks_run_together_and_each_suite_alone(self):
        (self.root / "vcs/src").mkdir(parents=True)
        self.commit("vcs/src/lib.rs")
        running = self.root.parent / "running"
        running.mkdir()
        alone = " | ".join(sorted(pre_push.ALONE))
        # A light check ends only once another has been seen beside it. A suite fails if anything is
        # running when it starts, or joins it.
        result = self.push(RUNNING=str(running), ON_MAKE=f"""
            count() {{ ls "$RUNNING" | grep -c "$1"; }}
            case "$2" in
              {alone})
                [ "$(count now)" -eq 0 ] || {{ echo "$2 started beside another gate"; exit 1; }}
                touch "$RUNNING/$2.now"; sleep 0.1
                [ "$(count now)" -eq 1 ] || {{ echo "a gate joined $2"; exit 1; }} ;;
              *)
                touch "$RUNNING/$2.now" "$RUNNING/$2.light"; tries=0
                until [ "$(count light)" -gt 1 ]; do
                  tries=$((tries + 1)); sleep 0.05
                  [ "$tries" -lt 200 ] || {{ echo "$2: no second gate started in 10s"; exit 1; }}
                done ;;
            esac
            rm "$RUNNING/$2.now" """)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("== make vcs-test", result.stdout)
        self.assertIn("== make app-test-packaging", result.stdout)

    def test_every_gate_that_failed_is_named_with_its_output(self):
        result = self.push(ON_MAKE='echo "about $2"; [ "$2" != docs-site-check ]')
        self.assertEqual(result.returncode, 1)
        self.assertIn("about docs-site-check", result.stdout)
        self.assertIn("about ci-scripts-test", result.stdout)
        self.assertIn("pre-push: FAILED: docs-site-check\n", result.stdout)

    def test_a_status_github_refuses_fails(self):
        self.push()
        result = self.script("--status", GH_EXIT="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Push ", result.stdout)


class CacheTests(unittest.TestCase):
    def test_docs_reuse_builds_and_source_changes_refresh_the_right_snapshots(self):
        workflow = (ROOT / ".github/workflows/ci-app.yml").read_text()
        jobs = jobs_of(workflow)

        def inputs(job):
            return re.search(r"inputs=\$\((git .*? \| git hash-object --stdin)\)", jobs[job])[1]

        app = re.search(r"tree=\$\((git rev-parse .*?)\)", workflow)[1]
        commands = {"cargo": inputs("app"), "xcode": app, "packaging": inputs("build-daemon")}
        with tempfile.TemporaryDirectory() as tmp:
            git(tmp, "init", "-q")

            def change(path):
                file = Path(tmp, path)
                file.parent.mkdir(parents=True, exist_ok=True)
                file.touch()
                git(tmp, "add", ".")
                git(tmp, "commit", "-qm", path)
                return {name: subprocess.check_output(["bash", "-eo", "pipefail", "-c", command],
                                                      cwd=tmp) for name, command in commands.items()}

            before = change("macapp/App.swift")
            for path, expected in (
                ("docs/guide.md", set()),
                ("macapp/Other.swift", {"xcode"}),
                ("vcs/crates/main.rs", {"cargo", "packaging"}),
                ("vcs/crates/workroomd/tests/file_service.rs", {"cargo"}),
                ("testdata/fixture", {"cargo"}),
                ("macapp/Scripts/build-daemon.sh", {"cargo", "xcode", "packaging"}),
            ):
                after = change(path)
                self.assertEqual({k for k in commands if before[k] != after[k]}, expected, path)
                before = after

    def test_only_full_packaging_runs_publish_intermediates_and_their_source_index(self):
        jobs = jobs_of((ROOT / ".github/workflows/ci-app.yml").read_text())
        daemon = jobs["build-daemon"]
        self.assertIn("github.event_name == 'pull_request' && '1' || '0'", daemon)
        self.assertIn('WORKROOMD_BUILD: "1"', daemon)
        self.assertIn("fetch-depth: 0", daemon)
        cache = daemon.split("id: packaging\n")[1].split("key:", 1)[0]
        self.assertIn("vcs/build-daemon-intermediates", cache)
        self.assertNotIn("vcs/build-daemon-target", cache)
        self.assertIn("'vcs/Cargo.lock'", daemon)
        snapshot = "vcs/build-daemon-intermediates/.built-from"
        lines = [line.strip() for line in daemon.splitlines()]

        def starts(prefix):
            return next(i for i, line in enumerate(lines) if line.startswith(prefix))

        order = [lines.index("id: packaging"),
                 lines.index(f"run: python3 macapp/Scripts/restore-mtime.py --fresh {snapshot} vcs"),
                 starts("sh macapp/Scripts/build-daemon_test.sh"),
                 lines.index(f"run: git ls-files -s -z > {snapshot}"), starts("uses: actions/cache/save@")]
        self.assertEqual(sorted(order), order)
        guard = re.search(r"if: &([\w-]+) github.event_name == 'push' && "
                          r"github.ref == 'refs/heads/master'", daemon)[1]
        self.assertIn(f"if: *{guard}", lines[order[-2]:order[-1]])
        restore = re.search(r"- &([\w-]+)\s+name: Restore packaging builds", daemon)[1]
        self.assertIn(f"- *{restore}", jobs["cli-archives"])
        self.assertNotIn("actions/cache/save", jobs["cli-archives"])


class AppBuildTests(unittest.TestCase):
    def run_app(self, single, *, fail="", selection=""):
        # Exercise the make recipe in an empty checkout. Neither the app nor Xcode runs here.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "macapp/Scripts"
            scripts.mkdir(parents=True)
            (scripts / "sweep-dev-orphans.sh").touch()
            (scripts / "prune-test-preferences.py").touch()
            (scripts / "seed-swift-packages.py").touch()
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/prune_build_caches.py").touch()
            (scripts / "test-summary.sh").write_text('test -f "$3" && echo summary\n')
            (root / "xcodegen").write_text("#!/bin/sh\nexit 0\n")
            (root / "xcodebuild").write_text("""#!/bin/sh
echo "$TEST_RUNNER_CI $*" >> "$RECORD"
for arg in "$@"; do
  if [ "$arg" = "$FAIL_ACTION" ]; then exit 65; fi
  if [ "$arg" = build-for-testing ]; then mkdir -p DerivedData; fi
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
        self.assertIn("PR_TEST_HOST: ${{ github.event_name == 'pull_request' && 'YES' || 'NO' }}", job)
        self.assertIn("WORKROOM_PR_TEST_HOST=$PR_TEST_HOST", job)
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
