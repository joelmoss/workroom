import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Following a cd: the inspector names the folder a standalone terminal's shell is in and its
/// innermost repository, and the selection that switches between that terminal and a workroom
/// (#805, ADR 0081), on `StandaloneFollowsFolderTestCase`'s scaffold.
@MainActor
final class StandaloneFollowsFolderTests: StandaloneFollowsFolderTestCase {
  // MARK: Following a cd

  /// Value: protects=the inspector naming the repo the shell is in (stories 1, 2, 18);
  /// fails_when=a standalone terminal still has nothing to inspect, or names the folder's own path
  /// rather than the repo's root; why_new=#805; seam=AppStore; no_claim=the header's rendering
  func testACdIntoARepositoryFollowsItsFolderAndRepository() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let root = repo("app", branch: "feature/x")

    try await cd(store, tab, root + "/src")

    let subject = followed(store)
    XCTAssertEqual(subject?.folder, root + "/src")
    XCTAssertEqual(subject?.repository?.root, root)
    XCTAssertEqual(subject?.repository?.branch, "feature/x")
    XCTAssertEqual(subject?.repository?.isWritable, true)
    XCTAssertNil(store.inspectorTargetID, "a followed folder is no sidebar item")
    XCTAssertEqual(store.inspectorHistoryTarget?.path, root, "History reads the repository")
    XCTAssertEqual(provider.logRoots.last, root)
  }

  /// Value: protects=History not reloading on a cd inside one repo, and switching on a cd into
  /// another (stories 3, 4); fails_when=a same-repo cd re-reads the log, or a repo switch keeps the
  /// old one; why_new=#805; seam=AppStore + HistoryModel; no_claim=Changes and Pull Request (#807)
  func testACdWithinARepositoryKeepsHistoryAndACdToAnotherSwitchesIt() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let first = repo("one")
    let second = repo("two")

    try await cd(store, tab, first)
    let reads = provider.logRoots.count
    let key = store.inspectorSubject.repositoryKey

    try await cd(store, tab, first + "/src/lib")
    XCTAssertEqual(followed(store)?.folder, first + "/src/lib", "the folder follows")
    XCTAssertEqual(store.inspectorSubject.repositoryKey, key)
    XCTAssertEqual(provider.logRoots.count, reads, "a cd within one repository reads no log")

    try await cd(store, tab, second + "/src")
    XCTAssertEqual(followed(store)?.repository?.root, second)
    XCTAssertEqual(provider.logRoots.last, second, "History switches to the new repository")
  }

  /// Value: protects=the not-a-repo state (story 19); fails_when=a plain folder reads as a repo,
  /// or History keeps the last repo; why_new=#805; seam=AppStore; no_claim=its copy
  func testAFolderOutsideAnyRepositoryHasNoRepository() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let plain = folder("plain/deeper")
    try await cd(store, tab, repo("app"))

    try await cd(store, tab, plain)

    let subject = followed(store)
    XCTAssertEqual(subject?.folder, plain)
    XCTAssertNil(subject?.repository)
    XCTAssertNil(store.inspectorHistoryTarget, "History has no repository to read")
    XCTAssertNil(store.commitHistory.root, "and empties")
  }

  /// Value: protects=the branch bar and Commit only where there is a repository (QA of #803);
  /// fails_when=a plain folder, one git couldn't tell about, or one still being told shows
  /// "Current Branch —", a sync chip or a Commit button, or a followed folder's chip says "No
  /// workroom selected"; why_new=#803 QA; seam=AppStore; no_claim=the views' layout
  func testOnlyAFollowedRepositoryShowsTheBranchBarAndCommit() async throws {
    let store = makeStore()
    store.followedFolderRetryWait = { _ in try? await Task.sleep(for: .seconds(3600)) }
    let tab = try await openTerminal(store)
    try await cd(store, tab, repo("app"))
    XCTAssertNotNil(followed(store)?.repository)
    XCTAssertTrue(store.inspectorShowsRepositoryControls, "a repository shows them")

    try await cd(store, tab, folder("plain"))
    XCTAssertEqual(followed(store)?.isOutsideRepository, true)
    XCTAssertFalse(store.inspectorShowsRepositoryControls, "not a repository")
    XCTAssertNotEqual(store.vcsSyncNoTargetSubtitle, "No workroom selected")

    store.resolveFollowedRepository = { _ in .unknown }
    try await cd(store, tab, folder("unreadable"))
    XCTAssertEqual(followed(store)?.repositoryUndetermined, true)
    XCTAssertFalse(store.inspectorShowsRepositoryControls, "couldn't tell")
    store.followedFolder.retryTask?.cancel()

    // A first visit still being told: a fresh window's terminal, its lookup held.
    let slow = makeStore()
    let lookup = Gate()
    slow.resolveFollowedRepository = { _ in
      await lookup.pass()
      return .notARepository
    }
    slow.newTerminalInSelectedTarget()
    XCTAssertEqual(followed(slow)?.repositoryPending, true)
    XCTAssertFalse(slow.inspectorShowsRepositoryControls, "still being told")
    XCTAssertNotEqual(slow.vcsSyncNoTargetSubtitle, "No workroom selected")
    for _ in 0..<3 { lookup.open() }
    await slow.followedFolderResolved()
  }

  /// Value: protects=the innermost repo winning (stories 25, 26); fails_when=a nested repo, a
  /// linked worktree or a submodule resolves to its outer repository; why_new=#805;
  /// seam=AppStore over real git; no_claim=git's own resolution beyond these three shapes
  func testTheInnermostRepositoryWinsForNestedWorktreeAndSubmodule() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let outer = repo("outer")
    // A repository nested inside another's working tree, not a submodule.
    let nested = outer + "/vendor/inner"
    try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
    sh("git init -q -b main . && git commit -q --allow-empty -m base", in: nested)
    // A linked worktree of `outer`, on a branch of its own.
    let worktree = scratch.appendingPathComponent("outer-wt").path
    sh("git worktree add -q -b wt \(worktree)", in: outer)
    // A submodule of a fresh superproject.
    let superproject = repo("super")
    let library = repo("library")
    sh(
      "git -c protocol.file.allow=always submodule add -q \(library) lib && git commit -qm sub",
      in: superproject)

    try await cd(store, tab, nested)
    XCTAssertEqual(followed(store)?.repository?.root, nested, "a nested repository")

    try await cd(store, tab, worktree + "/src")
    XCTAssertEqual(followed(store)?.repository?.root, worktree, "a linked worktree")
    XCTAssertEqual(followed(store)?.repository?.branch, "wt", "on its own branch")

    try await cd(store, tab, superproject + "/lib/src")
    XCTAssertEqual(followed(store)?.repository?.root, superproject + "/lib", "a submodule")
  }

  // MARK: Selection

  /// Value: protects=straight-away switches (stories 31, 32); fails_when=going back to the
  /// terminal waits on a resolve, or the workroom inspector changes; why_new=#805;
  /// seam=AppStore; no_claim=the panels' rendering
  func testWorkroomToTerminalToWorkroomShowsTheRightSubjectAtOnce() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    let terminal = try XCTUnwrap(store.selectedTargetID)
    let root = repo("app")
    try await cd(store, tab, root)
    store.terminals.addTab(for: try XCTUnwrap(store.target(for: workroom)))

    store.selectedTargetID = workroom
    XCTAssertEqual(store.inspectorSubject, .target(workroom))
    XCTAssertEqual(store.inspectorHistoryTarget?.path, "/p/a")

    store.selectedTargetID = terminal
    XCTAssertEqual(followed(store)?.repository?.root, root, "at once, before any resolve")
    XCTAssertEqual(store.inspectorHistoryTarget?.path, root)

    store.selectedTargetID = workroom
    XCTAssertEqual(store.inspectorSubject, .target(workroom))
  }

  /// Value: protects=per-window subjects and the Quick Terminal's exclusion (stories 28, 30);
  /// fails_when=one window's cd, or a Quick Terminal pane's, moves another window's inspector;
  /// why_new=#805; seam=AppStore + QuickTerminalHost; no_claim=the panel's own status bar
  func testOtherWindowsAndTheQuickTerminalLeaveTheSubjectAlone() async throws {
    let first = makeStore()
    let tab = try await openTerminal(first)
    let root = repo("app")
    try await cd(first, tab, root)
    let second = makeStore()
    second.terminals.addTab(for: try XCTUnwrap(second.target(for: workroom)))
    second.selectedTargetID = workroom
    let panel = makeQuickTerminalHost(notifications: NotificationCenterStore(), section: section)
    let quick = panel.terminals.addTab(for: panel.target)

    try await cd(first, tab, repo("other"))
    XCTAssertEqual(second.inspectorSubject, .target(workroom), "the other window stays put")

    let firstSubject = first.inspectorSubject
    try XCTUnwrap(panel.terminals.surface(quick)).handlePwd(root)
    await first.followedFolderResolved()
    XCTAssertEqual(first.inspectorSubject, firstSubject, "the Quick Terminal feeds no window")
    XCTAssertEqual(second.inspectorSubject, .target(workroom))
  }

  /// Value: protects=the subject emptying when the terminal closes (story 36); fails_when=a
  /// closed terminal's folder lingers; why_new=#805; seam=AppStore; no_claim=the successor's own
  /// inspector beyond its subject
  func testClosingTheTerminalStopsFollowingIt() async throws {
    let store = makeStore()
    let tab = try await openTerminal(store)
    try await cd(store, tab, repo("app"))
    let target = try XCTUnwrap(store.selectedTarget)

    store.terminals.closeTab(tab.id, for: target)

    if case .followed = store.inspectorSubject {
      XCTFail("still following a closed terminal")
    }
  }
}
