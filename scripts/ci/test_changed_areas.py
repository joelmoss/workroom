"""Regression tests for the path filter that decides which CI jobs a pull request runs."""

import io
import json
import os
import re
import subprocess
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from changed_areas import JOBS, MACOS_JOBS, app_tests, areas, main, package_paths, rust_tests

ROOT = Path(__file__).resolve().parents[2]
GITHUB = ROOT / ".github"


def needed(*paths, pull_request=True):
    return {job for job, run in areas(paths, pull_request=pull_request).items() if run}


def outputs(*paths, event="pull_request"):
    out = io.StringIO()
    with patch.dict(os.environ, GITHUB_EVENT_NAME=event), \
            patch("sys.stdin", io.StringIO("\n".join(paths))), redirect_stdout(out):
        main()
    return dict(line.split("=", 1) for line in out.getvalue().splitlines())


def jobs_of(workflow):
    """Each job's name and body in a workflow's text: the 4-space lines under its 2-space key."""
    body = workflow.split("\njobs:\n", 1)[1]
    return dict(re.findall(r"^  ([\w-]+):\n((?:(?:    .*)?\n)*)", body, re.M))


def composites(text):
    """The local composite actions a job or an action uses, and those they use in turn."""
    found = set()
    for name in re.findall(r"uses: \./\.github/actions/([\w-]+)", text):
        found |= {name} | composites((GITHUB / "actions" / name / "action.yml").read_text())
    return found


def filtered_jobs():
    """Each job ci.yml's calls run behind the path filter: its workflow, the filter output it runs
    on, and the composites it uses. A job with no `if: inputs.<name>` always runs."""
    for call in jobs_of((GITHUB / "workflows" / "ci.yml").read_text()).values():
        called = re.search(r"uses: \./\.github/workflows/(\S+)", call)
        if not called:
            continue
        outputs = dict(re.findall(
            r"^\s+([\w-]+): \$\{\{ needs\.changes\.outputs\.(\w+) != 'false' \}\}", call, re.M))
        workflow = called[1]
        for job in jobs_of((GITHUB / "workflows" / workflow).read_text()).values():
            # `if: inputs.<name>`, alone or narrowed further (`&& github.event_name …`).
            gate = re.search(r"^    if: inputs\.([\w-]+)(?: && .*)?$", job, re.M)
            if gate:
                yield workflow, outputs[gate[1]], composites(job)


class ChangedAreasTests(unittest.TestCase):
    def test_the_channel_cases_run_the_jobs_that_read_them(self):
        # The Rust classifier's tests, the app's ReleaseChannelTests and channel-helper_test.sh.
        self.assertEqual(needed("testdata/channel_cases.tsv"), {"rust", "linux", "app", "scripts"})

    def test_each_fixture_table_runs_the_jobs_that_read_it(self):
        cases = {
            "testdata/contracts/list.json": {"rust", "linux", "packages", "app"},
            "testdata/contracts/create-events.ndjson": {"rust", "linux", "packages", "app"},
            "testdata/contracts/frames.tsv": {"rust", "linux", "packages"},
            "testdata/twins/login_shell.tsv": {"rust", "linux", "packages", "app"},
            "testdata/twins/split_base.tsv": {"rust", "linux", "packages", "app"},
            "testdata/program-status/status.json": {"rust", "linux", "packages", "app"},
            "testdata/script-env/local.txt": {"rust", "linux", "app"},
        }
        for path, jobs in cases.items():
            with self.subTest(path=path):
                self.assertEqual(needed(path), jobs)

    def test_a_new_fixture_tree_runs_everything(self):
        self.assertEqual(needed("testdata/new-table/cases.tsv"), set(JOBS))

    def test_each_workflow_runs_its_own_jobs(self):
        cases = {
            ".github/workflows/ci.yml": set(JOBS),
            ".github/workflows/ci-rust.yml": {"rust", "linux", "site"},
            ".github/workflows/ci-app.yml": {"packages", "app", "scripts", "builds"},
            ".github/workflows/release.yml": {"scripts"},
            ".github/workflows/nightly.yml": {"scripts"},
            ".github/workflows/ci-actions.yml": set(),
            ".github/workflows/ci-full.yml": set(),
            ".github/workflows/download-stats.yml": set(),
            # The site's deploy: it builds and tests the site itself, so no filtered job reads it.
            ".github/workflows/ci-docs.yml": set(),
            ".github/workflows/site.yml": set(),
            ".github/workflows/site-deploy.yml": set(),
            ".github/workflows/site-preview.yml": set(),
        }
        for path, jobs in cases.items():
            with self.subTest(path=path):
                self.assertEqual(needed(path), jobs)

    def test_each_composite_runs_the_jobs_that_use_it(self):
        cases = {
            ".github/actions/setup-app-build/action.yml": {"packages", "app", "scripts", "builds"},
            ".github/actions/setup-daemon-build/action.yml": {"app", "scripts", "builds"},
            ".github/actions/install-zig/action.yml": {"rust", "linux", "app", "scripts", "builds"},
            ".github/actions/install-cargo-zigbuild/action.yml":
                {"rust", "linux", "app", "scripts", "builds"},
            ".github/actions/import-signing-certificate/action.yml": set(),
        }
        for path, jobs in cases.items():
            with self.subTest(path=path):
                self.assertEqual(needed(path), jobs)

    def test_repository_settings_and_templates_run_nothing_filtered(self):
        self.assertEqual(needed(".github/dependabot.yml", ".github/CODEOWNERS",
                                ".github/PULL_REQUEST_TEMPLATE.md",
                                ".github/ISSUE_TEMPLATE/bug_report.yml"), set())

    def test_shared_make_files_run_the_jobs_that_run_make(self):
        # Every make parses the shared files, test-invariants_test.sh reads each one make reads, the
        # rust job runs `make notices-check`, and the crate builds on mk/vcs.mk's VCS_RUST.
        for path in ("Makefile", "mk/app.mk", "mk/docs.mk", "mk/vcs.mk",
                     "mk/actions.mk", "mk/notices.mk", "mk/new.mk"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), set(JOBS))

    def test_benchmarks_are_listed_and_callable_but_not_parsed_by_ci_targets(self):
        def make(*args):
            return subprocess.check_output(["make", "-s", *args], cwd=ROOT, text=True)

        self.assertIn("app-bench-file-editor", make())
        self.assertIn("app-bench-file-editor", make("help"))
        self.assertIn("TextEnginePerformanceTests", make("-n", "app-bench-text-engine"))
        self.assertNotIn("mk/benchmarks.mk", make("print-MAKEFILE_LIST").split())
        self.assertEqual(needed("mk/benchmarks.mk", "macapp/Benchmarks/Sentry/Failure.swift"),
                         {"scripts"})
        self.assertEqual(needed("mk/benchmarks.mk", "mk/app.mk"), set(JOBS))

    def test_new_plumbing_runs_everything(self):
        for path in (".github/workflows/ci-new.yml", ".github/actions/new/action.yml",
                     ".github/new.yml"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), set(JOBS))

    def test_the_daemon_runs_rust_and_everything_that_bundles_it(self):
        self.assertEqual(needed("vcs/crates/workroomd/src/main.rs"),
                         {"rust", "linux", "app", "scripts", "builds"})

    def test_rust_integration_tests_keep_both_feature_builds_and_their_other_readers(self):
        root = "vcs/crates/workroomd/tests/"
        self.assertEqual(needed(root + "run_session.rs"), {"rust"})
        self.assertEqual(needed(root + "run_session.rs", "vcs/crates/workroomd/src/main.rs"),
                         {"rust", "linux", "app", "scripts", "builds"})
        for name in ("commands_contract.rs", "outside/mod.rs", "exception_ports.rs",
                     "attach_falls_back_to_a_shell.rs"):
            with self.subTest(name=name):
                self.assertEqual(needed(root + name), {"rust", "app"})
        for name in ("remote_transport.rs", "common/mod.rs"):
            with self.subTest(name=name):
                self.assertEqual(needed(root + name), {"rust", "linux", "app"})

    def test_branch_pushes_and_missing_diffs_run_everything_without_selectors(self):
        full = {job: "true" for job in JOBS}
        for path in ("vcs/crates/workroomd/tests/run_session.rs", "README.md",
                     "macapp/Packages/TextEngine/Tests/A.swift", "site/docs/nav.yml",
                     "macapp/WorkroomAppTests/FileDocumentsTests.swift"):
            with self.subTest(path=path):
                self.assertEqual(outputs(path, event="push"), full)
        self.assertEqual(outputs(""), full)
        self.assertEqual(outputs("scripts/ci/changed_areas.py"), full)

    def test_local_macos_checks_turn_off_only_the_macos_jobs_and_only_on_pull_requests(self):
        with patch.dict(os.environ, MACOS_LOCAL="true"):
            self.assertEqual(outputs("Makefile"), {
                "rust": "true", "linux": "true", "site": "true", "packages": "false",
                "app": "false", "scripts": "false", "builds": "false"})
            self.assertEqual(outputs("Makefile", event="push"), {job: "true" for job in JOBS})
        with patch.dict(os.environ, MACOS_LOCAL="false"):
            self.assertEqual(outputs("Makefile"), {job: "true" for job in JOBS})

    def test_the_bootstrap_scripts_also_run_rust(self):
        self.assertEqual(needed("macapp/Resources/daemon-bootstrap/probe.sh"),
                         {"rust", "linux", "packages", "app", "scripts"})
        self.assertEqual(needed("macapp/Resources/host-setup/systemd.sh"),
                         {"packages", "app", "scripts"})

    def test_app_sources_skip_the_packages_and_rust(self):
        self.assertEqual(needed("macapp/WorkroomApp/Views/AppShell/RootView.swift"),
                         {"app", "scripts"})

    def test_an_app_only_change_skips_the_crate_builds(self):
        # build-daemon_test.sh and cli-archives_test.sh build from vcs/ and their scripts, never
        # the app's Swift, the packages or the other scripts.
        for path in ("macapp/WorkroomApp/Views/AppShell/RootView.swift",
                     "macapp/Packages/WorkroomDomain/Sources/WorkroomDomain/X.swift",
                     "macapp/Scripts/release.sh", "macapp/project.yml"):
            with self.subTest(path=path):
                self.assertNotIn("builds", needed(path))

    def test_the_scripts_that_build_the_crate_run_the_crate_builds(self):
        for path in ("macapp/Scripts/build-daemon.sh", "macapp/Scripts/cli-archives.sh",
                     "macapp/Scripts/notarize.sh"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), {"app", "scripts", "builds"})

    def test_script_tests_keep_the_job_that_runs_them(self):
        self.assertEqual(needed("macapp/Scripts/appcast_test.sh"), {"scripts"})
        self.assertEqual(needed("macapp/Scripts/build-daemon_test.sh"), {"builds"})
        self.assertEqual(needed("macapp/Scripts/cli-archives_test.sh"), set())
        self.assertIn("builds", needed("macapp/Scripts/cli-archives_test.sh", pull_request=False))

    def test_app_tests_still_build_the_host_including_benchmarks(self):
        self.assertEqual(needed("macapp/WorkroomAppTests/FileEditorBenchmarkTests.swift"), {"app"})

    def test_ui_tests_run_no_unit_tests_and_widen_nothing_beside_them(self):
        ui = "macapp/WorkroomAppUITests/FlatTabsUITests.swift"
        self.assertEqual(needed(ui), {"scripts"})
        unit = "macapp/WorkroomAppTests/KeyboardShortcutsDocsTests.swift"
        self.assertEqual(app_tests([unit, ui]), app_tests([unit]))
        self.assertNotEqual(app_tests([unit]), "")
        # The reason they can be left out: the scheme `make app-test` runs doesn't build them.
        project = (ROOT / "macapp/project.yml").read_text()
        scheme = re.search(r"^schemes:\n  WorkroomApp:\n((?:    .*\n)+)", project, re.M)[1]
        self.assertIn("WorkroomAppTests", scheme)
        self.assertNotIn("UITests", scheme)
        # A target's own `scheme:` replaces the one above.
        self.assertNotRegex(project, r"(?m)^    scheme:")

    def test_the_daemon_is_compiled_beside_the_swift_with_the_apps_version(self):
        project = (ROOT / "macapp/project.yml").read_text()
        for scheme in re.findall(r"^  WorkroomApp(?:UITests)?:\n    build:\n(?:      .*\n)+", project, re.M):
            self.assertRegex(scheme, r"parallelizeBuild: true[\s\S]*WorkroomDaemon: \[run, test\]")
        # Stamped into the daemon: one set on the app alone would compile it twice.
        self.assertEqual(len(re.findall(r"^ +MARKETING_VERSION:", project, re.M)), 1)
        self.assertRegex(project, r"(?m)^settings:\n  base:\n(?:    .*\n)*    MARKETING_VERSION:")
        # A dependency would hold the Swift back until the daemon is done.
        self.assertNotIn("target: WorkroomDaemon", project)

    def test_package_test_edits_select_only_their_own_packages(self):
        tests = ["macapp/Packages/TextEngine/Tests/TextEngineTests/MarkedClauseTests.swift",
                 "macapp/Packages/EditorRules/Tests/EditorRulesTests/IndentTests.swift",
                 "macapp/Packages/TextEngine/Tests/TextEnginePerformanceTests/Fixtures.swift"]
        self.assertEqual(needed(*tests), {"packages"})
        self.assertEqual(package_paths(tests + ["site/docs/nav.yml"]),
                         "macapp/Packages/EditorRules/ macapp/Packages/TextEngine/")
        for other in ("macapp/Packages/EditorRules/Package.swift",
                      "macapp/Packages/Unknown/Tests/A.swift",
                      "macapp/Packages/A B/Tests/X.swift", "macapp/Packages/$A/Tests/X.swift",
                      "testdata/contracts/frames.tsv", "macapp/Resources/host-setup/systemd.sh",
                      "unknown"):
            with self.subTest(other=other):
                self.assertEqual(package_paths(tests + [other]), "")

    def test_package_sources_run_the_packages_and_the_app(self):
        self.assertEqual(needed("macapp/Packages/WorkroomDomain/Sources/WorkroomDomain/X.swift"),
                         {"packages", "app", "scripts"})

    def test_docs_site_runs_site_checks_and_the_shortcuts_page_the_app(self):
        self.assertEqual(needed("site/docs/pages/guides/remote.md"), {"site"})
        self.assertEqual(needed("site/docs/nav.yml"), {"site"})
        self.assertEqual(needed("site/docs/pages/reference/keyboard-shortcuts.md"), {"site", "app"})
        # The CLI pages, which the Rust tests generate and check.
        self.assertEqual(needed("site/docs/pages/cli/workroom-wait.md"), {"site"})

    def test_design_docs_run_nothing_filtered(self):
        self.assertEqual(needed("docs/designs/x.md", "README.md", "scripts/ci/watch_pr_checks.py"),
                         set())

    def test_markdown_inside_a_tree_follows_that_tree(self):
        self.assertEqual(needed("macapp/Resources/ghostty/SOURCE.md"), {"app", "scripts"})
        self.assertEqual(needed("vcs/crates/workroomd/README.md"),
                         {"rust", "linux", "app", "scripts", "builds"})

    def test_the_notices_inputs_also_run_the_rust_job_that_checks_them(self):
        self.assertEqual(needed("third-party/components.json",
                                ".github/actions/install-cargo-about/action.yml"), {"rust", "linux"})
        for path in ("macapp/WorkroomApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/"
                     "Package.resolved", "macapp/Resources/THIRD-PARTY-NOTICES.txt",
                     "macapp/Resources/markdown/VENDOR.md"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), {"rust", "linux", "app", "scripts"})
        for path in ("macapp/Packages/TreeSitter/VENDOR.md",
                     "macapp/Packages/LibGit2/VENDOR.md",
                     "macapp/Packages/SyntaxHighlighting/Grammars/tree-sitter-css/VENDOR.md"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), {"rust", "linux", "packages", "app", "scripts"})

    def test_what_the_archive_test_reads_also_runs_the_crate_builds(self):
        # cli-archives_test.sh checks the archives' targets and features against about.toml and
        # the notices script.
        self.assertEqual(needed("third-party/about.toml"), {"rust", "linux", "builds"})
        self.assertEqual(needed("scripts/third_party_notices.py"), {"rust", "linux", "builds"})

    def test_every_file_the_notices_check_reads_runs_the_rust_job(self):
        # The licence files and pinned version lines components.json names, and the generated
        # files: a change to any of them can make `make notices-check` fail (#714).
        root = Path(__file__).resolve().parents[2]
        manifest = json.loads((root / "third-party" / "components.json").read_text())
        paths = {"vcs/Cargo.lock", "third-party/about.toml",
                 "vcs/crates/workroomd/THIRD-PARTY-NOTICES.txt",
                 "macapp/Resources/THIRD-PARTY-NOTICES.txt",
                 "macapp/WorkroomApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/"
                 "Package.resolved"}
        for component in manifest["components"]:
            paths.update(component["files"])
            if "pin" in component:
                paths.add(component["pin"]["file"])
        for path in sorted(paths):
            with self.subTest(path=path):
                self.assertIn("rust", needed(path))

    def test_the_apps_and_the_daemons_own_docs_run_nothing_filtered(self):
        self.assertEqual(needed("macapp/AGENTS.md", "macapp/README.md", "macapp/QA-libghostty.md",
                                "macapp/QA-libghostty-results/2026-08-12-bump.md",
                                "vcs/scripts/oq19/results/boxd.md"), set())

    def test_the_oq19_scripts_still_run_the_daemon_jobs(self):
        self.assertEqual(needed("vcs/scripts/oq19/run.sh"),
                         {"rust", "linux", "app", "scripts", "builds"})

    def test_an_unknown_path_runs_everything(self):
        self.assertEqual(needed("install.sh"), set(JOBS))

    def test_no_paths_runs_everything(self):
        self.assertEqual(needed(), set(JOBS))
        self.assertEqual(needed(""), set(JOBS))

    def test_the_union_of_every_path(self):
        self.assertEqual(needed("site/docs/nav.yml", "macapp/Packages/A/B.swift"),
                         {"site", "packages", "app", "scripts"})

    def test_prints_github_output_lines(self):
        out = io.StringIO()
        with patch.dict(os.environ, GITHUB_EVENT_NAME="pull_request"), \
                patch("sys.stdin", io.StringIO("site/docs/nav.yml\n")), redirect_stdout(out):
            main()
        self.assertEqual(out.getvalue(), "rust=false\nlinux=false\nsite=true\npackages=false\n"
                         "app=false\nscripts=false\nbuilds=false\n")


class TargetedTests(unittest.TestCase):
    def test_source_edits_follow_transitive_consumers_but_test_edits_stop_at_the_owner(self):
        source = "macapp/Packages/WorkroomWire/Sources/X/Tests/A.swift"
        tests = "macapp/Packages/TreeSitter/Tests/T.swift"
        selected = outputs(source, tests)["package_paths"].split()
        names = {Path(path).name for path in selected}
        self.assertTrue({"WorkroomWire", "DaemonConnection", "HostDrivers", "DevContainer",
                         "WorkroomSystem", "TreeSitter"} <= names)
        self.assertTrue({"SyntaxHighlighting", "TerminalModel", "TextEngine"}.isdisjoint(names))
        self.assertEqual(outputs(tests)["package_paths"], "macapp/Packages/TreeSitter/")
        for shared in ("macapp/Packages/HostDrivers/Package.swift", "testdata/contracts/list.json",
                       "macapp/Packages/New/Sources/A.swift", "Makefile"):
            self.assertNotIn("package_paths", outputs(source, shared))

    def test_changed_files_select_all_their_classes_even_with_unrelated_source_edits(self):
        path = "macapp/WorkroomAppTests/PaneCollaboratorTests.swift"
        checks = outputs(path, "macapp/Packages/TextEngine/Sources/TextView.swift")
        selected = checks["app_tests"].split()
        for name in ("PaneLiveStateTests", "ProgramStatusBindingTests", "RemotePaneLinksTests",
                     "FileTextViewTests", "FileDocumentsIntegrationTests"):
            self.assertIn(f"-only-testing:WorkroomAppTests/{name}", selected)
        self.assertNotIn("-only-testing:WorkroomAppTests/UpdaterTests", selected)
        self.assertEqual(checks["mac_daemon"], "false")

    def test_mixed_domains_keep_their_integration_tests(self):
        checks = outputs("macapp/WorkroomApp/Core/Terminal/TerminalTabs.swift",
                         "macapp/WorkroomApp/Views/VersionControl/FileTextView.swift",
                         "vcs/crates/workroomd/src/vcs/file.rs")
        for name in ("StandaloneTerminalTests", "FileTreeModelPerfTests", "DaemonFileIntegrationTests"):
            self.assertIn(f"-only-testing:WorkroomAppTests/{name}", checks["app_tests"].split())
        self.assertNotIn("mac_daemon", checks)
        self.assertNotIn("rust_tests", checks)

    def test_source_edits_include_their_own_test_file_even_when_class_names_differ(self):
        for source, test in (("CodingAgents/SecretRedactor", "SecretRedactorTests"),
                             ("CodingAgents/FailureClassifier", "FailureClassifierTests"),
                             ("RemoteHosts/CredentialRelay", "CredentialRelayTests"),
                             ("Terminal/SavedLayoutStore", "SavedLayoutStoreTests"),
                             ("Terminal/GhosttySurfaceView", "ScrollbarGeometryTests"),
                             ("Terminal/Session/DaemonBootstrap+Bundle", "DaemonBootstrapBundleTests"),
                             ("Terminal/Session/PaneSessionAttachment", "RemoteReconnectBackoffTests")):
            with self.subTest(source=source):
                selected = app_tests([f"macapp/WorkroomApp/Core/{source}.swift"])
                self.assertIn(f"-only-testing:WorkroomAppTests/{test}", selected.split())

    def test_deleted_tests_shared_helpers_and_unknown_owners_widen_the_run(self):
        test = "macapp/WorkroomAppTests/KeyboardShortcutsDocsTests.swift"
        self.assertEqual(app_tests([test]), "-only-testing:WorkroomAppTests/KeyboardShortcutsDocsTests")
        for other in ("macapp/WorkroomAppTests/DeletedTests.swift",
                      "macapp/WorkroomAppTests/Session/DaemonHarness.swift",
                      "macapp/WorkroomAppTests/FollowedRepositoryStatusTests.swift",
                      "macapp/WorkroomAppTests/AgentRowTests.swift",
                      "macapp/WorkroomAppTests/FileEditorTransferBenchmarkTests.swift",
                      "macapp/WorkroomApp/Core/NewContext/Thing.swift", "macapp/project.yml",
                      "vcs/crates/workroomd/src/daemon/rpc.rs", "unknown"):
            with self.subTest(path=other):
                self.assertNotIn("app_tests", outputs(test, other))

    def test_rust_test_selection_keeps_the_source_guard_and_widens_for_other_readers(self):
        tests = "vcs/crates/workroomd/tests/"
        single = tests + "run_session.rs"
        self.assertEqual(set(outputs(single, tests + "remote_transport.rs")["rust_tests"].split()),
                         {"--test=run_session", "--test=remote_transport",
                          "--test=guarded_commands_run_outside"})
        for path in (tests + "common/mod.rs", tests + "deleted.rs", "site/docs/nav.yml",
                     "vcs/crates/workroomd/src/main.rs", "testdata/contracts/frames.tsv"):
            self.assertEqual(rust_tests([single, path]), "")


class WorkflowReadersTests(unittest.TestCase):
    """The .github rules, checked against the workflows they describe rather than restated."""

    def test_pushes_bypass_selection_and_empty_outputs_enable_each_suite(self):
        jobs = jobs_of((GITHUB / "workflows/ci.yml").read_text())
        self.assertNotRegex(jobs["changes"], r"(?m)^    if:")
        self.assertIn('if [ "$GITHUB_EVENT_NAME" != pull_request ]; then', jobs["changes"])
        for call in ("app", "rust"):
            self.assertIn("if: ${{ !cancelled() }}", jobs[call])
            workflow = (GITHUB / f"workflows/ci-{call}.yml").read_text()
            for key in re.findall(r"^      (\w+):\n.*\n        type: boolean", workflow, re.M):
                self.assertRegex(jobs[call], rf"{key}: .*needs.changes.outputs.\w+ != 'false'")
            for key in re.findall(r"^      (\w+):\n.*\n        type: string", workflow, re.M):
                self.assertIn(f"{key}: ${{{{ needs.changes.outputs.{key} }}}}", jobs[call])
                self.assertIn(f"{key}: ${{{{ steps.areas.outputs.{key} }}}}", jobs["changes"])
                self.assertIn(f"inputs.{key}", workflow)

    def test_the_macos_jobs_are_exactly_the_app_workflows(self):
        found = {job for workflow, job, _ in filtered_jobs() if workflow == "ci-app.yml"}
        self.assertEqual(found, set(MACOS_JOBS))

    def test_the_full_run_selects_every_macos_job_and_test(self):
        call = jobs_of((GITHUB / "workflows/ci-full.yml").read_text())["full"]
        workflow = (GITHUB / "workflows/ci-app.yml").read_text()
        for key, kind in re.findall(r"^      (\w+):\n.*\n        type: (\w+)", workflow, re.M):
            self.assertIn(f"      {key}: " + ("true" if kind == "boolean" else '""') + "\n", call)

    def test_mac_and_ssh_integration_tests_keep_their_jobs(self):
        app = jobs_of((GITHUB / "workflows/ci-app.yml").read_text())["app"]
        ssh = (ROOT / "vcs/scripts/ssh-fixture/run.sh").read_text()
        for flag, script in (("app", app), ("linux", ssh)):
            binaries = set(re.findall(r"--test (\w+)", script))
            self.assertTrue(binaries, f"found no integration test binaries in {flag}")
            for binary in binaries:
                with self.subTest(job=flag, binary=binary):
                    self.assertIn(flag, needed(f"vcs/crates/workroomd/tests/{binary}.rs"))
                    if flag == "app":
                        self.assertNotIn("mac_daemon", outputs(f"vcs/crates/workroomd/tests/{binary}.rs"))
        for source in (ROOT / "vcs/crates/workroomd/tests").glob("*.rs"):
            if '#![cfg(target_os = "macos")]' in source.read_text():
                self.assertIn(f"--test {source.stem}", app)

    def test_every_filtered_job_is_found(self):
        found = {(workflow, job) for workflow, job, _ in filtered_jobs()}
        self.assertEqual({job for _, job in found}, set(JOBS))

    def test_a_workflow_runs_every_job_it_holds(self):
        for workflow, job, _ in filtered_jobs():
            with self.subTest(workflow=workflow, job=job):
                self.assertIn(job, needed(f".github/workflows/{workflow}"))

    def test_a_composite_runs_every_job_that_uses_it(self):
        for workflow, job, used in filtered_jobs():
            for name in used:
                with self.subTest(composite=name, job=job):
                    self.assertIn(job, needed(f".github/actions/{name}/action.yml"))

    def test_a_workflow_that_runs_the_app_tests_runs_the_invariants_that_check_it(self):
        # test-invariants_test.sh, which app-scripts runs, fails when a workflow that ran
        # `make app-test` or `make app-package-test` stops running it.
        for path in sorted((GITHUB / "workflows").glob("*.yml")):
            if re.search(r"make app-(package-)?test([^-]|$)", path.read_text(), re.M):
                with self.subTest(workflow=path.name):
                    self.assertIn("scripts", needed(f".github/workflows/{path.name}"))


if __name__ == "__main__":
    unittest.main()
