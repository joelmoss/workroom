import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The probe cost, the unfollow grace and the registered-path index of a followed repository, on
/// `FollowedRepositoryWatchTestCase`'s scaffold.
@MainActor
final class FollowedRepositoryWatchProbeCostTests: FollowedRepositoryWatchTestCase {
  // MARK: Probe cost (#812 perf lane P3)

  /// Counts the followed working-status reads (each one a daemon `working_status`: 2 to 4 git
  /// processes), and holds them open while `holds` is set, as a slow read on a large tree does.
  private final class ReadCounter: Sendable {
    let started = Mutex(0)
    let running = Mutex(0)
    let mostAtOnce = Mutex(0)
    let holds = Mutex(false)
    var count: Int { started.withLock { $0 } }
  }

  private func countReads(_ status: VCSStatusService) -> ReadCounter {
    let counter = ReadCounter()
    status.readFollowedWorkingStatus = { resolver, item, path in
      counter.started.withLock { $0 += 1 }
      let now = counter.running.withLock {
        $0 += 1
        return $0
      }
      counter.mostAtOnce.withLock { $0 = max($0, now) }
      while counter.holds.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
      let read = await VCSStatusService.readWorkingStatus(resolver, item: item, path: path)
      counter.running.withLock { $0 -= 1 }
      return read
    }
    return counter
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(condition(), "timed out")
  }

  /// Value: protects=one `git status` per ref change (perf I3); fails_when=the local lane and the
  /// full probe each read the status for the same change; why_new=#812 perf review;
  /// seam=VCSStatusService change handler (read counted); no_claim=the daemon's own cost
  func testARefChangeReadsTheStatusOnce() async throws {
    let status = makeStatus(onGitHub: true)
    let root = repo("app")
    status.follow(root)
    await status.followedStatusSettled()
    let watch = try XCTUnwrap(watcher(for: root))
    let reads = countReads(status)

    sh("git commit -qam second", in: root)
    watch.onChange([root + "/.git/refs/heads/main", root + "/.git/index"], false)
    await status.followedStatusSettled()

    XCTAssertEqual(reads.count, 1, "the full probe reuses the local lane's read")
    XCTAssertEqual(pullRequestBranches, ["main", "main"], "and still asks GitHub")
    XCTAssertEqual(status.followedStatuses[root]?.changedFiles, [])
  }

  /// Value: protects=single-flight status reads per repository (perf I4); fails_when=a change
  /// landing while a read runs starts a second read beside it (the daemon can't cancel the
  /// first), or a burst queues more than one follow-up; why_new=#812 perf review;
  /// seam=VCSStatusService change handler (read held open); no_claim=the daemon's permit pool
  func testChangesDuringAReadQueueOneFollowUpAndNeverOverlap() async throws {
    let status = makeStatus()
    let root = repo("app")
    status.follow(root)
    await status.followedStatusSettled()
    let watch = try XCTUnwrap(watcher(for: root))
    let reads = countReads(status)
    reads.holds.withLock { $0 = true }

    watch.onChange([root + "/src/a.txt"], false)
    try await waitUntil { reads.count == 1 }
    try "later\n".write(toFile: root + "/b.txt", atomically: true, encoding: .utf8)
    for _ in 0..<3 { watch.onChange([root + "/b.txt"], false) }
    status.refreshFollowedStatus(root, gitHub: false)
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(reads.count, 1, "nothing starts beside the read in flight")
    reads.holds.withLock { $0 = false }
    await status.followedStatusSettled()

    XCTAssertEqual(reads.count, 2, "one follow-up for the whole burst")
    XCTAssertEqual(reads.mostAtOnce.withLock { $0 }, 1)
    XCTAssertEqual(
      Set(status.followedStatuses[root]?.changedFiles?.map(\.path) ?? []), ["src/a.txt", "b.txt"],
      "the follow-up saw the later change")
  }

  /// Value: protects=a commit the daemon delivers as a leading and a trailing batch costing one
  /// GitHub round (perf I3); fails_when=the trailing batch cancels the round in flight and asks
  /// GitHub again; why_new=#812 perf review; seam=VCSStatusService change handler (gh held);
  /// no_claim=a second commit landing mid-round (it keeps the round's answer until the TTL)
  func testACommitDeliveredInTwoBatchesAsksGitHubOnce() async throws {
    let status = makeStatus(onGitHub: true)
    let root = repo("app")
    status.follow(root)
    await status.followedStatusSettled()
    let watch = try XCTUnwrap(watcher(for: root))
    let reads = countReads(status)
    runner.holdsPullRequests.withLock { $0 = true }

    sh("git commit -qam second", in: root)
    watch.onChange([root + "/.git/refs/heads/main", root + "/.git/index"], false)
    try await waitUntil { self.pullRequestBranches.count == 2 }
    watch.onChange([root + "/.git/refs/heads/main", root + "/.git/logs/HEAD"], false)
    runner.holdsPullRequests.withLock { $0 = false }
    await status.followedStatusSettled()

    XCTAssertEqual(pullRequestBranches, ["main", "main"], "one GitHub round for the commit")
    XCTAssertLessThanOrEqual(reads.count, 2)
    XCTAssertEqual(status.followedStatuses[root]?.pr?.number, 9)
  }

  /// Value: protects=what a git-directory path costs (perf I6); fails_when=an index write, an
  /// object or a reflog counts as metadata (a re-resolve per window) or asks GitHub, or a ref
  /// stops doing either; why_new=#812 perf review; seam=the change classifier;
  /// no_claim=FSEvents' path spelling
  func testOnlyRefsAndTheGitEntryCountAsMetadata() {
    let r = "/r"
    func change(_ paths: [String], overflow: Bool = false) -> FollowedRepositoryChange {
      VCSStatusService.followedChange(paths: paths, overflow: overflow)
    }
    let none = FollowedRepositoryChange(readsStatus: false, asksGitHub: false, metadata: false)
    let local = FollowedRepositoryChange(readsStatus: true, asksGitHub: false, metadata: false)
    let all = FollowedRepositoryChange(readsStatus: true, asksGitHub: true, metadata: true)
    XCTAssertEqual(change([r + "/src/a.txt"]), local)
    XCTAssertEqual(change([r + "/.git/index"]), local, "an index write is a local change only")
    XCTAssertEqual(change([r + "/.git/objects/ab/cdef", r + "/.git/logs/HEAD"]), none)
    XCTAssertEqual(change([r + "/.git/index.lock", r + "/.git/COMMIT_EDITMSG"]), none)
    XCTAssertEqual(change([r + "/.git/HEAD"]), all)
    XCTAssertEqual(change([r + "/.git/refs/heads/main"]), all)
    XCTAssertEqual(change([r + "/.git/packed-refs"]), all)
    XCTAssertEqual(change([r + "/.git/FETCH_HEAD"]), all)
    XCTAssertEqual(change([r + "/sub/.git"]), all, "a `git init` or `rm -rf .git`")
    XCTAssertEqual(change([r + "/.git/objects/x", r + "/src/a.txt"]), local)
    XCTAssertEqual(change([], overflow: true), all)
    XCTAssertEqual(change([]), all)
    XCTAssertTrue(change([r + "/.git/refs/heads/main"]).movesOnlyLocalBranches)
    XCTAssertFalse(change([r + "/.git/refs/remotes/origin/main"]).movesOnlyLocalBranches)
    XCTAssertFalse(change([r + "/.git/HEAD"]).movesOnlyLocalBranches)

    // A linked worktree's watch on its repository's git directory.
    func linked(_ paths: [String], own: String = r + "/.git/worktrees/wt")
      -> FollowedRepositoryChange
    {
      VCSStatusService.followedChange(
        paths: paths, overflow: false, gitDirectory: own, commonDirectory: r + "/.git")
    }
    XCTAssertEqual(linked([r + "/.git/worktrees/wt/HEAD"]), all)
    XCTAssertEqual(linked([r + "/.git/worktrees/wt/FETCH_HEAD"]), all)
    XCTAssertEqual(linked([r + "/.git/worktrees/wt/index"]), local)
    XCTAssertEqual(linked([r + "/.git/refs/heads/wt"]), all)
    XCTAssertEqual(
      linked([r + "/.git/worktrees/other/index", r + "/.git/index", r + "/.git/objects/a"]), none)
    XCTAssertEqual(linked(["/elsewhere/.git/refs/heads/wt"]), all, "a spelling it can't place")
    XCTAssertEqual(
      linked([r + "/.git/refs/heads/main"], own: r + "/.git"), all,
      "a submodule's git directory is its own and its repository's")
  }

  /// Value: protects=a `git switch` in a reftable repository re-resolving the folder and asking
  /// GitHub (#812 perf review A, I1); fails_when=a reftable table or `tables.list` write counts
  /// as a status change only, in a repository or a linked worktree's own or shared directory;
  /// why_new=the switch writes no HEAD file there; seam=the change classifiers; no_claim=the
  /// daemon's delivery
  func testAReftableWriteCountsAsARefChange() {
    let r = "/r"
    let all = FollowedRepositoryChange(readsStatus: true, asksGitHub: true, metadata: true)
    let none = FollowedRepositoryChange(readsStatus: false, asksGitHub: false, metadata: false)
    // What git 2.54 writes for `git switch` under `--ref-format=reftable` (observed).
    let tables = [r + "/.git/reftable/tables.list", r + "/.git/reftable/0x01-0x04-eda58e32.ref"]
    for path in tables {
      let change = VCSStatusService.followedChange(paths: [path], overflow: false)
      XCTAssertEqual(change, all, path)
      XCTAssertFalse(change.movesOnlyLocalBranches, "a table write may be HEAD moving")
    }
    XCTAssertEqual(
      VCSStatusService.followedChange(
        paths: [r + "/.git/reftable/tables.list.lock"], overflow: false), none)
    func linked(_ paths: [String]) -> FollowedRepositoryChange {
      VCSStatusService.followedChange(
        paths: paths, overflow: false, gitDirectory: r + "/.git/worktrees/wt",
        commonDirectory: r + "/.git")
    }
    XCTAssertEqual(linked([r + "/.git/worktrees/wt/reftable/tables.list"]), all, "its own HEAD")
    XCTAssertEqual(linked([r + "/.git/reftable/tables.list"]), all, "the shared refs")
    XCTAssertEqual(linked([r + "/.git/worktrees/other/reftable/tables.list"]), none)
  }

  /// Value: protects=a linked worktree's `git switch`, `pack-refs`, merge, rebase and excludes
  /// landing under the fallback FSEvents watcher and the daemon alike (#812 perf review A, I2 +
  /// N4); fails_when=a directory-level path (`…/worktrees/wt/`, `…/.git/`) or a worktree's own
  /// merge or rebase state, `info/exclude` or `info/sparse-checkout` asks nothing; why_new=review;
  /// seam=the linked-worktree change classifier; no_claim=FSEvents itself
  func testALinkedWorktreeCountsDirectoryLevelPathsAndItsOwnState() {
    let r = "/r"
    let own = r + "/.git/worktrees/wt"
    func linked(_ paths: [String]) -> FollowedRepositoryChange {
      VCSStatusService.followedChange(
        paths: paths, overflow: false, gitDirectory: own, commonDirectory: r + "/.git")
    }
    let all = FollowedRepositoryChange(readsStatus: true, asksGitHub: true, metadata: true)
    let local = FollowedRepositoryChange(readsStatus: true, asksGitHub: false, metadata: false)
    let none = FollowedRepositoryChange(readsStatus: false, asksGitHub: false, metadata: false)
    // FSEvents with no file events names the directory, with a trailing slash.
    XCTAssertEqual(linked([own + "/"]), all, "its own HEAD may have moved")
    XCTAssertEqual(linked([r + "/.git/"]), all, "`packed-refs` may have moved")
    XCTAssertEqual(linked([r + "/.git/refs/heads/"]), all)
    XCTAssertEqual(linked([r + "/.git/worktrees/other/"]), none, "a sibling's")
    XCTAssertEqual(linked([r + "/.git/objects/ab/"]), none)
    // The daemon names the files.
    XCTAssertEqual(linked([own + "/HEAD"]), all)
    XCTAssertEqual(linked([r + "/.git/packed-refs"]), all)
    for state in [
      "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge/done", "rebase-apply/next",
      "info/sparse-checkout",
    ] {
      XCTAssertEqual(linked([own + "/" + state]), local, state)
    }
    for directory in ["rebase-merge/", "rebase-apply/", "info/"] {
      XCTAssertEqual(linked([own + "/" + directory]), local, directory)
    }
    XCTAssertEqual(linked([r + "/.git/info/exclude"]), local, "its excludes")
    XCTAssertEqual(linked([r + "/.git/info/"]), local)
    XCTAssertEqual(linked([r + "/.git/worktrees/other/MERGE_HEAD"]), none, "a sibling's merge")
    XCTAssertEqual(linked([r + "/.git/MERGE_HEAD"]), none, "the main checkout's merge")
  }

  /// Value: protects=an object or reflog write costing nothing (perf I6); fails_when=it re-reads
  /// the status or asks GitHub; why_new=#812 perf review; seam=VCSStatusService change handler;
  /// no_claim=the classifier's every path (above)
  func testAnObjectWriteReadsNothing() async throws {
    let status = makeStatus(onGitHub: true)
    let root = repo("app")
    status.follow(root)
    await status.followedStatusSettled()
    let watch = try XCTUnwrap(watcher(for: root))
    let reads = countReads(status)

    watch.onChange([root + "/.git/objects/ab/cdef", root + "/.git/logs/HEAD"], false)
    await status.followedStatusSettled()
    XCTAssertEqual(reads.count, 0)
    XCTAssertEqual(pullRequestBranches, ["main"])
  }

  /// Value: protects=a followed linked worktree ignoring its siblings (perf I5); fails_when=a
  /// sibling's index write, an object or the main checkout's index in the shared git directory
  /// reads its status or asks GitHub, or its own HEAD and index stop doing so; why_new=#812 perf
  /// review; seam=VCSStatusService (watch recorder); no_claim=FSEvents itself
  func testALinkedWorktreeIgnoresItsSiblingsInTheSharedGitDirectory() async throws {
    let status = makeStatus(onGitHub: true)
    let root = repo("app")
    sh("git commit -qam edit", in: root)
    let linked = worktree(of: root, "feature")
    _ = worktree(of: root, "other")
    status.follow(linked)
    await status.followedWatchesSettled()
    await status.followedStatusSettled()
    let gitDirectory = try XCTUnwrap(watcher(for: root + "/.git"))
    let reads = countReads(status)
    let asked = pullRequestBranches.count

    gitDirectory.onChange(
      [
        root + "/.git/worktrees/other/index", root + "/.git/worktrees/other/HEAD",
        root + "/.git/objects/ab/cdef", root + "/.git/index",
      ], false)
    await status.followedStatusSettled()
    XCTAssertEqual(reads.count, 0, "a sibling's writes read nothing")
    XCTAssertEqual(pullRequestBranches.count, asked)

    gitDirectory.onChange([root + "/.git/worktrees/feature/index"], false)
    await status.followedStatusSettled()
    XCTAssertEqual(reads.count, 1, "its own index re-reads Changes")
    XCTAssertEqual(pullRequestBranches.count, asked, "and asks GitHub nothing")

    gitDirectory.onChange([root + "/.git/refs/heads/feature"], false)
    await status.followedStatusSettled()
    XCTAssertEqual(pullRequestBranches.count, asked + 1, "a ref asks GitHub")
  }

  // MARK: Unfollow grace (#812 perf lane P3)

  /// Value: protects=focus moving between panes in two repositories (perf-files note);
  /// fails_when=the last unfollow drops the watch at once, so a re-follow sets it up and asks
  /// GitHub again, or the grace keeps the right to write; why_new=#812 perf review;
  /// seam=VCSStatusService follow/unfollow + writeLocation; no_claim=the router's own refusals
  func testAReFollowInsideTheGraceReusesTheWatchAndStatusButNotTheWrite() async throws {
    let status = makeStatus(onGitHub: true)
    status.followedUnfollowGrace = 3600
    let root = repo("app")
    status.follow(root)
    await status.followedStatusSettled()
    await status.followedRegistrationsSettled()
    let watch = try XCTUnwrap(watcher(for: root))
    let hold = try XCTUnwrap(status.followedHold(of: root))
    let watches = watchers.count
    let reads = countReads(status)
    let gitHubRuns = runner.gitHubRuns.withLock { $0 }

    status.unfollow(root)
    XCTAssertFalse(watch.stopped, "the watch outlives the unfollow")
    XCTAssertNotNil(status.followedStatuses[root], "so does the status")
    XCTAssertFalse(status.isFollowing(root))
    XCTAssertFalse(status.canAddress(.followed(root: root)))
    XCTAssertNil(status.followedHold(of: root))
    let refused = await status.followedWriteLocation(root)
    XCTAssertNil(refused, "nothing writes through a repository no window follows")
    do {
      _ = try await status.writeLocation(for: .followed(root: root))
      XCTFail("refused")
    } catch is FollowedRepositoryGone {}
    await status.followedRegistrationsSettled()
    XCTAssertNil(RepositoryRouter.shared.localLocation(for: root), "the router lets go at once")

    status.follow(root)
    await status.followedStatusSettled()
    await status.followedRegistrationsSettled()
    XCTAssertEqual(watchers.count, watches, "no new watch")
    XCTAssertFalse(watch.stopped)
    XCTAssertEqual(reads.count, 0, "no status read")
    XCTAssertEqual(runner.gitHubRuns.withLock { $0 }, gitHubRuns, "and no GitHub round")
    XCTAssertTrue(status.isFollowing(root))
    let renewed = try XCTUnwrap(status.followedHold(of: root))
    XCTAssertNotEqual(renewed, hold, "a write captured before the unfollow stays refused")
    let live = await status.followedWriteLocation(root)
    XCTAssertEqual(live.map { VCSStatusService.canonicalPath($0.path) }, root)

    status.followedUnfollowGrace = 0
    status.unfollow(root)
    XCTAssertTrue(watch.stopped)
    await status.followedRegistrationsSettled()
    XCTAssertNil(RepositoryRouter.shared.localLocation(for: root))
  }

  /// Value: protects=the grace costing nothing and ending (perf-files note); fails_when=a change
  /// while no window follows reads or asks GitHub, a re-follow after one shows it stale, or the
  /// watch and status outlive the grace; why_new=#812 perf review; seam=VCSStatusService;
  /// no_claim=the 10 s figure
  func testAChangeInTheGraceWaitsForAReFollowAndTheGraceEnds() async throws {
    let status = makeStatus(onGitHub: true)
    status.followedUnfollowGrace = 3600
    let root = repo("app")
    status.follow(root)
    await status.followedStatusSettled()
    let watch = try XCTUnwrap(watcher(for: root))
    let reads = countReads(status)
    status.unfollow(root)

    sh("git commit -qam second", in: root)
    watch.onChange([root + "/.git/refs/heads/main"], false)
    await status.followedStatusSettled()
    XCTAssertEqual(reads.count, 0, "nothing reads while no window follows it")
    XCTAssertEqual(pullRequestBranches, ["main"])

    status.follow(root)
    await status.followedStatusSettled()
    XCTAssertEqual(reads.count, 1, "the re-follow reads what changed")
    XCTAssertEqual(pullRequestBranches, ["main", "main"])
    XCTAssertEqual(status.followedStatuses[root]?.changedFiles, [])

    status.followedUnfollowGrace = 0.01
    status.unfollow(root)
    XCTAssertFalse(watch.stopped)
    await status.followedGraceSettled()
    XCTAssertTrue(watch.stopped, "the grace ends")
    XCTAssertNil(status.followedStatuses[root])
    XCTAssertFalse(status.isFollowing(root))
  }

  // MARK: The registered-path index (offactor review)

  /// Value: protects=the index always ending on the current project list (offactor review I1);
  /// fails_when=a list that goes A, B and back to A while B's build is stalled installs B's index
  /// over A's, or a repository followed while B's build was out is never probed; why_new=review;
  /// seam=VCSStatusService's canonicaliser (stalled on B's path only); no_claim=a real network
  /// mount
  func testAListThatGoesAToBAndBackNeverInstallsBsIndex() async throws {
    let a = repo("a")
    let b = folder("b")
    let other = repo("other")
    let status = makeStatus()
    let guarded = GuardedCanonicaliser(stalled: b)
    defer { guarded.release() }
    status.canonicalise = guarded.canonicalise
    status.registeredPathTimeout = 5
    let listA = [Project(path: a, vcs: "git", workrooms: [])]
    projects.projects = listA
    await status.registeredIndexSettled()

    projects.projects = listA + [Project(path: b, vcs: "git", workrooms: [])]
    status.rebuildRegisteredIndex()
    let buildB = try XCTUnwrap(status.registeredIndexBuild?.task)
    status.follow(other)
    projects.projects = listA
    status.rebuildRegisteredIndex()
    guarded.release()
    await buildB.value
    // Read before any settle, which would rebuild for the current list and hide a stale install.
    XCTAssertEqual(status.registeredIndex?.projects, listA, "B's build landing installs nothing")
    XCTAssertNil(status.registeredSidebarID(forCanonicalRoot: b))
    await status.registeredIndexSettled()

    await status.followedStatusSettled()
    XCTAssertEqual(status.registeredIndex?.projects, listA, "A's list stays indexed")
    XCTAssertNil(status.registeredSidebarID(forCanonicalRoot: b), "B's build never lands")
    XCTAssertEqual(status.registeredSidebarID(forCanonicalRoot: a), .root(project: a))
    XCTAssertEqual(
      status.followedStatuses[other]?.changedFiles?.map(\.path), ["src/a.txt"],
      "followed while B's build was out, and probed once the list is A's again")
    status.unfollow(other)
    await status.followedRegistrationsSettled()
  }

  /// Value: protects=a registered path whose `realpath` timed out healing on its own (offactor
  /// review N2); fails_when=a timed-out entry stays indexed by its literal path until some follow
  /// or project change; why_new=review; seam=VCSStatusService's canonicaliser (stalled) + the
  /// retry wait (recorded); no_claim=the real backoff's timing
  func testATimedOutRegisteredPathIsRetriedOnABackoff() async throws {
    let real = repo("real")
    let link = scratch.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
    let status = makeStatus()
    let guarded = GuardedCanonicaliser(stalled: link)
    defer { guarded.release() }
    status.canonicalise = guarded.canonicalise
    status.registeredPathTimeout = 0.2
    let streaks = Mutex<[Int]>([])
    // The wait is where the mount recovers.
    status.registeredIndexRetryWait = { streak in
      streaks.withLock { $0.append(streak) }
      guarded.release()
    }
    projects.projects = [Project(path: link, vcs: "git", workrooms: [])]
    await status.registeredIndexSettled()
    XCTAssertEqual(status.registeredIndex?.timedOut, [link])

    await status.registeredIndexRetry?.value
    await status.registeredIndexSettled()

    XCTAssertEqual(streaks.withLock { $0 }, [1])
    XCTAssertEqual(status.registeredIndex?.timedOut, [])
    XCTAssertEqual(status.registeredSidebarID(forCanonicalRoot: real), .root(project: link))
    XCTAssertNil(status.registeredIndexRetry, "a clean build schedules no retry")
  }

  /// Value: protects=a registered row followed before the index lands never being read as
  /// unregistered (offactor review N3); fails_when=it gets a status of its own (or a recent one)
  /// while its source is unknown, or an unregistered repository followed meanwhile is never
  /// probed once it lands; why_new=review; seam=VCSStatusService follow + the canonicaliser
  /// (stalled); no_claim=the sidebar's rendering
  func testARepositoryFollowedBeforeTheIndexLandsWaitsForIt() async throws {
    let registered = repo("registered")
    let other = repo("other")
    let status = makeStatus()
    await status.registeredIndexSettled()
    let guarded = GuardedCanonicaliser(stalled: registered)
    defer { guarded.release() }
    status.canonicalise = guarded.canonicalise
    status.registeredPathTimeout = 5
    projects.projects = [Project(path: registered, vcs: "git", workrooms: [])]
    status.rebuildRegisteredIndex()

    status.follow(registered)
    status.follow(other)
    status.handleFollowedRepositoryChange(registered, paths: [], overflow: true)
    XCTAssertNil(status.followedStatuses[registered], "no status of its own while it waits")
    XCTAssertNil(status.followedStatuses[other])
    guarded.release()
    await status.followedStatusSettled()

    let row = SidebarID.root(project: registered)
    XCTAssertNil(status.followedStatuses[registered])
    XCTAssertNil(status.recentFollowedStatuses.value(for: registered), "nor a recent one")
    XCTAssertEqual(status.workroomStatuses[row]?.changedFiles?.map(\.path), ["src/a.txt"])
    XCTAssertEqual(
      status.followedStatuses[other]?.changedFiles?.map(\.path), ["src/a.txt"],
      "one unregistered is probed once the index lands")
    status.unfollow(registered)
    status.unfollow(other)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  /// Value: protects=an unfollow's grace keeping a fresh follow's wait on the index (perf lanes 3
  /// and 4 merged); fails_when=the grace drops the wait so the index landing finds nothing to
  /// route, or the landing reads a repository no window follows, or the re-follow never reads it;
  /// why_new=merge; seam=VCSStatusService follow + the canonicaliser (stalled); no_claim=the 10 s
  /// figure
  func testAFollowThatWaitsOnTheIndexKeepsWaitingThroughTheGrace() async throws {
    let registered = repo("registered")
    let other = repo("other")
    let status = makeStatus()
    await status.registeredIndexSettled()
    let guarded = GuardedCanonicaliser(stalled: registered)
    defer { guarded.release() }
    status.canonicalise = guarded.canonicalise
    status.registeredPathTimeout = 5
    status.followedUnfollowGrace = 3600
    projects.projects = [Project(path: registered, vcs: "git", workrooms: [])]
    status.rebuildRegisteredIndex()

    status.follow(other)
    // A registration still running is let go of at once, grace or not.
    await status.followedRegistrationsSettled()
    let reads = countReads(status)
    status.unfollow(other)
    XCTAssertTrue(status.followedRootsAwaitingIndex.contains(other), "the grace keeps its wait")
    guarded.release()
    await status.registeredIndexSettled()
    await status.followedStatusSettled()
    XCTAssertTrue(status.followedRootsAwaitingIndex.isEmpty, "the landing routes it")
    XCTAssertEqual(reads.count, 0, "nothing reads while no window follows it")

    status.follow(other)
    await status.followedStatusSettled()
    XCTAssertEqual(reads.count, 1, "the re-follow reads it")
    XCTAssertEqual(status.followedStatuses[other]?.changedFiles?.map(\.path), ["src/a.txt"])
    status.followedUnfollowGrace = 0
    status.unfollow(other)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  /// Value: protects=Changes leaving "Checking…" once a commit ends, for a repository re-routed
  /// while it committed (offactor review N4); fails_when=the re-route's probe, held off by the
  /// commit, waits for a watch event; why_new=review; seam=VCSStatusService's commit marks + the
  /// project list; no_claim=the commit itself
  func testARepositoryReRoutedWhileItCommitsIsProbedWhenTheCommitEnds() async throws {
    let root = repo("app")
    projects.projects = [Project(path: root, vcs: "git", workrooms: [])]
    let status = makeStatus()
    status.follow(root)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
    XCTAssertNil(status.followedStatuses[root], "in place")
    let shared = try XCTUnwrap(status.followedSharedLocation(root))

    status.beginCommit(.followed(root: root), root: shared)
    projects.projects = []
    await status.followedStatusSettled()
    XCTAssertEqual(status.followedStatuses[root], .unresolved, "held off while it commits")

    status.endCommit(.followed(root: root), root: shared)
    await status.followedStatusSettled()

    XCTAssertEqual(status.followedStatuses[root]?.changedFiles?.map(\.path), ["src/a.txt"])
    status.unfollow(root)
    await status.followedRegistrationsSettled()
  }
}
