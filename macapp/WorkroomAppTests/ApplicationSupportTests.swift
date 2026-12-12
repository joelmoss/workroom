import Foundation
import XCTest

@testable import Workroom

/// A fixture launched with a throwaway `HOME` keeps everything the app keeps in Application
/// Support (its daemon's socket, layouts, backups, config) under that `HOME`, never in the
/// developer's real Library; any other launch keeps the user's own.
final class ApplicationSupportTests: XCTestCase {
  func testAGivenHomeHoldsApplicationSupport() {
    XCTAssertEqual(
      FileManager.default.applicationSupport(home: "/tmp/qa").path,
      "/tmp/qa/Library/Application Support")
    XCTAssertEqual(
      FileManager.default.applicationSupport(home: nil),
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    // A hosted unit run is no UI launch: it is given no home of its own.
    XCTAssertNil(AppEnvironment.launchHome)
  }

  /// The daemon's socket, the folder `workroom` in a pane is told to reach (`WORKROOM_DAEMON`),
  /// goes under the given home.
  func testTheDaemonSocketGoesUnderTheGivenHome() throws {
    let home = FileManager.default.temporaryDirectory
      .appendingPathComponent(String(UUID().uuidString.prefix(8)), isDirectory: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let socket = try PersistentSessionPaths.preferredSocketPath(home: home.path, backend: .daemon)
    XCTAssertTrue(
      socket.hasPrefix(home.appendingPathComponent("Library/Application Support/").path), socket)
    XCTAssertTrue(socket.hasSuffix("/sessions/workroomd"), socket)
  }
}
