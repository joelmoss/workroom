import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// A followed repository's registration with the router, and the router's holds on it. Split from
/// the other `FollowedRepositoryWritesTestCase` classes so they run on separate parallel workers.
@MainActor
final class FollowedRepositoryRegistrationAndHoldsTests: FollowedRepositoryWritesTestCase {
  // MARK: Registration

  /// Value: protects=the registration lasting exactly while some window follows the repository
  /// (AC 2); fails_when=it is dropped while a window still follows it, or outlives the last one;
  /// why_new=#808; seam=AppStore x2 + the router; no_claim=window close (below)
  func testTheRegistrationLastsWhileSomeWindowFollowsTheRepository() async throws {
    let status = makeStatus()
    let first = makeStore(status)
    let second = makeStore(status)
    let root = repo("app")
    let location = try await RepositoryLocation.local(root)
    do {
      _ = try await router.writer(for: location)
      XCTFail("nothing follows it yet: a write needs a registration")
    } catch {}
    let firstTab = try await openTerminal(first)
    try await cd(first, firstTab, root)
    let secondTab = try await openTerminal(second)
    try await cd(second, secondTab, root)
    XCTAssertTrue(router.isHeldFollowed(location))
    _ = try await router.writer(for: location)

    try await cd(first, firstTab, folder("elsewhere"))
    XCTAssertTrue(router.isHeldFollowed(location), "the other window still follows it")
    XCTAssertEqual(second.inspectorActionTarget, .followed(root: root))

    // A project reload replaces the projects' registrations, never a followed repository's.
    router.replaceLocal([])
    XCTAssertTrue(router.isHeldFollowed(location))
    _ = try await router.writer(for: location)

    second.selectedTargetID = nil
    await status.followedRegistrationsSettled()
    XCTAssertFalse(router.isHeldFollowed(location), "no window follows it any more")
    XCTAssertNil(router.entry(for: location))
    do {
      _ = try await router.writer(for: location)
      XCTFail("a write to a repository nothing follows is refused")
    } catch {}
  }

  /// Value: protects=a repository let go and followed again while its registration is in flight
  /// (the review of #807's finding 6 class); fails_when=the two holds unbalance: one left behind
  /// with nothing following, or none while a window follows; why_new=#808; seam=VCSStatusService +
  /// the router; no_claim=timing of the real resolve
  func testLettingGoAndFollowingAgainLeavesExactlyOneRegistration() async throws {
    let status = makeStatus()
    let root = repo("app")
    let location = try await RepositoryLocation.local(root)

    status.follow(root)
    status.unfollow(root)
    status.follow(root)
    await status.followedRegistrationsSettled()
    XCTAssertTrue(router.isHeldFollowed(location), "the second follow's hold stands")

    status.unfollow(root)
    await status.followedRegistrationsSettled()
    XCTAssertFalse(router.isHeldFollowed(location), "and its release leaves none")
  }

  /// Value: protects=a closed window letting go of its followed repository's registration;
  /// fails_when=a window that closed while following keeps the repository writable for good;
  /// why_new=#808; seam=AppStore's lifetime; no_claim=AppKit's window teardown
  func testAClosedWindowReleasesItsRegistration() async throws {
    let status = makeStatus()
    let root = repo("app")
    let location = try await RepositoryLocation.local(root)
    weak var closed: AppStore?
    do {
      let store = makeStore(status)
      let tab = try await openTerminal(store)
      try await cd(store, tab, root)
      XCTAssertTrue(router.isHeldFollowed(location))
      closed = store
    }
    for _ in 0..<200 where closed != nil || status.isFollowing(root) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try XCTSkipIf(closed != nil, "the store outlived its last reference in this harness")
    await status.followedRegistrationsSettled()
    XCTAssertFalse(status.isFollowing(root))
    XCTAssertFalse(router.isHeldFollowed(location))
  }

  /// Value: protects=a registered project's repository keeping its own registration (AC 2), and
  /// its Changes actions working in place from a terminal; fails_when=following it replaces or,
  /// on unfollow, removes the project's registration, or the commit goes to a second entry;
  /// why_new=#808; seam=AppStore + the router; no_claim=the sidebar
  func testARegisteredProjectsRepositoryKeepsItsOwnRegistration() async throws {
    let root = repo("platform")
    projects.projects = [Project(path: root, vcs: "git", workrooms: [])]
    router.replaceLocal(try await RepositoryRouter.prepare(projects.projects))
    let location = try XCTUnwrap(router.localLocation(for: root))
    let registered = try XCTUnwrap(router.entry(for: location))
    let row = SidebarID.root(project: projects.projects[0].id)
    let status = makeStatus()
    let store = makeStore(status)
    let tab = try await openTerminal(store)
    try await cd(store, tab, root)

    XCTAssertEqual(store.inspectorActionTarget, .row(row), "it acts as its row, in place")
    XCTAssertEqual(store.remoteState.target?.sid, row)
    XCTAssertNil(store.remoteState.target?.actionTarget.followedRoot)
    let result = await Self.commit(store, .row(row), message: "in place")
    guard case .ok = result else { return XCTFail("commit: \(result)") }
    await settle(store)
    XCTAssertEqual(head(root), "in place")
    XCTAssertEqual(changedPaths(store), [])
    XCTAssertTrue(status.followedStatuses.isEmpty)

    store.selectedTargetID = nil
    await status.followedRegistrationsSettled()
    XCTAssertFalse(router.isHeldFollowed(location))
    XCTAssertEqual(router.entry(for: location), registered, "the project's registration stands")
    _ = try await router.writer(for: location)
  }

  // MARK: The router's holds

  /// Value: protects=the router's followed registrations as counted holds apart from the
  /// projects'; fails_when=one release drops another holder's, a release removes a project's
  /// registration, or a project's is shadowed by a followed one; why_new=#808; seam=RepositoryRouter;
  /// no_claim=remote hosts (never held)
  func testTheRoutersFollowedHoldsAreCountedAndNeverTouchAProjectsRegistration() async throws {
    let router = RepositoryRouter()
    let root = repo("app")
    let location = try await RepositoryLocation.local(root)
    let other = try await RepositoryLocation.local(folder("main"))
    let followed = try RepositoryRouter.Registration(
      location: location, sharedLocation: location, localSourcePath: root)

    router.holdFollowed(followed)
    router.holdFollowed(followed)
    router.releaseFollowed(location)
    XCTAssertEqual(router.entry(for: location)?.sharedLocation, location, "one hold still stands")
    XCTAssertEqual(router.localLocation(for: root), location)
    router.releaseFollowed(location)
    XCTAssertNil(router.entry(for: location))
    XCTAssertNil(router.localLocation(for: root))
    router.releaseFollowed(location)
    XCTAssertFalse(router.isHeldFollowed(location), "a release with no hold does nothing")

    // A project's registration of the same place routes it, and no release removes it.
    router.replaceLocal([try .init(location: location, sharedLocation: other)])
    router.holdFollowed(followed)
    XCTAssertEqual(router.entry(for: location)?.sharedLocation, other)
    router.releaseFollowed(location)
    router.releaseFollowed(location)
    XCTAssertEqual(router.entry(for: location)?.sharedLocation, other)
  }

  /// Value: protects=what a followed repository's writes are serialised on; fails_when=a linked
  /// worktree is registered as its own repository (its commits would race its main working
  /// tree's), or a plain repository as anything but itself; why_new=#808;
  /// seam=VCSStatusService.followedRegistration, real git; no_claim=submodules, bare repositories
  func testALinkedWorktreeSharesItsMainRepositorysWriteLock() async throws {
    let main = repo("main")
    let linked = scratch.appendingPathComponent("linked").path
    sh("git worktree add -q -b side '\(linked)'", in: main)

    let plain = await VCSStatusService.followedRegistration(root: main)
    let worktree = await VCSStatusService.followedRegistration(root: linked)

    let mainLocation = try await RepositoryLocation.local(main)
    let linkedLocation = try await RepositoryLocation.local(linked)
    XCTAssertEqual(plain?.location, mainLocation)
    XCTAssertEqual(plain?.entry.sharedLocation, mainLocation)
    XCTAssertEqual(worktree?.location, linkedLocation)
    XCTAssertEqual(worktree?.entry.sharedLocation, mainLocation)
  }
}
