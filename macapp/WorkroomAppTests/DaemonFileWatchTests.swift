import DaemonConnection
import DaemonConnectionTestSupport
import Synchronization
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The File service's change subscriptions end to end, on `DaemonFileIntegrationTestCase`'s
/// scaffold.
final class DaemonFileWatchTests: DaemonFileIntegrationTestCase {
  func testASubscriptionDeliversARealChangeAndStopsAfterUnwatch() async throws {
    let (connection, _) = try await connect()
    let root = try root()
    let files = try await daemonFiles(root, connection: connection)
    let seen = Deliveries()
    let watched = try await files.watch(root: root.path) { event in
      if case .changed(let paths, let overflow) = event { seen.add(paths, overflow) }
    }
    let handle = try XCTUnwrap(watched)
    // Settle: FSEvents may still be reporting the directory's own creation.
    _ = await seen.wait(1.5) { false }

    try "1".write(to: root.appendingPathComponent("first.txt"), atomically: true, encoding: .utf8)
    let got = await seen.wait { seen.touched("first.txt") }
    XCTAssertTrue(got, "a leading event carrying the changed path")
    XCTAssertTrue(seen.all.allSatisfy { !$0.overflow })

    await handle.cancel()
    let before = seen.all.count
    try "2".write(to: root.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
    _ = await seen.wait(2.5) { false }
    XCTAssertEqual(seen.all.count, before, "nothing is delivered after unwatch")
  }

  /// The coalescing bound, end to end: a sustained burst is two-ish deliveries, not one per write.
  func testABurstOfWritesCoalescesToAFewDeliveries() async throws {
    let (connection, _) = try await connect()
    let root = try root()
    let files = try await daemonFiles(root, connection: connection)
    let seen = Deliveries()
    let watched = try await files.watch(root: root.path) { event in
      if case .changed(let paths, let overflow) = event { seen.add(paths, overflow) }
    }
    let handle = try XCTUnwrap(watched)
    _ = await seen.wait(1.5) { false }
    let baseline = seen.all.count
    for index in 0..<300 {
      try "x".write(
        to: root.appendingPathComponent("burst-\(index).txt"), atomically: true, encoding: .utf8)
    }
    let last = await seen.wait { seen.touched("burst-299.txt") }
    XCTAssertTrue(last, "the trailing delivery reports the final state")
    let deliveries = seen.all.count - baseline
    XCTAssertLessThanOrEqual(deliveries, 4, "300 writes must not be ~300 deliveries")
    await handle.cancel()
  }

  func testEverySubscriptionLearnsWhenItsConnectionIsLost() async throws {
    let (connection, _) = try await connect()
    let root = try root()
    let files = try await daemonFiles(root, connection: connection)
    let lost = expectation(description: "lost")
    let watched = try await files.watch(root: root.path) { event in
      if event == .lost { lost.fulfill() }
    }
    let handle = try XCTUnwrap(watched)
    await connection.close()
    await fulfillment(of: [lost], timeout: 5)
    await handle.cancel()  // idempotent, and harmless on a dead connection
  }
}
