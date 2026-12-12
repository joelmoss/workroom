"""Regression tests for the path filter that decides which CI jobs a pull request runs."""

import io
import json
import re
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from changed_areas import JOBS, RULES, areas, main

ROOT = Path(__file__).resolve().parents[2]
GITHUB = ROOT / ".github"


def needed(*paths):
    return {job for job, run in areas(paths).items() if run}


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
        self.assertEqual(needed("testdata/channel_cases.tsv"), {"rust", "app", "scripts"})

    def test_each_fixture_table_runs_the_jobs_that_read_it(self):
        cases = {
            "testdata/contracts/list.json": {"rust", "packages", "app"},
            "testdata/contracts/create-events.ndjson": {"rust", "packages", "app"},
            "testdata/contracts/frames.tsv": {"rust", "packages"},
            "testdata/twins/login_shell.tsv": {"rust", "packages", "app"},
            "testdata/twins/split_base.tsv": {"rust", "packages", "app"},
            "testdata/program-status/status.json": {"rust", "packages", "app"},
            "testdata/script-env/local.txt": {"rust", "app"},
        }
        for path, jobs in cases.items():
            with self.subTest(path=path):
                self.assertEqual(needed(path), jobs)

    def test_a_new_fixture_tree_runs_everything(self):
        self.assertEqual(needed("testdata/new-table/cases.tsv"), set(JOBS))

    def test_each_workflow_runs_its_own_jobs(self):
        cases = {
            ".github/workflows/ci.yml": set(JOBS),
            ".github/workflows/ci-rust.yml": {"rust"},
            ".github/workflows/ci-app.yml": {"packages", "app", "scripts", "builds"},
            ".github/workflows/release.yml": {"scripts"},
            ".github/workflows/nightly.yml": {"scripts"},
            ".github/workflows/ci-actions.yml": set(),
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
            ".github/actions/install-zig/action.yml": {"rust", "app", "scripts", "builds"},
            ".github/actions/install-cargo-zigbuild/action.yml":
                {"rust", "app", "scripts", "builds"},
            ".github/actions/import-signing-certificate/action.yml": set(),
        }
        for path, jobs in cases.items():
            with self.subTest(path=path):
                self.assertEqual(needed(path), jobs)

    def test_repository_settings_and_templates_run_nothing_filtered(self):
        self.assertEqual(needed(".github/dependabot.yml", ".github/CODEOWNERS",
                                ".github/PULL_REQUEST_TEMPLATE.md",
                                ".github/ISSUE_TEMPLATE/bug_report.yml"), set())

    def test_every_make_file_runs_the_jobs_that_run_make(self):
        # Every make parses every mk file, test-invariants_test.sh reads each one make reads, the
        # rust job runs `make notices-check`, and the crate builds on mk/vcs.mk's VCS_RUST.
        for path in ("Makefile", "mk/app.mk", "mk/docs.mk", "mk/vcs.mk",
                     "mk/actions.mk", "mk/notices.mk", "mk/new.mk"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), set(JOBS))

    def test_new_plumbing_runs_everything(self):
        for path in (".github/workflows/ci-new.yml", ".github/actions/new/action.yml",
                     ".github/new.yml"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), set(JOBS))

    def test_the_daemon_runs_rust_and_everything_that_bundles_it(self):
        self.assertEqual(needed("vcs/crates/workroomd/src/main.rs"),
                         {"rust", "app", "scripts", "builds"})

    def test_the_cli_contract_suite_runs_the_jobs_that_run_it(self):
        # rust runs its groups that work anywhere; app runs the whole suite on macOS.
        self.assertEqual(needed("vcs/crates/workroomd/tests/commands_contract.rs"),
                         {"rust", "app", "scripts", "builds"})

    def test_the_bootstrap_scripts_also_run_rust(self):
        self.assertEqual(needed("macapp/Resources/daemon-bootstrap/probe.sh"),
                         {"rust", "app", "scripts"})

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
        for path in ("macapp/Scripts/build-daemon.sh", "macapp/Scripts/build-daemon_test.sh",
                     "macapp/Scripts/cli-archives.sh", "macapp/Scripts/cli-archives_test.sh",
                     "macapp/Scripts/notarize.sh"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), {"app", "scripts", "builds"})

    def test_package_sources_run_the_packages_and_the_app(self):
        self.assertEqual(needed("macapp/Packages/WorkroomDomain/Sources/WorkroomDomain/X.swift"),
                         {"packages", "app", "scripts"})

    def test_docs_site_runs_the_rust_checks_and_the_shortcuts_page_the_app(self):
        self.assertEqual(needed("site/docs/pages/guides/remote.md"), {"rust"})
        self.assertEqual(needed("site/docs/nav.yml"), {"rust"})
        self.assertEqual(needed("site/docs/pages/reference/keyboard-shortcuts.md"), {"rust", "app"})
        # The CLI pages, which the Rust tests generate and check.
        self.assertEqual(needed("site/docs/pages/cli/workroom-wait.md"), {"rust"})

    def test_design_docs_run_nothing_filtered(self):
        self.assertEqual(needed("docs/designs/x.md", "README.md", "scripts/ci/watch_pr_checks.py"),
                         set())

    def test_markdown_inside_a_tree_follows_that_tree(self):
        self.assertEqual(needed("macapp/Resources/ghostty/SOURCE.md"), {"app", "scripts"})
        self.assertEqual(needed("vcs/crates/workroomd/README.md"),
                         {"rust", "app", "scripts", "builds"})

    def test_the_notices_inputs_also_run_the_rust_job_that_checks_them(self):
        self.assertEqual(needed("third-party/components.json",
                                ".github/actions/install-cargo-about/action.yml"), {"rust"})
        for path in ("macapp/WorkroomApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/"
                     "Package.resolved", "macapp/Resources/THIRD-PARTY-NOTICES.txt",
                     "macapp/Resources/markdown/VENDOR.md"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), {"rust", "app", "scripts"})
        for path in ("macapp/Packages/TreeSitter/VENDOR.md",
                     "macapp/Packages/LibGit2/VENDOR.md",
                     "macapp/Packages/SyntaxHighlighting/Grammars/tree-sitter-css/VENDOR.md"):
            with self.subTest(path=path):
                self.assertEqual(needed(path), {"rust", "packages", "app", "scripts"})

    def test_what_the_archive_test_reads_also_runs_the_crate_builds(self):
        # cli-archives_test.sh checks the archives' targets and features against about.toml and
        # the notices script.
        self.assertEqual(needed("third-party/about.toml"), {"rust", "builds"})
        self.assertEqual(needed("scripts/third_party_notices.py"), {"rust", "builds"})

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
        self.assertEqual(needed("vcs/scripts/oq19/run.sh"), {"rust", "app", "scripts", "builds"})

    def test_an_unknown_path_runs_everything(self):
        self.assertEqual(needed("install.sh"), set(JOBS))

    def test_no_paths_runs_everything(self):
        self.assertEqual(needed(), set(JOBS))
        self.assertEqual(needed(""), set(JOBS))

    def test_the_union_of_every_path(self):
        self.assertEqual(needed("site/docs/nav.yml", "macapp/Packages/A/B.swift"),
                         {"rust", "packages", "app", "scripts"})

    def test_prints_github_output_lines(self):
        out = io.StringIO()
        with patch("sys.stdin", io.StringIO("site/docs/nav.yml\n")), redirect_stdout(out):
            main()
        self.assertEqual(out.getvalue(),
                         "rust=true\npackages=false\napp=false\nscripts=false\nbuilds=false\n")


class WorkflowReadersTests(unittest.TestCase):
    """The .github rules, checked against the workflows they describe rather than restated."""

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
