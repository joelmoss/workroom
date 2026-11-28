import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Changes and Pull Request for the repository a terminal's inspector follows, kept live (#807):
/// its status comes from the repository's root, not a sidebar row; a registered workroom's repository
/// shows that row's status in place; and the repository is watched while some window follows it.
/// Real throwaway repositories; the watch is a recorder whose changes the test delivers.
@MainActor
class FollowedRepositoryStatusTestCase: XCTestCase {
  let projects = ProjectStore()
  let section = TerminalsSection()
  var scratch: URL!
  var watchers: [RecordingWatcher] = []

  /// A watch that records what it watches; `fire` delivers a change as the host watcher would.
  final class RecordingWatcher: RepositoryWatching {
    let onChange: @MainActor ([String], Bool) -> Void
    private(set) var path: String?
    private(set) var stopped = false
    init(onChange: @escaping @MainActor ([String], Bool) -> Void) { self.onChange = onChange }
    func start(path: String) { self.path = path }
    func stop() { stopped = true }
  }

  /// `git` runs for real; `gh` never does. With `onGitHub` it answers as a GitHub repository with
  /// one open pull request, else as a repository with no GitHub remote.
  final class GitHubRunner: StatusCommandRunning, Sendable {
    private let real = StatusCommandRunner()
    private let onGitHub: Bool
    /// The branch each `gh pr list` run asked about.
    let pullRequestLists = Mutex<[String?]>([])
    /// How many times `gh` ran at all.
    let gitHubRuns = Mutex(0)
    /// While set, `gh pr list` waits: a GitHub round held in flight.
    let holdsPullRequests = Mutex(false)
    init(onGitHub: Bool) { self.onGitHub = onGitHub }
    func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
      async -> CommandResult
    {
      guard executable == "gh" else {
        return await real.run(executable, args, in: directory, timeout: timeout)
      }
      gitHubRuns.withLock { $0 += 1 }
      if args.prefix(2) == ["pr", "list"] {
        let branch = args.firstIndex(of: "--head").map { args.index(after: $0) }
          .flatMap { args.indices.contains($0) ? args[$0] : nil }
        pullRequestLists.withLock { $0.append(branch) }
        while holdsPullRequests.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
      }
      func ok(_ out: String) -> CommandResult {
        CommandResult(stdout: out, stderr: "", exitCode: 0, timedOut: false)
      }
      if args.first == "--version" { return ok("gh version 2.60.0 (2024-10-01)\n") }
      guard onGitHub else {
        if args.first == "auth" { return ok("") }
        return CommandResult(
          stdout: "", stderr: "no git remotes found", exitCode: 1, timedOut: false)
      }
      if args.prefix(2) == ["repo", "view"] { return ok("https://github.com/octo/repo\n") }
      if args.prefix(2) == ["pr", "checks"] { return ok("[]") }
      if args.contains("graphql") {
        return ok(#"{"data":{"repository":{"object":{"statusCheckRollup":null}}}}"#)
      }
      if args.prefix(2) == ["pr", "list"] {
        return ok(
          #"[{"number":9,"title":"Feature","state":"OPEN","isDraft":false,"url":"u","reviewDecision":null}]"#
        )
      }
      return ok("")
    }
  }

  override func setUp() async throws {
    try await super.setUp()
    try XCTSkipIf(sh("command -v git", in: NSTemporaryDirectory()) != 0, "git is not installed")
    let made = FileManager.default.temporaryDirectory
      .appendingPathComponent("followed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
    scratch = URL(fileURLWithPath: VCSStatusService.canonicalPath(made.path))
  }

  override func tearDown() async throws {
    if let scratch { try? FileManager.default.removeItem(at: scratch) }
    try await super.tearDown()
  }

  // MARK: Scaffold

  var runner: GitHubRunner!

  /// The branches `gh pr list` was asked about, in order.
  var pullRequestBranches: [String?] {
    runner.pullRequestLists.withLock { $0 }
  }

  func makeStatus(
    onGitHub: Bool = false, debounce: TimeInterval = 0,
    seeded: (@MainActor () -> AppServices.SeededStatuses)? = nil
  ) -> VCSStatusService {
    let status = VCSStatusService(projectStore: projects, seededStatuses: seeded)
    runner = GitHubRunner(onGitHub: onGitHub)
    status.statusResolver = WorkroomStatusResolver(runner: runner)
    status.followedProbeDebounce = debounce
    // Let go of at once: the grace a last unfollow gets has its own tests, which set it.
    status.followedUnfollowGrace = 0
    status.makeRepositoryWatcher = { [weak self] onChange in
      let watcher = RecordingWatcher(onChange: onChange)
      self?.watchers.append(watcher)
      return watcher
    }
    return status
  }

  func makeStore(_ status: VCSStatusService) -> AppStore {
    let store = AppStore(
      projectStore: projects, vcsStatus: status, terminalsSection: section,
      commitHistory: HistoryModel())
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.terminals.recordUnrecognizedTool = { _ in }
    store.terminals.recency = SwitcherRecency()
    store.terminals.sessionService = PersistentSessionService(
      probe: { _ in .unhealthy(reason: "isolated") }, ownership: { _ in .notOwned },
      retag: { _, _ in true })
    store.inspectorVisibleOverrideForTesting = true
    store.isolatesInspectorSectionForTesting = true
    store.isolatesInspectorLayoutForTesting = true
    store.activeInspectorSection = .changes
    store.historySectionCollapsed = false
    return store
  }

  func openTerminal(_ store: AppStore) async throws -> TerminalTab {
    store.newTerminalInSelectedTarget()
    let target = try XCTUnwrap(store.selectedTarget)
    guard case .standalone = target.id else { throw XCTSkip("not a standalone terminal") }
    await store.followedFolderResolved()
    return try XCTUnwrap(store.terminals.tabs(for: target).first)
  }

  /// The shell in `tab` reports `folder`; wait for its repository and status to settle.
  func cd(_ store: AppStore, _ tab: TerminalTab, _ folder: String) async throws {
    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(folder)
    await settle(store)
  }

  func settle(_ store: AppStore) async {
    await store.followedFolderResolved()
    await store.vcsStatus.followedStatusSettled()
    await store.commitHistory.awaitCurrentLoad()
  }

  func watcher(for path: String) -> RecordingWatcher? {
    watchers.last { $0.path == path }
  }

  func changedPaths(_ store: AppStore) -> [String]? {
    store.vcsStatus.status(for: store.inspectorSubject)?.changedFiles?.map(\.path)
  }

  // MARK: Repositories on disk

  @discardableResult
  func sh(_ cmd: String, in dir: String) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", cmd]
    p.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    env["GIT_AUTHOR_NAME"] = "T"
    env["GIT_AUTHOR_EMAIL"] = "t@e.com"
    env["GIT_COMMITTER_NAME"] = "T"
    env["GIT_COMMITTER_EMAIL"] = "t@e.com"
    env["PATH"] = ShellEnvironment.path()
    p.environment = env
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
    return p.terminationStatus
  }

  func folder(_ name: String) -> String {
    let path = scratch.appendingPathComponent(name).path
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
  }

  /// A git repository with one commit on `branch`, a `src` folder, and a pending edit to `a.txt`.
  func repo(_ name: String, branch: String = "main") -> String {
    let dir = folder(name)
    sh("git init -q -b \(branch) .", in: dir)
    try? FileManager.default.createDirectory(
      atPath: dir + "/src", withIntermediateDirectories: true)
    try? "x\n".write(toFile: dir + "/src/a.txt", atomically: true, encoding: .utf8)
    sh("git add -A && git commit -qm base", in: dir)
    try? "edited\n".write(toFile: dir + "/src/a.txt", atomically: true, encoding: .utf8)
    return dir
  }
}

/// The first of the tests on `FollowedRepositoryStatusTestCase`'s scaffold; the
/// `FollowedRepositoryWatch…Tests` classes have the rest, so they run on separate parallel workers.
@MainActor
final class FollowedRepositoryStatusTests: FollowedRepositoryStatusTestCase {
  // MARK: Changes and Pull Request

  /// Value: protects=Changes for a followed repository (AC 1); fails_when=a followed folder shows
  /// no status, or the repository's changes are written under the terminal's sidebar row (AC 7);
  /// why_new=#807; seam=AppStore + VCSStatusService; no_claim=the panel's rendering
  func testChangesListsTheFollowedRepositorysChangesUnderNoSidebarRow() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")

    try await cd(store, tab, root + "/src")

    XCTAssertEqual(changedPaths(store), ["src/a.txt"])
    XCTAssertNotNil(status.followedStatuses[root])
    let sid = try XCTUnwrap(store.selectedTargetID)
    XCTAssertNil(status.workroomStatuses[sid], "a terminal's row gains no changes badge")
    XCTAssertTrue(status.workroomStatuses.isEmpty)
  }

  /// Value: protects=Pull Request for a followed repository's branch (AC 1); fails_when=the PR
  /// probe never runs for a followed repository, or lands nowhere the panel reads; why_new=#807;
  /// seam=VCSStatusService (gh stubbed, git real); no_claim=the PR actions (#808)
  func testPullRequestShowsTheFollowedBranchsPullRequest() async throws {
    let status = makeStatus(onGitHub: true)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app", branch: "feature/x")

    try await cd(store, tab, root)

    let followed = try XCTUnwrap(status.status(for: store.inspectorSubject))
    XCTAssertEqual(followed.pr?.number, 9)
    XCTAssertNotNil(followed.prCheckedAt)
  }

  /// Value: protects=a save while the pull request is being read; fails_when=the watch's
  /// local-only re-read cancels the PR probe, leaving "Checking…" until a manual refresh;
  /// why_new=#807; seam=VCSStatusService; no_claim=timing of the real watch
  func testASaveWhileThePullRequestLoadsDoesNotCancelIt() async throws {
    let status = makeStatus(onGitHub: true)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app", branch: "feature/x")

    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(root)
    await store.followedFolderResolved()
    try XCTUnwrap(watcher(for: root)).onChange([root + "/src/a.txt"], false)
    await settle(store)

    XCTAssertEqual(status.status(for: store.inspectorSubject)?.pr?.number, 9)
  }

  /// Value: protects=a followed repository with no GitHub remote settling (no "Checking…" forever);
  /// fails_when=its PR check stamp stays nil; why_new=#807; seam=VCSStatusService; no_claim=CI
  func testAFollowedRepositoryWithNoGitHubRemoteSettlesWithNoPullRequest() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)

    try await cd(store, tab, repo("app"))

    let followed = try XCTUnwrap(status.status(for: store.inspectorSubject))
    XCTAssertNil(followed.pr)
    XCTAssertNotNil(followed.prCheckedAt, "the section settles as having no pull request")
  }

  /// Value: protects=the UI-test fixture's followed repositories (QA of #803); fails_when=seeded
  /// statuses stop a followed repository's probe, so Changes and Pull Request say "Checking…"
  /// forever, or a followed repository there reaches `gh`; why_new=#803 QA; seam=VCSStatusService
  /// with seeded statuses; no_claim=History (the fixture's reader), registered workrooms
  func testSeededStatusesStillProbeAFollowedRepositoryButNeverAskGitHub() async throws {
    let status = makeStatus(
      onGitHub: true,
      seeded: {
        AppServices.SeededStatuses(root: .unresolved, workroom: .unresolved, gitHubCLI: nil)
      })
    XCTAssertFalse(status.probesRepositories, "the fixture's workrooms stay seeded")
    let store = makeStore(status)
    let tab = try await openTerminal(store)

    try await cd(store, tab, repo("app", branch: "feature/x") + "/src")

    XCTAssertEqual(changedPaths(store), ["src/a.txt"])
    let followed = try XCTUnwrap(status.status(for: store.inspectorSubject))
    XCTAssertNil(followed.pr)
    XCTAssertNotNil(followed.prCheckedAt, "Pull Request settles as having none")
    XCTAssertEqual(runner.gitHubRuns.withLock { $0 }, 0, "gh never runs under seeded statuses")
  }

  /// Value: protects=History for the UI-test fixture's followed repositories (QA of #803);
  /// fails_when=the fixture's reader serves its canned commits for a real repository, or reads a
  /// fixture path (not a repository) for real; why_new=#803 QA; seam=AppServices.fixture.vcsReader;
  /// no_claim=the History panel's rendering
  func testTheFixturesReaderReadsARealRepositoryForRealAndAFixturePathCanned() throws {
    let read = try XCTUnwrap(AppServices.fixture.vcsReader)
    let root = URL(fileURLWithPath: repo("app"))
    XCTAssertEqual(try read(root).log(root: root, limit: 10).commits.map(\.summary), ["base"])

    let plain = URL(fileURLWithPath: folder("plain"))
    XCTAssertEqual(
      try read(plain).log(root: plain, limit: 10).commits.first?.summary, "Fixture commit 1")
  }

  /// Value: protects=a registered workroom's repository showing in place (AC 2); fails_when=the
  /// selection or sidebar moves, or a second, sidebar-less entry shadows the row's status;
  /// why_new=#807; seam=AppStore + VCSStatusService; no_claim=the sidebar's rendering
  func testARegisteredWorkroomsRepositoryShowsInPlace() async throws {
    let root = repo("platform")
    projects.projects = [Project(path: root, vcs: "git", workrooms: [])]
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let selected = store.selectedTargetID

    try await cd(store, tab, root + "/src")

    XCTAssertEqual(store.selectedTargetID, selected, "the selection does not move")
    guard case .followed = store.inspectorSubject else {
      return XCTFail("subject is \(store.inspectorSubject)")
    }
    let row = SidebarID.root(project: projects.projects[0].id)
    XCTAssertEqual(status.registeredSidebarID(forCanonicalRoot: root), row)
    XCTAssertEqual(status.status(for: store.inspectorSubject), status.workroomStatuses[row])
    XCTAssertEqual(changedPaths(store), ["src/a.txt"])
    XCTAssertTrue(status.followedStatuses.isEmpty)
  }

  /// Value: protects=the registered match comparing canonical paths (parent decision after #805):
  /// a workroom registered as `/var/...` while git names it `/private/var/...`; fails_when=the
  /// spelling difference makes it a second, sidebar-less entry; why_new=#807;
  /// seam=VCSStatusService; no_claim=remote workrooms (never matched)
  func testAWorkroomRegisteredByAnotherSpellingStillShowsInPlace() async throws {
    let root = repo("wr")
    let spelled = root.hasPrefix("/private/") ? String(root.dropFirst("/private".count)) : root
    try XCTSkipIf(spelled == root, "the scratch folder has no second spelling")
    projects.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [Workroom(name: "a", path: spelled, vcsName: "workroom/a", warnings: [])])
    ]
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)

    try await cd(store, tab, root)

    let row = SidebarID.workroom(project: "/p", name: "a")
    XCTAssertEqual(status.registeredSidebarID(forCanonicalRoot: root), row)
    XCTAssertEqual(status.workroomStatuses[row]?.changedFiles?.map(\.path), ["src/a.txt"])
    XCTAssertTrue(status.followedStatuses.isEmpty)
  }

  /// Value: protects=a diff opened from a followed repository reading that repository, and two
  /// repositories' same-named files staying apart; fails_when=the diff reads the terminal's folder,
  /// or repo two's `src/a.txt` re-selects repo one's tab; why_new=#807; seam=AppStore content
  /// tabs; no_claim=the diff's rendering
  func testADiffFromAFollowedRepositoryReadsThatRepository() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let one = repo("one")
    let two = repo("two")
    let target = try XCTUnwrap(store.selectedTarget)
    let file = ChangedFile(path: "src/a.txt", change: .modified)
    func focusedDiffRoot() -> String? {
      guard case .diff(let d) = store.terminals.focusedTab(for: target)?.content else { return nil }
      return d.repositoryRoot
    }

    try await cd(store, tab, one)
    store.openDiffPersistent(file, source: .gitWorktree)
    XCTAssertEqual(focusedDiffRoot(), one)

    try await cd(store, tab, two)
    store.openDiffPersistent(file, source: .gitWorktree)
    XCTAssertEqual(focusedDiffRoot(), two)
  }

  /// Value: protects=the not-a-repo state's store half (AC 5); fails_when=a folder outside any
  /// repository gets a status or a watch; why_new=#807; seam=AppStore; no_claim=the copy
  func testOutsideARepositoryThereIsNoStatusAndNoWatch() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)

    try await cd(store, tab, folder("plain"))

    XCTAssertNil(status.status(for: store.inspectorSubject))
    XCTAssertTrue(watchers.isEmpty)
    XCTAssertNil(store.heldFollowedRepository)
  }

  // MARK: Live

  /// Value: protects=an edit in the followed repository refreshing Changes, and a commit refreshing
  /// History (AC 3); fails_when=the watch's change re-reads nothing; why_new=#807;
  /// seam=VCSStatusService change handler (the watch's delivery); no_claim=FSEvents itself
  func testAnEditRefreshesChangesAndACommitRefreshesHistory() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    let watch = try XCTUnwrap(watcher(for: root))

    try "new\n".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
    watch.onChange([root + "/b.txt"], false)
    await settle(store)
    XCTAssertEqual(Set(changedPaths(store) ?? []), ["src/a.txt", "b.txt"])

    let before = store.commitHistory.commits.count
    sh("git add -A && git commit -qm second", in: root)
    watch.onChange([root + "/.git/refs/heads/main"], false)
    await settle(store)
    XCTAssertEqual(changedPaths(store), [])
    XCTAssertEqual(store.commitHistory.commits.count, before + 1, "History re-reads the log")
  }

  /// Value: protects=the watch's lifetime (AC 4), refcounted across windows; fails_when=a second
  /// window's leaving stops the first's watch, or the last one leaving keeps it (and its status);
  /// why_new=#807; seam=AppStore + VCSStatusService; no_claim=the daemon's subscription
  func testWatchingLastsWhileSomeWindowFollowsTheRepository() async throws {
    let status = makeStatus()
    let first = makeStore(status)
    let second = makeStore(status)
    let root = repo("app")
    let firstTab = try await openTerminal(first)
    try await cd(first, firstTab, root)
    let secondTab = try await openTerminal(second)
    try await cd(second, secondTab, root + "/src")
    let watch = try XCTUnwrap(watcher(for: root))
    XCTAssertEqual(watchers.filter { $0.path == root }.count, 1, "one watch for both windows")

    try await cd(first, firstTab, folder("elsewhere"))
    XCTAssertFalse(watch.stopped, "the other window still follows it")
    XCTAssertNotNil(status.followedStatuses[root])

    second.selectedTargetID = nil
    XCTAssertTrue(watch.stopped, "no window follows it any more")
    XCTAssertNil(status.followedStatuses[root])
    XCTAssertFalse(status.isFollowing(root))
  }

  /// Value: protects=a deleted or moved repository falling back to not-a-repo (AC 6);
  /// fails_when=its stale status or an error stays on screen; why_new=#807; seam=AppStore +
  /// VCSStatusService; no_claim=the copy
  func testADeletedRepositoryFallsBackToNotARepository() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root + "/src")
    let watch = try XCTUnwrap(watcher(for: root))

    try FileManager.default.moveItem(atPath: root, toPath: root + "-moved")
    watch.onChange([], true)
    await settle(store)

    guard case .followed(let followed) = store.inspectorSubject else {
      return XCTFail("subject is \(store.inspectorSubject)")
    }
    XCTAssertNil(followed.repository)
    XCTAssertNil(status.status(for: store.inspectorSubject))
    XCTAssertTrue(watch.stopped)
    XCTAssertTrue(status.followedStatuses.isEmpty)
  }

  /// Value: protects=the header's branch following a `git switch` without a `cd` (parent decision
  /// after #805), from the watch and from a finished command; fails_when=the branch stays stale;
  /// why_new=#807; seam=AppStore; no_claim=the header's rendering
  func testASwitchedBranchIsReReadWithoutACd() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    let watch = try XCTUnwrap(watcher(for: root))

    sh("git switch -q -c topic", in: root)
    watch.onChange([root + "/.git/HEAD"], false)
    await settle(store)
    guard case .followed(let afterWatch) = store.inspectorSubject else { return XCTFail() }
    XCTAssertEqual(afterWatch.repository?.branch, "topic")

    // A finished command re-reads nothing while the live watch covers the repository (#812 perf):
    // the watch's own report of the switch is what re-reads it.
    await store.vcsStatus.followedWatchesSettled()
    sh("git switch -q main", in: root)
    try XCTUnwrap(store.terminals.surface(tab)).onEvent?(.commandFinished(0))
    await settle(store)
    guard case .followed(let afterCommand) = store.inspectorSubject else { return XCTFail() }
    XCTAssertEqual(afterCommand.repository?.branch, "topic", "the command alone runs no git")
    watch.onChange([root + "/.git/HEAD"], false)
    await settle(store)
    guard case .followed(let afterSwitch) = store.inspectorSubject else { return XCTFail() }
    XCTAssertEqual(afterSwitch.repository?.branch, "main")
  }

  /// Value: protects=Files staying on a browsed folder across a re-read of the repository (#809
  /// meets #807); fails_when=a save or a finished command snaps Files back; why_new=#807;
  /// seam=AppStore; no_claim=the breadcrumb's rendering
  func testAReReadKeepsTheFolderFilesIsBrowsing() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root + "/src")
    store.browseFiles(toSegment: 0)
    let browse = try XCTUnwrap(store.filesBrowse)

    try XCTUnwrap(watcher(for: root)).onChange([root + "/src/a.txt"], false)
    try XCTUnwrap(store.terminals.surface(tab)).onEvent?(.commandFinished(0))
    await settle(store)

    XCTAssertEqual(store.filesBrowse, browse)
  }

  /// Value: protects=a `git init` in the followed folder, with no `cd`, making it a repository
  /// (adversarial review of #805, finding 2); fails_when=the folder stays not-a-repo;
  /// why_new=#807; seam=AppStore; no_claim=the watch
  func testAGitInitIsPickedUpAfterTheCommandFinishes() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let plain = folder("plain")
    try await cd(store, tab, plain)

    sh("git init -q -b main .", in: plain)
    try XCTUnwrap(store.terminals.surface(tab)).onEvent?(.commandFinished(0))
    await settle(store)

    guard case .followed(let followed) = store.inspectorSubject else { return XCTFail() }
    XCTAssertEqual(followed.repository?.root, plain)
    XCTAssertTrue(status.isFollowing(plain))
  }
}
