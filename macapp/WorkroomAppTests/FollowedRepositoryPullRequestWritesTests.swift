import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Pull request actions, review nits and the registration retry for a followed repository
/// (#808), on `FollowedRepositoryWritesTestCase`'s scaffold.
@MainActor
final class FollowedRepositoryPullRequestWritesTests: FollowedRepositoryWritesTestCase {
  // MARK: Pull request actions

  /// `git` runs for real. `gh repo view` names each repository after its folder (`octo/<name>`),
  /// so the `--repo` a pull request write carries says which repository it addressed; the writes
  /// (`gh pr ready`, `gh pr merge`, …) are recorded and answer `writeResult`, and with `gated` each
  /// waits for `release()` first. Every other `gh` call answers as a branch with no pull request.
  private final class RecordingGitHubRunner: StatusCommandRunning, @unchecked Sendable {
    private let real = StatusCommandRunner()
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var calls: [[String]] = []
    private var released = false
    var gated = false
    var writeResult = CommandResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)

    var writes: [[String]] { lock.withLock { recorded } }
    var allCalls: [[String]] { lock.withLock { calls } }
    func release() { lock.withLock { released = true } }

    func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
      async -> CommandResult
    {
      guard executable == "gh" else {
        return await real.run(executable, args, in: directory, timeout: timeout)
      }
      lock.withLock { calls.append(args) }
      switch args.first {
      case "--version":
        return CommandResult(
          stdout: "gh version 2.60.0 (2024-10-01)\n", stderr: "", exitCode: 0, timedOut: false)
      case "auth": return CommandResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)
      default: break
      }
      if args.prefix(2) == ["repo", "view"] {
        let name = (directory as NSString).lastPathComponent
        return CommandResult(
          stdout: "https://github.com/octo/\(name)\n", stderr: "", exitCode: 0, timedOut: false)
      }
      let writeVerbs: Set<String> = ["ready", "merge", "close", "reopen"]
      if args.first == "pr", args.count > 1, writeVerbs.contains(args[1]) {
        lock.withLock { recorded.append(args) }
        while gated, !lock.withLock({ released }) {
          try? await Task.sleep(for: .milliseconds(10))
        }
        return writeResult
      }
      // `gh pr list` and the rest: no pull request for the branch.
      return CommandResult(stdout: "[]", stderr: "", exitCode: 0, timedOut: false)
    }
  }

  private static func pullRequest(
    _ number: Int, draft: Bool, mergeable: Bool = false
  ) -> PullRequestInfo {
    PullRequestInfo(
      number: number, title: "t", state: .open, isDraft: draft, url: "u", reviewDecision: nil,
      reviewers: [], mergeable: mergeable)
  }

  /// Seed what GitHub would have said about `target`'s pull request.
  private static func seed(
    _ pr: PullRequestInfo, on target: VCSActionTarget, in s: VCSStatusService
  ) {
    switch target {
    case .row(let sid):
      var status = s.workroomStatuses[sid] ?? WorkroomStatus(dirty: false)
      status.pr = pr
      s.workroomStatuses[sid] = status
    case .followed(let root):
      var status = s.followedStatuses[root] ?? WorkroomStatus(dirty: false)
      status.pr = pr
      s.followedStatuses[root] = status
    }
  }

  private func waitForPRAction(_ store: AppStore) async {
    for _ in 0..<400 where store.prActionInFlight {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(store.prActionInFlight, "the pull request action never settled")
  }

  private func waitForWrites(_ runner: RecordingGitHubRunner, count: Int) async {
    for _ in 0..<400 where runner.writes.count < count {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(runner.writes.count, count, "gh writes: \(runner.writes)")
  }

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

  // MARK: Registration retry

  /// A flag and a stepped gate the registration seams read, set from the test.
  private final class RegistrationControl: @unchecked Sendable {
    private let lock = NSLock()
    private var registers = false
    private var permits = 0
    private var resolving = true
    private var recordedStreaks: [Int] = []
    var streaks: [Int] { lock.withLock { recordedStreaks } }
    func letRegister() { lock.withLock { registers = true } }
    func step() { lock.withLock { permits += 1 } }
    func finishResolving() { lock.withLock { resolving = false } }
    func shouldRegister() -> Bool { lock.withLock { registers } }
    func isResolving() -> Bool { lock.withLock { resolving } }
    func record(_ streak: Int) { lock.withLock { recordedStreaks.append(streak) } }
    func take() -> Bool {
      lock.withLock {
        guard permits > 0 else { return false }
        permits -= 1
        return true
      }
    }
  }

  /// A registration seam that comes back empty until `control.letRegister()`, and a retry wait
  /// that records its streak and returns only on `control.step()`.
  private func controlRegistration(_ status: VCSStatusService) -> RegistrationControl {
    let control = RegistrationControl()
    status.resolveFollowedRegistration = { root in
      guard control.shouldRegister() else { return nil }
      return await VCSStatusService.followedRegistration(root: root)
    }
    status.followedRegistrationRetryWait = { streak in
      control.record(streak)
      while !control.take() {
        if Task.isCancelled { return }
        try? await Task.sleep(for: .milliseconds(10))
      }
    }
    return control
  }

  private func assertOffersWrites(
    _ store: AppStore, _ root: String, file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertEqual(store.inspectorActionTarget, .followed(root: root), file: file, line: line)
    XCTAssertEqual(store.inspectorPullRequestTarget, .followed(root: root), file: file, line: line)
    XCTAssertEqual(
      store.remoteState.target?.actionTarget, .followed(root: root), "the toolbar is back",
      file: file, line: line)
  }

  /// Value: protects=a followed repository whose registration came back empty once (a transient
  /// `rev-parse` timeout), followed in two windows; fails_when=Commit, the pull request's actions
  /// and the toolbar stay off in either window until every window leaves the repository, or the
  /// retries don't back off; why_new=lane B review M1; seam=AppStore x2, the registration and
  /// retry-wait seams; no_claim=the real 2 s..60 s sleeps
  func testAnEmptyRegistrationRetriesWithBackoffInEveryWindow() async throws {
    let status = makeStatus()
    let control = controlRegistration(status)
    let first = makeStore(status)
    let second = makeStore(status)
    let root = repo("app")
    let firstTab = try await openTerminal(first)
    try await cd(first, firstTab, root)
    let secondTab = try await openTerminal(second)
    try await cd(second, secondTab, root)
    XCTAssertNil(first.inspectorActionTarget)
    XCTAssertNil(second.inspectorActionTarget)

    // The first retry comes back empty too: the next one waits longer.
    control.step()
    await status.followedRegistrationRetriesSettled()
    XCTAssertNil(first.inspectorActionTarget, "still unregistered: the actions stay off")
    control.letRegister()
    control.step()
    await status.followedRegistrationRetriesSettled()
    await first.remoteState.awaitCurrentLoad()
    await second.remoteState.awaitCurrentLoad()

    XCTAssertEqual(Array(control.streaks.prefix(2)), [1, 2])
    XCTAssertFalse(status.unregisteredFollowedRoots.contains(root))
    assertOffersWrites(first, root)
    assertOffersWrites(second, root)
  }

  /// An unregistered followed repository in `store`, ready to register on its next attempt. The
  /// retry wait never ends on its own, so only the trigger under test can register it.
  private func unregisteredRepository() async throws
    -> (status: VCSStatusService, store: AppStore, tab: TerminalTab, root: String)
  {
    let status = makeStatus()
    let control = controlRegistration(status)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try FileManager.default.createDirectory(
      atPath: root + "/sub", withIntermediateDirectories: true)
    try await cd(store, tab, root)
    XCTAssertNil(store.inspectorActionTarget)
    control.letRegister()
    return (status, store, tab, root)
  }

  /// Value: protects=registration recovering when a second window follows the repository (the
  /// review's scenario); fails_when=a window's follow re-uses the empty registration;
  /// why_new=lane B review M1; seam=AppStore x2; no_claim=the backoff
  func testASecondWindowFollowingAnUnregisteredRepositoryRetriesIt() async throws {
    let (status, first, _, root) = try await unregisteredRepository()
    let second = makeStore(status)
    let tab = try await openTerminal(second)
    try await cd(second, tab, root)
    await first.remoteState.awaitCurrentLoad()
    assertOffersWrites(first, root)
    assertOffersWrites(second, root)
  }

  /// Value: protects=registration recovering on a `cd` within the repository; fails_when=a `cd`
  /// inside it, which keeps the hold, never retries; why_new=lane B review M1; seam=AppStore;
  /// no_claim=the backoff
  func testACdWithinAnUnregisteredRepositoryRetriesItsRegistration() async throws {
    let (_, store, tab, root) = try await unregisteredRepository()
    try await cd(store, tab, root + "/sub")
    assertOffersWrites(store, root)
  }

  /// Value: protects=registration recovering on a re-resolve (a change in the git directory);
  /// fails_when=a re-resolve landing on the same subject never retries; why_new=lane B review M1;
  /// seam=AppStore; no_claim=the watch itself
  func testAReresolveOfAnUnregisteredRepositoryRetriesItsRegistration() async throws {
    let (_, store, _, root) = try await unregisteredRepository()
    store.followedRepositoryDidChange(root: root, metadata: true)
    await settle(store)
    assertOffersWrites(store, root)
  }

  /// Value: protects=registration recovering on the Changes header's Refresh; fails_when=Refresh
  /// re-reads the status but leaves the actions off; why_new=lane B review M1; seam=AppStore;
  /// no_claim=the button's rendering
  func testRefreshRetriesAnUnregisteredRepositorysRegistration() async throws {
    let (_, store, _, root) = try await unregisteredRepository()
    store.refreshFollowedRepository()
    await settle(store)
    assertOffersWrites(store, root)
  }

  /// Value: protects=a write clicked while the registration was still resolving, which then came
  /// back empty; fails_when=it says the repository is no longer available while the terminal is
  /// still in it; why_new=lane B review L2; seam=AppStore, the registration seam held open;
  /// no_claim=the commit's own copy of the message
  func testAWriteWhoseRegistrationComesBackEmptySaysWhy() async throws {
    let runner = RecordingGitHubRunner()
    let status = makeStatus(runner: runner)
    let control = RegistrationControl()
    status.resolveFollowedRegistration = { _ in
      while control.isResolving() { try? await Task.sleep(for: .milliseconds(10)) }
      return nil
    }
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(root)
    await store.followedFolderResolved()
    await status.followedStatusSettled()
    let target = try XCTUnwrap(store.inspectorActionTarget, "offered while it resolves")
    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)

    store.performPRAction(.markReady, number: 5, on: target)
    control.finishResolving()
    await waitForPRAction(store)

    XCTAssertEqual(runner.writes, [])
    XCTAssertEqual(
      store.modals.errorMessage,
      "Workroom couldn't tell which repository this worktree belongs to. Try again in a moment.")
  }

  /// Value: protects=a stale followed write's failure title naming the repository as the shell
  /// spelled it (a symlink), as the header did; fails_when=it names the canonical root instead;
  /// why_new=lane B review L3; seam=AppStore, `gh` held on a gate; no_claim=the toolbar's dialog
  func testAStaleFollowedWritesFailureNamesTheShellsSpelling() async throws {
    let runner = RecordingGitHubRunner()
    runner.gated = true
    runner.writeResult = CommandResult(stdout: "", stderr: "nope", exitCode: 1, timedOut: false)
    let status = makeStatus(runner: runner)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let first = repo("first")
    let link = scratch.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
    try await cd(store, tab, link)
    let target = try XCTUnwrap(store.inspectorActionTarget)
    XCTAssertEqual(target, .followed(root: first))
    Self.seed(Self.pullRequest(5, draft: true), on: target, in: status)

    store.performPRAction(.markReady, number: 5, on: target)
    await waitForWrites(runner, count: 1)
    try await cd(store, tab, repo("second"))
    runner.release()
    await waitForPRAction(store)

    let title = try XCTUnwrap(store.modals.errorTitle)
    XCTAssertTrue(title.hasSuffix(" in \((link as NSString).abbreviatingWithTildeInPath)"), title)
  }

  /// Value: protects=pull request actions on a followed repository the app can't write to, which
  /// `gh` writes only on GitHub, as the same repository's registered row has them; fails_when=they
  /// are hidden with Commit, or Commit is offered with them; why_new=#808 review finding 6;
  /// seam=AppStore, the resolve seam; no_claim=the panel's rendering
  func testAReadOnlyFollowedRepositoryKeepsItsPullRequestActions() async throws {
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
    status.githubCLIStatus = .available
    Self.seed(Self.pullRequest(5, draft: true), on: .followed(root: root), in: status)

    XCTAssertNil(store.inspectorActionTarget)
    XCTAssertEqual(store.inspectorPullRequestTarget, .followed(root: root))
    let state = RoomCommandState.read(store)
    XCTAssertFalse(state.canCommit)
    XCTAssertEqual(state.pullRequest?.target, .followed(root: root))
    XCTAssertTrue(state.canChangeDraft)
  }

  /// Value: protects=a linked worktree whose main repository git couldn't name; fails_when=it is
  /// registered as its own repository, so its writes and its main repository's stop refusing each
  /// other; why_new=#808 review nit 2; seam=VCSStatusService.followedRegistration, real git;
  /// no_claim=the 3 s timeout itself
  func testALinkedWorktreeWhoseMainRepositoryCantBeReadIsNotRegistered() async throws {
    let broken = folder("broken")
    try "gitdir: \(scratch.path)/nowhere/.git/worktrees/broken\n".write(
      toFile: broken + "/.git", atomically: true, encoding: .utf8)

    let registration = await VCSStatusService.followedRegistration(root: broken)

    XCTAssertNil(registration, "refused, to be retried on the next follow")
  }
}
