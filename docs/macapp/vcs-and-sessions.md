# App VCS and terminal-session architecture

Paths beginning `Core/`, `Packages/`, `Resources/` and `Scripts/` are relative to `macapp/`.
Read the [session/VCS working rules](../../AGENTS.md#sessions-routing-and-remote-hosts) when changing
or reviewing these layers.

## VCS core (libgit2 + the daemon)

Workroom is git-only. VCS data reaches the app two ways, behind
one Swift layer (the app is growing into a VCS-first IDE — issue #59 is the first brick):

- **Local reads → libgit2's C API, from Swift.** `GitProvider` implements `LocalVCSProviding` over
  `GitRepository`, which holds its libgit2 reads and returns Swift values. libgit2 is the release
  `macapp/Scripts/vendor-libgit2.sh` vendors into `macapp/Packages/LibGit2` (`VENDOR.md` there),
  built with no network transport. No Rust bridge or xcframework. (An all-Rust core with gix was
  tried and dropped: gix bought no real unification and libgit2 is the more complete git engine.)
- **Daemon-routed reads and writes → the daemon (`workroom serve`).** The `vcs/` Rust workspace
  holds the `workroom` binary's daemon (once named `workroomd`) (terminal sessions and its Control, VCS, File, Forward, Layout and ProgramStatus
  services) and its git read crates (`wr-vcs-git`,
  `wr-vcs-model`); see "Terminal sessions" below. The app talks to it through `DaemonVCSReader` /
  `DaemonClient`.

The local git engine is the `WorkroomGit` package (`macapp/Packages/WorkroomGit`): `GitProvider`,
the libgit2 readers below, `UnifiedDiff` and its line algorithms, `CLIVCSWriter` and
`RepositoryWriteGate`. Its tests run under `swift test` (`make app-package-test`), as do the
`LibGit2` package's checks of the vendored build.

Only `WorkroomGit` imports `libgit2` (ADR 0002). `LibGit2.swift` owns the single `git_libgit2_init`,
hands out raw `git_repository` handles and turns a failed call into a `LibGit2.Failure` carrying
libgit2's reason. `GitRepository.swift` holds `GitProvider`'s reads (history, HEAD and branches,
tags, status, blobs, single-file patches), and three reads have readers of their own:

- **Push state — `GitGraph.swift`.** "Which commits aren't on `origin` yet"
  (`HEAD --not refs/remotes/origin/*`) is a commit *range*: `git_revwalk_push` plus
  `git_revwalk_hide`. Push state is **origin-scoped** and any unreadable ref degrades the WHOLE page
  to "unknown" (no badge) rather than a partial answer.
- **Commit diffs — `GitCommitDiff.swift`.** Rename detection is `git_diff_find_similar` run over a
  live `git_diff`. Without it a committed rename read as delete + add while `git show` showed one
  rename row (git defaults to `diff.renames=true`), and a root commit's diff came back empty.
  Detection options are NULL, which is what makes libgit2 read the repo's own `diff.renames` /
  `diff.renamelimit` — naming a flag explicitly suppresses that config read, so a repo set to
  `diff.renames=false` or `=copies` would silently disagree with its own CLI. Typechanges are included
  (`GIT_DIFF_INCLUDE_TYPECHANGE`); without it libgit2 splits a file↔symlink change into delete + add
  on the SAME path, giving the file list two rows with one `id`. `GitProvider.changeset`/`.fileDiff`
  both read through it, so the History file list and the patch text can't disagree.
- **Working-tree ± line counts — `GitDiffStats.swift`**, via `git_diff_get_stats`, which counts in C
  and allocates nothing Swift-side, where summing hunk lines would cost one `String` per changed line
  of the whole worktree on **every** status refresh. The diff itself is irreducible — that's what
  `git diff --shortstat` costs too. **No** `+N −M` in the app is summed off hunk lines (`changeset`
  counts through `GitCommitDiff`), which also keeps a past bug out: that sum counted the EOFNL
  markers (`\ No newline at end of file`) as lines, so changing only a file's trailing newline
  reported two deletions where git reports `1 insertion(+), 1 deletion(-)`. libgit2 skips them, as
  `git diff --shortstat`/`--numstat` do. It runs
  `git_diff_find_similar` too, for the same reason `GitCommitDiff` does: the file list beside these
  counts already pairs renames (status' `GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX` and
  `_INDEX_TO_WORKDIR`), so without it
  a staged rename rendered as one "renamed" row badged `+N −N` while `git diff HEAD --shortstat`
  reported `0 insertions(+), 0 deletions(-)`.

**Read surface & routing.** `WorkroomVCS` defines the context-bound `VCSProviding` and
`VCSWriting` protocols and the validated `RepositoryLocation` / `RepositoryContext` they bind to;
only `RepositoryRouter` (`Core/VersionControl/RepositoryRouter.swift`) builds a context, through an
SPI initializer. `RepositoryRouter` captures the shared ownership for a validated host/path identity;
native engines implement `LocalVCSProviding` behind its local adapter, and `GitProvider` is the git
one. `WorkingStatusResolver` and `BranchResolver` read through this layer — no CLI text
parsing. Reads never take a repository lock and are not gated. The exceptions run `git` themselves
and live in one place, `GitRepositoryProbe`: a checkout's origin and remotes, whether origin has a
branch, and the branch and commit a local CI probe keys off. `gh` runs in `GitHubStatusResolver`.
The app-wide `VCSStatusService` holds every workroom's status and runs the sweep; each window keeps
only the probes that follow its selection.

**Writes are serialized per project.** git worktrees of one project share the backing `.git`, so a
commit in one workroom and a fetch or pull in another contend for the same `index.lock` /
`packed-refs.lock`. `RepositoryWriteGate` (in `WorkroomGit`) is a per-project
serializer that every commit, fetch, push and pull goes through (`CLIVCSWriter.gated`); callers pass
the raw, untimed call as the operation and wrap the gate in `withTimeout`, never the reverse (see the
type's doc comment). Swift coverage: `RepositoryWriteGateTests`.

## Subprocess waits and cancellation

Blocking pipe reads and `waitUntilExit()` can starve Swift's cooperative thread pool even in
a detached task. For bounded status probes, follow `WorkroomSystem`'s `StatusCommandRunner`:
drain stdout and stderr concurrently while the child runs, observe termination and bound the
wait. If the parent waits for exit before reading, the child can block forever on a full pipe.

When moving blocking work to a GCD queue, pass cancellation explicitly. `Task.isCancelled`
inside that closure cannot see the calling task. Signal the read from a cancellation handler,
check between files and discard late results. For a subprocess, cancelling the waiter alone
doesn't stop the child.

When diagnosing leftover processes on macOS, put all BSD `pgrep`/`pkill` options before the
pattern. Preview matches with `pgrep` and verify ownership separately. For the dev app use
`Scripts/stop-dev-app.sh` with the checkout's identity, never a process-name match.

## Terminal sessions

The daemon owns the pty, so the shell survives when its pane detaches or the app quits.
The app uses one binary (`vcs/crates/workroomd`, Rust) for both roles:
  `workroom serve | attach`, multiplexing services over one stream with a versioned envelope
  (`service:u8 | stream:u32 | length:u32 | payload`). It keeps a **shadow terminal** (libghostty-vt,
  behind the `terminal-state` cargo feature) so a reattaching pane is repainted from emulator state
  rather than a byte replay, with the images on its active screen following in the background (ADR
  0062). A newer app does not kill a running daemon: it asks it to replace its
  own program with the bundled binary in place, keeping its pid and every session
  (`DaemonHandOff.start()`, protocol 6, `workroom hand-off`, #230), in every build; see
  the module comment in `vcs/crates/workroomd/src/daemon/handoff.rs` for the mechanics, and ADR 0009 for
  why.

**A restored remote pane can show its last screen instead of a fresh shell (#232).** When a host's
supervisor opts in (`workroom serve --screens <dir>`), the daemon keeps each session's last screen on
disk and, after a reboot kills the shells, answers a reattach for a session it no longer holds with
that screen plus a bottom-row notice rather than the usual fresh shell. The app needs no code for
this: the notice arrives as ordinary VT bytes over the same reattach path `terminal-state` already
repaints from. See the module comment in `vcs/crates/workroomd/src/terminal/screens.rs` for the
write/prune/restore mechanics, and ADR 0031 for why. The supervisor boxd and exe.dev hosts run
(`Resources/host-setup/systemd.sh`) passes `--screens`, as does the ssh fixture's.

**Routing.** `PersistentSessionService.attach` checks the remote registration first. The host
driver builds the command, and a failure produces a notice rather than a local shell. A local
pane needs the bundled `workroom` and the daemon socket. `PersistentSessionPaths.daemonSocket`
checks both `workroomd` and `agent.sock` on each lookup because a running daemon can still hold
the old socket and its lock (#526). The legacy Swift session helper is no longer supported
([ADR 0006](../adr/0006-workroomwire-frozen-shim-until-2027.md)).

A restored pane uses `attach --no-create`. The daemon decides whether the session still exists
during attachment. The app's earlier lookup only prepares the notice or resume record. In
`vcs/crates/workroomd/src/cli/attach.rs`, a refusal can start a replacement shell for a local app
pane, never a replacement run command or a shell on the Mac for a remote pane.

**Building it.** `macapp/Scripts/build-daemon.sh` is a build phase. It builds the one `workroom`
binary (ADR 0078: the CLI, and the daemon as `workroom serve`) into `Contents/Resources/workroom`, the
Go CLI's path until #681, and removes the daemon's former `Contents/MacOS/workroomd` from a bundle
an earlier build made. It iterates `ARCHS` and `lipo`s the slices, though the app itself is arm64 only (ADR 0061). The
built binary is staged beside `$DEST` and **renamed into place, never written over it** — a running
daemon executes that file, and macOS SIGKILLs a process whose signed binary changes under it ("Code
Signature Invalid"); writing in place used to kill every Dev session, and any hand-off (#230), on
each rebuild. `build-daemon_test.sh` guards both that loop — the same regression once shipped an
arm64-only CLI inside 23 universal betas; with no two-arch build left, its unknown and blank
`ARCHS` cases fail a single-token match, though the two-slice `lipo` join is no longer tested —
and the rename (a hard link stands in for the
running binary, and a rebuild must leave it unwritten). In a Debug build the `WorkroomDaemon` target
compiles the same binaries beside the app's Swift (`--ahead`), so the phase, which Xcode only starts
after the Swift, finds cargo done. Only the phase writes to the bundle. `terminal-state` is **not optional for
the app**: without it a reattaching pane repaints blank, which only shows up after a
quit-and-relaunch. `workroom protocol` reports `terminal-state yes|no`, and the build test asserts it
against the shipped binary.

**Linux daemons (issue #227).** Every app build except the PR unit-test host puts a static musl `workroom` per
Linux arch in `Contents/Resources/workroom-linux-{aarch64,x86_64}`, for pushing to remote hosts,
where it is installed as `<daemon dir>/workroomd` (ADR 0057; the file keeps the old name for
compatibility) with a `workroom` link beside it that
the daemon puts on its panes' `PATH`.
Both arches ship always, whatever `ARCHS` says, because a remote box's arch has nothing to do with
the Mac's. They are not codesigned; the app's signature seals them as resources. Debug builds them
too. On PRs the `build-daemon` job tests the complete Debug bundle separately when the daemon
or its build scripts change. Building the Linux binaries needs `cargo install
cargo-zigbuild --locked` and `rustup target add aarch64-unknown-linux-musl
x86_64-unknown-linux-musl`, which the CI and release workflows install. `release.sh` asserts both ELFs are
present and static, and the `daemon-linux` CI job runs `protocol` on each under Linux.
`DaemonBootstrap.connect` (#231) pushes the matching one to a remote host on first connect, beside
the daemon's socket, and hands the running daemon off to it; the far side is
`Resources/daemon-bootstrap/{probe,install,resources}.sh`, run through `HostDriver.exec` (plus
`start.sh` for an SSH host with no listener). The same
connect pushes Ghostty's terminfo and shell integration beside the daemon (#239), so a remote pane
runs as `xterm-ghostty` with the integration. See the "As built
(#231)" section of the design doc, and `vcs/scripts/ssh-fixture/run.sh` for running its tests.
`DaemonBootstrap` lives in `Packages/HostDrivers` and takes what the app bundles (the daemons, the
Ghostty set and the scripts) from its caller; the app's own entry points, which pass the bundle,
are `Core/Terminal/Session/DaemonBootstrap+Bundle.swift`. Its stub-driver tests run under
`swift test`; the real-script tests (`DaemonBootstrapScriptTests`) stay hosted, since they push the
bundled Ghostty set.

The Zig toolchain and the pinned Ghostty engine come from `vcs/scripts/build-ghostty-vt.sh`
(cached per `(engine sha, Zig version, target)` outside the repo). The same script builds the
GhosttyKit the app links, so a remote pane's shadow and the local engine use the same revision.
Only the app applies the initial size and image patches (ADRs 0061 and 0094).
