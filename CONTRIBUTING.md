# Contributing to Workroom

Issues and PRs are welcome at <https://github.com/joelmoss/workroom>. This document covers the
local development setup and the test/lint gates. The architecture is in
[`docs/contributing/architecture.md`](docs/contributing/architecture.md), the release process in
[`docs/contributing/releasing.md`](docs/contributing/releasing.md), and who owns each area in
[`docs/contributing/ownership.md`](docs/contributing/ownership.md). For what Workroom *is* and how to
use it, see the [user docs](https://workroom.computer/docs), written in [`site/docs/`](site/docs/).

Before opening a PR:

- Run the linters on everything you touched: `make app-lint` (Swift), `make vcs-lint` (Rust) and
  `make actions-lint` (GitHub workflows).
- Run the relevant tests: `make vcs-test` and `make contract-test` (Rust, the CLI included) and/or
  `make app-test`.
- Keep the `--json` contract stable — it's the boundary between the CLI and the app. Breaking changes
  bump `SCHEMA_VERSION` (`vcs/crates/workroomd/src/commands/envelope.rs`). See
  [the contract](site/docs/pages/reference/json-output.md).
- Workroom supports Git repos only, so contribute through Git.
- Report security vulnerabilities privately, as [`SECURITY.md`](SECURITY.md) describes. Do not file
  them as public issues or PRs.

See [`AGENTS.md`](AGENTS.md) and [`macapp/AGENTS.md`](macapp/AGENTS.md) for the conventions the
maintainer follows.

---

## Table of Contents

- [Prerequisites](#prerequisites)
- [Tech Stack](#tech-stack)
- [Architecture Overview](#architecture-overview)
- [Local Development](#local-development)
  - [Working on the macOS app](#working-on-the-macos-app)
  - [Working on the CLI](#working-on-the-cli)
  - [Available commands (`make`)](#available-commands-make)
- [Testing](#testing)
- [Deployment & Releases](#deployment--releases)
- [Troubleshooting a build](#troubleshooting-a-build)

---

## Prerequisites

**To develop the app** (the primary product):

- **Xcode 27.3**, the version CI, Nightly and Release build with.
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** (`brew install xcodegen`) — the `.xcodeproj`
  is generated from `macapp/project.yml`, not checked in.
- **Rust 1.100.1** through rustup (`rustup toolchain install 1.100.1`, then `rustup target add
  --toolchain 1.100.1` the darwin and `*-unknown-linux-musl` targets you build) — the app build compiles
  the embedded `workroom` from the `vcs/` workspace (`macapp/Scripts/build-daemon.sh`) on
  `mk/vcs.mk`'s `VCS_RUST`, the Rust its third-party notices describe; a Release or Nightly build
  refuses any other.
- **Zig 0.17.1** (installed through mise when it is available) — `xcodegen generate` builds the pinned
  Ghostty on its first run, which also needs Xcode's Metal toolchain (the build downloads it, about
  840 MB, if it is missing).

Those are the only toolchains: Rust and Swift (Xcode's). The Go CLI retired with #682.

**To change the CLI or the rest of the Rust workspace (`vcs/`):** Rust **1.100.1** with rustfmt and clippy for `make vcs-lint`
(`rustup toolchain install 1.100.1 --component rustfmt,clippy`), the version CI's lint jobs pin. Its
`terminal-state` half also needs Zig 0.17.1 (installed through mise when it is available) and builds a
pinned Ghostty on its first run. The workspace lint table in `vcs/Cargo.toml` is a floor of lints the
code already passes; never silence one with an `allow` without asking first.

Use `make vcs-lint-linux` before landing Linux-specific Rust changes from a Mac: native lint
does not compile `cfg(target_os = "linux")` code. It runs the same Makefile gate in a Linux
image with pinned Rust and checksum-verified Zig, using the host's architecture. The first run
downloads the image, crates and Ghostty; later runs reuse caches under
`${XDG_CACHE_HOME:-~/.cache}/workroom/linux-lint/<architecture>`, except Zig's own caches: they
live inside the container, because a macOS bind mount's file locks don't hold, so a Ghostty pin
change rebuilds them from cold. The checkout is mounted read-only,
and Linux Cargo output and credentials are separate from the Mac's. A working `container`, Docker
or Podman runtime is required; the compiler container gets 4 GB of memory. The command fails rather
than reporting a skipped check as a pass.
On Linux it runs the canonical gate natively, with its normal Rust/Zig prerequisites.

**To change a dependency** (`vcs/Cargo.lock`, a Swift package, a vendored library): **cargo-about
0.9.3** for `make notices` and `make notices-check`, which `make pre-push` runs too
(`cargo install --locked --features cli cargo-about@0.9.3`, or Homebrew's `cargo-about` when it is
that version; no mise needed). Run `make notices` after the change and commit the two notices files
it rewrites; CI's `rust` job fails while they are stale.

**To change a GitHub workflow:** **`arbitre` 3.2.0** (formerly jactionlint) for `make actions-lint`
(`mise use -g arbitre@3.2.0`, or the release archive from
[jdx/arbitre](https://github.com/jdx/arbitre/releases/tag/v3.2.0)), with `shellcheck` on `PATH` so `run:` blocks are
checked too. It runs every actionlint check plus security rules: pinned action SHAs, job-level
`permissions`, `timeout-minutes` on every job, no restored caches in publishing jobs. CI's
`workflows` job (`ci-actions.yml`) runs the same version, checked by the release archive's sha256: bump the version
and the hash there together. That job
installs `shellcheck` 0.12.0 the same way (`SHELLCHECK_VERSION` and `SHELLCHECK_SHA256`), because the
runner's own is older, and also lints `macapp/Scripts/*.sh` through `make app-scripts-lint`.

When a build or lint fails oddly, run `make tools-check`: it compares the tools on your `PATH` with
the versions pinned above and says what to install, however you installed them.

Runtime requirements for *using* Workroom are in the docs'
[Install page](site/docs/pages/get-started/install.md).

---

## Tech Stack

The macOS app is the product; the Rust `workroom` binary is the bundled engine and daemon (and an
optional standalone CLI).

| Component | Technology |
| --- | --- |
| **App language** | Swift 6 + SwiftUI (macOS 15 Sequoia+, Apple silicon only) |
| **Terminal engine** | [libghostty](https://ghostty.org) (stock upstream built from source, Metal-rendered) |
| **VCS reading core** | git via [libgit2](https://libgit2.org)'s C API (vendored in `macapp/Packages/LibGit2`); daemon-routed reads and writes via the `workroom` daemon |
| **Syntax highlighting** | [tree-sitter](https://github.com/tree-sitter/tree-sitter) C runtime (vendored in `macapp/Packages/TreeSitter`) + grammars (four vendored in `macapp/Packages/SyntaxHighlighting/Grammars`) |
| **App auto-update** | [Sparkle](https://sparkle-project.org) 2.10 (EdDSA-signed appcast) |
| **App crash reporting** | [Sentry](https://sentry.io) (optional, dSYM upload at release) |
| **App build tooling** | [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`project.yml` → `.xcodeproj`) |
| **VCS backend** | Git worktrees |
| **Config store** | JSON at `~/.config/workroom/config.json` |
| **CLI and daemon language** | Rust 1.100.1 (the `vcs/` workspace; one binary, `workroom`, ADR 0078) |
| **CLI commands** | One table in `vcs/crates/workroomd/src/commands/mod.rs`, which `--help`, shell completion (cobra's scripts and protocol) and the docs' CLI pages read |
| **CLI release tooling** | `macapp/Scripts/cli-archives.sh` (the Rust binary, under the archive names the retired Go CLI's GoReleaser used) |
| **CI/CD** | GitHub Actions (CI on push/PR, release on `v*` tags) |

---

## Architecture Overview

How the app and the `workroom` binary fit together, the repository layout, the create and delete
lifecycles, the VCS abstraction and the config file are in
[`docs/contributing/architecture.md`](docs/contributing/architecture.md).

---

## Local Development

Dev tasks run through the **repo-root `Makefile`**, namespaced `app-*` (macOS app) and `vcs-*` (the
Rust workspace, the CLI included), plus `contract-test` for the CLI's contract suite. Run `make` with
no target to list everything.

### Working on the macOS app

The app is built with [XcodeGen](https://github.com/yonaskolb/XcodeGen): the `.xcodeproj` is
generated from `macapp/project.yml` and **gitignored**, so you regenerate it rather than editing it.

A Debug build bundles the daemon built in the `app-debug` Cargo profile, which rebuilds in seconds
after an edit; Release and Nightly builds ship the `release` profile. Install
[sccache](https://github.com/mozilla/sccache) (`brew install sccache`) and a Debug build compiles
through it, so a new workroom reuses the third-party crates another checkout already built.

```bash
# Fastest loop: generate (if needed) → build (Debug) → relaunch the dev app
make app-run

# Build / test / lint / format
make app-build
make app-test           # WorkroomAppTests (unit, headless)
make app-package-test   # macapp/Packages tests (swift test, no app host)
make app-uitest         # WorkroomAppUITests (XCUITest — needs a real GUI login session)
make app-lint           # swift-format --strict
make app-format         # swift-format, rewrite in place
make app-generate       # force-regenerate the .xcodeproj from project.yml

# Open in Xcode instead
cd macapp && xcodegen generate && open WorkroomApp.xcodeproj   # then ⌘R
```

The Debug product is **"Workroom Dev"** — a distinct bundle id (`…workroom.dev`) and name, with an
amber icon — so it runs alongside the installed release "Workroom" without conflict. It keeps its
own config at `~/Library/Application Support/Workroom/<bundle id>/config.json` (the app sets
`$WORKROOM_CONFIG` for the CLI), so its remote workrooms never show in your installed app. It also
skips the global `⌘§` hotkey and Sparkle scheduled checks so it doesn't interfere with your real
install.

> **Adding/removing Swift files** requires regenerating the project (`make app-generate`), since the
> file list lives in the generated `.xcodeproj`.

The Xcode build runs `macapp/Scripts/build-daemon.sh` as a phase, which compiles the one Rust
`workroom` binary (the CLI and the daemon, ADR 0078) and embeds it in the app bundle, so a Rust
toolchain must be on `PATH` when building the app. See
[`macapp/README.md`](macapp/README.md) for setup and signing, the
[app instructions](macapp/AGENTS.md) for working rules and reference navigation, and
[VCS and sessions](docs/macapp/vcs-and-sessions.md) for their architecture.
The [runtime reference](docs/macapp/runtime.md) links the libghostty integration and pin procedure.

### Working on the CLI

The CLI is the `workroom` crate in `vcs/crates/workroomd` (the folder keeps the daemon's old name),
built and tested with the rest of the Rust workspace:

```bash
# Build the binary: vcs/target/debug/workroom, version `dev` (which disables `workroom update`)
cargo build --manifest-path vcs/Cargo.toml -p workroom

# Test the workspace on CI's toolchain, then the daemon with terminal-state
make vcs-test
make vcs-test VCS_TEST_FLAGS="-p workroom --lib commands::create"   # narrowed

# The CLI's black-box contract suite, against this checkout's binary
make contract-test

# Lint: rustfmt, clippy and rustdoc
make vcs-lint

# After changing a command or flag, regenerate the CLI reference pages
make docs-cli
```

**Where to make changes:**

- A new command or flag → its entry in `COMMANDS` (`vcs/crates/workroomd/src/commands/mod.rs`) and a
  module beside it; `--help`, shell completion and `site/docs/pages/cli/` all read the table.
- A new error class → a `Kind` in `commands/kind.rs`, with its code and exit code, which never change
  once shipped.
- A config field → `commands/config.rs`.
- A `--json` payload change → `commands/envelope.rs`, and the goldens in `testdata/contracts`
  (`WORKROOM_CONTRACT_UPDATE=1 make contract-test` rewrites the ones the suite owns).

### Available commands (`make`)

| Target | What it does |
| --- | --- |
| `make` | List all targets |
| `verify` | Between edits: format, lint and run the tests your changes affect, stopping at the first failure (`SINCE=HEAD` covers only what isn't committed) |
| `app-run` | Build (Debug) and relaunch the dev app |
| `app-run-exedev-fresh` | Build (Debug) and launch the dev app as a user exe.dev has never seen, to try the exe.dev setup (`rm -rf ~/.workroom-exedev-fresh` to start over) |
| `app-run-boxd-fresh` | Build (Debug) and launch the dev app as a user boxd has never seen, to try the boxd setup (install, sign in, GitHub) without signing your own boxd out (`rm -rf ~/.workroom-boxd-fresh` to start over) |
| `app-build` | Build the app (Debug) |
| `app-test` | Run `WorkroomAppTests` (unit) |
| `app-package-test` | Run each `macapp/Packages` package's tests with `swift test` (no app host) |
| `app-uitest` | Run `WorkroomAppUITests` (XCUITest; needs a GUI session) |
| `app-generate` | Regenerate the `.xcodeproj` from `project.yml` |
| `app-format` / `app-lint` | Format / lint Swift via swift-format |
| `app-test-remote` | Run the remote-host and container suites for real; fails on one that ran no test or skipped them all (`REMOTE_SUITES=`, `WR_LINUX_DAEMON=`) |
| `app-test-preflight` | Fast Makefile/workflow invariants and headless benchmark failure checks; run after changing test infrastructure |
| `app-test-scripts` | Run the preflight, then packaging and helper script tests |
| `app-test-packaging` | Run the two tests that build the packaged `workroom`, unless they have passed on the same sources, tools and settings (`PRE_PUSH_FULL=1` runs them anyway) |
| `app-scripts-lint` | shellcheck over `macapp/Scripts/*.sh` (needs `shellcheck` on `PATH`) |
| `app-release` | Build → sign → notarize → staple → DMG (full release) |
| `app-icon` | Regenerate the AppIcon PNGs |
| `app-clean` | Remove `DerivedData` + the `.xcodeproj` |
| `prune-caches` | Delete old UI-test results, and Cargo output not written for a week (two days for our own crates), in every checkout and the Linux lint cache (`PRUNE_FLAGS=--dry-run` only lists it). `app-test` and `app-uitest-vm` run it once a day |
| `contract-test` | Run the CLI's black-box contract suite against this checkout's `workroom`, or `WORKROOM_BIN=<binary>` |
| `vcs-test` | The Rust workspace's tests, then the daemon's with `terminal-state`, on CI's Rust 1.100.1, with cargo-nextest when it is installed |
| `docs-cli` / `docs-check` | Regenerate the CLI reference pages / check `site/docs/` |
| `docs-urls` | Add new docs pages and headings to `site/docs/urls.txt`, the list of every published URL |
| `site-preview` | Build `site/`, serve it at `http://127.0.0.1:4000` and rebuild on save |
| `vcs-format` | Format the Rust workspace via rustfmt |
| `vcs-lint` | rustfmt, clippy and `cargo doc -D warnings` over `vcs/`, with and without `terminal-state`, on CI's Rust 1.100.1 |
| `vcs-lint-linux` | The same pinned lint gate on Linux, including Linux-only code; uses the first working Docker, Podman or Apple `container` runtime on macOS (`WR_LINT_RUNTIME` names one) |

---

## Testing

Run `make verify` while you work. It formats and lints what you changed, then runs the package, Rust
and app tests that `make pre-push` would pick for it, and stops at the first failure. It prints one
line per step with its time, and the relevant output when a step fails. Whole logs go to `verify/` in
the worktree's git directory. It doesn't replace `make pre-push`, and lists what it left out.

Run `make pre-push` before pushing. It checks the commits since `origin/master` and includes
staged, unstaged and untracked files. It uses the [PR selectors](docs/contributing/releasing.md#continuous-integration)
for Rust tests, Swift packages and app tests. It always runs the CI script tests and the docs policy
check. The app tests open a test app that never takes focus, and wait for any UI-test run on this Mac.

CI doesn't run the macOS jobs on this repository's own PRs to `master`, so `make pre-push` is their
macOS check. When it passes on a checkout with nothing uncommitted that isn't behind `origin/master`,
it records the commit. Push, then run `make pre-push-status` to report it as the `local / macos`
status. Add the `full-ci` label to run the hosted macOS jobs on a PR as well. PRs from forks always
get the hosted jobs and need no status.

If the branch is behind `origin/master`, it stops before running anything: rebase, then run it again.

The lint, docs and script checks run together first, and each one's output is printed when it ends.
The test suites then run one at a time. The two packaging tests, which take minutes, are left out if
they have already passed on the same sources, tools and settings in any worktree of this repository.
They fail if a tool they build with is missing. They see only a few of your environment variables, so
to test with one of your own, such as `WR_GHOSTTY_SRC`, run the script itself with `sh`.

`make pre-push PRE_PUSH_FULL=1` runs all local gates, including Release packaging, whatever has passed
before. You also get the full run if the fetch fails. An empty diff or an unknown path selects every
gate, but still leaves out a packaging test that has passed.
For a daemon change the default checks Debug packaging. Changes to the packaging scripts themselves
run both Debug and Release checks.

Two tests run only by hand, since they use the real programs on your Mac. The comment above each has
its command:

- `the_real_programs_install_and_remove_the_plugin` (`vcs/crates/workroomd/tests/agent_hooks.rs`)
  after changing how `workroom agent-hooks` installs or removes anything.
- `testALiveFeatureBuildsOnApplesRuntime` (`DevContainerFeaturesTests`) after changing how
  devcontainer features are fetched or built.

**CLI and daemon** — `cargo test`: unit tests beside the code, integration tests under
`vcs/crates/workroomd/tests/`, and the black-box contract suite (`tests/commands_contract.rs`), which
checks each command's `--json` envelope, `kind`, exit code and config writes against
`testdata/contracts`. Its Mac-only groups run only on a Mac.

`make vcs-test` runs them with [cargo-nextest](https://nexte.st), which runs every test binary at
once and takes about a third of the time (`cargo install --locked cargo-nextest@0.9.154`; `make
tools-check` reports it). Without it, the target says so and runs `cargo test`.

```bash
make vcs-test                                                  # everything
make vcs-test VCS_TEST_FLAGS="-p workroom --test run_script"   # one test target
make contract-test                                             # the contract suite
```

**macOS app** — two suites:

- **`WorkroomAppTests/`** — host-based unit tests (`@testable import Workroom`) covering app logic:
  the AppStore, tab/split math, navigation history, notification routing, diff resolution, run
  commands, multi-window behavior, and the CLI bridge. Run with `make app-test` (headless).
- **`WorkroomAppUITests/`** — XCUITest workflows driven through the accessibility tree (sidebar,
  tabs, menus, diffs). Run with `make app-uitest`. These need a **real GUI login session** (not a
  headless runner), and the Metal-rendered terminal content isn't in the a11y tree, so they exercise
  the app shell rather than terminal output.

**Remote hosts and containers** — the suites that need a real host skip without one (the Rust ones
are `#[ignore]`d), so `make app-test`, `make app-package-test` and `make vcs-test` pass without
running them: the ssh fixture's Rust and app tests (`vcs/scripts/ssh-fixture/run.sh`; CI runs only
the Rust ones), the container classes on Docker and Apple's `container`, and HostDrivers' live test.
`make app-test-remote` runs them all for real. It builds the Linux
`workroom` for this Mac's architecture (static musl, `terminal-state`, with cargo-zigbuild and the
pinned Zig), or takes one as `WR_LINUX_DAEMON=<path>`, and ends with a table of each suite's
passed, skipped and failed counts. It fails when a suite ran no test or skipped every one, and when
Docker or `container` isn't running, naming which. Run it after a change to the daemon, its
bootstrap, the CLI or remote hosts; `make pre-push` leaves it out, since it needs both runtimes and
the GUI test host.

```bash
make app-test-remote                                  # every suite: Docker and `container` running
make app-test-remote REMOTE_SUITES=ssh                # only the ssh fixture's suites
make app-test-remote REMOTE_SUITES=rust,host-drivers  # the over_ssh runs and HostDrivers' live test
```

`REMOTE_SUITES` takes suites (`over-ssh`, `over-ssh-systemd`, `remote-host`, `ssh-host`,
`ssh-host-systemd`, `docker-containers`, `apple-containers`, `host-drivers`) and groups (`rust`,
`app`, `ssh`, `containers`, `all`); `macapp/Scripts/remote-tests.sh` says what each runs.

> On Xcode 26, the test summary can be hidden; read pass/fail from the `.xcresult` via
> `xcresulttool` if `make app-test` looks quiet.

---

## Deployment & Releases

Continuous integration, cutting a release, patch releases, release channels, the CI secrets,
release artifacts, the macOS app release pipeline and the Sparkle appcast are in
[`docs/contributing/releasing.md`](docs/contributing/releasing.md).

---

## Troubleshooting a build

**App build fails** — most app build failures trace to a stale generated project or a missing tool.
Run `make app-generate` (or `make app-clean` then `make app-build`), confirm `xcodegen` and Rust 1.100.1
are on `PATH`, and remember adding/removing Swift files requires regenerating the project.

See the docs' [Troubleshooting page](site/docs/pages/help/troubleshooting.md) for runtime issues.
