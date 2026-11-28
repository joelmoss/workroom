import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The delayed loader a slow repository lookup shows, and the lookups that cannot tell (#803, #805),
/// on `StandaloneFollowsFolderTestCase`'s scaffold.
@MainActor
final class StandaloneFollowsFolderLoaderTests: StandaloneFollowsFolderTestCase {
  // MARK: Delayed loader

  /// Value: protects=a slow repository lookup showing the sections' loader after a short delay, and
  /// dropping it on the answer (#803 polish); fails_when=the loader shows at once, never shows, or
  /// outlives the answer; why_new=#803 owner's UI decision; seam=AppStore; no_claim=the panels'
  /// rendering
  func testASlowLookupShowsTheLoaderOnlyAfterTheDelay() async throws {
    let store = makeStore()
    let delay = Gate()
    let lookup = Gate()
    store.followedFolderLoaderWait = { await delay.pass() }
    store.resolveFollowedRepository = { _ in
      await lookup.pass()
      return .notARepository
    }

    store.newTerminalInSelectedTarget()
    XCTAssertEqual(followed(store)?.repositoryPending, true)
    XCTAssertFalse(store.followedFolderLoaderShown, "blank before the delay")

    delay.open()
    await store.followedFolderLoaderElapsed()
    XCTAssertTrue(store.followedFolderLoaderShown, "the loader after it")

    lookup.open()
    await store.followedFolderResolved()
    XCTAssertEqual(followed(store)?.repositoryPending, false)
    XCTAssertFalse(store.followedFolderLoaderShown, "gone with the answer")
    XCTAssertEqual(FollowedFolderTracker.loaderDelay, .milliseconds(300))
  }

  /// Value: protects=a fast answer never flashing the loader (#803 polish); fails_when=the delay
  /// elapsing after the answer still shows it; why_new=#803 owner's UI decision; seam=AppStore;
  /// no_claim=the panels' rendering
  func testAFastLookupNeverShowsTheLoader() async throws {
    let store = makeStore()
    let delay = Gate()
    store.followedFolderLoaderWait = { await delay.pass() }
    store.resolveFollowedRepository = { _ in .notARepository }

    store.newTerminalInSelectedTarget()
    let wait = try XCTUnwrap(store.followedFolder.loaderTask, "the delay starts with the lookup")
    await store.followedFolderResolved()
    delay.open()
    await wait.value

    XCTAssertFalse(store.followedFolderLoaderShown)
  }

  /// Value: protects=the loader staying up across a cd while still pending, and restarting its
  /// delay after the terminal is left mid-lookup (#803 polish); fails_when=a cd blinks the loader
  /// off, or a return shows it at once; why_new=#803 owner's UI decision; seam=AppStore;
  /// no_claim=the panels' rendering
  func testTheLoaderSurvivesACdAndRestartsAfterLeavingTheTerminal() async throws {
    let store = makeStore()
    let delay = Gate()
    let lookup = Gate()
    store.followedFolderLoaderWait = { await delay.pass() }
    store.resolveFollowedRepository = { _ in
      await lookup.pass()
      return .notARepository
    }
    store.newTerminalInSelectedTarget()
    let target = try XCTUnwrap(store.selectedTarget)
    let terminal = try XCTUnwrap(store.selectedTargetID)
    let tab = try XCTUnwrap(store.terminals.tabs(for: target).first)
    delay.open()
    await store.followedFolderLoaderElapsed()
    XCTAssertTrue(store.followedFolderLoaderShown)

    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(folder("elsewhere"))
    XCTAssertEqual(followed(store)?.repositoryPending, true)
    XCTAssertTrue(store.followedFolderLoaderShown, "a cd while pending keeps the loader")

    store.terminals.addTab(for: try XCTUnwrap(store.target(for: workroom)))
    store.selectedTargetID = workroom
    XCTAssertFalse(store.followedFolderLoaderShown)
    store.selectedTargetID = terminal
    XCTAssertEqual(followed(store)?.repositoryPending, true)
    XCTAssertFalse(store.followedFolderLoaderShown, "a return waits out the delay again")
    delay.open()
    await store.followedFolderLoaderElapsed()
    XCTAssertTrue(store.followedFolderLoaderShown)

    for _ in 0..<3 { lookup.open() }
    await store.followedFolderResolved()
    XCTAssertFalse(store.followedFolderLoaderShown)
  }

  /// Value: protects=a lookup that can't tell dropping the loader for its message (#803 polish);
  /// fails_when=the undetermined folder keeps the loader up; why_new=#803 owner's UI decision;
  /// seam=AppStore; no_claim=the retry
  func testALookupThatCannotTellDropsTheLoader() async throws {
    let store = makeStore()
    let delay = Gate()
    let lookup = Gate()
    store.followedFolderLoaderWait = { await delay.pass() }
    store.followedFolderRetryWait = { _ in try? await Task.sleep(for: .seconds(3600)) }
    store.resolveFollowedRepository = { _ in
      await lookup.pass()
      return .unknown
    }
    store.newTerminalInSelectedTarget()
    delay.open()
    await store.followedFolderLoaderElapsed()
    XCTAssertTrue(store.followedFolderLoaderShown)

    lookup.open()
    await store.followedFolderResolved()
    XCTAssertEqual(followed(store)?.repositoryUndetermined, true)
    XCTAssertFalse(store.followedFolderLoaderShown)
    store.followedFolder.retryTask?.cancel()
  }

  /// Value: negative control for R1: protects=a re-read of the folder already shown keeping its
  /// repository when git can't tell this time; fails_when=a transient timeout on a re-read (a
  /// watch event, a finished command) blanks the repository shown; why_new=#805 re-review;
  /// seam=AppStore; no_claim=the retry's timing
  func testAReReadThatCannotTellKeepsTheRepositoryShown() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let app = repo("app")
    try await cd(store, tab, app)
    store.followedFolderRetryWait = { _ in try? await Task.sleep(for: .seconds(3600)) }
    store.resolveFollowedRepository = { _ in .unknown }

    store.reresolveFollowedFolder()
    await store.followedFolderResolved()

    XCTAssertEqual(followed(store)?.repository?.root, app)
    XCTAssertEqual(followed(store)?.repositoryUndetermined, false)
    store.followedFolder.retryTask?.cancel()
  }

  /// Value: protects=a wedged mount costing one blocked thread, not one per event (re-review R2);
  /// fails_when=every resolve of a folder whose stat never returns blocks another GCD thread, until
  /// the global pool starves History and status reads; why_new=#805 re-review;
  /// seam=GitRepositoryProbe with a stat that blocks; no_claim=git runs (the runner kills those)
  func testAStuckFolderBlocksOneReadHoweverOftenItIsAsked() async throws {
    let app = repo("app")
    let gate = DispatchSemaphore(value: 0)
    let blocks = Mutex(true)
    let stats = Mutex(0)
    let probe = GitRepositoryProbe(
      timeout: 0.1,
      isFolder: { path in
        stats.withLock { $0 += 1 }
        if blocks.withLock({ $0 }) { gate.wait() }
        return GitRepositoryProbe.isFolder(path)
      })
    defer {
      blocks.withLock { $0 = false }
      gate.signal()
    }

    for _ in 0..<5 {
      let discovered = await probe.discoverRepository(containing: app)
      XCTAssertEqual(discovered, .unknown, "the stat outruns its timeout")
    }
    XCTAssertEqual(stats.withLock { $0 }, 1, "one blocked read, joined by every later ask")

    blocks.withLock { $0 = false }
    gate.signal()
    // The blocked read's entry clears once it returns, and is shared by every probe. A default
    // timeout here, so a slow git spawn on a loaded runner never reads as couldn't tell.
    var discovered = GitRepositoryProbe.Discovery.unknown
    for _ in 0..<100 where discovered == .unknown {
      try await Task.sleep(for: .milliseconds(20))
      discovered = await GitRepositoryProbe().discoverRepository(containing: app)
    }
    guard case .repository(let found) = discovered else {
      return XCTFail("once the read returns, the folder resolves: \(discovered)")
    }
    XCTAssertEqual(found.root, app)
  }

  /// Value: protects=an unreachable main repository reading as "couldn't tell" (re-review R4);
  /// fails_when=a linked worktree whose `.git` file names a git directory that isn't there (an
  /// unmounted volume) is cached as no repository for the session; why_new=#805 re-review;
  /// seam=GitRepositoryProbe over real git; no_claim=a plain folder (its own test)
  func testAWorktreeWhoseRepositoryIsUnreachableCannotTell() async throws {
    let orphan = folder("orphan")
    try "gitdir: /nonexistent/\(UUID().uuidString)\n".write(
      toFile: orphan + "/.git", atomically: true, encoding: .utf8)

    let discovered = await GitRepositoryProbe().discoverRepository(containing: orphan)

    XCTAssertEqual(discovered, .unknown)
  }

  /// Value: protects=the resolve finding a repository above the folder over any runner (finding 5);
  /// fails_when=a runner that drops the per-call environment (the daemon's) makes every subfolder
  /// read as no repository; why_new=#805 review; seam=GitRepositoryProbe; no_claim=the daemon
  func testTheResolveLooksAboveTheFolderWhateverTheProbesRunner() async throws {
    let root = repo("app")

    let resolved = await GitRepositoryProbe(runner: NoEnvironmentRunner())
      .repository(containing: root + "/src/lib")

    XCTAssertEqual(resolved?.root, root)
  }

  /// Value: protects=the user's own discovery limits (finding 6); fails_when=a shell's
  /// `GIT_CEILING_DIRECTORIES` (a dotfiles repository at $HOME) is overridden, so the inspector
  /// shows a repository the user's prompt doesn't; why_new=#805 review; seam=GitRepositoryProbe;
  /// no_claim=how the login shell is probed
  func testTheUsersCeilingIsHonoured() async throws {
    let home = repo("home")
    let downloads = folder("home/Downloads")

    let limited = await GitRepositoryProbe(discoveryEnvironment: {
      GitRepositoryProbe.discoveryLimits(
        inherited: [:], probed: ["GIT_CEILING_DIRECTORIES": home])
    }).discoverRepository(containing: downloads)
    let unlimited = await GitRepositoryProbe(discoveryEnvironment: {
      GitRepositoryProbe.discoveryLimits(inherited: [:], probed: [:])
    }).repository(containing: downloads)

    XCTAssertEqual(limited, .notARepository)
    XCTAssertEqual(unlimited?.root, home, "negative control: with no ceiling it finds $HOME's")
    XCTAssertEqual(
      GitRepositoryProbe.discoveryLimits(
        inherited: ["GIT_CEILING_DIRECTORIES": "/a"],
        probed: ["GIT_CEILING_DIRECTORIES": "/b", "GIT_DISCOVERY_ACROSS_FILESYSTEM": "1"]),
      ["GIT_CEILING_DIRECTORIES": "/a", "GIT_DISCOVERY_ACROSS_FILESYSTEM": "1"],
      "the app's own environment wins over the probed shell's, as for network commands")
  }
}
