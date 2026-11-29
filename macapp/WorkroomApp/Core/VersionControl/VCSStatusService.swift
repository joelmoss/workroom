import Foundation
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS

/// Every workroom's VCS and CI status (issue #24), one for the whole app: the status every window
/// shows, the sweep that refreshes it, `gh`'s availability, and the commits and writes in flight
/// against each project, which every window's read lanes stand clear of.
///
/// Best-effort / "last checked", NOT real-time: statuses refresh on load, on app focus (via reload),
/// on selection (debounced), and never via a file watcher in Phase 1. The fan-out across all
/// workrooms is bounded (so 50 workrooms don't fork 50 git + 50 gh processes at once); CI is a
/// second, slower stage that never blocks the dirty dot, and is gated by a much longer TTL than the
/// local git probe. Several lanes (this sweep, and each window's `scheduleSelectedStatusRefresh` and
/// `handleWorkroomFileChange` in `AppStore+WorkroomStatus`) can all read the same project
/// concurrently, and nothing orders their RESULTS — a slow probe still lands after a faster one that
/// read the tree later — so `WorkingStatusResolver.resolve(location:)` stamps each read's completion
/// and `mergeLocalStatus` drops a result stamped earlier than the one already recorded.
///
/// The probes that follow a window's selection stay with that window. Each window registers here
/// (`register`) so that what it caches from a status, the toolbar's branch name and an open diff
/// tab's change kind, is settled by every merge, whichever lane made it.
///
/// Production builds every window's store with `.shared`; tests build an isolated `AppStore()` with
/// its own, over its own `ProjectStore`.
@MainActor
@Observable
// `ObservableObject` only so views can take it as an `@EnvironmentObject`, as they take the store;
// Observation tracks the reads.
final class VCSStatusService: ObservableObject {
  static let shared = VCSStatusService(projectStore: .shared)

  fileprivate static let localStatusTTL: TimeInterval = 15  // git dirty/changed-files
  fileprivate static let ciStatusTTL = GitHubCIResultCache.defaultTTL  // gh CI (network)
  // The `gh auth status` TTL lives in `GitHubAuthCache`, which owns that probe's freshness outright.
  static let localConcurrency = 5
  static let ciConcurrency = 2

  /// The projects whose status this is.
  @ObservationIgnored let projectStore: ProjectStore
  /// The services' seeded statuses (the UI-test fixture's), read once: the process chooses its
  /// services before any window exists.
  @ObservationIgnored private let seededStatuses: (@MainActor () -> AppServices.SeededStatuses)?

  init(
    projectStore: ProjectStore,
    seededStatuses: (@MainActor () -> AppServices.SeededStatuses)? = AppServices.current
      .seededStatuses
  ) {
    self.projectStore = projectStore
    self.seededStatuses = seededStatuses
    let ciResultCache = GitHubCIResultCache()
    self.ciResultCache = ciResultCache
    statusResolver = WorkroomStatusResolver(ciCache: ciResultCache)
    observeRegisteredPaths()
  }

  // MARK: Status

  /// Per-project resolved root branch labels, hydrated asynchronously after each load (see
  /// `WorkroomLifecycle.resolveBranches`). Absent ⇒ the root row shows a dim "root" until resolved.
  ///
  /// This and the other status collections are computed over private stored ones so that a write
  /// which changes nothing notifies no one: `@Observable` skips an equal whole-value assignment, but
  /// an in-place write (`workroomStatuses[sid] = s`, `insert(_:)`) to a stored property always
  /// notifies. The setter makes every write the first kind, as `AppStore`'s forwarding proxies once
  /// did; a status sweep that finds nothing new must not redraw the sidebar.
  var rootRefs: [Project.ID: RootRef] {
    get { storedRootRefs }
    set { storedRootRefs = newValue }
  }
  private var storedRootRefs: [Project.ID: RootRef] = [:]

  /// How `projectID`'s root shows its branch, the placeholder while it is unresolved.
  func rootPresentation(for projectID: Project.ID) -> RootPresentation.Style {
    RootPresentation.make(rootRefs[projectID] ?? .unresolved)
  }

  /// Per-workroom (and per-root) VCS + CI status driving the ambient badges and the Changes panel
  /// (issue #24), keyed by `SidebarID`. Resolved app-side, best-effort/"last checked". Shared so two
  /// windows showing the same workroom report a consistent badge and don't double the probes.
  /// Deliberately NOT persisted. Hydrated after each load, on selection, and on focus.
  var workroomStatuses: [SidebarID: WorkroomStatus] {
    get { storedWorkroomStatuses }
    set { storedWorkroomStatuses = newValue }
  }
  private var storedWorkroomStatuses: [SidebarID: WorkroomStatus] = [:]

  /// The status of each repository an inspector follows (#807) that no workroom or project root
  /// is, keyed by its canonical root (`VCSStatusService.canonicalPath`). Kept apart from
  /// `workroomStatuses` so a terminal's sidebar row never gains a badge. Present only while some
  /// window follows the repository.
  var followedStatuses: [String: WorkroomStatus] {
    get { storedFollowedStatuses }
    set { storedFollowedStatuses = newValue }
  }
  private var storedFollowedStatuses: [String: WorkroomStatus] = [:]
  /// The last-known status of the repositories followed most recently and let go of since (QA
  /// round 2 of #803): what a revisit shows at once while its fresh probe runs. Data only; it
  /// never makes a repository followed, watched or writable. Each keeps its first
  /// `recalledFileCap` changed files and a count of the rest (#812): what Changes shows of it at
  /// once, until the fresh probe brings the whole list.
  @ObservationIgnored var recentFollowedStatuses = RecentRepositoryCache<WorkroomStatus>(
    prepare: { $0.recalled(keepingFiles: VCSStatusService.recalledFileCap) })
  /// How many changed files a recalled status keeps: as many as Changes draws (`renderCap`).
  nonisolated static let recalledFileCap = 200
  /// Who follows which repository, and its watches (`VCSStatusService+Followed.swift`).
  @ObservationIgnored var followedRepositories: [String: FollowedRepositoryHold] = [:]
  /// The followed repositories with a commit in flight, by canonical root: what `committingTargets`
  /// is for a sidebar row (#808).
  var committingFollowedRoots: Set<String> {
    get { storedCommittingFollowedRoots }
    set { storedCommittingFollowedRoots = newValue }
  }
  private var storedCommittingFollowedRoots: Set<String> = []
  /// The followed repositories whose registration came back empty (git couldn't say which
  /// repository a linked worktree belongs to), by canonical root: nothing writes to them, so no
  /// action is offered for them, until a retry registers them (review of #808, finding 5; lane B
  /// review M1).
  var unregisteredFollowedRoots: Set<String> {
    get { storedUnregisteredFollowedRoots }
    set { storedUnregisteredFollowedRoots = newValue }
  }
  private var storedUnregisteredFollowedRoots: Set<String> = []
  /// Resolves a followed repository's registration (`followedRegistration(root:)`). A seam for
  /// tests.
  @ObservationIgnored var resolveFollowedRegistration:
    @Sendable (String) async -> RepositoryRouter.Registration? = {
      await VCSStatusService.followedRegistration(root: $0)
    }
  /// Wait before retrying a followed repository's registration that came back empty `streak` times
  /// in a row: the folder resolve's backoff (`FollowedFolderTracker.retryDelay`), 2 s doubling to
  /// 60 s. A seam for tests.
  @ObservationIgnored var followedRegistrationRetryWait: @Sendable (_ streak: Int) async -> Void = {
    streak in
    try? await Task.sleep(for: FollowedFolderTracker.retryDelay(streak))
  }
  /// The router releases in flight, chained in order (`releaseFollowed`).
  @ObservationIgnored var followedRelease: Task<Void, Never>?
  /// The linked-worktree git-directory watches being set up (`startWatching`), by hold, each until
  /// it lands.
  @ObservationIgnored var followedWatchSetups: [UUID: Task<Void, Never>] = [:]
  /// Whether a followed repository's `.git` is a file (a linked worktree's, naming a git directory
  /// elsewhere): a stat, which a stalled network mount blocks, so it runs off the main actor under
  /// `followedStatTimeout` (Codex on #812). A seam for tests.
  @ObservationIgnored var followedGitFileStat: @Sendable (String) -> Bool = {
    VCSStatusService.gitDirectoryIsOutsideTree($0)
  }
  /// How long `followedGitFileStat` may take before the watch setup goes on without it.
  @ObservationIgnored var followedStatTimeout: TimeInterval = 3
  /// Makes a watch on a followed repository's tree, or on a linked worktree's git directory. The
  /// host file watcher in the app; tests record it and drive the change handler themselves.
  @ObservationIgnored var makeRepositoryWatcher:
    @MainActor (@escaping @MainActor ([String], Bool) -> Void) -> any RepositoryWatching = {
      HostFileWatcher(onChange: $0)
    }
  /// How long a followed repository's full probe waits before it forks `git` and `gh`: the selected
  /// workroom's coalesce window, so arrow-keying past terminals in other repositories probes none of
  /// them (review of #807, finding 5). Tests set 0.
  @ObservationIgnored var followedProbeDebounce: TimeInterval = 0.3
  /// How long the last window's unfollow keeps a followed repository's watch and status before
  /// letting go of them, so focus moving between panes in two repositories re-follows for free.
  /// Never its writes: those end at the unfollow. 0 lets go at once. A seam for tests.
  @ObservationIgnored var followedUnfollowGrace: TimeInterval = 10
  /// The status reads of each followed repository, by root: one in flight at a time, since the
  /// daemon can't cancel one (`followedRead`).
  @ObservationIgnored var followedReads: [String: FollowedStatusReads] = [:]
  /// Reads a followed repository's working status. A seam for tests, which count the reads.
  @ObservationIgnored var readFollowedWorkingStatus:
    @Sendable (WorkroomStatusResolver, StatusWorkItem?, String) async -> WorkroomStatus = {
      await VCSStatusService.readWorkingStatus($0, item: $1, path: $2)
    }
  /// The home folder, canonical, which no followed repository's tree watch covers
  /// (`HostFileWatcher.isTooBroadToWatch`). A seam for tests.
  @ObservationIgnored var watchHome: String = VCSStatusService.canonicalPath(NSHomeDirectory())
  /// Resolves a registered path's symlinks (`canonicalPath`) while the registered-path index is
  /// built, off the main actor under `registeredPathTimeout`. A seam for tests, which count it or
  /// stall it.
  @ObservationIgnored var canonicalise: @Sendable (String) -> String = {
    VCSStatusService.canonicalPath($0)
  }
  /// How long one registered path's `realpath` may take before the index takes its literal path.
  @ObservationIgnored var registeredPathTimeout: TimeInterval = 3
  /// The registered project roots and local workrooms by canonical path, as last built
  /// (`rebuildRegisteredIndex`), so a status read never touches the file system. Observed: a
  /// rebuild landing moves what a followed repository's sections and actions read.
  var registeredIndex: RegisteredPathIndex?
  /// The index build in flight, the latest asked for, and the project list and generation it is
  /// for.
  @ObservationIgnored var registeredIndexBuild:
    (projects: [Project], generation: Int, task: Task<Void, Never>)?
  /// The generation of the latest index build asked for: only that build lands.
  @ObservationIgnored var registeredIndexGeneration = 0
  /// How many index builds in a row left a registered path's `realpath` timed out: what spaces out
  /// their retries (`registeredIndexRetryWait`).
  @ObservationIgnored var registeredIndexTimeouts = 0
  /// The wait before rebuilding an index that left a path timed out.
  @ObservationIgnored var registeredIndexRetry: Task<Void, Never>?
  /// Wait before rebuilding an index whose last `streak` builds left a path timed out: the
  /// followed-folder backoff (`FollowedFolderTracker.retryDelay`), 2 s doubling to 60 s. A seam for
  /// tests.
  @ObservationIgnored var registeredIndexRetryWait: @Sendable (_ streak: Int) async -> Void = {
    streak in
    try? await Task.sleep(for: FollowedFolderTracker.retryDelay(streak))
  }
  /// The followed repositories re-routed while a commit held their read lanes off
  /// (`rerouteFollowed`), by the shared location committing: probed as soon as the last commit
  /// there ends, so a section never waits on a watch event to leave "Checking…".
  @ObservationIgnored var followedRootsAwaitingCommit: [RepositoryLocation: Set<String>] = [:]
  /// The followed repositories whose follow waits on the registered-path index
  /// (`followAwaitsIndex`): re-routed, so seeded and probed, once it is for the current projects.
  @ObservationIgnored var followedRootsAwaitingIndex: Set<String> = []

  /// Whether the GitHub CLI is usable for the PR/CI probes (machine-global). Optimistic default so
  /// no warning flashes before the first check; refreshed by `refreshGitHubCLI`. Drives the Pull
  /// Request section's warning and gates the `gh` probes when not available.
  var githubCLIStatus: GitHubCLIStatus = .available

  /// Owns the `gh auth status` probe: its freshness clock AND its single-flight, so N windows share
  /// one `gh` and the staleness check can't interleave with the write the way a bare timestamp on
  /// this class did. `githubCLIStatus` above is the SwiftUI-observable mirror of what it decided.
  ///
  /// A `var` purely so tests can swap in an instance with millisecond TTLs; production never
  /// reassigns it.
  var ghAuthCache = GitHubAuthCache()
  /// Commit-keyed CI facts shared by windows, with the same five-minute lifetime as the sweep.
  let ciResultCache: GitHubCIResultCache

  /// Owns the `git --version` probe: its freshness clock AND its single-flight, so N windows share
  /// one probe rather than racing two. `vcsToolReport` on `AppStore` mirrors what
  /// this decided (per-window, since `apply(projects)` runs per-window even though the underlying
  /// facts are machine-wide).
  ///
  /// A `var` for the same reason `ghAuthCache` is: tests swap in an instance with millisecond TTLs;
  /// production never reassigns it.
  var vcsToolVersionCache = VCSToolVersionCache()

  /// Target ids of workrooms whose create process is still running, which every probe stands clear
  /// of (`isCreating`). Held here, where every lane reads it; `WorkroomLifecycle.creatingWorkrooms`,
  /// which writes it, is this set.
  var creatingWorkrooms: Set<TerminalTarget.ID> {
    get { storedCreatingWorkrooms }
    set { storedCreatingWorkrooms = newValue }
  }
  private var storedCreatingWorkrooms: Set<TerminalTarget.ID> = []

  /// Sidebar rows with a commit in flight, for the per-row button state.
  ///
  /// App-wide for the reason `creatingWorkrooms` is shared: `AppStore` is per WINDOW, but
  /// `RepositoryWriteGate` and the `index.lock` contention it exists to prevent are per PROCESS. Held
  /// on the window's own store, a second window's 15s sweep, FSEvents lane and Refresh button all saw
  /// an empty set and kept probing a repo mid-write.
  var committingTargets: Set<SidebarID> {
    get { storedCommittingTargets }
    set { storedCommittingTargets = newValue }
  }
  private var storedCommittingTargets: Set<SidebarID> = []

  /// How many commits are in flight against each project root, which is what the read lanes actually
  /// have to stand clear of.
  ///
  /// Keyed by project root, not by row: the gate serializes on the project root, and a git worktree's
  /// index and refs live in the MAIN repo — so a commit in workroom A contends with a status probe of
  /// workroom B of the same project, which a per-row check waved straight through. Counted rather than
  /// a `Set` because the app's premise is N parallel workrooms, so two of one project can legitimately
  /// commit at once and the first to finish must not clear the other's suppression.
  var committingProjectRoots: [RepositoryLocation: Int] {
    get { storedCommittingProjectRoots }
    set { storedCommittingProjectRoots = newValue }
  }
  private var storedCommittingProjectRoots: [RepositoryLocation: Int] = [:]

  /// How many writes (commit, fetch, push, or pull) are in flight against each project root,
  /// across every window. Checked by the write ACTIONS THEMSELVES before starting — not just
  /// by read lanes — so a second write on the same project root is refused outright rather than
  /// queuing into `RepositoryWriteGate` and possibly racing a live one past its wedge-detection
  /// ceiling (VCS-foundation eng-review: the gate's `maxChainWait` self-heal is far shorter than
  /// fetch/pull's own timeouts, so two windows could otherwise both queue a write and run them
  /// concurrently on the shared `.git`). Distinct from `committingProjectRoots`, which exists for
  /// a different reason (suppressing READ lanes during a commit specifically) and keeps its own
  /// narrower role unchanged; this counter is the umbrella that all four write kinds share.
  var writingProjectRoots: [RepositoryLocation: Int] {
    get { storedWritingProjectRoots }
    set { storedWritingProjectRoots = newValue }
  }
  private var storedWritingProjectRoots: [RepositoryLocation: Int] = [:]

  /// The resolvers every lane reads through. `var` (not `let`) so tests can inject one with a mock
  /// command runner.
  var statusResolver: WorkroomStatusResolver
  /// The in-flight sweep, cancelled and replaced by the next one so a slow sweep can't write stale
  /// values over a newer one.
  var statusSweepTask: Task<Void, Never>?

  // MARK: Windows

  /// The windows that cache what a local status says, in the order they registered.
  @ObservationIgnored private var windows = WeakList<any VCSStatusWindow>()

  /// The version-control status of what an inspector is about: what its Changes and Pull Request
  /// sections, and the indicators beside them, show. A workroom or a project root resolves to its
  /// own entry in `workroomStatuses`; a project's header row is no working copy, so it has none.
  func status(for subject: InspectorSubject) -> WorkroomStatus? {
    switch subject {
    case .target(let sid): return sid.isStatusable ? workroomStatuses[sid] : nil
    case .followed(let followed):
      guard let root = followed.repository?.root else { return nil }
      return status(forFollowedRoot: root)
    case .nothing: return nil
    }
  }

  /// The status a version-control action reads: a row's, or a followed repository's own.
  func status(for target: VCSActionTarget) -> WorkroomStatus? {
    switch target {
    case .row(let sid): return sid.isStatusable ? workroomStatuses[sid] : nil
    case .followed(let root): return followedStatuses[root]
    }
  }

  /// Hand `window` every local status merged while it lives. Idempotent.
  func register(_ window: any VCSStatusWindow) {
    windows.insert(window)
  }

  // MARK: Work items

  struct StatusWorkItem: Sendable, Equatable {
    let sid: SidebarID
    let path: String
    /// The project root. Equals `path` for the root row; for a workroom it's the parent project's
    /// path — the shared repository its writes are keyed by.
    let projectRoot: String
    let location: RepositoryLocation?

    init(
      sid: SidebarID, path: String, projectRoot: String,
      location: RepositoryLocation? = nil
    ) {
      self.sid = sid
      self.path = path
      self.projectRoot = projectRoot
      self.location = location ?? RepositoryRouter.shared.localLocation(for: path)
    }

    func resolvedLocation() async throws -> RepositoryLocation {
      if let location { return location }
      return try await RepositoryLocation.local(path)
    }

    var permitsLocalAccess: Bool { location == nil || location?.host == .local }
    /// Whether GitHub status may be read for, or written through, this item: a local one, or a
    /// remote one registered with a GitHub identity (`gh` stays on this Mac — only the repository's
    /// NAME comes from the registration). A remote item without one is still refused.
    var permitsGitHubAccess: Bool {
      permitsLocalAccess
        || location.flatMap { RepositoryRouter.shared.entry(for: $0)?.github } != nil
    }
    var sharedLocation: RepositoryLocation? {
      location.flatMap { RepositoryRouter.shared.entry(for: $0)?.sharedLocation }
    }
  }

  /// Every root + workroom as a status work item.
  func statusWorkItems() -> [StatusWorkItem] {
    var items: [StatusWorkItem] = []
    for p in projectStore.projects {
      items.append(
        StatusWorkItem(sid: .root(project: p.id), path: p.path, projectRoot: p.path))
      // A remote workroom's path is not a path on this Mac: a reachable one is probed on its host,
      // and any other has nothing to probe.
      for w in p.workrooms where w.isRemote {
        if let item = remoteStatusWorkItem(w, in: p) { items.append(item) }
      }
      for w in p.workrooms where !w.isRemote {
        items.append(
          StatusWorkItem(
            sid: .workroom(project: p.id, name: w.name), path: w.path, projectRoot: p.path))
      }
    }
    return items
  }

  /// `sid`'s work item, or nil when it names no live root or workroom (or a remote one this app
  /// can't reach). The commit sheet needs a row's path to open against it.
  func selectedStatusWorkItem(for sid: SidebarID) -> StatusWorkItem? {
    switch sid {
    case .root(let path):
      guard let p = projectStore.project(at: path) else { return nil }
      return StatusWorkItem(sid: sid, path: p.path, projectRoot: p.path)
    case .workroom(let path, let name):
      guard let p = projectStore.project(at: path),
        let w = p.workrooms.first(where: { $0.id == name })
      else { return nil }
      // A remote workroom's item is on its host. One this app can't reach has none, which also
      // makes `targetExists` false, so commits, PR actions and late status merges skip it.
      if w.isRemote { return remoteStatusWorkItem(w, in: p) }
      return StatusWorkItem(sid: sid, path: w.path, projectRoot: p.path)
    case .project, .creation, .standalone, .terminalGroup, .agents:
      // A standalone terminal has no version control (ADR 0077).
      return nil
    }
  }

  /// Whether `sid` still maps to a live root/workroom. A status sweep captures its work-list up
  /// front, so a workroom can be deleted before its (slow) probe lands — without this guard the
  /// merge would write a ghost entry into `workroomStatuses` for a target that no longer exists.
  func targetExists(_ sid: SidebarID) -> Bool {
    selectedStatusWorkItem(for: sid) != nil
  }

  /// A reachable remote workroom's item (#253): read via its daemon at its location on its host,
  /// and its own shared root there (`RemoteWorkrooms.registrations`).
  private func remoteStatusWorkItem(_ w: Workroom, in p: Project) -> StatusWorkItem? {
    guard let host = w.reachableHost,
      let location = try? RepositoryLocation.remote(host: host, path: w.path)
    else { return nil }
    return StatusWorkItem(
      sid: .workroom(project: p.id, name: w.name), path: w.path, projectRoot: w.path,
      location: location)
  }

  // MARK: The sweep

  /// Sweep every workroom's status. Cancels any in-flight sweep so a slow one can't write stale
  /// values over a newer one. `force` ignores the TTLs (e.g. a manual refresh). Two stages:
  /// fast local git first, then the slow `gh` CI pass — so the dirty dots land immediately.
  func refreshWorkroomStatuses(force: Bool = false) {
    // Seeded statuses never shell out to git/gh — keep them (and let the manual Refresh button
    // re-apply them rather than wipe them to "unknown").
    if !probesRepositories {
      seedStatuses()
      return
    }
    statusSweepTask?.cancel()
    let resolver = statusResolver
    let now = Date()
    let localTTL = Self.localStatusTTL
    let ciTTL = Self.ciStatusTTL
    let localItems = statusWorkItems().filter { item in
      // Never sweep a workroom whose setup is still writing its worktree (issue: create-time FSEvents
      // storm) — even on `force`. Its status is refreshed once, post-setup, by `createWorkroom`.
      // Covers every window's create, since `creatingWorkrooms` is shared.
      if isCreating(item.sid) { return false }
      // Nor one whose PROJECT has a commit in flight — see `isCommittingProject`. Also honoured on
      // `force`, because a manual Refresh during a long hook races the write just as readily as the
      // timer does.
      if isCommittingProject(item.sharedLocation) { return false }
      guard !force else { return true }
      guard let checked = workroomStatuses[item.sid]?.lastChecked else { return true }
      return now.timeIntervalSince(checked) >= localTTL
    }
    // `.utility` so this background sweep yields CPU to a mounting terminal surface + its login shell.
    statusSweepTask = Task(priority: .utility) { [weak self] in
      guard let self else { return }
      let interval = LaunchSignposts.begin("Workroom status sweep")
      defer { LaunchSignposts.end("Workroom status sweep", interval) }
      await self.runLocalSweep(localItems, resolver: resolver, cap: Self.localConcurrency)
      if Task.isCancelled { return }
      // Guard the network stage: if `gh` isn't installed/authenticated, skip the whole CI sweep
      // rather than spawn a `gh` per dirty workroom only to have each fail.
      await self.refreshGitHubCLI(resolver: resolver, force: force)
      if Task.isCancelled { return }
      guard self.githubCLIStatus == .available else { return }
      let ciItems = self.statusWorkItems().filter { item in
        guard let s = self.workroomStatuses[item.sid], s.dirty != nil, s.failure == nil
        else {
          return false
        }
        guard !force else { return true }
        guard let c = s.ciCheckedAt else { return true }
        return now.timeIntervalSince(c) >= ciTTL
      }
      if Task.isCancelled { return }
      // A followed repository no row reads (#807) has no item above: its CI and pull request
      // re-read on the same TTL, so CI finishing or a pull request merging elsewhere reaches it
      // (Codex on #812). Its local status is its watch's.
      for (root, s) in self.followedStatuses where s.dirty != nil && s.failure == nil {
        if !force, let c = s.ciCheckedAt, now.timeIntervalSince(c) < ciTTL { continue }
        self.refreshFollowedStatus(root, gitHub: true)
      }
      await self.runCISweep(ciItems, resolver: resolver, cap: Self.ciConcurrency, force: force)
    }
  }

  /// Mirror the `gh` verdict onto the observable service so the warning + probe guards reflect
  /// whether `gh` is usable. Freshness, single-flight and the `force` contract all belong to
  /// `GitHubAuthCache`; this function only decides whether to paint what it says. No-ops in fixture
  /// mode (the fixture seeds the status directly).
  ///
  /// **This is the one status mutation that happens INSIDE an awaited function**, so the callers' own
  /// `Task.isCancelled` checks run too late to protect it — the guard has to live here. It was
  /// missing, and that was the false, sticky "GitHub CLI not signed in": a superseded sweep or a
  /// workroom switched mid-probe SIGKILLs the `gh` child, `StatusCommandRunner`'s non-throwing
  /// continuation still hands back `exitCode: 9` with empty stdout, and the classifier read that as a
  /// logout. Publishing it also stamped the freshness clock, so the staleness gate turned every lane
  /// that would have healed the value into an early return for a full minute — the wrong answer
  /// suppressing its own repair, escapable only via the Refresh button's `force`.
  ///
  /// The tempting instinct — "gh's auth state is machine-global, so record it even from a cancelled
  /// task" — is wrong: a cancelled probe holds no fact at all. A `nil` here means the same thing (the
  /// probe told us nothing and there was no prior verdict), so leave the mirror alone in both cases.
  func refreshGitHubCLI(resolver: WorkroomStatusResolver, force: Bool = false) async {
    if !probesRepositories { return }
    guard let status = await ghAuthCache.status(force: force, resolver: resolver.gitHub)
    else { return }
    if Task.isCancelled { return }
    githubCLIStatus = status
  }

  /// Bounded fan-out: at most `cap` local probes in flight; refill as each completes.
  private func runLocalSweep(_ items: [StatusWorkItem], resolver: WorkroomStatusResolver, cap: Int)
    async
  {
    guard !items.isEmpty else { return }
    let working = resolver.working
    await withTaskGroup(of: (StatusWorkItem, WorkroomStatus).self) { group in
      var idx = 0
      let initial = min(cap, items.count)
      while idx < initial {
        let item = items[idx]
        idx += 1
        group.addTask {
          (
            item,
            await working.resolve(item: item)
          )
        }
      }
      while let (item, fresh) = await group.next() {
        if Task.isCancelled { break }
        if selectedStatusWorkItem(for: item.sid) == item { mergeLocalStatus(fresh, into: item.sid) }
        if idx < items.count {
          let item = items[idx]
          idx += 1
          group.addTask {
            (
              item,
              await working.resolve(item: item)
            )
          }
        }
      }
    }
  }

  private func runCISweep(
    _ items: [StatusWorkItem], resolver: WorkroomStatusResolver, cap: Int, force: Bool
  )
    async
  {
    var services: [(StatusWorkItem, RepositoryGitHub)] = []
    // One repository lookup per PROJECT, shared by all its workrooms — and the whole answer, not just
    // a found repo: a `keepPrior` blip must reach every workroom's CI probe or the project's badges
    // blank. (Each workroom has its own `RepositoryGitHub`, so its per-instance lookup cannot span
    // them.)
    var repositories: [RepositoryLocation: GitHubRepositoryResolution] = [:]
    for item in items where item.permitsGitHubAccess {
      if Task.isCancelled { return }
      do {
        let location = try await item.resolvedLocation()
        let service = try await RepositoryRouter.shared.gitHub(for: location, resolver: resolver)
        let key = service.context.sharedLocation ?? service.context.location
        if repositories[key] == nil { repositories[key] = await service.repository() }
        services.append((item, service))
      } catch { continue }
    }
    let branches = workroomStatuses.mapValues(\.branchForCI)
    await withTaskGroup(of: (StatusWorkItem, CIStatusSnapshot).self) { group in
      var index = 0
      func enqueue() {
        guard index < services.count else { return }
        let (item, service) = services[index]
        index += 1
        let branch = branches[item.sid] ?? nil
        let key = service.context.sharedLocation ?? service.context.location
        let repository = repositories[key]
        group.addTask {
          (item, await service.ciSnapshot(branch: branch, repository: repository, force: force))
        }
      }
      for _ in 0..<min(cap, services.count) { enqueue() }
      while let (item, result) = await group.next() {
        if Task.isCancelled { break }
        if selectedStatusWorkItem(for: item.sid) == item {
          applyCIStatus(result.resolution, to: item.sid, checkedAt: result.checkedAt)
        }
        enqueue()
      }
    }
  }

  // MARK: Seeded statuses

  /// Whether statuses, branches and history come from probing the repositories, rather than the
  /// services' seeded statuses (the UI-test fixture's, whose paths are not repositories).
  var probesRepositories: Bool { seededStatuses == nil }

  /// Put the services' seeded statuses on the first project's root and first workroom, so the
  /// Changes inspector is exercisable hermetically — the fixture paths aren't real repos, so the
  /// live probe would only ever report "unknown". No-ops when the services probe instead.
  func seedStatuses() {
    guard let seededStatuses, let project = projectStore.projects.first else {
      return
    }
    let seed = seededStatuses()
    workroomStatuses[.root(project: project.path)] = seed.root
    if let workroom = project.workrooms.first {
      workroomStatuses[.workroom(project: project.path, name: workroom.name)] = seed.workroom
    }
    // Seed here — not only at load — because this runs again on the manual Refresh button, and
    // `refreshGitHubCLI` no-ops when statuses are seeded, so a re-seed is the only thing that can
    // restate the value. Left alone when there is none, so the optimistic `.available` default
    // stands and every existing fixture test still sees no warning.
    if let gitHubCLI = seed.gitHubCLI { githubCLIStatus = gitHubCLI }
  }

  // MARK: Merging results

  /// The worst-status child of a project (root + workrooms), for the collapsed project row's
  /// aggregate badge. nil when nothing needs attention (all clean / unresolved).
  func aggregateStatus(forProject projectPath: String) -> WorkroomStatus? {
    guard let p = projectStore.project(at: projectPath) else { return nil }
    var sids: [SidebarID] = [.root(project: p.id)]
    sids += p.workrooms.map { SidebarID.workroom(project: p.id, name: $0.name) }
    let worst = sids.compactMap { workroomStatuses[$0] }
      .max(by: { $0.aggregateWeight < $1.aggregateWeight })
    guard let worst, worst.aggregateWeight > 0 else { return nil }
    return worst
  }

  /// Merge a fresh local result into the stored snapshot, preserving the (separately-resolved)
  /// CI fields so a local refresh never wipes the CI badge.
  /// Ordering comes from `fresh.localReadAt`, which `WorkingStatusResolver.resolve(location:)` stamps
  /// when the read FINISHED. Deliberately not a caller-supplied invocation time: a read can queue for
  /// a while before it observes anything, so invocation time would call a probe older when it
  /// actually saw a later tree. A result with no stamp (a hand-built status in a test)
  /// cannot be ordered, so it merges.
  ///
  /// The five local lanes (this file's sweep, selection refresh, post-commit refresh, file-watcher
  /// refresh, and the post-create probe) cancel-and-replace within themselves but are NOT ordered
  /// against each other, so a slow probe routinely lands after a faster one that read the tree later.
  /// Ordering on merge time cannot fix that — by then both results exist and the timestamps say
  /// nothing about which tree each one saw. So the ordering lives here, on the read: a result whose
  /// read began before the recorded one's is dropped. That is what keeps a stale answer off the dirty
  /// dot no matter which lane wins the race, rather than each lane guarding itself and getting the
  /// comparison subtly wrong.
  func mergeLocalStatus(_ fresh: WorkroomStatus, into sid: SidebarID) {
    guard targetExists(sid) else { return }  // deleted mid-sweep → don't write a ghost entry
    var s = workroomStatuses[sid] ?? .unresolved
    guard s.mergeLocal(fresh) else { return }
    workroomStatuses[sid] = s
    // This merge is the freshest evidence anyone has, so each window settles what it caches from a
    // status: the branch name its toolbar published, and the change kind an open diff tab captured.
    for window in windows.elements { window.localStatusDidMerge(s, into: sid) }
  }

  func applyCIStatus(_ res: CIResolution, to sid: SidebarID, checkedAt: Date) {
    guard var s = workroomStatuses[sid] else { return }
    s.applyCI(res, checkedAt: checkedAt)
    workroomStatuses[sid] = s
  }

  func applyPRStatus(_ res: PRResolution, to sid: SidebarID) {
    guard var s = workroomStatuses[sid] else { return }
    s.applyPR(res)
    workroomStatuses[sid] = s
  }

  /// Apply a PR-checks probe result (issue #75); see `WorkroomStatus.applyChecks`.
  func applyChecksStatus(_ res: ChecksResolution, to sid: SidebarID) {
    guard var s = workroomStatuses[sid] else { return }
    s.applyChecks(res)
    workroomStatuses[sid] = s
  }

  /// Every window that caches what a status says, for the followed-repository lane.
  var statusWindows: [any VCSStatusWindow] { windows.elements }

  // MARK: Creates, commits and writes in flight

  /// Whether `sid` is a workroom whose create/setup is still in flight (issue: create-time FSEvents
  /// storm). While a setup script writes the worktree (e.g. `npm install`), arming the recursive
  /// FSEvents watcher on it or probing its VCS status is pointless churn — the tree isn't settled and
  /// FSEvents floods ~70 callbacks/sec under that load. `creatingWorkrooms` (set as setup begins,
  /// cleared when it finishes) is the exact signal; this is the single conversion point from the
  /// `SidebarID`-keyed status world to the `TerminalTarget.ID`-keyed `creatingWorkrooms` set. Roots
  /// and projects are never "creating".
  func isCreating(_ sid: SidebarID) -> Bool {
    guard case .workroom(let project, let name) = sid else { return false }
    return creatingWorkrooms.contains(.workroom(project: project, name: name))
  }

  /// Whether a commit is running for this row. Suppresses the same three lanes `isCreating` does, for
  /// a closely-related reason.
  ///
  /// Status probes are reads and never queue behind the write gate, so without this a probe would
  /// run **concurrently with the commit** — contending on `index.lock`. Suppressing the lanes is the
  /// fix.
  ///
  /// It also stops the panel rendering a half-staged tree: `git commit` moves the index and refs as it
  /// goes, and `GitProvider.workingStatus` collapses index and worktree deltas into one row, so a
  /// probe landing mid-commit shows a state that never really existed.
  func isCommitting(_ sid: SidebarID) -> Bool { committingTargets.contains(sid) }

  /// Whether ANY workroom of this project has a commit in flight.
  ///
  /// The question every read lane has to ask, rather than `isCommitting(sid)`: a project's workrooms
  /// share one repository, so a sibling's commit churns the files this workroom's probe reads.
  /// Suppression is what keeps these lanes off a repo mid-write; reads are not gated.
  func isCommittingProject(_ repository: RepositoryLocation?) -> Bool {
    guard let repository else { return false }
    return committingProjectRoots[repository, default: 0] > 0
  }

  /// Whether ANY write (commit, fetch, push, or pull) is in flight against this project root, in
  /// any window. Checked by the write actions themselves BEFORE they start — the
  /// umbrella `isCommittingProject` above never was, and neither was any fetch/push/pull call
  /// site, which is what let two windows each queue a write on the same project and run them
  /// concurrently once `RepositoryWriteGate`'s self-heal ceiling passed. A write that finds this true
  /// refuses outright (surfaced as `.locked(nil)` — "The repository was busy. Try again.") rather
  /// than queuing into the gate and racing the one already running.
  func isWritingProject(_ repository: RepositoryLocation) -> Bool {
    writingProjectRoots[repository, default: 0] > 0
  }

  func isCommitting(_ target: VCSActionTarget) -> Bool {
    switch target {
    case .row(let sid): return isCommitting(sid)
    case .followed(let root): return committingFollowedRoots.contains(root)
    }
  }

  /// `beginCommit(sid:root:)` for whatever a commit acts on. Pair with `endCommit(_:root:)`.
  func beginCommit(_ target: VCSActionTarget, root: RepositoryLocation) {
    switch target {
    case .row(let sid): beginCommit(sid: sid, root: root)
    case .followed(let followed):
      committingFollowedRoots.insert(followed)
      committingProjectRoots[root, default: 0] += 1
      beginWrite(projectRoot: root)
    }
  }

  func endCommit(_ target: VCSActionTarget, root: RepositoryLocation) {
    switch target {
    case .row(let sid): endCommit(sid: sid, root: root)
    case .followed(let followed):
      Self.decrement(&committingProjectRoots, at: root)
      endWrite(projectRoot: root)
      committingFollowedRoots.remove(followed)
      reprobeFollowedAfterCommit(at: root)
    }
  }

  /// Mark a commit of `sid` starting against `root`: the row's button state, the read lanes'
  /// suppression (`isCommittingProject`) and the write umbrella (`beginWrite`). Pair with
  /// `endCommit(sid:root:)` unconditionally, as `AppStore.performCommit` does.
  func beginCommit(sid: SidebarID, root: RepositoryLocation) {
    committingTargets.insert(sid)
    committingProjectRoots[root, default: 0] += 1
    beginWrite(projectRoot: root)
  }

  /// Mark that commit finishing. Decremented, never cleared: a sibling workroom of the same project
  /// can be committing too, and dropping the key would re-open every read lane against a write still
  /// in progress. Needs no window, as `endWrite` does not.
  func endCommit(sid: SidebarID, root: RepositoryLocation) {
    Self.decrement(&committingProjectRoots, at: root)
    endWrite(projectRoot: root)
    committingTargets.remove(sid)
    reprobeFollowedAfterCommit(at: root)
  }

  /// Mark a write starting against `projectRoot`. Pair with `endWrite(projectRoot:)` — always in a
  /// `defer` or an equivalent unconditional cleanup, mirroring how `beginCommit` and `endCommit`
  /// bracket `AppStore.performCommit`'s own write.
  func beginWrite(projectRoot: RepositoryLocation) {
    writingProjectRoots[projectRoot, default: 0] += 1
  }

  /// Mark a write finishing against `projectRoot`. Decremented rather than cleared, matching
  /// `committingProjectRoots`'s own shape: in steady state this should only ever be 0 or 1, since
  /// `isWritingProject` refuses a second write before `beginWrite` is ever called for it — but
  /// decrementing (not clearing) is the robust form if that invariant is ever violated by a future
  /// caller, the same defensive reasoning `committingProjectRoots` already applies.
  ///
  /// Needs no window: `performCommit`'s Task and the `writeDidFinish` closure wired in `AppStore.init`
  /// both hold this service strongly and call it after the `AppStore`/`RemoteStateModel` that started
  /// the write may be gone.
  func endWrite(projectRoot: RepositoryLocation) {
    Self.decrement(&writingProjectRoots, at: projectRoot)
  }

  /// One fewer in flight at `root`, its key gone at none.
  private static func decrement(
    _ counts: inout [RepositoryLocation: Int], at root: RepositoryLocation
  ) {
    let remaining = (counts[root] ?? 1) - 1
    if remaining > 0 {
      counts[root] = remaining
    } else {
      counts.removeValue(forKey: root)
    }
  }

  // MARK: One row's probe

  /// Probe ONE row's local status now, named explicitly, whatever any window has selected, and merge
  /// it. Undebounced, and tracked by no task handle, so a landing can't cancel a pending selection
  /// probe; like every lane it hands its read time to `mergeLocalStatus`, where the cross-lane
  /// ordering lives.
  ///
  /// Two lanes need it. The post-create refresh (issue #167): when two creates overlap, the second
  /// owns the selection by the time the first finishes, so the selection probe would skip the
  /// finished workroom and its dirty dot would keep its pre-setup value. It passes
  /// `skippingCreatesAndCommits`, the two suppressions the selection path applies, as another create
  /// or a commit may still be writing. And the post-commit refresh: the selection probe derives its
  /// row from the live selection, so switching workrooms mid-commit would refresh the wrong one;
  /// every post-commit refresh names the sid it captured when the sheet opened.
  func refreshLocalStatus(for sid: SidebarID, skippingCreatesAndCommits: Bool) {
    guard probesRepositories, let item = selectedStatusWorkItem(for: sid) else { return }
    if skippingCreatesAndCommits, isCreating(sid) || isCommittingProject(item.sharedLocation) {
      return
    }
    let working = statusResolver.working
    Task { [weak self] in
      let fresh = await working.resolve(item: item)
      guard let self, self.selectedStatusWorkItem(for: sid) == item else { return }
      self.mergeLocalStatus(fresh, into: sid)
    }
  }
}

/// A window that caches what a local status says (the toolbar's branch name, an open diff tab's
/// change kind), settled by every merge whichever lane made it. A window's `AppStore` is one.
@MainActor
protocol VCSStatusWindow: AnyObject {
  func localStatusDidMerge(_ status: WorkroomStatus, into sid: SidebarID)
  /// Something changed under a followed repository's root (`metadata`: in its git directory). A
  /// window following it re-reads what it shows of it (#807).
  func followedRepositoryDidChange(root: String, metadata: Bool)
  /// A followed repository's registration came back empty, or a retry registered it
  /// (`unregisteredFollowedRoots`): a window following it stops, or starts again, offering its
  /// writes (review of #808, finding 5).
  func followedRegistrationDidChange(root: String)
  /// The watches on followed repository `root` now cover its git directory and its tree: a window
  /// holding it checks what it cached before then (#812 perf review A, N3).
  func followedWatchDidGoLive(root: String)
}

extension VCSStatusWindow {
  func followedWatchDidGoLive(root: String) {}
}

/// The three resolvers a status sweep and `RepositoryGitHub` use, built over one command runner so a
/// test stands in for git and gh in one place: working status through the router, GitHub through
/// `gh`, and the git probe of a local checkout.
struct WorkroomStatusResolver: Sendable {
  let working: WorkingStatusResolver
  let gitHub: GitHubStatusResolver
  let git: GitRepositoryProbe

  init(
    runner: StatusCommandRunning = StatusCommandRunner(), timeout: TimeInterval = 3,
    ciTimeout: TimeInterval = 10, router: RepositoryRouter = .shared,
    ciCache: GitHubCIResultCache = GitHubCIResultCache()
  ) {
    working = WorkingStatusResolver(timeout: timeout, router: router)
    gitHub = GitHubStatusResolver(runner: runner, ciTimeout: ciTimeout, ciCache: ciCache)
    git = GitRepositoryProbe(runner: runner, timeout: timeout, networkTimeout: ciTimeout)
  }
}
