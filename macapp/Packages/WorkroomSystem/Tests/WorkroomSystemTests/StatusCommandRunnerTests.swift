import XCTest

@testable import WorkroomSystem

/// Direct tests of the real `StatusCommandRunner` against real shell tools (no git repo): the
/// concurrent drain, the byte cap, the timeout→terminate path, and the launch-failure path — the
/// deadlock-/crash-free guarantees the whole status layer rests on.
final class StatusCommandRunnerTests: XCTestCase {
  private let runner = StatusCommandRunner(maxBytes: 64 * 1024)
  private let tmp = NSTemporaryDirectory()

  func testCapturesStdoutStderrAndExitCode() async {
    let r = await runner.run(
      "sh", ["-c", "printf out; printf err 1>&2; exit 3"], in: tmp, timeout: 5)
    XCTAssertEqual(r.stdout, "out")
    XCTAssertEqual(r.stderr, "err")
    XCTAssertEqual(r.exitCode, 3)
    XCTAssertFalse(r.timedOut)
    XCTAssertFalse(r.ok)
    // A child that CHOSE its exit status is not signalled, so 3 really is an exit code here. This is
    // the baseline the flag distinguishes from a 9/15 that only looks like one.
    XCTAssertFalse(r.signaled)
  }

  func testLargeOutputCappedWithoutDeadlock() async {
    // ~1MB of output, far over the 64KB cap. The drain must keep reading past the cap (so the
    // child never blocks on a full pipe buffer) while retaining only `maxBytes`. Must finish fast.
    let r = await runner.run("sh", ["-c", "yes aaaa | head -n 200000"], in: tmp, timeout: 10)
    XCTAssertEqual(r.exitCode, 0)
    XCTAssertFalse(r.timedOut)
    XCTAssertFalse(r.stdout.isEmpty)
    XCTAssertLessThanOrEqual(r.stdout.utf8.count, 64 * 1024)
  }

  func testTimeoutTerminatesAndFlags() async {
    let r = await runner.run("sh", ["-c", "sleep 10"], in: tmp, timeout: 0.3)
    XCTAssertTrue(r.timedOut)
    XCTAssertFalse(r.ok)
    // ORDERING LOCK: the timeout path SIGTERMs the child, so a timed-out result carries `signaled`
    // too and `exitCode` is the signal number, not an exit status. Every classifier must therefore
    // test `timedOut` BEFORE `signaled` — see `GitHubStatusResolver.classifyGitHubCLI`.
    XCTAssertTrue(r.signaled, "our timeout kills the child, so a timeout is also a signal")
    XCTAssertEqual(r.exitCode, 15)  // SIGTERM, not something `sleep` chose
  }

  func testSigtermIgnoringChildIsSigkilledAndStillReturns() async {
    // A child that traps SIGTERM must NOT hang the continuation forever: the hard-kill fallback
    // SIGKILLs it ~2s after the timeout, terminationHandler fires, and the bounded drain resumes.
    // Assert the call returns (flagged timed-out) well within the SIGKILL grace rather than hanging.
    let start = Date()
    let r = await runner.run("sh", ["-c", "trap '' TERM; sleep 30"], in: tmp, timeout: 0.3)
    XCTAssertTrue(r.timedOut)
    XCTAssertFalse(r.ok)
    XCTAssertLessThan(Date().timeIntervalSince(start), 8)  // not the 30s sleep
  }

  func testCancellingAProbeDoesNotBlockTheCancellingThread() async throws {
    // `withTaskCancellationHandler`'s `onCancel` runs synchronously on whichever thread calls
    // `cancel()`, and the hottest canceller is the MAIN thread — every selection change supersedes the
    // in-flight status probe. The kill walks the child's process tree with a blocking `pgrep -P` per
    // node, so inline it stalled that thread for the whole walk (and a blocking wait spins a nested run
    // loop, reordering queued main-queue work against SwiftUI's update — how this surfaced).
    //
    // Proved by order, not by elapsed time: the kill waits on a gate this test opens only once
    // `cancel()` has returned. A kill run inside `cancel()` waits out the gate's 30 s fail-safe
    // instead, and says so. Timing either the cancel or the kill fails on a busy CI runner, where
    // the real tree walk's `pgrep` spawns took over 10 s (#644).
    let gate = KillGate()
    var runner = self.runner
    runner.killTree = { pid in
      gate.hold()
      ProcessTree.killTree(pid)
    }
    let tmp = self.tmp
    let ready = URL(fileURLWithPath: tmp).appendingPathComponent("cancel-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: ready) }
    // A 60 s timeout, past the gate's fail-safe, so only the kill can end this child.
    let task = Task { [runner] in
      await runner.run(
        "sh", ["-c", "touch \"$0\"; exec sleep 60", ready.path], in: tmp, timeout: 60)
    }
    // Cancel only once the child runs, or there is nothing to kill. Setup, so a generous budget.
    let deadline = Date().addingTimeInterval(30)
    while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: ready.path), "the probe's child didn't start in 30 s")

    task.cancel()
    gate.open()

    let r = await task.value
    XCTAssertTrue(
      gate.wasOpenedForTheKill,
      "cancelling a probe ran the kill on the cancelling thread: the kill waited on a gate that "
        + "opens only after cancel() returns")
    XCTAssertFalse(r.ok, "a cancelled probe's result is abandoned, not a success")
    // The result shape a cancelled probe actually has — and the one `classifyGitHubCLI` used to read
    // as a logout. Killed by SIGKILL, so `exitCode` is the SIGNAL NUMBER (9), `timedOut` is false
    // (the 60s deadline never fired), and stdout is empty or half-written. Nothing here is evidence
    // about gh's auth state, which is why the flag exists.
    XCTAssertTrue(r.signaled, "a cancelled probe's child was killed by a signal")
    XCTAssertFalse(r.timedOut, "cancellation is not a timeout")
    XCTAssertEqual(r.exitCode, 9)  // SIGKILL, not a CLI exit status
  }

  /// A missing cwd must classify as `launchFailed`, NOT `commandNotFound` — the two are different
  /// facts (nothing ran at all vs. `env` ran and searched PATH), and every consumer that reads 127
  /// as "tool not installed" would otherwise misdiagnose a deleted workroom as a missing git/gh.
  func testLaunchFailureInMissingDirIsLaunchFailedNotCommandNotFound() async {
    let r = await runner.run(
      "git", ["status"], in: "/no/such/dir-\(UUID().uuidString)", timeout: 5)
    XCTAssertEqual(r.exitCode, CommandResult.launchFailed)
    XCTAssertNotEqual(
      r.exitCode, CommandResult.commandNotFound,
      "a vanished directory is not the same fact as env searching PATH and failing")
    XCTAssertFalse(r.stderr.isEmpty, "the underlying launch error must be preserved for diagnosis")
    // Nothing was ever spawned, so nothing was signalled — this must stay a clean, fixed sentinel.
    XCTAssertFalse(r.signaled)
  }

  // MARK: repository discovery

  /// git must never discover an ANCESTOR repository from the folder it runs in. A workroom whose
  /// `.git` is empty (or missing) inside a parent repository otherwise resolves to that parent, and a
  /// commit, push or fetch aimed at the workroom acts on the wrong repository.
  func testGitNeverDiscoversARepositoryAboveTheWorkingDirectory() async throws {
    let parent = URL(fileURLWithPath: tmp).appendingPathComponent("ceiling-\(UUID().uuidString)")
    let child = parent.appendingPathComponent("workroom")
    try FileManager.default.createDirectory(
      at: child.appendingPathComponent(".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    let initialized = await runner.run("git", ["init", "-q"], in: parent.path, timeout: 10)
    XCTAssertTrue(initialized.ok, initialized.stderr)

    let r = await runner.run("git", ["rev-parse", "--show-toplevel"], in: child.path, timeout: 10)
    XCTAssertFalse(r.ok, "git escaped to an ancestor repository: \(r.stdout)")
    XCTAssertEqual(r.exitCode, CommandResult.gitFatal)
    // The REASON, not just a failure: a missing git (127) or any other fatal must not pass for the
    // ceiling having stopped the walk.
    XCTAssertTrue(r.stderr.contains("not a git repository"), r.stderr)
  }

  /// A symlinked working directory: git runs in the symlink's TARGET (`getcwd` is the real path), so
  /// the ceiling must be the target's parent. The symlink's own parent is not an ancestor of the real
  /// directory, and a ceiling there would let git walk up to the repository above the target.
  func testASymlinkedWorkingDirectoryGetsTheResolvedParentAsItsCeiling() async throws {
    let scratch = URL(fileURLWithPath: tmp).appendingPathComponent("ceiling-\(UUID().uuidString)")
    let base = scratch.appendingPathComponent("base")
    let real = base.appendingPathComponent("real/wr")
    let outside = scratch.appendingPathComponent("outside")
    let link = outside.appendingPathComponent("link")
    let fm = FileManager.default
    try fm.createDirectory(
      at: real.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: link, withDestinationURL: real)
    defer { try? fm.removeItem(at: scratch) }
    let initialized = await runner.run("git", ["init", "-q"], in: base.path, timeout: 10)
    XCTAssertTrue(initialized.ok, initialized.stderr)

    let ceiling = try XCTUnwrap(StatusCommandRunner.discoveryCeiling(for: link.path))
    XCTAssertEqual(
      URL(fileURLWithPath: ceiling).resolvingSymlinksInPath().path,
      real.deletingLastPathComponent().resolvingSymlinksInPath().path)
    let r = await runner.run("git", ["rev-parse", "--show-toplevel"], in: link.path, timeout: 10)
    XCTAssertFalse(r.ok, "git escaped to an ancestor repository: \(r.stdout)")
    XCTAssertTrue(r.stderr.contains("not a git repository"), r.stderr)
  }

  /// The ceiling is the working directory's PARENT, so git still finds a repository AT the working
  /// directory — the case every caller relies on.
  func testGitStillFindsTheRepositoryAtTheWorkingDirectory() async throws {
    let repo = URL(fileURLWithPath: tmp).appendingPathComponent("ceiling-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: repo) }
    let initialized = await runner.run("git", ["init", "-q"], in: repo.path, timeout: 10)
    XCTAssertTrue(initialized.ok, initialized.stderr)
    let r = await runner.run("git", ["rev-parse", "--show-toplevel"], in: repo.path, timeout: 10)
    XCTAssertTrue(r.ok, r.stderr)
    let toplevel = URL(fileURLWithPath: r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    XCTAssertEqual(toplevel.resolvingSymlinksInPath().path, repo.resolvingSymlinksInPath().path)
  }

  /// A workroom is a LINKED worktree: its `.git` is a file whose `gitdir:` points into the project's
  /// `.git/worktrees/<name>`, ABOVE the ceiling. The ceiling bounds only the upward discovery walk, so
  /// reads and a commit there must still work.
  func testALinkedWorktreeStillWorksUnderTheCeiling() async throws {
    let project = URL(fileURLWithPath: tmp).appendingPathComponent("ceiling-\(UUID().uuidString)")
    let workroom = project.appendingPathComponent(".workrooms/wr")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: project) }
    let identity = ["-c", "user.name=t", "-c", "user.email=t@example.com"]
    // Each call is timed and its whole outcome goes in the assertion: on CI's busy runners these
    // setup calls once came back failed with empty stderr and nothing else to go on (#644).
    func git(_ args: [String], in directory: URL, timeout: TimeInterval) async -> (
      CommandResult, String
    ) {
      let start = Date()
      let r = await runner.run("git", args, in: directory.path, timeout: timeout)
      let took = String(format: "%.1f", Date().timeIntervalSince(start))
      return (
        r,
        "\(args): exit \(r.exitCode), timedOut \(r.timedOut), signaled \(r.signaled), "
          + "\(took)s of \(Int(timeout))s, stderr: \(r.stderr)"
      )
    }
    // In CI the first git commands stalled for up to 84 s while other packages built.
    // Give setup a shared budget. The worktree probes below keep their own shorter limits.
    let deadline = ContinuousClock.now + .seconds(120)
    for args in [
      ["init", "-q"], identity + ["commit", "-q", "--allow-empty", "-m", "root"],
      ["worktree", "add", "-q", workroom.path],
    ] {
      let remaining = (deadline - ContinuousClock.now) / .seconds(1)
      guard remaining > 0 else { return XCTFail("Git setup exceeded 120 s before \(args)") }
      let (r, said) = await git(args, in: project, timeout: remaining)
      guard r.ok else { return XCTFail(said) }
    }

    let (top, topSaid) = await git(["rev-parse", "--show-toplevel"], in: workroom, timeout: 10)
    XCTAssertTrue(top.ok, topSaid)
    let toplevel = URL(fileURLWithPath: top.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
    XCTAssertEqual(
      toplevel.resolvingSymlinksInPath().path, workroom.resolvingSymlinksInPath().path)
    let (status, statusSaid) = await git(["status", "--porcelain"], in: workroom, timeout: 10)
    XCTAssertTrue(status.ok, statusSaid)
    let (commit, commitSaid) = await git(
      identity + ["commit", "-q", "--allow-empty", "-m", "in workroom"], in: workroom, timeout: 10)
    XCTAssertTrue(commit.ok, commitSaid)
  }

  /// boxd takes an inherited `BOXD_TOKEN` over its saved sign-in, and then writes no ssh stanza for
  /// a machine it makes, so no child inherits one.
  func testAnInheritedBoxdTokenNeverReachesAChild() {
    for network in [false, true] {
      let env = StatusCommandRunner.childEnvironment(
        network: network, in: "/a/b", inherited: ["BOXD_TOKEN": "tok", "HOME": "/h"])
      XCTAssertNil(env["BOXD_TOKEN"], "network: \(network)")
      XCTAssertEqual(env["HOME"], "/h")
    }
  }

  func testCeilingIsTheWorkingDirectorysParent() {
    let env = StatusCommandRunner.childEnvironment(network: false, in: "/a/b")
    XCTAssertEqual(env["GIT_CEILING_DIRECTORIES"], "/a")
    XCTAssertEqual(
      StatusCommandRunner.childEnvironment(network: true, in: "/a/b/")["GIT_CEILING_DIRECTORIES"],
      "/a")
    XCTAssertEqual(
      StatusCommandRunner.childEnvironment(network: false, in: "/a")["GIT_CEILING_DIRECTORIES"], "/"
    )
    // `/` has no parent: no ceiling is set, and an inherited one is left alone.
    let root = StatusCommandRunner.childEnvironment(
      network: false, in: "/", inherited: ["GIT_CEILING_DIRECTORIES": "/x"])
    XCTAssertEqual(root["GIT_CEILING_DIRECTORIES"], "/x")
    // Anywhere else ours replaces an inherited one.
    let replaced = StatusCommandRunner.childEnvironment(
      network: false, in: "/a/b", inherited: ["GIT_CEILING_DIRECTORIES": "/x"])
    XCTAssertEqual(replaced["GIT_CEILING_DIRECTORIES"], "/a")
  }

  /// git splits `GIT_CEILING_DIRECTORIES` on `:`, so a parent containing one becomes two entries
  /// that are neither an ancestor, and the ceiling silently stops nothing. No ceiling is set then;
  /// `isGitRepo`'s strict check is what keeps git from running in such a folder.
  func testAParentContainingAColonGetsNoCeiling() {
    XCTAssertNil(StatusCommandRunner.discoveryCeiling(for: "/a:b/c"))
    XCTAssertNil(
      StatusCommandRunner.childEnvironment(network: false, in: "/a:b/c", inherited: [:])[
        "GIT_CEILING_DIRECTORIES"])
    // A colon in the working directory's own name is fine: only the parent goes in the variable.
    XCTAssertEqual(StatusCommandRunner.discoveryCeiling(for: "/a/b:c"), "/a")
  }

  // MARK: stdin

  /// A child must never inherit the app's stdin. Unpinned it does, and under `make app-run` that is a
  /// real terminal — so a prompting `git`/`ssh` could block on a tty the Finder-launched build won't
  /// have. Pinned to /dev/null, any read is an immediate EOF. `read` returns non-zero at EOF, so the
  /// assertion is that this returns AT ALL rather than hitting the timeout.
  func testStdinIsNullDeviceSoAPromptingChildGetsEOF() async {
    let r = await runner.run(
      "sh", ["-c", "read x; printf 'got=[%s]' \"$x\""], in: tmp, timeout: 5)
    XCTAssertFalse(r.timedOut, "a child reading stdin must hit EOF, not block until the timeout")
    XCTAssertEqual(r.stdout, "got=[]")
  }

  /// A caller's variables reach the child, over what the runner sets itself, and the runner's PATH
  /// stays when the caller sets none.
  func testACallersEnvironmentReachesTheChildOverTheRunnersOwn() async {
    let r = await runner.run(
      "sh", ["-c", "printf '%s|%s|%s' \"$WR_TEST_VAR\" \"$LC_ALL\" \"$PATH\""], in: tmp,
      timeout: 5, environment: ["WR_TEST_VAR": "set", "LC_ALL": "en_GB.UTF-8"])
    XCTAssertEqual(r.stdout, "set|en_GB.UTF-8|\(ShellEnvironment.path())")
  }

  // MARK: network environment (pure)

  func testNetworkEnvironmentForwardsAuthVarsFromTheProbe() {
    let env = StatusCommandRunner.networkEnvironment(
      base: ["PATH": "/usr/bin"],
      probed: [
        "SSH_AUTH_SOCK": "/tmp/agent.sock", "SSH_AGENT_PID": "42",
        "GIT_CONFIG_GLOBAL": "/home/me/.gitconfig", "XDG_CONFIG_HOME": "/home/me/.config",
        "IRRELEVANT": "nope",
      ])
    XCTAssertEqual(env["SSH_AUTH_SOCK"], "/tmp/agent.sock")
    XCTAssertEqual(env["SSH_AGENT_PID"], "42")
    XCTAssertEqual(env["GIT_CONFIG_GLOBAL"], "/home/me/.gitconfig")
    XCTAssertEqual(env["XDG_CONFIG_HOME"], "/home/me/.config")
    XCTAssertNil(env["IRRELEVANT"], "only the allowlist is forwarded, not the whole probed env")
  }

  func testNetworkEnvironmentPinsBatchModeAndAskpassRequire() {
    let env = StatusCommandRunner.networkEnvironment(base: [:], probed: [:])
    XCTAssertEqual(env["GIT_SSH_COMMAND"], "ssh -o BatchMode=yes")
    XCTAssertEqual(env["SSH_ASKPASS_REQUIRE"], "never")
  }

  /// A user's own `GIT_SSH_COMMAND` commonly carries `-i <key>` or a proxy command. It must survive.
  func testNetworkEnvironmentAppendsToAUserGitSshCommand() {
    let env = StatusCommandRunner.networkEnvironment(
      base: [:], probed: ["GIT_SSH_COMMAND": "ssh -i /home/me/.ssh/work"])
    XCTAssertEqual(env["GIT_SSH_COMMAND"], "ssh -i /home/me/.ssh/work -o BatchMode=yes")
  }

  /// If the app was launched from a shell that already had the variable, that value is at least as
  /// current as the probe's — the inherited one wins.
  func testNetworkEnvironmentPrefersInheritedOverProbed() {
    let env = StatusCommandRunner.networkEnvironment(
      base: ["SSH_AUTH_SOCK": "/inherited.sock"], probed: ["SSH_AUTH_SOCK": "/probed.sock"])
    XCTAssertEqual(env["SSH_AUTH_SOCK"], "/inherited.sock")
  }

  func testNetworkEnvironmentClearsAskpassAndDisplay() {
    let env = StatusCommandRunner.networkEnvironment(
      base: ["SSH_ASKPASS": "/usr/bin/gui-prompt", "DISPLAY": ":0"], probed: [:])
    XCTAssertNil(env["SSH_ASKPASS"], "ssh must not find a graphical prompt helper")
    XCTAssertNil(env["DISPLAY"])
  }

  func testNetworkEnvironmentIgnoresEmptyProbedValues() {
    let env = StatusCommandRunner.networkEnvironment(base: [:], probed: ["SSH_AUTH_SOCK": ""])
    XCTAssertNil(env["SSH_AUTH_SOCK"], "an empty value is worse than absent — it looks configured")
  }

  // MARK: network environment (reaches the child)

  func testRunNetworkSetsBatchModeInTheChild() async {
    let r = await runner.runNetwork(
      "sh", ["-c", "printf '%s|%s' \"$GIT_SSH_COMMAND\" \"$SSH_ASKPASS_REQUIRE\""],
      in: tmp, timeout: 5)
    XCTAssertTrue(r.ok)
    XCTAssertTrue(r.stdout.hasSuffix("|never"), "got \(r.stdout)")
    XCTAssertTrue(r.stdout.contains("-o BatchMode=yes"), "got \(r.stdout)")
  }

  /// The hardening is scoped to network ops: a plain status read keeps the environment it always had,
  /// so the automatic sweep's behaviour is unchanged by this feature.
  ///
  /// Asserted differentially rather than against a literal empty string — `run` inherits the process
  /// environment, so a machine that legitimately exports `GIT_SSH_COMMAND` would fail an absolute
  /// assertion. The invariant that actually matters is that only `runNetwork` adds the BatchMode flag.
  func testOnlyRunNetworkAddsBatchMode() async {
    let script = "printf '%s' \"$GIT_SSH_COMMAND\""
    let plain = await runner.run("sh", ["-c", script], in: tmp, timeout: 5)
    let network = await runner.runNetwork("sh", ["-c", script], in: tmp, timeout: 5)
    XCTAssertTrue(plain.ok)
    XCTAssertTrue(network.ok)
    XCTAssertFalse(
      plain.stdout.contains("-o BatchMode=yes"), "plain run must not be hardened: \(plain.stdout)")
    let expectedBase = plain.stdout.isEmpty ? "ssh" : plain.stdout
    XCTAssertEqual(network.stdout, "\(expectedBase) -o BatchMode=yes")
  }
}

/// Holds a kill until the test opens it, and records whether the test's `open()` released it or
/// the fail-safe ran out. Only the kill blocks on it; the async test body just opens it.
private final class KillGate: @unchecked Sendable {
  private let semaphore = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var opened = false

  func hold() {
    let released = semaphore.wait(timeout: .now() + 30) == .success
    lock.withLock { opened = released }
  }

  func open() { semaphore.signal() }

  var wasOpenedForTheKill: Bool { lock.withLock { opened } }
}
