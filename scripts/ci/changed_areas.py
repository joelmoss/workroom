#!/usr/bin/env python3
"""Which of CI's path-filtered jobs a pull request's changes need.

Reads the changed paths, one per line, on stdin and prints one `<job>=true|false` line per job,
in the form `$GITHUB_OUTPUT` takes. ci.yml's `changes` job runs it on a pull request's diff, and
on a push's (the branch's tip before the push against after it).

Each rule names the jobs whose tests or build read that path, which is wider than the language it
is written in: the shared tables under `testdata/` are read by several languages' tests, the app
bundles the daemon, the Rust tests read the daemon bootstrap scripts, and the Rust and app tests
both read `site/docs/`. A path no rule names runs every job, as does an empty diff, so a file a new test
starts to read is over-tested until a rule says otherwise, never skipped; each narrow rule sits
ahead of a catch-all for its tree (`.github/`, `testdata/`) that runs everything. Add a rule
here when a test reads a new path outside its own tree. The master push follows these rules too,
so a missing one now skips a job on master as well; the Nightly and every release still run
their own full gates.
"""

import sys
from fnmatch import fnmatchcase

# `scripts` is ci-app.yml's `app-scripts`; `builds` is its `build-daemon` and `cli-archives`, the
# script tests that build the workroom crate, which read the crate and the scripts that build it,
# not the app's Swift.
JOBS = ("rust", "packages", "app", "scripts", "builds")
ALL = frozenset(JOBS)

# First match wins. Patterns are fnmatch globs, matched case-sensitively, whose `*` also matches
# "/": "mk/*" is everything under mk/, and "*.md" is every Markdown file in the tree.
RULES = (
    # ci.yml calls every job. Each other workflow, and each composite action, runs the jobs that
    # run it: test_changed_areas.py reads those off the workflows and checks these rules name them.
    ((".github/workflows/ci.yml",), ALL),
    ((".github/workflows/ci-rust.yml",), {"rust"}),
    ((".github/workflows/ci-app.yml", ".github/actions/setup-app-build/*"),
     {"packages", "app", "scripts", "builds"}),
    ((".github/actions/setup-daemon-build/*",), {"app", "scripts", "builds"}),
    ((".github/actions/install-zig/*", ".github/actions/install-cargo-zigbuild/*"),
     {"rust", "app", "scripts", "builds"}),
    ((".github/actions/install-cargo-about/*",), {"rust"}),
    # No pull request runs these, but test-invariants_test.sh (app-scripts) checks that both still
    # run the app's tests.
    ((".github/workflows/release.yml", ".github/workflows/nightly.yml"), {"scripts"}),
    # Run by no pull request job. The `workflows` job, which is never filtered, lints every file
    # here and is ci-actions.yml itself.
    ((".github/workflows/ci-actions.yml", ".github/workflows/ci-docs.yml",
      ".github/workflows/download-stats.yml", ".github/workflows/appcast-notes.yml",
      ".github/workflows/docs-site-check.yml", ".github/workflows/site.yml",
      ".github/workflows/site-deploy.yml", ".github/workflows/site-preview.yml",
      ".github/actions/import-signing-certificate/*", ".github/dependabot.yml",
      ".github/CODEOWNERS", ".github/PULL_REQUEST_TEMPLATE.md", ".github/ISSUE_TEMPLATE/*"),
     frozenset()),
    # The macOS jobs and the rust job's `make notices-check` run `make` (the rust job's other steps
    # call cargo directly), and every make parses every mk file: a setting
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
    (("third-party/about.toml", "scripts/third_party_notices.py"), {"rust", "builds"}),
    (("third-party/*",), {"rust"}),
    (("macapp/WorkroomApp.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
      "macapp/Resources/THIRD-PARTY-NOTICES.txt", "macapp/Resources/markdown/VENDOR.md",
      "macapp/Resources/ghostty/themes/SOURCE.md", "macapp/Resources/ghostty/themes/LICENSE",
      "macapp/Resources/ghostty/shell-integration/*/LICENSE"),
     {"rust", "app", "scripts"}),
    (("macapp/Packages/TreeSitter/VENDOR.md", "macapp/Packages/TreeSitter/lib/LICENSE",
      "macapp/Packages/LibGit2/VENDOR.md", "macapp/Packages/LibGit2/libgit2/COPYING",
      "macapp/Packages/LibGit2/libgit2/deps/llhttp/LICENSE-MIT",
      "macapp/Packages/SyntaxHighlighting/Grammars/*/VENDOR.md",
      "macapp/Packages/SyntaxHighlighting/Grammars/*/LICENSE",
      "macapp/Packages/TextEngine/VENDOR.md", "macapp/Packages/TextEngine/LICENSE"),
     {"rust", "packages", "app", "scripts"}),
    # The shared fixture tables, each with the jobs whose tests read it. The tables a Rust unit
    # test include_str!s count the app too: its macOS `cargo test --lib` compiles those tests.
    (("testdata/contracts/frames.tsv",), {"rust", "packages"}),
    # The contract suite (rust on Linux, app on macOS) and the app's CLIContractTests (packages).
    (("testdata/contracts/*",), {"rust", "packages", "app"}),
    (("testdata/twins/*",), {"rust", "packages", "app"}),
    (("testdata/program-status/*",), {"rust", "packages", "app"}),
    (("testdata/script-env/*",), {"rust", "app"}),
    # The channel classifiers' shared cases: the Rust tests, the app's ReleaseChannelTests and
    # channel-helper_test.sh (app-scripts).
    (("testdata/channel_cases.tsv",), {"rust", "app", "scripts"}),
    (("testdata/*",), ALL),
    # The app's and the daemon's own docs, which nothing builds, bundles or reads. The Markdown the
    # app bundles lives under macapp/Resources and stays with the app.
    (("macapp/AGENTS.md", "macapp/README.md", "macapp/QA-libghostty.md",
      "macapp/QA-libghostty-results/*", "vcs/scripts/oq19/*.md"), frozenset()),
    # The app's packages, which the app imports and the script tests grep.
    (("macapp/Packages/*",), {"packages", "app", "scripts"}),
    # The daemon's far-side bootstrap, which remote_transport.rs runs too.
    (("macapp/Resources/daemon-bootstrap/*",), {"rust", "app", "scripts"}),
    # The scripts that build the workroom crate (the app's build runs build-daemon.sh, and
    # cli-archives.sh sources notarize.sh) and the two tests that run them.
    (("macapp/Scripts/build-daemon.sh", "macapp/Scripts/build-daemon_test.sh",
      "macapp/Scripts/cli-archives.sh", "macapp/Scripts/cli-archives_test.sh",
      "macapp/Scripts/notarize.sh"), {"app", "scripts", "builds"}),
    (("macapp/*",), {"app", "scripts"}),
    # The app bundles the daemon and runs its macOS-only tests; `builds` builds it, and script tests
    # read its protocol, its channel classifier and the libghostty-vt pin.
    (("vcs/*",), {"rust", "app", "scripts", "builds"}),
    # KeyboardShortcutsDocsTests reads this page; the Rust docs tests (commands::docs and
    # wr-site's tests/contract.rs) read every page, and wr-site's tests/build.rs builds all of
    # site/.
    (("site/docs/pages/reference/keyboard-shortcuts.md",), {"rust", "app"}),
    (("site/*",), {"rust"}),
    # Read by no job's tests. The `workflows` job, which is never filtered, covers scripts/ci/.
    (("docs/*", "*.md", ".agents/*", ".claude/*", ".out-of-scope/*", "scripts/ci/*",
      "MIT-LICENSE"), frozenset()),
)


def jobs_for(path):
    for patterns, jobs in RULES:
        if any(fnmatchcase(path, pattern) for pattern in patterns):
            return jobs
    return ALL


def areas(paths):
    paths = [path for path in paths if path]
    if not paths:
        return {job: True for job in JOBS}
    needed = set()
    for path in paths:
        needed |= jobs_for(path)
    return {job: job in needed for job in JOBS}


def main():
    for job, needed in areas(line.rstrip("\n") for line in sys.stdin).items():
        print(f"{job}={'true' if needed else 'false'}")


if __name__ == "__main__":
    main()
