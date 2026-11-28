import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The review of #807 for a followed repository, on `FollowedRepositoryStatusTestCase`'s scaffold.
@MainActor
final class FollowedRepositoryWatchReviewTests: FollowedRepositoryStatusTestCase {
  // MARK: Review of #807

  /// Value: protects=a `cd` back to a folder seen before holding its repository (review of #807,
  /// finding 1); fails_when=the cached folder shows its repository with no status and no watch, or
  /// the repository left behind stays watched; why_new=review; seam=AppStore + VCSStatusService;
  /// no_claim=the panels' rendering
  func testACdBackToAFolderSeenBeforeFollowsItsRepository() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let one = repo("one")
    let two = repo("two")

    try await cd(store, tab, one)
    try await cd(store, tab, folder("plain"))
    try await cd(store, tab, one)

    XCTAssertTrue(status.isFollowing(one))
    XCTAssertEqual(store.heldFollowedRepository, one)
    XCTAssertEqual(watcher(for: one)?.stopped, false, "the repository shown is watched")
    XCTAssertEqual(changedPaths(store), ["src/a.txt"])

    try await cd(store, tab, two)
    try await cd(store, tab, one)

    XCTAssertTrue(status.isFollowing(one))
    XCTAssertFalse(status.isFollowing(two))
    XCTAssertEqual(watcher(for: two)?.stopped, true, "the repository left behind is not watched")
  }

  /// Value: protects=instant revisits (QA round 2): going back to a repository followed lately
  /// shows its last-known Changes, Pull Request and History at once, and refreshes them behind;
  /// fails_when=the last unfollow drops them, so a revisit shows "Checking…" and "Loading
  /// history…" until the fresh reads land; why_new=QA round 2; seam=AppStore + VCSStatusService +
  /// HistoryModel; no_claim=the panels' rendering
  func testARevisitShowsTheRepositorysLastKnownStateAtOnce() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let one = repo("one")

    try await cd(store, tab, one)
    let known = try XCTUnwrap(status.followedStatuses[one])
    XCTAssertEqual(store.commitHistory.commits.map(\.summary), ["base"])
    try await cd(store, tab, folder("plain"))
    XCTAssertFalse(status.isFollowing(one))

    // The fresh reads are held back, so only what was kept can show.
    status.followedProbeDebounce = 3600
    try XCTUnwrap(store.terminals.surface(tab)).handlePwd(one)
    await store.followedFolderResolved()

    XCTAssertEqual(status.followedStatuses[one], known, "Changes and Pull Request, at once")
    XCTAssertEqual(changedPaths(store), ["src/a.txt"])
    XCTAssertEqual(store.commitHistory.commits.map(\.summary), ["base"], "History, at once")
    XCTAssertEqual(store.commitHistory.state, .loading, "and re-read behind it")
    await store.commitHistory.awaitCurrentLoad()
    XCTAssertEqual(store.commitHistory.state, .loaded)
  }

  /// Value: protects=stale cached data is never acted on (QA round 2); fails_when=a repository
  /// kept only in the recent cache counts as followed, or a write resolves through it rather than
  /// the live hold's registration; why_new=QA round 2; seam=VCSStatusService;
  /// no_claim=the write itself (FollowedRepositoryWritesTests)
  func testAKeptRepositoryIsNeverWrittenThroughUntilItIsFollowedAgain() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let one = repo("one")

    try await cd(store, tab, one)
    await status.followedRegistrationsSettled()
    try await cd(store, tab, folder("plain"))
    await status.followedRegistrationsSettled()

    XCTAssertFalse(status.canAddress(.followed(root: one)))
    let refused = await status.followedWriteLocation(one)
    XCTAssertNil(refused, "a kept status addresses nothing")
    do {
      _ = try await status.writeLocation(for: .followed(root: one))
      XCTFail("a write to a repository no window follows is refused")
    } catch is FollowedRepositoryGone {}

    try await cd(store, tab, one)
    await status.followedRegistrationsSettled()
    XCTAssertTrue(status.canAddress(.followed(root: one)))
    let live = await status.followedWriteLocation(one)
    XCTAssertEqual(
      live.map { VCSStatusService.canonicalPath($0.path) }, one,
      "through the new hold's registration")
  }

  /// Value: protects=Pull Request following a branch switched, committed or pushed in the terminal
  /// (review of #807, finding 2); fails_when=a change to the repository's refs never asks GitHub
  /// again, or a plain save does; why_new=review; seam=VCSStatusService change handler (gh
  /// stubbed); no_claim=CI finishing on GitHub with nothing changed here
  func testAMovedRefReProbesThePullRequestAndASaveDoesNot() async throws {
    let status = makeStatus(onGitHub: true)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    let watch = try XCTUnwrap(watcher(for: root))
    XCTAssertEqual(pullRequestBranches, ["main"])

    try "saved\n".write(toFile: root + "/src/a.txt", atomically: true, encoding: .utf8)
    watch.onChange([root + "/src/a.txt"], false)
    watch.onChange([root + "/.git/index"], false)
    await settle(store)
    XCTAssertEqual(
      pullRequestBranches, ["main"], "a save, and git's index write, ask GitHub nothing")

    sh("git switch -q -c feature", in: root)
    watch.onChange([root + "/.git/HEAD"], false)
    await settle(store)
    XCTAssertEqual(pullRequestBranches, ["main", "feature"])
    XCTAssertEqual(status.status(for: store.inspectorSubject)?.pr?.number, 9)

    watch.onChange([root + "/.git/refs/remotes/origin/feature"], false)
    await settle(store)
    XCTAssertEqual(pullRequestBranches, ["main", "feature", "feature"], "a push asks again")
  }

  /// Value: protects=a repository rooted at the home folder (a dotfiles repository) not being
  /// watched as a tree (review of #807, finding 3); fails_when=the watch covers all of `~`, or the
  /// repository's branch stops being watched; why_new=review; seam=VCSStatusService (watch
  /// recorder); no_claim=the daemon's cost
  func testARepositoryAtTheHomeFolderWatchesOnlyItsGitDirectory() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let home = repo("home")
    status.watchHome = home

    try await cd(store, tab, home + "/src")

    XCTAssertNil(watcher(for: home), "the home folder's tree is not watched")
    XCTAssertNotNil(watcher(for: home + "/.git"), "its git directory is")
    XCTAssertEqual(changedPaths(store), ["src/a.txt"], "its status still reads on follow")
  }

  /// Value: the bound itself; fails_when=`/`, the home folder, `/Users` or a volume's root is
  /// watched as a tree, or an ordinary folder isn't; why_new=review of #807, finding 3;
  /// seam=pure function; no_claim=which folders a user keeps repositories in
  func testTheWatchBoundRefusesTheHomeFolderTheDiskAndVolumes() {
    let home = "/Users/me"
    for root in ["/", "/Users", "/Users/me", "/Volumes/Backup"] {
      XCTAssertTrue(HostFileWatcher.isTooBroadToWatch(root, home: home), root)
    }
    for root in ["/Users/me/dev/app", "/Volumes/Backup/app", "/private/tmp/x"] {
      XCTAssertFalse(HostFileWatcher.isTooBroadToWatch(root, home: home), root)
    }
  }

  /// Value: protects=a save re-reading the status only (review of #807, finding 3); fails_when=
  /// every save in the tree re-resolves the folder in every window following it; why_new=review;
  /// seam=AppStore resolve seam (counted); no_claim=FSEvents itself
  func testASaveDoesNotReResolveTheFolder() async throws {
    let status = makeStatus()
    let store = makeStore(status)
    let resolves = Mutex(0)
    let resolve = store.resolveFollowedRepository
    store.resolveFollowedRepository = { folder in
      resolves.withLock { $0 += 1 }
      return await resolve(folder)
    }
    let tab = try await openTerminal(store)
    let root = repo("app")
    try await cd(store, tab, root)
    let watch = try XCTUnwrap(watcher(for: root))
    let before = resolves.withLock { $0 }

    watch.onChange([root + "/src/a.txt"], false)
    await settle(store)
    XCTAssertEqual(resolves.withLock { $0 }, before)

    watch.onChange([root + "/.git/HEAD"], false)
    await settle(store)
    XCTAssertEqual(resolves.withLock { $0 }, before + 1, "a change to its git directory does")
  }

  /// Value: protects=the inspector's status reads touching no file system (review of #807,
  /// finding 4); fails_when=a read canonicalises the registered paths again; why_new=review;
  /// seam=VCSStatusService's canonicaliser (counted); no_claim=the first index build
  func testReadingAFollowedStatusCanonicalisesNothing() async throws {
    let root = repo("platform")
    projects.projects = [
      Project(
        path: root, vcs: "git",
        workrooms: [Workroom(name: "a", path: folder("wr"), vcsName: "workroom/a", warnings: [])])
    ]
    let status = makeStatus()
    let counted = Mutex(0)
    status.canonicalise = { path in
      counted.withLock { $0 += 1 }
      return VCSStatusService.canonicalPath(path)
    }
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    try await cd(store, tab, root + "/src")
    XCTAssertNotNil(status.status(for: store.inspectorSubject))
    let before = counted.withLock { $0 }

    for _ in 0..<10 { _ = status.status(for: store.inspectorSubject) }

    XCTAssertEqual(counted.withLock { $0 }, before)
    projects.projects.append(Project(path: folder("later"), vcs: "git", workrooms: []))
    XCTAssertNotNil(status.status(for: store.inspectorSubject))
    await status.registeredIndexSettled()
    XCTAssertGreaterThan(counted.withLock { $0 }, before, "a new project rebuilds the index")
  }

  /// Value: protects=a stalled mount never freezing the windows (Codex on #812); fails_when=
  /// following, asking about, refreshing or letting go of a followed repository resolves its path
  /// (`realpath`) on the main actor, rather than reading git's canonical root as the key it is;
  /// why_new=review; seam=VCSStatusService follow/unfollow + `canonicalise`; no_claim=a real stall
  func testFollowingAndLettingGoResolveNoPath() async throws {
    let root = repo("app")
    let link = scratch.appendingPathComponent("link").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: root)
    let status = makeStatus()
    let counted = Mutex(0)
    status.canonicalise = { path in
      counted.withLock { $0 += 1 }
      return VCSStatusService.canonicalPath(path)
    }

    status.follow(root)
    XCTAssertTrue(status.isFollowing(root))
    XCTAssertFalse(status.isFollowing(link), "a key is read as given: nothing resolves it")
    status.refreshFollowedStatus(root, gitHub: false)
    status.retryFollowedRegistration(root)
    await status.followedStatusSettled()
    status.unfollow(link)
    XCTAssertTrue(status.isFollowing(root), "another spelling holds nothing")
    status.unfollow(root)

    XCTAssertFalse(status.isFollowing(root))
    XCTAssertEqual(watcher(for: root)?.stopped, true)
    XCTAssertEqual(counted.withLock { $0 }, 0)
    await status.followedRegistrationsSettled()
  }

  /// Value: protects=a held followed repository's pull request and CI staying current (Codex on
  /// #812); fails_when=the status sweep refreshes only registered rows, so CI finishing or a PR
  /// merging elsewhere leaves a followed repository's state stale; why_new=review;
  /// seam=VCSStatusService.refreshWorkroomStatuses (gh stubbed); no_claim=the timer's interval
  func testTheSweepRefreshesAFollowedRepositorysGitHubStateOnTheWorkroomsCadence() async throws {
    let status = makeStatus(onGitHub: true)
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    let root = repo("app", branch: "feature/x")
    try await cd(store, tab, root)
    let checked = try XCTUnwrap(status.followedStatuses[root]?.ciCheckedAt)
    let probed = pullRequestBranches.count

    status.refreshWorkroomStatuses()
    await status.statusSweepTask?.value
    await status.followedStatusSettled()
    XCTAssertEqual(pullRequestBranches.count, probed, "not again within the CI TTL")

    status.followedStatuses[root]?.ciCheckedAt = checked.addingTimeInterval(-3600)
    status.refreshWorkroomStatuses()
    await status.statusSweepTask?.value
    await status.followedStatusSettled()
    XCTAssertEqual(pullRequestBranches.count, probed + 1, "once it is stale, as a workroom's")
  }

  /// Value: protects=arrow-keying past terminals in different repositories (review of #807,
  /// finding 5); fails_when=a repository followed for less than the selection's debounce forks
  /// git and gh; why_new=review; seam=VCSStatusService follow/unfollow (gh stubbed);
  /// no_claim=the folder's resolve
  func testARepositoryPassedByQuicklyIsNotProbed() async throws {
    let status = makeStatus(onGitHub: true, debounce: 0.3)
    // Even while the repository passed by lingers in its unfollow grace.
    status.followedUnfollowGrace = 3600
    let one = repo("one", branch: "passed-by")
    let two = repo("two")

    status.follow(one)
    status.unfollow(one)
    status.follow(two)
    await status.followedStatusSettled()

    XCTAssertEqual(pullRequestBranches, ["main"], "only the repository stayed on is asked about")
    XCTAssertEqual(status.followedStatuses[two]?.changedFiles?.map(\.path), ["src/a.txt"])
  }
}
