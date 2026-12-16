# Repository Guidelines

## Project Structure & Module Organization

Workroom is a native macOS app. It bundles one Rust binary, `workroom` (ADR 0078), at `Contents/Resources/workroom`: the CLI it shells out to for every project and workroom operation, and the daemon (`workroom serve`). The same binary is the standalone CLI a release ships for macOS and Linux. Most work lands in `macapp/`.

- `macapp/WorkroomApp/Core/` contains app services and models; `Views/` contains SwiftUI interfaces. Both are grouped into one folder per `CONTEXT.md` context: `AppShell`, `WorkroomManagement`, `VersionControl`, `Terminal`, `RemoteHosts`, `DaemonConnection` (Core only) and `CodingAgents`, plus `Core/Testing` for the UI-test fixture. Assets and bundled resources live under `macapp/WorkroomApp/`.
- `macapp/Packages/` holds local Swift packages the app imports: `WorkroomDomain` (models such as `HostDescriptor`, and the CLI's `--json` envelopes with their `WorkroomCLIError` mapping), `WorkroomVCS` (VCS values, `RepositoryLocation` and the `VCSProviding`/`VCSWriting`/`FileProviding` interfaces), `WorkroomGit` (the local git engine: `GitProvider`, libgit2, `UnifiedDiff`, `CLIVCSWriter`), `WorkroomWire`, `WorkroomSystem`, `DaemonConnection` (the daemon connection and its port-forward pumps, plus the `DaemonConnectionTestSupport` fixtures for tests), `HostDrivers` (container, boxd, exe.dev and SSH drivers, and `DaemonBootstrap`; the app hands both the scripts it bundles), `DevContainer` (devcontainer.json, its features and the container spec they make), `DesignSystem` (`ThemeTokens` and shared UI), `FuzzyMatch` (Go to File's matcher and ranker, with its keystroke budget test), `EditorRules` (`.editorconfig`, indentation detection and the order a file tab's indent and save rules come in, ADR 0091), `SyntaxHighlighting` (its JavaScript, Python, CSS and YAML grammars are vendored under `Grammars/` by `macapp/Scripts/vendor-tree-sitter-grammars.sh`), `TreeSitter` (the tree-sitter C runtime, vendored by `macapp/Scripts/vendor-tree-sitter.sh`), `LibGit2` (libgit2, vendored by `macapp/Scripts/vendor-libgit2.sh`; only `WorkroomGit` imports it, ADR 0002), `TextEngine` (the text engine file tabs edit on: our own fork of CodeEditTextView, with syntax colour applied at draw time, ADR 0087; its `VENDOR.md` lists what we changed, and `make app-bench-text-engine` holds it to its performance budgets) and `TerminalModel` (`PaneState` and its rules, the `TargetPanes` layout, `TabRecords`, `TerminalLaunch`). Search there too when a type is missing from `Core/`; `make app-package-test` runs their tests.
- `macapp/WorkroomAppTests/` and `WorkroomAppUITests/` contain app tests.
- `vcs/` is the Rust workspace. `vcs/crates/workroomd` (its folder keeps the daemon's old name) is the `workroom` crate: the CLI's commands (`src/commands/`, one table that `--help`, shell completion and the docs' CLI pages all read), the daemon (terminal sessions and its Control, VCS, File, Forward, Layout and ProgramStatus services) and the terminal API. Beside it are its git read crates. Fixtures shared across languages live in `testdata/`.
- `docs/` contains supporting documentation.
- `site/docs/` is the user documentation, served at `workroom.computer/docs`. Its format contract is `site/README.md`; `make docs-check` checks it.

## Build, Test, and Development Commands

Run commands from the repository root; `make` lists available targets.

- `make app-build`: build Rust dependencies, generate the Xcode project, and build Debug.
- `make app-run`: rebuild and relaunch this checkout's Workroom Dev; stops its persisted session helpers.
- `make app-run-exedev-fresh`: build and launch the dev app as a user exe.dev has never seen, to try the exe.dev setup sheet without touching your own ssh; `rm -rf ~/.workroom-exedev-fresh` starts over.
- `make app-run-boxd-fresh`: the same for boxd: the dev app's boxd commands run with `~/.workroom-boxd-fresh` as their home, so you can try the boxd setup sheet (install, sign in, GitHub) without signing your own boxd out; `rm -rf ~/.workroom-boxd-fresh` starts over.
- `make app-test`: run app unit/integration tests; safe alongside other workrooms' runs. It ends with the run's pass/fail/skip counts and each failing test, read from its `.xcresult`; don't query the bundle by hand.
- `make app-package-test`: run the tests of the local Swift packages in `macapp/Packages/` with `swift test`; `make app-test` does not run them.
- `make app-uitest`: run XCUITest in a logged-in GUI session; it takes that session exclusively, so runs from several workrooms queue.
- `make app-uitest-vm`: the same build and `APP_UITEST_FLAGS`, run in throwaway Tart macOS guests instead of on this Mac's screen; two guests at a time across all workrooms, a third waits. `VM_SHARDS=2` splits one run's classes over both guests. Needs tart and the `wr-uitest-base` image (`docs/designs/parallel-workroom-testing.md`).
- `make app-test-scripts`: check packaging/helper shell scripts.
- `make app-scripts-lint`: run shellcheck over `macapp/Scripts/*.sh`.
- `make app-format`, `make app-lint`: format Swift and enforce strict linting. `make app-check` runs both, in that order.
- `make contract-test`: run the CLI's black-box contract suite (`vcs/crates/workroomd/tests/commands_contract.rs`) against this checkout's `workroom`, or against `WORKROOM_BIN=<binary>`; its Mac-only groups run only on a Mac. It checks `--json` envelopes, `kind` and exit codes, and config.json writes against `testdata/contracts`; `WORKROOM_CONTRACT_UPDATE=1` rewrites the goldens it owns.
- `make vcs-test`: run the Rust tests on CI's pinned toolchain with cargo-nextest, as CI does: the whole `vcs/` workspace, then `workroomd` with `terminal-state` (in its own target dir, `vcs/target/terminal-state`). Without cargo-nextest it says so and runs `cargo test`, slower. Narrow both with `VCS_TEST_FLAGS="-p workroom --test <name>"`. No `PATH` changes needed.
- `make vcs-lint`: run rustfmt, clippy and `cargo doc -D warnings` over the `vcs/` Rust workspace, with and without `terminal-state`, on CI's Rust 1.100.1. For Linux-only code from a Mac, use `make vcs-lint-linux`, and `make vcs-test-linux VCS_TEST_FLAGS=…` to run the tests there as you, not root (container prerequisites in `CONTRIBUTING.md`).
- `make notices`, `make notices-check`: regenerate, or check, the third-party notices the binary embeds and the app bundles, after a change to `Cargo.lock`, a Swift package or a vendored dependency (`docs/contributing/releasing.md`). Needs cargo-about 0.9.3 (`cargo install --locked --features cli cargo-about@0.9.3`; no mise needed).
- `make actions-lint`: lint `.github/workflows`, the composite actions and `dependabot.yml` with jactionlint, shellcheck included.
- `make pre-push`: before a push that changes something CI checks, run CI's cheap gates (scripts and the `scripts/ci` suites, docs and the docs-site rule, Rust on macOS and Linux, the third-party notices, Swift lint and packages) and get one summary. It says when the branch is behind `origin/master`; rebase onto it first, since CI tests the merge. A merge commit on the branch fails it: PRs land by rebase-merge. It also says when a newer libgit2 release is out than the one `macapp/Packages/LibGit2` vendors (`macapp/Scripts/vendor-libgit2.sh --latest`); that notice never fails the run. Skip it when CI's own path rules send every file the push changes to no job: `git diff --name-only origin/master..HEAD | python3 scripts/ci/changed_areas.py` prints only `=false` lines and none of the files is under `scripts/ci/`. That covers `AGENTS.md` files, `.agents/` skills, `docs/` and other Markdown outside `site/docs/`.

Use `macapp/project.yml` for project configuration; do not edit generated `.xcodeproj` files.

## Coding Style & Naming Conventions

Swift uses two-space indentation and a 100-column limit from `macapp/.swift-format`; name types in UpperCamelCase and members in lowerCamelCase. Follow adjacent Rust conventions and rustfmt. Keep changes focused and preserve established abstractions.

Edit source files with your agent's file-editing tool, not with shell rewrites such as Python heredocs or `sed -i`. Those edits show no reviewable diff, and agents tend to run them with the command sandbox off.

## Testing Guidelines

Rust tests sit beside their code (`#[cfg(test)] mod tests`) or under a crate's `tests/`. Swift uses XCTest/XCUITest with `*Tests.swift` files and `test…` methods. Run relevant tests and linters before submitting; cover changed behavior and regressions. Use temporary repositories for VCS tests. Declare app preference keys with `suite: .app` to preserve test isolation.

## Commit & Pull Request Guidelines

Update `site/docs/` in the same PR for changes to user-facing behaviour, controls, wording users rely on, CLI commands, configuration or script variables. Purely cosmetic changes (such as spacing or colour alone) are exempt. If the path-based docs check flags a cosmetic-only change or internal refactor, use `NO_DOCS=1` locally and the `no-docs` PR label.

Mark features absent from Stable as Nightly ([site format](site/README.md)). After changing a CLI command or flag, a terminal API method or event, a daemon request or an error kind, run `make docs-cli`.

Use concise, descriptive commits. History commonly uses `fix(macapp): …`, `refactor(macapp): …`, and `docs(…): …`; plain imperative subjects also occur. PRs should explain behavior changes, link issues (`Fixes #177`), report validation and skipped checks, and include screenshots for visible UI changes.

## Reviews & Reported Bugs

A finding from a review, a reviewer bot or an agent is not a bug until it is checked against how the app is actually used, or could plausibly be used. Before fixing or filing it, answer three questions:

- **What triggers it?** Name the real sequence: what the user does, what the environment does, and what timing it needs.
- **How likely is that?** It needs a realistic path in ordinary use, or a failure that does happen (an outage, a quit mid-operation, a corrupt config). A race that needs a click inside one actor hop, or input the code never produces, does not qualify.
- **What does it cost when it happens?** Lost or corrupted data, a paid resource left running, a broken or misleading UI, or nothing that persists.

Fix it only when it is likely enough to happen, or costly enough when it does. Otherwise reply on the thread with that reasoning and close it. File an issue only when a future change could make it reachable. Comment wording, test-timing hypotheticals and style suggestions never justify another review round.

## Code Review Rules

These apply when reviewing a pull request. Raise a finding only when it passes the three questions in Reviews & Reported Bugs above: name the trigger in ordinary use, how likely it is, and what it costs, in the finding itself.

- Ground a finding in what the programs and hosts Workroom serves actually send. For program status, `docs/program-status.md` records what Claude Code and Codex report: Claude Code sends one record with no id, and Codex never answers the probe.
- Treat the findings a PR body lists as reviewed and skipped as decided. Raise one again only when the diff changes the code it names.
- For a change that does something on a remote workroom's host, check it against every state in `docs/remote-host-states.md` it can meet, and against its plan's local-parity rows when it should behave as a local workroom does.
- For a change that deletes or moves a filesystem path it did not create in that same run (a sweep, a cleanup of leftovers, `os.RemoveAll`, `rm -rf`, `removeItem`, `trashItem`, `remove_dir_all` on a path it found), check that the code proves the path is its own before touching it. A name that matches a pattern is not proof: a user's file, another run's live work or an earlier build's output can have the same shape. Name the proof: a marker only this code writes, a lock that a live owner holds, a process that is gone. Name what each other kind of entry with that shape would lose. Check that symlinks and FIFOs are judged without being followed or opened in a blocking mode. A deletion with no such proof is a blocking finding. Its author should get a design review of the ownership rule before writing more fixes, because patching edge cases one round at a time doesn't converge (#637 took four rounds).

## Architecture & Configuration

Preserve the CLI `--json` contract; breaking changes require a `SCHEMA_VERSION` bump in `vcs/crates/workroomd/src/commands/envelope.rs`. Read `CONTRIBUTING.md`, [the architecture](docs/contributing/architecture.md) and [repository notes](docs/repository-notes.md) for architecture and operations. For app work, also follow [macapp/AGENTS.md](macapp/AGENTS.md). Never use personal workrooms as destructive test fixtures.

## Agent skills

### Pull requests

After every push to a PR branch, run the watcher in [PR watching](docs/agents/pr-watching.md) and report its verdict before calling the work done.

### Issue tracker

Issues live as GitHub issues in `joelmoss/workroom`, via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

Default five-role vocabulary (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`), used as-is. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context layout (root `CONTEXT.md` + `docs/adr/`, created lazily). See `docs/agents/domain.md`.

## Shared Agent Instructions

Maintain instructions in `AGENTS.md` files; do not add `CLAUDE.md` files — Claude Code reads `AGENTS.md` natively, and a `CLAUDE.md` would stop it doing so. These rules apply to every coding agent. Use relevant skills when available through your agent's supported mechanism; do not assume a particular tool or slash command exists.

Repository skills live in `.agents/skills/`; `.claude/skills` links to that directory. Edit skills only in the shared location.
