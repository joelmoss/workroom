import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// A write that races a `cd` lands in the followed repository it was started in. Split from the
/// other `FollowedRepositoryWritesTestCase` classes so they run on separate parallel workers.
@MainActor
final class FollowedRepositoryWriteRaceTests: FollowedRepositoryWritesTestCase {
  // MARK: Races with a `cd`

  /// Value: protects=a commit racing a `cd` to another repository; fails_when=the commit, its
  /// status refresh or its History refresh lands in the repository the terminal moved to, or the
  /// write marks leak; why_new=#808; seam=AppStore, a pre-commit hook held on a gate file;
  /// no_claim=the sheet's progress UI
  func testACommitRacingACdLandsInTheRepositoryItWasStartedIn() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = repo("first")
    let second = repo("second")
    let hook = installGatedHook("pre-commit", in: first)
    try await cd(store, tab, first)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    let location = try await RepositoryLocation.local(first)

    async let pending = Self.commit(store, target, message: "mid-flight")
    try await waitForFile(hook.started)
    XCTAssertTrue(status.isWritingProject(location), "the commit holds the write mark")
    XCTAssertTrue(
      status.isCommittingProject(status.followedSharedLocation(first)),
      "and keeps the followed repository's read lanes off it meanwhile")
    try await cd(store, tab, second)
    let kept = status.followedStatuses[first]
    XCTAssertEqual(store.inspectorActionTarget, .followed(root: second))
    FileManager.default.createFile(atPath: hook.gate, contents: nil)
    let result = await pending
    await settle(store)

    guard case .ok = result else { return XCTFail("commit: \(result)") }
    XCTAssertEqual(head(first), "mid-flight", "it lands where the user committed")
    XCTAssertEqual(head(second), "base", "never where the terminal went")
    XCTAssertEqual(changedPaths(store), ["a.txt"], "the second repository's change still shows")
    XCTAssertEqual(
      status.followedStatuses[first], kept,
      "nothing writes to the status of one let go, kept through its unfollow grace")
    XCTAssertEqual(store.commitHistory.commits.map(\.summary), ["base"], "History is the second's")
    XCTAssertFalse(status.isWritingProject(location), "the write mark is released")
    XCTAssertTrue(status.committingFollowedRoots.isEmpty)
    XCTAssertFalse(router.isHeldFollowed(location), "and so is the registration")
  }

  /// Value: protects=a push racing a `cd` to another repository; fails_when=the push runs against
  /// the repository the terminal moved to, or its outcome is shown on that one's toolbar;
  /// why_new=#808; seam=AppStore + RemoteStateModel, a pre-push hook held on a gate file;
  /// no_claim=the failure dialog
  func testAPushRacingACdPushesTheRepositoryItWasStartedIn() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = clone("first")
    let second = clone("second")
    let hook = installGatedHook("pre-push", in: first.work)
    try await cd(store, tab, first.work)

    store.performRemoteAction(.push)
    try await waitForFile(hook.started)
    try await cd(store, tab, second.work, toolbar: false)
    XCTAssertEqual(store.remoteState.target?.actionTarget.followedRoot, second.work)
    FileManager.default.createFile(atPath: hook.gate, contents: nil)
    await store.remoteState.awaitCurrentLoad()
    await settle(store)

    XCTAssertEqual(head(first.bare, "main"), "local work", "the first repository was pushed")
    XCTAssertEqual(head(second.bare, "main"), "pushed", "the second was not")
    XCTAssertNil(store.remoteState.inFlight)
    XCTAssertNil(store.remoteState.lastFailure)
    XCTAssertNil(store.remoteState.activeAction)
  }

  /// Value: protects=a pull confirmation answered after the terminal moved to another repository;
  /// fails_when=the confirmed pull rewrites the repository the terminal is in now (its row is the
  /// same terminal, so the row alone can't tell them apart); why_new=#808; seam=AppStore;
  /// no_claim=the dialog
  func testAConfirmedPullNeverRunsInTheRepositoryTheTerminalMovedTo() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = clone("first")
    let second = clone("second")
    try "dirty\n".write(toFile: first.work + "/a.txt", atomically: true, encoding: .utf8)
    try await cd(store, tab, first.work)

    store.performRemoteAction(.pull)
    let asked = try XCTUnwrap(store.modals.pendingRemoteConfirm, "a dirty tree asks first")
    XCTAssertEqual(asked.target, .followed(root: first.work))
    XCTAssertNil(store.remoteState.inFlight)
    try await cd(store, tab, second.work)

    store.runRemoteAction(asked.action, on: asked.target)
    XCTAssertNil(store.remoteState.inFlight, "nothing runs against the second repository")

    // Negative control: answered while still in the repository it asked about, it runs.
    try await cd(store, tab, first.work)
    store.runRemoteAction(asked.action, on: asked.target)
    XCTAssertEqual(store.remoteState.inFlight, .pull)
    await store.remoteState.awaitCurrentLoad()
  }
}
