import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// What History and the branch bar read of the followed repository, and when the repository cannot be
/// told (#805, ADR 0081), on `StandaloneFollowsFolderTestCase`'s scaffold.
@MainActor
final class StandaloneFollowsFolderRepositoryTests: StandaloneFollowsFolderTestCase {
  /// Value: protects=the launch-folder fallback (story 27); fails_when=a shell that hasn't
  /// reported a folder leaves the inspector empty; why_new=#805; seam=AppStore; no_claim=which
  /// folder new terminals open in (Settings)
  func testAShellThatHasNotReportedAFolderFollowsTheFolderItStartedIn() async throws {
    let store = makeStore()
    _ = try await openTerminal(store)

    XCTAssertEqual(followed(store)?.folder, TerminalsSection.newTerminalDirectory())
  }

  /// Value: protects=the inspector keeping the last local folder after an `ssh` (story 34);
  /// fails_when=a remote command's reports blank or move the subject; why_new=#805; seam=AppStore
  /// (libghostty sends no pwd for a foreign host, so only the command's own events arrive);
  /// no_claim=libghostty's filtering
  func testAnSshSessionKeepsTheLastLocalFolder() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    let before = store.inspectorSubject

    let surface = try XCTUnwrap(store.terminals.surface(tab))
    surface.onEvent?(.titleChanged("ssh build-host"))
    surface.onEvent?(.commandFinished(0))
    await store.followedFolderResolved()

    XCTAssertEqual(store.inspectorSubject, before)
  }

  /// Value: protects=a commit opened from a followed repo's History reading that repo (story 1);
  /// fails_when=its changeset tab reads the folder the terminal opened in; why_new=#805;
  /// seam=AppStore's content tabs; no_claim=the detail view's own load
  func testACommitOpenedFromFollowedHistoryReadsTheFollowedRepository() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root + "/src")
    let target = try XCTUnwrap(store.selectedTarget)

    store.openChangesetPersistent(commitID: "abc", title: "base")

    let opened = store.terminals.tabs(for: target).compactMap { tab -> ChangesetDescriptor? in
      if case .changeset(let changeset) = tab.content { return changeset }
      return nil
    }
    XCTAssertEqual(opened.map(\.repositoryRoot), [root])
    XCTAssertEqual(
      followed(store)?.repository?.root, root,
      "with the changeset focused, the terminal it was opened from is still followed")
  }

  /// Value: protects=History loading a followed repo's log through the app's real read path, for
  /// a plain repo, a linked worktree and a submodule (stories 1, 25, 26); fails_when=the router
  /// can't read an unregistered root whose `.git` is a file; why_new=#805; seam=AppStore +
  /// HistoryModel over the repository router; no_claim=paging
  func testHistoryReadsAFollowedRepositorysLogThroughTheRouter() async throws {
    let store = makeStore(realHistory: true)
    let tab = try await openTerminal(store)
    let plain = repo("plain")
    let worktree = scratch.appendingPathComponent("plain-wt").path
    sh("git worktree add -q -b wt \(worktree) && git commit -q --allow-empty -m one", in: plain)
    sh("git commit -q --allow-empty -m wt-only", in: worktree)
    let superproject = repo("super")
    sh(
      "git -c protocol.file.allow=always submodule add -q \(repo("library")) lib"
        + " && git commit -qm sub", in: superproject)

    for (folder, summary) in [
      (plain + "/src", "one"), (worktree, "wt-only"), (superproject + "/lib", "base"),
    ] {
      try await cd(store, tab, folder)
      XCTAssertEqual(
        store.commitHistory.commits.first?.summary, summary, "the log of \(folder)'s repository")
    }
  }

  /// Value: protects=every other git read keeping the ceiling that stops it finding an ANCESTOR
  /// repository (negative control for lifting it in the one resolve); fails_when=the lift leaks
  /// into the runner, so a commit aimed at a broken workroom lands in its parent; why_new=#805;
  /// seam=GitRepositoryProbe + StatusCommandRunner; no_claim=the daemon-routed runner
  func testOnlyTheFollowedResolveLooksAboveItsFolder() async throws {
    let root = repo("app")
    let sub = root + "/src/lib"

    let resolved = await GitRepositoryProbe().repository(containing: sub)
    let plain = await StatusCommandRunner().run(
      "git", ["rev-parse", "--show-toplevel"], in: sub, timeout: 5)

    XCTAssertEqual(resolved?.root, root, "the resolve finds the repository above the folder")
    XCTAssertFalse(plain.ok, "a plain read in a subfolder still stops at the ceiling")
  }

  /// Returns one canned result for every command.
  private struct CannedRunner: StatusCommandRunning {
    let result: CommandResult
    func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
      async -> CommandResult
    { result }
  }

  /// Value: protects=the followed repository being the one the folder is in (review finding 1);
  /// fails_when=a `core.worktree` pointing elsewhere makes the folder resolve to an unrelated
  /// repository, or to a plain folder shown as a detached checkout; why_new=#805 review;
  /// seam=GitRepositoryProbe over real git; no_claim=a submodule (its own test keeps it resolving)
  func testAWorkTreeSetElsewhereIsNotTheFolderRepository() async throws {
    let other = repo("other")
    let plain = folder("plain")
    let pointsAtRepo = repo("holder")
    sh("git config core.worktree \(other)", in: pointsAtRepo)
    let pointsAtPlain = repo("holder2")
    sh("git config core.worktree \(plain)", in: pointsAtPlain)
    let probe = GitRepositoryProbe()

    let atRepo = await probe.discoverRepository(containing: folder("holder/sub"))
    let atPlain = await probe.discoverRepository(containing: folder("holder2/sub"))

    XCTAssertEqual(atRepo, .notARepository, "not the unrelated repository its work tree names")
    XCTAssertEqual(atPlain, .notARepository, "not a plain folder read as a detached checkout")
    let own = await probe.repository(containing: other + "/src")
    XCTAssertEqual(own?.root, other, "the work tree's own repository still resolves from inside")
  }

  /// Value: protects=telling "not a repository" from "couldn't tell" (review finding 3);
  /// fails_when=a timeout, a failed spawn or a refused (dubious-ownership) repository reads as no
  /// repository; why_new=#805 review; seam=GitRepositoryProbe; no_claim=the inspector's copy
  func testCouldNotTellIsNotNotARepository() async throws {
    let app = repo("app")
    func probe(_ result: CommandResult) -> GitRepositoryProbe {
      GitRepositoryProbe(discoveryRunner: CannedRunner(result: result))
    }

    // git's own answer for a repository owned by someone else, canned: on CI, real git with
    // GIT_TEST_ASSUME_DIFFERENT_OWNER=1 still returned the repository, so it can't produce it there.
    let refused = await probe(
      CommandResult(
        stdout: "",
        stderr: "fatal: detected dubious ownership in repository at '\(app)'\n"
          + "To add an exception for this directory, call:\n\n"
          + "\tgit config --global --add safe.directory \(app)\n",
        exitCode: CommandResult.gitFatal, timedOut: false)
    ).discoverRepository(containing: app + "/src")
    let timedOut = await probe(
      CommandResult(stdout: "", stderr: "", exitCode: 15, timedOut: true, signaled: true)
    ).discoverRepository(containing: app)
    let notLaunched = await probe(
      CommandResult(stdout: "", stderr: "", exitCode: CommandResult.launchFailed, timedOut: false)
    ).discoverRepository(containing: app)
    let plain = await GitRepositoryProbe().discoverRepository(containing: folder("plain"))
    let insideGitDir = await GitRepositoryProbe().discoverRepository(containing: app + "/.git")
    let gone = await GitRepositoryProbe().discoverRepository(containing: app + "/no-such-folder")

    XCTAssertEqual(refused, .unknown, "git refused a repository it found")
    XCTAssertEqual(timedOut, .unknown)
    XCTAssertEqual(
      notLaunched, .unknown, "the folder is there, so git failing to start says nothing")
    XCTAssertEqual(plain, .notARepository)
    XCTAssertEqual(insideGitDir, .notARepository)
    XCTAssertEqual(gone, .notARepository)
  }

  /// Value: protects=the subject naming the folder the terminal is in when git can't tell (re-review
  /// R1); fails_when=a `cd` into a folder git can't read keeps showing the previous folder's
  /// repository (History, Details and writes addressing the wrong repository), the undetermined
  /// state is cached, every event re-runs git, or it is never retried; why_new=#805 re-review;
  /// seam=AppStore; no_claim=the copy the panels show
  func testAFolderThatCannotTellShowsItselfUndeterminedAndRetries() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let app = repo("app")
    let refused = repo("refused")
    try await cd(store, tab, app)
    let fails = Mutex(true)
    let resolves = Mutex(0)
    let retries = Gate()
    let streaks = Mutex<[Int]>([])
    store.followedFolderRetryWait = { streak in
      streaks.withLock { $0.append(streak) }
      await retries.pass()
    }
    store.resolveFollowedRepository = { folder in
      resolves.withLock { $0 += 1 }
      if fails.withLock({ $0 }) { return .unknown }
      return await GitRepositoryProbe().discoverRepository(containing: folder)
    }

    try await cd(store, tab, refused)
    XCTAssertEqual(followed(store)?.folder, refused, "the subject moves to the new folder")
    XCTAssertNil(followed(store)?.repository, "not the previous folder's repository")
    XCTAssertEqual(followed(store)?.repositoryUndetermined, true)
    XCTAssertNil(store.inspectorHistoryTarget, "History addresses no repository")
    XCTAssertNil(store.followedRepositoryRoot)
    XCTAssertNil(store.followedFolder.cache[refused], "and nothing is cached for the folder")

    // Focus and tab events meanwhile wait for the retry rather than each re-running git.
    store.refreshFollowedFolder()
    store.refreshFollowedFolder()
    await store.followedFolderResolved()
    XCTAssertEqual(resolves.withLock { $0 }, 1, "events before the retry run no git")

    retries.open()
    await store.followedFolderRetried()
    XCTAssertEqual(resolves.withLock { $0 }, 2, "the retry asks again")
    XCTAssertEqual(followed(store)?.repositoryUndetermined, true, "and still can't tell")

    fails.withLock { $0 = false }
    retries.open()
    await store.followedFolderRetried()
    XCTAssertEqual(streaks.withLock { $0 }, [1, 2], "each retry counts the failures before it")
    XCTAssertEqual(
      [1, 2, 3, 6, 9].map(FollowedFolderTracker.retryDelay),
      [.seconds(2), .seconds(4), .seconds(8), .seconds(60), .seconds(60)],
      "and waits longer for each, up to a minute")
    XCTAssertEqual(followed(store)?.repository?.root, refused, "the retry resolves it")
    XCTAssertEqual(followed(store)?.repositoryUndetermined, false)
  }

  /// Value: protects=a first visit whose resolve can't tell showing the folder undetermined, not
  /// pending for good (review C1); fails_when=the pending folder shown at once is taken for the
  /// folder already shown, so the answer never replaces it; why_new=#803 code review;
  /// seam=AppStore; no_claim=the retry (testAFolderThatCannotTellShowsItselfUndeterminedAndRetries)
  func testAFirstVisitThatCannotTellShowsTheFolderUndetermined() async throws {
    let store = makeStore()
    store.followedFolderRetryWait = { _ in try? await Task.sleep(for: .seconds(3600)) }
    store.resolveFollowedRepository = { _ in .unknown }

    store.newTerminalInSelectedTarget()
    XCTAssertEqual(followed(store)?.repositoryPending, true)
    await store.followedFolderResolved()

    XCTAssertEqual(followed(store)?.repositoryPending, false)
    XCTAssertEqual(followed(store)?.repositoryUndetermined, true)
    store.followedFolder.retryTask?.cancel()
  }
}
