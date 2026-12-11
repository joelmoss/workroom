import DaemonConnection
import DaemonConnectionTestSupport
import Synchronization
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The host watcher over the File service end to end, on `DaemonFileIntegrationTestCase`'s
/// scaffold.
final class DaemonHostWatcherTests: DaemonFileIntegrationTestCase {
  /// The host watcher end to end: routed to the daemon, and re-subscribed after the connection dies
  /// with exactly one synthetic refresh for the gap.
  @MainActor
  func testTheHostWatcherReconnectsAfterALostConnectionWithOneSyntheticRefresh() async throws {
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let root = try root()
    let seen = Deliveries()
    let current = Locked<DaemonClient?>(nil)
    let router = RepositoryRouter(localFiles: { [socket = daemon.socketPath] context in
      let connection = try await DaemonClient.connect(host: .local, socketPath: socket)
      current.set(connection)
      return try connection.files(context: context)
    })
    let watcher = HostFileWatcher(router: router) { paths, overflow in seen.add(paths, overflow) }
    watcher.start(path: root.path)
    defer { watcher.stop() }
    _ = await seen.wait(2) { false }
    try "1".write(to: root.appendingPathComponent("before.txt"), atomically: true, encoding: .utf8)
    let first = await seen.wait { seen.touched("before.txt") }
    XCTAssertTrue(first)

    let before = seen.all.filter { $0.paths.isEmpty && $0.overflow }.count
    await current.get()?.close()
    let refreshed = await seen.wait {
      seen.all.filter { $0.paths.isEmpty && $0.overflow }.count == before + 1
    }
    XCTAssertTrue(refreshed, "one synthetic refresh once the new subscription is live")
    _ = await seen.wait(1.5) { false }
    XCTAssertEqual(
      seen.all.filter { $0.paths.isEmpty && $0.overflow }.count, before + 1,
      "and no more than one for one gap")

    try "2".write(to: root.appendingPathComponent("after.txt"), atomically: true, encoding: .utf8)
    let after = await seen.wait { seen.touched("after.txt") }
    XCTAssertTrue(after, "changes flow again on the new generation")
  }

  /// A host's watch has no local fallback (#897): while its daemon can't be reached nothing
  /// watches, and once it can, one synthetic refresh says what might have been missed.
  @MainActor
  func testAWatchWithNoFallbackReportsTheGapOnceTheDaemonIsReached() async throws {
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let root = try root()
    let seen = Deliveries()
    let reachable = Locked(false)
    let router = RepositoryRouter(localFiles: { [socket = daemon.socketPath] context in
      guard reachable.get() else { throw VCSError.io("the host is offline") }
      return try await DaemonClient.connect(host: .local, socketPath: socket)
        .files(context: context)
    })
    let watcher = HostFileWatcher(router: router, localFallback: false) { paths, overflow in
      seen.add(paths, overflow)
    }
    watcher.start(path: root.path)
    defer { watcher.stop() }
    try "1".write(to: root.appendingPathComponent("offline.txt"), atomically: true, encoding: .utf8)
    _ = await seen.wait(1.5) { false }
    XCTAssertTrue(seen.all.isEmpty, "nothing watches while the host is offline: \(seen.all)")

    reachable.set(true)
    let refreshed = await seen.wait(10) { seen.all.contains { $0.paths.isEmpty && $0.overflow } }
    XCTAssertTrue(refreshed, "the gap is reported once the daemon's watch is live")
  }

  /// With no daemon (or one that predates the File service) the same watcher is FSEvents, unchanged.
  @MainActor
  func testTheHostWatcherFallsBackToLocalFSEventsWhenTheDaemonCannotWatch() async throws {
    let root = try root()
    let seen = Deliveries()
    let watcher = HostFileWatcher(
      router: RepositoryRouter(localFiles: { _ in throw VCSError.backendVersion("old") })
    ) { paths, overflow in seen.add(paths, overflow) }
    watcher.start(path: root.path)
    defer { watcher.stop() }
    _ = await seen.wait(1.5) { false }
    try "1".write(to: root.appendingPathComponent("native.txt"), atomically: true, encoding: .utf8)
    // `WorkroomFileWatcher` reports the CHANGED DIRECTORY, not the file (no per-file events), so this
    // asserts that a delivery arrives, not what it names. Never `overflow`: nothing was missed.
    let got = await seen.wait { !seen.all.isEmpty }
    XCTAssertTrue(got)
    XCTAssertTrue(seen.all.allSatisfy { !$0.overflow })
  }
}
