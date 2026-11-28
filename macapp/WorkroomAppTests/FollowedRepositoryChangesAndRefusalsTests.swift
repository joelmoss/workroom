import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The Changes actions and their refusals in a followed repository: commit, push, fetch and pull
/// there, and no write where the repository is gone, unread or not followed. Split from the other
/// `FollowedRepositoryWritesTestCase` classes so they run on separate parallel workers.
@MainActor
final class FollowedRepositoryChangesAndRefusalsTests: FollowedRepositoryWritesTestCase {
  // MARK: The Changes actions

  /// Value: protects=a commit through the Changes flow in a followed repository no project owns
  /// (AC 1, 4); fails_when=the commit button stays off, the sheet's asks find nothing to address,
  /// or the router refuses the write; why_new=#808; seam=AppStore; no_claim=the sheet's rendering
  func testACommitLandsInAFollowedRepositoryNoProjectOwns() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)

    let target = try XCTUnwrap(store.inspectorActionTarget)
    XCTAssertEqual(target, .followed(root: root))
    XCTAssertTrue(store.canCommit(target))
    store.requestCommit(target)
    XCTAssertEqual(store.modals.pendingCommit, PendingCommit(target: target))

    let preflight: Result<VCSCommitPreflight, Error> = await withCheckedContinuation { done in
      store.commitPreflight(on: target) { done.resume(returning: $0) }
    }
    XCTAssertNoThrow(try preflight.get())
    let files = try XCTUnwrap(status.status(for: target)?.changedFiles)
    let atRisk: Result<[String], Error> = await withCheckedContinuation { done in
      store.stagedContentAtRisk(on: target, files: files) { done.resume(returning: $0) }
    }
    XCTAssertEqual(try atRisk.get(), [])

    let result = await Self.commit(store, target, message: "from the inspector")
    guard case .ok = result else { return XCTFail("commit: \(result)") }
    await settle(store)

    XCTAssertEqual(head(root), "from the inspector")
    XCTAssertEqual(changedPaths(store), [], "Changes re-reads the repository it committed")
    XCTAssertFalse(store.canCommit(target), "nothing left to commit")
    XCTAssertEqual(store.commitHistory.commits.first?.summary, "from the inspector")
    XCTAssertTrue(status.workroomStatuses.isEmpty, "no sidebar row gains a status")
    XCTAssertTrue(status.committingFollowedRoots.isEmpty)
  }

  /// Value: protects=the toolbar's push, fetch and pull in a followed repository (AC 1, 3);
  /// fails_when=the toolbar has no target for it, or its read or action meets no registration;
  /// why_new=#808; seam=AppStore + RemoteStateModel, a local bare remote; no_claim=the toolbar's
  /// rendering, credentials
  func testPushFetchAndPullRunInAFollowedRepository() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let (work, bare) = clone("origin")
    try await cd(store, tab, work)

    XCTAssertEqual(store.remoteState.target?.actionTarget.followedRoot, work)
    XCTAssertNotNil(store.remoteState.snapshot, "the toolbar reads the followed repository")
    XCTAssertTrue(store.remoteState.canPush)

    await act(store, .push)
    XCTAssertNil(store.remoteState.lastFailure)
    XCTAssertEqual(head(bare, "main"), "local work")

    // Another clone pushes; fetch then sees it, and pull brings it in.
    sh(
      """
      git clone -q bare.git other && cd other && \(Self.identity) \
        && echo three > c.txt && git add . && git commit -qm theirs && git push -q origin main
      """, in: (bare as NSString).deletingLastPathComponent)
    await act(store, .fetch)
    XCTAssertNil(store.remoteState.lastFailure)
    XCTAssertEqual(head(work, "origin/main"), "theirs")
    XCTAssertEqual(head(work), "local work")

    await act(store, .pull)
    XCTAssertNil(store.remoteState.lastFailure)
    XCTAssertNil(store.modals.pendingRemoteConfirm, "a clean tree pulls without asking")
    XCTAssertEqual(head(work), "theirs")
  }

  /// Value: protects=the branch bar names a followed repository's branch, as a workroom's does
  /// (round-2 QA: it read "Current Branch —" while the header said `main`); fails_when=the bar's
  /// branch is read only through a sidebar row, which a followed repository has none of;
  /// why_new=QA round 2; seam=AppStore + RemoteStateModel; no_claim=the bar's rendering
  func testTheBranchBarNamesAFollowedRepositorysBranch() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let (work, _) = clone("origin")
    try await cd(store, tab, work)

    let target = try XCTUnwrap(store.remoteState.target)
    XCTAssertEqual(target.actionTarget.followedRoot, work)
    XCTAssertEqual(store.toolbarBranchName(for: target), "main")

    sh("git checkout -q -b feature/bar", in: work)
    store.reresolveFollowedFolder(forgetting: work)
    store.remoteState.refresh(force: true)
    await settle(store)
    XCTAssertEqual(store.toolbarBranchName(for: store.remoteState.target), "feature/bar")
  }

  // MARK: Refusals

  /// Value: protects=no write outside a repository; fails_when=a folder in no repository offers a
  /// commit or a toolbar action, or registers anything; why_new=#808; seam=AppStore;
  /// no_claim=the empty state's copy (#807)
  func testAFolderOutsideARepositoryOffersNoWrites() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let plain = folder("plain")
    try await cd(store, tab, plain)

    XCTAssertNil(store.inspectorActionTarget)
    XCTAssertFalse(store.canCommit(store.inspectorActionTarget))
    store.requestCommit(store.inspectorActionTarget)
    XCTAssertNil(store.modals.pendingCommit)
    XCTAssertNil(store.remoteTarget())
    store.performRemoteAction(.push)
    XCTAssertNil(store.remoteState.inFlight)
    let location = try await RepositoryLocation.local(plain)
    XCTAssertNil(router.entry(for: location))
  }

  /// Value: protects=no write while git couldn't tell which repository the folder is in (R1–R4:
  /// couldn't-tell has no repository, so a write addresses nothing); fails_when=the commit or the
  /// toolbar acts on the repository the terminal was in before; why_new=#808; seam=AppStore, the
  /// resolve seam; no_claim=the retry schedule
  func testWhenGitCouldNotTellNothingIsWritten() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    XCTAssertEqual(store.inspectorActionTarget, .followed(root: root))
    let real = store.resolveFollowedRepository
    let unknown = root + "/elsewhere"
    try FileManager.default.createDirectory(atPath: unknown, withIntermediateDirectories: true)
    store.resolveFollowedRepository = { folder in
      folder == unknown ? .unknown : await real(folder)
    }
    store.followedFolderRetryWait = { _ in try? await Task.sleep(for: .seconds(3600)) }

    try await cd(store, tab, unknown)

    guard case .followed(let followed) = store.inspectorSubject else {
      return XCTFail("subject is \(store.inspectorSubject)")
    }
    XCTAssertTrue(followed.repositoryUndetermined)
    XCTAssertNil(store.inspectorActionTarget)
    XCTAssertNil(store.remoteTarget())
    store.requestCommit(store.inspectorActionTarget)
    XCTAssertNil(store.modals.pendingCommit)
    // The repository it was in before is let go, so a write still addressed to it is refused.
    let late = await Self.commit(store, .followed(root: root), message: "late")
    XCTAssertEqual(late, .failed(.other("That repository is no longer available.")))
    XCTAssertEqual(head(root), "base")
  }

  /// Value: protects=a commit sheet whose repository the terminal left before Commit was pressed;
  /// fails_when=the commit lands in the repository the terminal is in now, or in the one it left
  /// with nothing following it; why_new=#808; seam=AppStore; no_claim=the sheet's own copy
  func testACommitForARepositoryNoLongerFollowedIsRefused() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = repo("first")
    let second = repo("second")
    try await cd(store, tab, first)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    store.requestCommit(target)

    try await cd(store, tab, second)

    let result = await Self.commit(store, target, message: "stray")
    XCTAssertEqual(result, .failed(.other("That repository is no longer available.")))
    let preflight: Result<VCSCommitPreflight, Error> = await withCheckedContinuation { done in
      store.commitPreflight(on: target) { done.resume(returning: $0) }
    }
    XCTAssertThrowsError(try preflight.get())
    XCTAssertEqual(head(first), "base")
    XCTAssertEqual(head(second), "base")
    XCTAssertEqual(changedPaths(store), ["a.txt"], "the second repository's own change still shows")
  }

  /// Value: protects=a followed repository whose `.git` was removed underneath, still followed
  /// (no watch event has re-resolved it yet); fails_when=the write runs anyway and git, finding
  /// no repository at the root, commits into the repository AROUND it; why_new=#808 (the
  /// registration skips the unregistered path's `.git` check); seam=AppStore + RemoteStateModel,
  /// a repository nested in another; no_claim=the re-resolve that follows a watch event (#807)
  func testARepositoryRemovedUnderneathIsNeverWrittenThroughToTheOneAroundIt() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let outer = repo("outer")
    sh("git commit -qam outer-edit", in: outer)
    let inner = clone("outer/inner").work
    try "edited\n".write(toFile: inner + "/a.txt", atomically: true, encoding: .utf8)
    try await cd(store, tab, inner)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    XCTAssertEqual(target, .followed(root: inner))
    XCTAssertTrue(store.canCommit(target))
    XCTAssertTrue(store.remoteState.canPush)
    let files = try XCTUnwrap(status.status(for: target)?.changedFiles)

    try FileManager.default.removeItem(atPath: inner + "/.git")

    let result: VCSCommitResult = await withCheckedContinuation { done in
      store.performCommit(
        VCSCommitRequest(message: "stray", files: files, mode: .commit), on: target
      ) { done.resume(returning: $0) }
    }
    XCTAssertEqual(result, .failed(.other("That repository is no longer available.")))
    await act(store, .push)
    XCTAssertEqual(
      store.remoteState.lastFailure, .other("That repository is no longer available."))
    XCTAssertEqual(head(outer), "outer-edit", "the repository around it gains no commit")
    XCTAssertEqual(sh("git diff --cached --name-only", in: outer).out, "", "nor a staged file")
  }

  /// Value: protects=the actions coming back when the selection returns to the terminal with no
  /// `cd` (the review of #807's finding 1 class: they depend on the hold matching the subject);
  /// fails_when=after leaving and reselecting, the commit button or the toolbar has no target;
  /// why_new=#808; seam=AppStore; no_claim=the sidebar
  func testReselectingTheTerminalBringsItsActionsBack() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    let row = try XCTUnwrap(store.selectedTargetID)

    store.selectedTargetID = nil
    await settle(store)
    XCTAssertNil(store.inspectorActionTarget)
    XCTAssertNil(store.remoteState.target)
    store.selectedTargetID = row
    await settle(store)

    XCTAssertEqual(store.inspectorActionTarget, .followed(root: root))
    XCTAssertEqual(store.remoteState.target?.actionTarget.followedRoot, root)
    let result = await Self.commit(store, .followed(root: root), message: "after returning")
    guard case .ok = result else { return XCTFail("commit: \(result)") }
    XCTAssertEqual(head(root), "after returning")
  }
}
