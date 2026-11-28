import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The watch's lifetime and its cost off the main actor for a followed repository, on
/// `FollowedRepositoryWatchTestCase`'s scaffold.
@MainActor
final class FollowedRepositoryWatchLifetimeTests: FollowedRepositoryWatchTestCase {
  // MARK: Watch lifetime

  /// Value: protects=a closed window letting go of its terminal's repository (AC 4, the `deinit`
  /// path); fails_when=closing the last window following a repository keeps its watch and status;
  /// why_new=deferred from #807; seam=AppStore deinit + VCSStatusService; no_claim=NSWindow close
  func testClosingAWindowStopsWatchingItsRepository() async throws {
    let status = makeStatus()
    let root = repo("app")
    weak var closed: AppStore?
    do {
      let store = makeStore(status)
      let tab = try await openTerminal(store)
      try await cd(store, tab, root + "/src")
      closed = store
    }
    let watch = try XCTUnwrap(watcher(for: root))
    XCTAssertNil(closed, "the window's store is gone")
    // `deinit` hands the unfollow to the main actor.
    for _ in 0..<100 where !watch.stopped { await Task.yield() }

    XCTAssertTrue(watch.stopped, "no window follows it any more")
    XCTAssertFalse(status.isFollowing(root))
    XCTAssertNil(status.followedStatuses[root])
  }

  /// Value: protects=a linked worktree's HEAD and refs being watched where they live, in its main
  /// repository's git directory (#807); fails_when=a commit or `git switch` in a linked worktree
  /// goes unseen until a save, or that watch outlives the follow; why_new=deferred from #807;
  /// seam=VCSStatusService (watch recorder); no_claim=FSEvents itself
  func testALinkedWorktreeAlsoWatchesItsRepositorysGitDirectory() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    sh("git commit -qam edit", in: root)
    let linked = worktree(of: root, "feature")

    try await cd(store, tab, linked)
    await status.followedWatchesSettled()

    let tree = try XCTUnwrap(watcher(for: linked), "its tree is watched")
    let gitDirectory = try XCTUnwrap(watcher(for: root + "/.git"), "so is its repository's")
    XCTAssertEqual(changedPaths(store), [])

    let before = store.commitHistory.commits.count
    try "new\n".write(toFile: linked + "/b.txt", atomically: true, encoding: .utf8)
    sh("git add -A && git commit -qm second", in: linked)
    gitDirectory.onChange([root + "/.git/worktrees/feature/HEAD"], false)
    await settle(store)
    XCTAssertEqual(changedPaths(store), [], "Changes re-reads")
    XCTAssertEqual(store.commitHistory.commits.count, before + 1, "History re-reads the log")

    store.selectedTargetID = nil
    XCTAssertTrue(tree.stopped)
    XCTAssertTrue(gitDirectory.stopped, "the git directory's watch ends with the follow")
  }

  /// Value: protects=one git-directory watch per followed linked worktree (review of #807,
  /// finding 6); fails_when=a follow let go of and taken again while git names the git directory
  /// adds a second watch, so every ref change is handled twice; why_new=review;
  /// seam=VCSStatusService (watch recorder); no_claim=FSEvents itself
  func testALinkedWorktreeFollowedAgainQuicklyHasOneGitDirectoryWatch() async throws {
    let status = makeStatus()
    let root = repo("app")
    let linked = worktree(of: root, "feature")

    status.follow(linked)
    status.unfollow(linked)
    status.follow(linked)
    await status.followedWatchesSettled()

    let live = watchers.filter { $0.path == root + "/.git" && !$0.stopped }
    XCTAssertEqual(live.count, 1, "one watch on the repository's git directory")
    status.unfollow(linked)
    XCTAssertTrue(watchers.allSatisfy(\.stopped))
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  /// A stat that never returns while its gate stands: a stalled SMB or NFS mount. `release` lets
  /// it return at last, as the kernel giving up would, so no GCD thread outlives the test.
  private final class StuckStat: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    let calls = Mutex(0)
    var stat: @Sendable (String) -> Bool {
      { [self] _ in
        calls.withLock { $0 += 1 }
        _ = gate.wait(timeout: .now() + 10)
        return false
      }
    }
    func release() { gate.signal() }
  }

  /// Value: protects=a stalled mount never freezing the windows on a revisit (Codex on #812):
  /// following a repository stats its `.git` off the main actor, under a bounded wait;
  /// fails_when=`follow` (from `updateFollowedFolder`'s cached repository) runs the stat on the
  /// main actor, or the watch setup waits on it unbounded; why_new=review;
  /// seam=VCSStatusService follow + the stat seam (stuck); no_claim=a real network mount
  func testAStuckStatNeverBlocksTheMainActor() async throws {
    let status = makeStatus()
    let stuck = StuckStat()
    defer { stuck.release() }
    status.followedGitFileStat = stuck.stat
    status.followedStatTimeout = 0.2
    let root = repo("app")
    status.watchHome = root

    let started = Date()
    status.follow(root)
    XCTAssertLessThan(Date().timeIntervalSince(started), 1, "follow returns at once")
    await status.followedWatchesSettled()

    XCTAssertEqual(stuck.calls.withLock { $0 }, 1, "the stat was asked, off the main actor")
    XCTAssertNotNil(watcher(for: root + "/.git"), "the watch goes on without it")
    status.unfollow(root)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  /// Value: protects=no watch for a hold let go of while its `.git` was stat'd (Codex on #812);
  /// fails_when=a watch is installed once the stat returns though no window follows the
  /// repository any more, or a hold taken afresh meanwhile gets the old one's watch as well as
  /// its own; why_new=review; seam=VCSStatusService follow/unfollow + the stat seam (stuck);
  /// no_claim=a real network mount
  func testAHoldLetGoOfDuringAStuckStatGetsNoWatch() async throws {
    let status = makeStatus()
    let stuck = StuckStat()
    status.followedGitFileStat = stuck.stat
    let root = repo("app")
    status.watchHome = root

    status.follow(root)
    status.unfollow(root)
    stuck.release()
    await status.followedWatchesSettled()
    XCTAssertTrue(watchers.isEmpty, "nothing watches a repository no window follows")

    status.followedGitFileStat = { _ in false }
    status.follow(root)
    await status.followedWatchesSettled()
    XCTAssertEqual(watchers.filter { !$0.stopped }.map(\.path), [root + "/.git"])
    status.unfollow(root)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  // MARK: Off the main actor (Codex on #812)

  /// Value: protects=a stalled registered project never freezing a follow (Codex on #812, thread
  /// 4681358213); fails_when=the registered-path index runs `realpath` on the main actor, or one
  /// stalled entry keeps the rest of the index from landing; why_new=review;
  /// seam=VCSStatusService follow + lookup + the canonicaliser (stalled, main-thread guarded);
  /// no_claim=a real network mount
  func testAStalledRegisteredProjectNeverBlocksFollowingAHealthyRepository() async throws {
    let healthy = repo("app")
    let stalled = folder("stalled")
    let status = makeStatus()
    let guarded = GuardedCanonicaliser(stalled: stalled)
    defer { guarded.release() }
    status.canonicalise = guarded.canonicalise
    status.registeredPathTimeout = 0.2
    projects.projects = [
      Project(path: stalled, vcs: "git", workrooms: []),
      Project(path: healthy, vcs: "git", workrooms: []),
    ]

    let started = Date()
    status.follow(healthy)
    _ = status.status(forFollowedRoot: healthy)
    XCTAssertLessThan(Date().timeIntervalSince(started), 1, "follow and a read return at once")
    await status.registeredIndexSettled()

    XCTAssertEqual(guarded.onMainThread.withLock { $0 }, [], "no realpath on the main actor")
    XCTAssertEqual(
      status.registeredSidebarID(forCanonicalRoot: healthy), .root(project: healthy),
      "the healthy entry lands though another stalled")
    XCTAssertEqual(
      status.registeredSidebarID(forCanonicalRoot: stalled), .root(project: stalled),
      "a timed-out entry falls back to its literal path")
    status.unfollow(healthy)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  /// Value: protects=a followed repository's status source following the registered index
  /// (Codex on #812); fails_when=a rebuild that registers the root leaves its own status behind,
  /// a probe in flight across the switch lands in the source it left, or the watch is dropped;
  /// why_new=the index builds off the main actor; seam=VCSStatusService follow + the project
  /// list; no_claim=the sidebar's rendering
  func testARebuildMovesAFollowedRepositoryInPlaceAndBack() async throws {
    let root = repo("app")
    let status = makeStatus()
    status.follow(root)
    await status.followedStatusSettled()
    XCTAssertEqual(status.followedStatuses[root]?.changedFiles?.map(\.path), ["src/a.txt"])

    // A probe in flight across the switch, held by its debounce.
    status.followedProbeDebounce = 5
    let stale = status.refreshFollowedStatus(root, gitHub: true, debounced: true)
    status.followedProbeDebounce = 0
    projects.projects = [Project(path: root, vcs: "git", workrooms: [])]
    await status.followedStatusSettled()
    await stale?.value

    let row = SidebarID.root(project: root)
    XCTAssertEqual(status.registeredSidebarID(forCanonicalRoot: root), row)
    XCTAssertNil(status.followedStatuses[root], "in place: no status of its own")
    XCTAssertEqual(status.workroomStatuses[row]?.changedFiles?.map(\.path), ["src/a.txt"])
    XCTAssertEqual(status.status(forFollowedRoot: root), status.workroomStatuses[row])
    XCTAssertEqual(watchers.filter { !$0.stopped }.map(\.path), [root], "its watch stands")

    projects.projects = []
    await status.followedStatusSettled()

    XCTAssertNil(status.registeredSidebarID(forCanonicalRoot: root))
    XCTAssertEqual(status.followedStatuses[root]?.changedFiles?.map(\.path), ["src/a.txt"])
    XCTAssertNotNil(status.followedStatuses[root]?.prCheckedAt, "its own probe ran again")
    XCTAssertEqual(watchers.filter { !$0.stopped }.map(\.path), [root])
    status.unfollow(root)
    XCTAssertTrue(watchers.allSatisfy(\.stopped))
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
  }

  /// Value: protects=holds, watches and router registrations balancing through follow and
  /// unfollow storms while an index build is stalled (Codex on #812); fails_when=a build landing
  /// re-routes a repository no window follows, leaves a followed one's own status behind once it
  /// is registered, or touches the file system on the main actor; why_new=the index builds off
  /// the main actor; seam=VCSStatusService follow/unfollow + the canonicaliser (stalled);
  /// no_claim=a real network mount
  func testFollowAndUnfollowStormsWhileARebuildIsInFlight() async throws {
    let one = repo("one")
    let two = repo("two")
    let status = makeStatus()
    let guarded = GuardedCanonicaliser(stalled: one)
    defer { guarded.release() }
    status.canonicalise = guarded.canonicalise
    status.registeredPathTimeout = 5
    projects.projects = [Project(path: one, vcs: "git", workrooms: [])]
    status.rebuildRegisteredIndex()

    for _ in 0..<20 {
      status.follow(one)
      status.follow(two)
      status.unfollow(one)
    }
    status.follow(one)
    XCTAssertNil(status.registeredSidebarID(forCanonicalRoot: one), "the build is still out")
    guarded.release()
    await status.followedStatusSettled()
    await status.followedWatchesSettled()

    XCTAssertEqual(guarded.onMainThread.withLock { $0 }, [], "no realpath on the main actor")
    XCTAssertEqual(status.registeredSidebarID(forCanonicalRoot: one), .root(project: one))
    XCTAssertNil(status.followedStatuses[one], "in place once the build lands")
    XCTAssertEqual(status.followedStatuses[two]?.changedFiles?.map(\.path), ["src/a.txt"])
    XCTAssertEqual(
      Set(watchers.filter { !$0.stopped }.map(\.path)), [one, two], "one watch each")

    for _ in 0..<20 { status.unfollow(two) }
    status.unfollow(one)
    XCTAssertFalse(status.isFollowing(one) || status.isFollowing(two))
    XCTAssertTrue(watchers.allSatisfy(\.stopped))
    XCTAssertTrue(status.followedStatuses.isEmpty)
    await status.followedRegistrationsSettled()
    await status.followedStatusSettled()
    XCTAssertNil(RepositoryRouter.shared.localLocation(for: one), "every router hold released")
    XCTAssertNil(RepositoryRouter.shared.localLocation(for: two))
  }
}
