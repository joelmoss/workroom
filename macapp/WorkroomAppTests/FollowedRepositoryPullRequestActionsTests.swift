import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Pull request actions and review nits for a followed repository (#808), on
/// `FollowedRepositoryPullRequestWritesTestCase`'s scaffold.
@MainActor
final class FollowedRepositoryPullRequestActionsTests: FollowedRepositoryPullRequestWritesTestCase {
  // MARK: Pull request actions

  /// Value: protects=Ready for Review and Merge on a followed repository's pull request, as a
  /// workroom has them (#808, "full read-write"); fails_when=either does nothing, or `gh` is
  /// pointed at any repository but the followed one; why_new=#808 review; seam=AppStore, `gh`
  /// stubbed per repository; no_claim=GitHub's own answer
  func testPullRequestActionsActOnAFollowedRepository() async throws {
    let runner = RecordingGitHubRunner()
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("first")
    try await cd(store, tab, root)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    XCTAssertEqual(target, .followed(root: root))

    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)
    store.performPRAction(.markReady, number: 5, on: target)
    XCTAssertEqual(status.followedStatuses[root]?.pr?.isDraft, false, "flipped at the click")
    XCTAssertTrue(store.prActionInFlight)
    await waitForPRAction(store)
    XCTAssertNil(store.modals.errorMessage)
    XCTAssertEqual(runner.writes, [["pr", "ready", "5", "--repo", "github.com/octo/first"]])
    await settle(store)

    Self.seed(Self.pullRequest(5, draft: false, mergeable: true), on: target, in: status)
    store.performMerge(.squash, number: 5, on: target)
    XCTAssertEqual(status.followedStatuses[root]?.pr?.state, .merged)
    await waitForPRAction(store)
    XCTAssertNil(store.modals.errorMessage)
    XCTAssertEqual(
      runner.writes.last, ["pr", "merge", "5", "--squash", "--repo", "github.com/octo/first"])
    await settle(store)
  }

  /// Value: protects=a failed pull request write in a followed repository; fails_when=the
  /// optimistic flip stays (the panel lies), or the failure goes unreported; why_new=#808 review;
  /// seam=AppStore; no_claim=the dialog's rendering
  func testAFailedPullRequestActionInAFollowedRepositoryReverts() async throws {
    let runner = RecordingGitHubRunner()
    runner.writeResult = CommandResult(stdout: "", stderr: "nope", exitCode: 1, timedOut: false)
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("first")
    try await cd(store, tab, root)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    let draft = Self.pullRequest(5, draft: true)
    Self.seed(draft, on: target, in: status)

    store.performPRAction(.markReady, number: 5, on: target)
    await waitForPRAction(store)

    XCTAssertEqual(runner.writes.count, 1)
    XCTAssertEqual(status.followedStatuses[root]?.pr, draft)
    XCTAssertEqual(store.modals.errorTitle, "Couldn't ready for review")
    XCTAssertEqual(store.modals.errorMessage, "nope")
  }

  /// Value: protects=a pull request action addressed to a repository the terminal has left;
  /// fails_when=it runs against the repository the terminal is in now (same PR number there), or
  /// flips that one's badge; why_new=#808 review; seam=AppStore; no_claim=the confirmation dialogs
  func testAPullRequestActionForARepositoryNoLongerFollowedIsRefused() async throws {
    let runner = RecordingGitHubRunner()
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = repo("first")
    let second = repo("second")
    try await cd(store, tab, first)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)

    try await cd(store, tab, second)
    let kept = status.followedStatuses[first]
    let theirs = Self.pullRequest(5, draft: true)
    Self.seed(theirs, on: try XCTUnwrap(store.inspectorActionTarget), in: status)

    store.performPRAction(.markReady, number: 5, on: target)
    await waitForPRAction(store)
    XCTAssertEqual(store.modals.errorMessage, "That repository is no longer available.")
    store.modals.errorMessage = nil
    store.performMerge(.squash, number: 5, on: target)
    await waitForPRAction(store)

    XCTAssertEqual(runner.writes, [], "no gh write runs")
    XCTAssertEqual(store.modals.errorMessage, "That repository is no longer available.")
    XCTAssertEqual(status.followedStatuses[second]?.pr, theirs, "the second's badge is untouched")
    XCTAssertEqual(
      status.followedStatuses[first], kept,
      "nothing writes to the status of one let go, kept through its unfollow grace")
  }

  /// Value: protects=a pull request write still running when the terminal moves to another
  /// repository; fails_when=its failure revert lands on the repository the terminal moved to,
  /// re-creates the one let go, or the write went anywhere but where it started; why_new=#808
  /// review; seam=AppStore, `gh` held on a gate; no_claim=GitHub's own answer
  func testAPullRequestActionRacingACdStaysWithItsRepository() async throws {
    let runner = RecordingGitHubRunner()
    runner.gated = true
    runner.writeResult = CommandResult(stdout: "", stderr: "nope", exitCode: 1, timedOut: false)
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = repo("first")
    let second = repo("second")
    try await cd(store, tab, first)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)

    store.performPRAction(.markReady, number: 5, on: target)
    await waitForWrites(runner, count: 1)
    try await cd(store, tab, second)
    let kept = status.followedStatuses[first]
    let theirs = Self.pullRequest(5, draft: true)
    Self.seed(theirs, on: try XCTUnwrap(store.inspectorActionTarget), in: status)
    runner.release()
    await waitForPRAction(store)

    XCTAssertEqual(runner.writes, [["pr", "ready", "5", "--repo", "github.com/octo/first"]])
    XCTAssertEqual(status.followedStatuses[second]?.pr, theirs, "the revert stays off the second")
    XCTAssertEqual(
      status.followedStatuses[first], kept,
      "nothing writes to the status of one let go, kept through its unfollow grace")
    XCTAssertEqual(store.modals.errorMessage, "nope", "the failure is still the user's to see")
    XCTAssertEqual(
      store.modals.errorTitle,
      "Couldn't ready for review in \((first as NSString).abbreviatingWithTildeInPath)",
      "it names the repository it failed in, which the inspector no longer shows")
  }

  /// Value: protects=a pull request write whose repository's `.git` went away before it ran, still
  /// followed; fails_when=`gh` runs for it anyway (resolved from the path, not the registration's
  /// checked location); why_new=#808 review; seam=AppStore; no_claim=the watch's re-resolve
  func testAPullRequestActionInARepositoryRemovedUnderneathIsRefused() async throws {
    let runner = RecordingGitHubRunner()
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("first")
    try await cd(store, tab, root)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    let draft = Self.pullRequest(5, draft: true)
    Self.seed(draft, on: target, in: status)

    try FileManager.default.removeItem(atPath: root + "/.git")
    store.performPRAction(.markReady, number: 5, on: target)
    await waitForPRAction(store)

    XCTAssertEqual(runner.writes, [])
    XCTAssertEqual(status.followedStatuses[root]?.pr, draft, "the optimistic flip is undone")
    XCTAssertEqual(store.modals.errorMessage, "That repository is no longer available.")
  }

  /// Value: protects=a failing pull request write that outlives its hold, the repository followed
  /// afresh before it returns; fails_when=its revert overwrites the fresh hold's re-read pull
  /// request; why_new=#808 review; seam=AppStore, `gh` held on a gate; no_claim=GitHub's answer
  func testAPullRequestRevertNeverLandsOnAHoldTakenAfresh() async throws {
    let runner = RecordingGitHubRunner()
    runner.gated = true
    runner.writeResult = CommandResult(stdout: "", stderr: "nope", exitCode: 1, timedOut: false)
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = repo("first")
    let second = repo("second")
    try await cd(store, tab, first)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)

    store.performPRAction(.markReady, number: 5, on: target)
    await waitForWrites(runner, count: 1)
    try await cd(store, tab, second)
    try await cd(store, tab, first)
    let fresh = Self.pullRequest(6, draft: false)
    Self.seed(fresh, on: target, in: status)
    runner.release()
    await waitForPRAction(store)

    XCTAssertEqual(status.followedStatuses[first]?.pr, fresh)
    XCTAssertEqual(store.modals.errorMessage, "nope")
  }

  /// Value: protects=pull request actions on a registered project's repository followed from a
  /// terminal, in place; fails_when=the write goes elsewhere, or no GitHub re-read follows it (no
  /// selection refresh reaches the row while a terminal is selected); why_new=#808 review;
  /// seam=AppStore + the router; no_claim=the sidebar
  func testPullRequestActionsActOnARegisteredRepositoryInPlace() async throws {
    let root = repo("platform")
    projects.projects = [Project(path: root, vcs: "git", workrooms: [])]
    router.replaceLocal(try await RepositoryRouter.prepare(projects.projects))
    let row = SidebarID.root(project: projects.projects[0].id)
    let runner = RecordingGitHubRunner()
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    try await cd(store, tab, root)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    XCTAssertEqual(target, .row(row))
    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)
    let before = runner.allCalls.count

    store.performPRAction(.markReady, number: 5, on: target)
    await waitForPRAction(store)
    await status.followedStatusSettled()

    XCTAssertNil(store.modals.errorMessage)
    XCTAssertEqual(runner.writes, [["pr", "ready", "5", "--repo", "github.com/octo/platform"]])
    let after = Array(runner.allCalls.dropFirst(before))
    XCTAssertTrue(
      after.contains { $0.prefix(2) == ["pr", "list"] },
      "GitHub is asked again for the row's pull request: \(after)")
  }

  /// Value: protects=the Room menu's draft item for a followed repository, addressed at the
  /// repository and number it showed; fails_when=it is missing, or carries no target, so a click
  /// after a `cd` could pair one repository's number with another's; why_new=#808 review;
  /// seam=RoomCommandState; no_claim=the menu's rendering
  func testTheRoomMenuOffersTheDraftItemForAFollowedRepository() async throws {
    let runner = RecordingGitHubRunner()
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("first")
    try await cd(store, tab, root)
    status.githubCLIStatus = .available
    Self.seed(Self.pullRequest(5, draft: true), on: .followed(root: root), in: status)

    let state = RoomCommandState.read(store)
    let pr = try XCTUnwrap(state.pullRequest)
    XCTAssertEqual(pr.draftAction, .markReady)
    XCTAssertEqual(pr.target, .followed(root: root))
    XCTAssertEqual(pr.number, 5)
    XCTAssertTrue(state.canChangeDraft)
  }

  // MARK: Review nits

  /// Value: protects=the toolbar agreeing with Commit on a repository the app can't write to;
  /// fails_when=Fetch, Push or Pull are offered where Commit is not; why_new=#808 review nit 1;
  /// seam=AppStore, the resolve seam; no_claim=the toolbar's rendering
  func testTheToolbarOffersNoWritesWhereCommitIsOff() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    let real = store.resolveFollowedRepository
    store.resolveFollowedRepository = { folder in
      let found = await real(folder)
      guard case .repository(var repository) = found else { return found }
      repository.isWritable = false
      return .repository(repository)
    }
    try await cd(store, tab, root)

    XCTAssertNil(store.inspectorActionTarget)
    XCTAssertNil(store.remoteTarget())
    store.performRemoteAction(.push)
    XCTAssertNil(store.remoteState.inFlight)
  }

  /// Value: protects=a followed repository whose registration came back empty; fails_when=Commit,
  /// the pull request's actions, the Room menu's items or the toolbar are offered for it, only to
  /// fail with "no longer available"; why_new=#808 review finding 5; seam=the registration seam;
  /// no_claim=git's own `--git-common-dir` failure
  func testAnUnregisteredFollowedRepositoryOffersNoWrites() async throws {
    let status = makeStatus()
    status.resolveFollowedRegistration = { _ in nil }
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    status.githubCLIStatus = .available
    Self.seed(Self.pullRequest(5, draft: true), on: .followed(root: root), in: status)

    XCTAssertTrue(status.isFollowing(root), "the status stays, for the inspector to show")
    XCTAssertNil(store.inspectorActionTarget)
    XCTAssertNil(store.inspectorPullRequestTarget)
    XCTAssertNil(store.remoteTarget())
    XCTAssertNil(store.remoteState.target, "the toolbar let go of it")
    let state = RoomCommandState.read(store)
    XCTAssertFalse(state.canCommit)
    XCTAssertNil(state.pullRequest)

    // Followed again, it registers afresh: the refusal lasted only as long as its hold.
    status.resolveFollowedRegistration = { await VCSStatusService.followedRegistration(root: $0) }
    try await cd(store, tab, folder("elsewhere"))
    try await cd(store, tab, root)
    XCTAssertEqual(store.inspectorActionTarget, .followed(root: root))
    XCTAssertEqual(store.remoteState.target?.actionTarget, .followed(root: root))
  }
}
