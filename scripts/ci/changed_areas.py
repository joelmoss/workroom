#!/usr/bin/env python3
"""Which of CI's path-filtered jobs a pull request's changes need.

Reads changed paths, one per line, on stdin and writes job flags and test selections to
`$GITHUB_OUTPUT` via stdout. Local use models a PR. Branch pushes run the full suites.

Each rule names the jobs whose tests or build read that path, which is wider than the language it
is written in: the shared tables under `testdata/` are read by several languages' tests, the app
bundles the daemon, the Rust tests read the daemon bootstrap scripts, and the Rust and app tests
both read `site/docs/`. A path no rule names runs every job, as does an empty diff, so a file a new test
starts to read is over-tested until a rule says otherwise, never skipped; each narrow rule sits
ahead of a catch-all for its tree (`.github/`, `testdata/`) that runs everything. Add a rule
here when a test reads a new path outside its own tree.
"""

import os
import re
import sys
from fnmatch import fnmatchcase
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FILE_RELAY = "macapp/Scripts/file-benchmark-relay.py"
DAEMON_TEST = "macapp/Scripts/build-daemon_test.sh"
ARCHIVES_TEST = "macapp/Scripts/cli-archives_test.sh"
PACKAGING = ("macapp/Scripts/build-daemon.sh", "macapp/Scripts/cli-archives.sh",
             "macapp/Scripts/notarize.sh")
ARCHIVE_NOTICES = ("third-party/about.toml", "scripts/third_party_notices.py")
RELEASE_INPUTS = frozenset((*PACKAGING, *ARCHIVE_NOTICES, ARCHIVES_TEST, DAEMON_TEST))

# `scripts` is ci-app.yml's `app-scripts`; `builds` is its `build-daemon` and `cli-archives`, the
# script tests that build the workroom crate, which read the crate and the scripts that build it,
# not the app's Swift. `rust` runs both feature configurations; `linux` builds the two shipped
# Linux binaries. `site` is the smaller alternative to `rust` for site changes.
JOBS = ("rust", "linux", "site", "packages", "app", "scripts", "builds")
ALL = frozenset(JOBS)
# ci-app.yml's jobs. MACOS_LOCAL=true turns them off: ci.yml sets it for the pull requests whose
# macOS checks `make pre-push` runs instead.
MACOS_JOBS = ("packages", "app", "scripts", "builds")

# First match wins. Patterns are fnmatch globs, matched case-sensitively, whose `*` also matches
# "/": "mk/*" is everything under mk/, and "*.md" is every Markdown file in the tree.
RULES = (
    # The app job runs integration binaries on macOS. remote_transport also runs its ignored SSH
    # cases in the Linux build job. Keep their shared helpers on those runners too.
    (("vcs/crates/workroomd/tests/remote_transport.rs", "vcs/crates/workroomd/tests/common/*"),
     {"rust", "linux", "app"}),
    (("vcs/crates/workroomd/tests/commands_contract.rs", "vcs/crates/workroomd/tests/outside/*",
      "vcs/crates/workroomd/tests/exception_ports.rs", "vcs/crates/workroomd/tests/in_a_terminal.rs",
      "vcs/crates/workroomd/tests/attach_falls_back_to_a_shell.rs"), {"rust", "app"}),
    (("vcs/crates/workroomd/tests/*", "vcs/crates/wr-site/tests/*",
      "vcs/crates/wr-vcs-git/tests/*"), {"rust"}),
    (("macapp/WorkroomAppTests/*", "macapp/Tests/run-supervisor/*", FILE_RELAY), {"app"}),
    # The app job doesn't build the UI tests: they have a scheme of their own, which runs nightly and
    # in `make app-uitest`. `scripts` lints them when no other job does.
    (("macapp/WorkroomAppUITests/*",), {"scripts"}),
    # The two packaging tests live in builds, not app-scripts. The archives test runs only on
    # branch pushes; the always-on workflow job still runs shellcheck on every script.
    ((DAEMON_TEST,), {"builds"}),
    ((ARCHIVES_TEST,), frozenset()),
    (("scripts/ci/build_packages.py",), {"packages"}),
    (("macapp/Scripts/*_test.sh", "macapp/Scripts/*_test.py", "macapp/Benchmarks/*",
      "mk/benchmarks.mk"), {"scripts"}),
    (("site/docs/pages/reference/keyboard-shortcuts.md",), {"site", "app"}),
    (("site/*",), {"site"}),
    # ci.yml calls every job. Each other workflow, and each composite action, runs the jobs that
    # run it: test_changed_areas.py reads those off the workflows and checks these rules name them.
    ((".github/workflows/ci.yml", "scripts/ci/changed_areas.py"), ALL),
    ((".github/workflows/ci-rust.yml",), {"rust", "linux", "site"}),
    ((".github/workflows/ci-app.yml", ".github/actions/setup-app-build/*"),
     {"packages", "app", "scripts", "builds"}),
    ((".github/actions/setup-daemon-build/*",), {"app", "scripts", "builds"}),
    ((".github/actions/install-zig/*", ".github/actions/install-cargo-zigbuild/*"),
     {"rust", "linux", "app", "scripts", "builds"}),
    ((".github/actions/install-cargo-about/*",), {"rust", "linux"}),
    # No pull request runs these, but test-invariants_test.sh (app-scripts) checks that both still
    # run the app's tests.
    ((".github/workflows/release.yml", ".github/workflows/nightly.yml"), {"scripts"}),
    # Run by no pull request job. The `workflows` job, which is never filtered, lints every file
    # here and is ci-actions.yml itself.
    ((".github/workflows/ci-actions.yml", ".github/workflows/ci-docs.yml",
      ".github/workflows/ci-full.yml",
      ".github/workflows/download-stats.yml", ".github/workflows/appcast-notes.yml",
      ".github/workflows/docs-site-check.yml", ".github/workflows/site.yml",
      ".github/workflows/site-deploy.yml", ".github/workflows/site-preview.yml",
      ".github/actions/import-signing-certificate/*", ".github/dependabot.yml",
      ".github/CODEOWNERS", ".github/PULL_REQUEST_TEMPLATE.md", ".github/ISSUE_TEMPLATE/*"),
     frozenset()),
    # The macOS jobs and the rust job's `make notices-check` run `make` (the rust job's other steps
    # call cargo directly), and every make parses the shared mk files: a setting
    # in any of them reaches those targets, mk/vcs.mk's VCS_RUST is a version the notices pin, and
    # test-invariants_test.sh (app-scripts) reads every file make reads. The script tests that build
    # the crate build it on mk/vcs.mk's VCS_RUST.
    (("Makefile", "mk/*"), ALL),
    ((".github/*",), ALL),
    # What the rust job's notices check reads (#714): its inputs and the app's copy, the licence
    # files components.json names and the version lines it pins. Each also runs the jobs its own
    # tree does. test_changed_areas.py checks every file components.json names is covered.
    # cli-archives_test.sh (`builds`) checks the standalone archives' targets and features against
    # these two (#681).
    (ARCHIVE_NOTICES, {"rust", "linux", "builds"}),
    (("third-party/*",), {"rust", "linux"}),
    (("macapp/WorkroomApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
      "macapp/Resources/THIRD-PARTY-NOTICES.txt", "macapp/Resources/markdown/VENDOR.md",
      "macapp/Resources/ghostty/themes/SOURCE.md", "macapp/Resources/ghostty/themes/LICENSE",
      "macapp/Resources/ghostty/shell-integration/*/LICENSE"),
     {"rust", "linux", "app", "scripts"}),
    (("macapp/Packages/TreeSitter/VENDOR.md", "macapp/Packages/TreeSitter/lib/LICENSE",
      "macapp/Packages/LibGit2/VENDOR.md", "macapp/Packages/LibGit2/libgit2/COPYING",
      "macapp/Packages/LibGit2/libgit2/deps/llhttp/LICENSE-MIT",
      "macapp/Packages/SyntaxHighlighting/Grammars/*/VENDOR.md",
      "macapp/Packages/SyntaxHighlighting/Grammars/*/LICENSE",
      "macapp/Packages/TextEngine/VENDOR.md", "macapp/Packages/TextEngine/LICENSE"),
     {"rust", "linux", "packages", "app", "scripts"}),
    # The shared fixture tables, each with the jobs whose tests read it. The tables a Rust unit
    # test include_str!s count the app too: its macOS `cargo test --lib` compiles those tests.
    (("testdata/contracts/frames.tsv",), {"rust", "linux", "packages"}),
    # The contract suite (rust on Linux, app on macOS) and the app's CLIContractTests (packages).
    (("testdata/contracts/*",), {"rust", "linux", "packages", "app"}),
    (("testdata/twins/*",), {"rust", "linux", "packages", "app"}),
    (("testdata/program-status/*",), {"rust", "linux", "packages", "app"}),
    (("testdata/script-env/*",), {"rust", "linux", "app"}),
    # The channel classifiers' shared cases: the Rust tests, the app's ReleaseChannelTests and
    # channel-helper_test.sh (app-scripts).
    (("testdata/channel_cases.tsv",), {"rust", "linux", "app", "scripts"}),
    (("testdata/*",), ALL),
    # The app's and the daemon's own docs, which nothing builds, bundles or reads. The Markdown the
    # app bundles lives under macapp/Resources and stays with the app.
    (("macapp/AGENTS.md", "macapp/README.md", "macapp/QA-libghostty.md",
      "macapp/QA-libghostty-results/*", "vcs/scripts/oq19/*.md"), frozenset()),
    # The app's packages, which the app imports and the script tests grep.
    (("macapp/Packages/*",), {"packages", "app", "scripts"}),
    # HostDrivers' tests read both script trees from the checkout. remote_transport.rs runs the
    # daemon bootstrap too.
    (("macapp/Resources/daemon-bootstrap/*",), {"rust", "linux", "packages", "app", "scripts"}),
    (("macapp/Resources/host-setup/*",), {"packages", "app", "scripts"}),
    # The scripts that build the workroom crate (the app's build runs build-daemon.sh, and
    # cli-archives.sh sources notarize.sh) and the two tests that run them.
    (PACKAGING, {"app", "scripts", "builds"}),
    (("macapp/*",), {"app", "scripts"}),
    # The app bundles the daemon and runs its macOS-only tests; `builds` builds it, and script tests
    # read its protocol, its channel classifier and the libghostty-vt pin.
    (("vcs/*",), {"rust", "linux", "app", "scripts", "builds"}),
    # Read by no job's tests. The `workflows` job, which is never filtered, covers scripts/ci/.
    (("docs/*", "*.md", ".agents/*", ".claude/*", ".out-of-scope/*", "scripts/ci/*",
      "MIT-LICENSE"), frozenset()),
)


# Only the package's own Tests tree, never e.g. Sources/Parser/Tests. Names reach make via
# GITHUB_OUTPUT, so only pass simple identifiers.
PACKAGE_TEST = re.compile(r"macapp/Packages/([A-Za-z0-9_-]+)/Tests/.+")
PACKAGE_SOURCE = re.compile(r"macapp/Packages/([A-Za-z0-9_-]+)/(?:Sources/.+|VENDOR\.md)")


def jobs_for(path):
    if PACKAGE_TEST.fullmatch(path):
        return {"packages"}
    for patterns, jobs in RULES:
        if any(fnmatchcase(path, pattern) for pattern in patterns):
            return jobs
    return ALL


def areas(paths, *, pull_request=True):
    paths = [path for path in paths if path]
    if not pull_request or not paths:
        return {job: True for job in JOBS}
    needed = set()
    for path in paths:
        needed |= jobs_for(path)
    return {job: job in needed for job in JOBS}


def package_graph():
    """Read the checkout's local SwiftPM dependencies. Unknown path expressions mean run all."""
    graph = {}
    for manifest in (ROOT / "macapp/Packages").glob("*/Package.swift"):
        name = manifest.parent.name
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
            return {}
        text = manifest.read_text()
        paths = re.findall(r'\.package\(\s*path:\s*"([^"]+)"\s*\)', text)
        if len(paths) != len(re.findall(r"\.package\s*\([^)]*\bpath\s*:", text)):
            return {}
        graph[name] = set()
        for path in paths:
            if path.startswith("Grammars/"):  # Vendored inside SyntaxHighlighting.
                continue
            if not re.fullmatch(r"\.\./[A-Za-z0-9_-]+", path):
                return {}
            graph[name].add(path[3:])
    if any(deps - graph.keys() for deps in graph.values()):
        return {}
    return graph


def package_paths(paths):
    """Source edits exercise consumers and their prerequisites. Test edits add just the owner."""
    sources, tests = set(), set()
    for path in paths:
        if match := PACKAGE_TEST.fullmatch(path):
            tests.add(match[1])
        elif match := PACKAGE_SOURCE.fullmatch(path):
            sources.add(match[1])
        elif "packages" in jobs_for(path):
            return ""
    if not sources and not tests:
        return ""
    graph = package_graph()
    if (sources | tests) - graph.keys():
        return ""
    # Walk up to consumers first. Walking back down mustn't pull in siblings just because they
    # share a dependency (a TerminalModel edit doesn't change every user of WorkroomDomain).
    while more := {name for name, deps in graph.items() if deps & sources} - sources:
        sources.update(more)
    while more := {dep for name in sources for dep in graph[name]} - sources:
        sources.update(more)
    return " ".join(f"macapp/Packages/{name}/" for name in sorted(sources | tests))


def rust_tests(paths):
    """A standalone workroom integration binary, plus the guard that reads every test's source."""
    selected = set()
    for path in paths:
        if match := re.fullmatch(r"vcs/crates/workroomd/tests/([a-z0-9_]+)\.rs", path):
            if not (ROOT / path).is_file():
                return ""
            selected.add(match[1])
        elif jobs_for(path) & {"rust", "site"}:
            return ""
    if not selected:
        return ""
    selected.add("guarded_commands_run_outside")
    return " ".join(f"--test={name}" for name in sorted(selected))


# App test classes share a single target. Group the ones with a clear owner by name, union the
# groups on mixed PRs, and always include the classes declared in edited test files. Shared
# inputs (AppStore, project settings, fixtures, protocol changes, etc.) run the full target.
FILES = ("File", "AppStoreFile", "ChangedFile", "CodeTextView", "DaemonFile", "Diff", "Editor",
         "GoToFile", "LocalFile", "Markdown", "OpenByPath", "RevealInFiles", "TextFile", "WorkroomFile")
VCS = FILES + ("Branch", "Change", "Commit", "Followed", "Git", "History", "PullRequest",
               "RecentRepository", "RemoteState", "Repository", "SidebarVCS", "Standalone", "VCS",
               "ViewVCS", "WorkingStatus", "WorkroomStatus", "DaemonVCS")
TERMINAL = ("Terminal", "Pane", "Ghostty", "Detached", "PersistentSession", "Session", "RemotePane",
            "QuickTerminal", "Standalone", "Tab", "ProgramStatus", "RunCommand", "OpenByPath",
            "AppStoreCloseTabs", "AppStoreSession", "HelperSession", "ShimReattach", "OrphanedSession",
            "DaemonHandOff")
AGENTS = ("Agent", "Activity", "Claude", "Codex", "CodingAgent", "Cswap", "ProgramStatus",
          "TerminalCodingAgent", "ToolLogo", "Usage")
HOSTS = ("Host", "Remote", "SSH", "Container", "AppleContainer", "Boxd", "ExeDev", "Railway",
         "Daemon", "PortForwarding", "ReverseForward", "WorkroomHandOver")
DAEMON = HOSTS + FILES
CONTEXTS = {
    "CodingAgents": AGENTS, "VersionControl": VCS, "Terminal": TERMINAL,
    "RemoteHosts": HOSTS, "DaemonConnection": DAEMON,
}
PACKAGE_GROUPS = {
    "EditorRules": FILES, "SyntaxHighlighting": FILES, "TextEngine": FILES,
    "FuzzyMatch": ("GoToFile", "QuickSwitcher"), "TerminalModel": TERMINAL,
    "HostDrivers": HOSTS, "DevContainer": HOSTS, "WorkroomGit": VCS, "WorkroomVCS": VCS,
    "DaemonConnection": DAEMON,
}


def app_group(path):
    if match := re.fullmatch(r"macapp/WorkroomApp/(?:Core|Views)/(\w+)/.+\.swift", path):
        return CONTEXTS.get(match[1])
    if match := PACKAGE_SOURCE.fullmatch(path):
        return PACKAGE_GROUPS.get(match[1])
    if path == "site/docs/pages/reference/keyboard-shortcuts.md":
        return ("KeyboardShortcutsDocs",)
    if path == FILE_RELAY:
        return ("FileEditor",)
    if path == "vcs/crates/workroomd/src/commands/docs/internal.rs":
        return ("WorkroomCLI", "Daemon")
    if path == "vcs/crates/workroomd/src/vcs/file.rs" or path.startswith(
            "vcs/crates/workroomd/src/vcs/file/"):
        return VCS
    if path.startswith("vcs/crates/workroomd/src/terminal/session/"):
        return TERMINAL + ("Daemon",)
    return None


def app_tests(paths):
    """Empty means all. Read declarations: several files define more than one XCTest class."""
    groups, edited, companions = set(), set(), set()
    for path in paths:
        if "app" not in jobs_for(path):
            continue
        if re.fullmatch(r"macapp/WorkroomAppTests/(?:Session/)?\w+Tests\.swift", path):
            edited.add(path)
        elif group := app_group(path):
            groups.add(group)
            if path.endswith(".swift"):
                stem = Path(path).stem
                companions.add(stem.split("+")[0] + "Tests.swift")
                companions.add(stem.replace("+", "") + "Tests.swift")
        else:
            return ""
    if not groups and not edited:
        return ""
    by_file = {}
    for source in (ROOT / "macapp/WorkroomAppTests").rglob("*.swift"):
        path = source.relative_to(ROOT).as_posix()
        text = source.read_text()
        # A test file can also supply a base class, fake or extension to other suites. A change
        # to that file needs its consumers, even if it also declares ordinary test classes.
        if path in edited and re.search(
                r"^(?:final )?(?:class (?!\w+Tests\b)|(?:actor|struct|enum|extension|func|"
                r"protocol|typealias|let|var) )", text, re.M):
            return ""
        if source.name in companions:
            edited.add(path)
        by_file[path] = set(re.findall(
            r"\bclass\s+([A-Za-z0-9_]+Tests)\s*:\s*\w*TestCase\b", text))
    if any(not by_file.get(path) for path in edited):
        return ""
    selected = {name for path in edited for name in by_file[path]}
    for group in groups:
        matches = {name for names in by_file.values() for name in names if name.startswith(group)}
        if not matches:
            return ""
        selected.update(matches)
    return " ".join(f"-only-testing:WorkroomAppTests/{name}" for name in sorted(selected))


def needs_mac_daemon(paths):
    """The supervisor and macOS cargo tests don't build or read Swift."""
    return not paths or any(
        "app" in jobs_for(path) and not path.startswith((
            "macapp/WorkroomApp/", "macapp/WorkroomAppTests/", "macapp/Packages/", "site/",
            FILE_RELAY,
        )) for path in paths)


def main():
    paths = [path for path in sys.stdin.read().splitlines() if path]
    pr = os.environ.get("GITHUB_EVENT_NAME", "pull_request") == "pull_request"
    jobs = areas(paths, pull_request=pr)
    if pr and os.environ.get("MACOS_LOCAL") == "true":
        jobs.update(dict.fromkeys(MACOS_JOBS, False))
    for job, needed in jobs.items():
        print(f"{job}={'true' if needed else 'false'}")
    if not pr:
        return
    if jobs["packages"] and (selected := package_paths(paths)):
        print(f"package_paths={selected}")
    if jobs["rust"] and (selected := rust_tests(paths)):
        print(f"rust_tests={selected}")
    if jobs["app"]:
        if selected := app_tests(paths):
            print(f"app_tests={selected}")
        if not needs_mac_daemon(paths):
            print("mac_daemon=false")


if __name__ == "__main__":
    main()
