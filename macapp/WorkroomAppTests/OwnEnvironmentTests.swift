import Foundation
import XCTest

@testable import Workroom

/// An app started from another Workroom's terminal passes none of that one's daemon, pane,
/// `workroom` or config to the shells it starts, nor to its daemon: it names its own config.
final class OwnEnvironmentTests: XCTestCase {
  private var saved: [String: String] = [:]

  override func setUp() {
    super.setUp()
    let environment = ProcessInfo.processInfo.environment
    for name in WorkroomCLI.inheritedPaneVariables { saved[name] = environment[name] }
  }

  override func tearDown() {
    for name in WorkroomCLI.inheritedPaneVariables {
      if let value = saved[name] { setenv(name, value, 1) } else { unsetenv(name) }
    }
    super.tearDown()
  }

  /// What a process started afterwards inherits, as `env` prints it.
  private func childEnvironment() throws -> [String: String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    return lines.reduce(into: [:]) { environment, line in
      guard let equals = line.firstIndex(of: "=") else { return }
      environment[String(line[..<equals])] = String(line[line.index(after: equals)...])
    }
  }

  /// The values another Workroom's pane gave this process reach no child of it; its own config
  /// does.
  func testAChildSeesNoInheritedPaneVariablesAndItsOwnConfig() throws {
    setenv("WORKROOM_DAEMON", "/other/sessions/workroomd", 1)
    setenv("WORKROOM_PANE", "5A1E0F7E-0D6C-4C9F-9C3E-2B7F1D0A8E11", 1)
    setenv("WORKROOM_BIN_DIR", "/other/sessions/workroomd.bin/path", 1)
    setenv("WORKROOM_CONFIG", "/other/config.json", 1)
    WorkroomCLI.ownEnvironment(config: "/own/config.json")
    let child = try childEnvironment()
    XCTAssertNil(child["WORKROOM_DAEMON"])
    XCTAssertNil(child["WORKROOM_PANE"])
    XCTAssertNil(child["WORKROOM_BIN_DIR"])
    XCTAssertEqual(child["WORKROOM_CONFIG"], "/own/config.json")
  }

  /// A build that keeps no config of its own (Release, Nightly) leaves the CLI to its shared one,
  /// not another build's.
  func testWithNoConfigOfItsOwnTheInheritedOneIsDropped() throws {
    setenv("WORKROOM_CONFIG", "/dev-build/config.json", 1)
    WorkroomCLI.ownEnvironment(config: nil)
    XCTAssertNil(try childEnvironment()["WORKROOM_CONFIG"])
  }
}
