import Foundation
import XCTest

@testable import Workroom

/// Use real executable fixtures so the tests exercise helper paths, symlinks and --version
/// without consulting Launch Services, the user's PATH or any provider.
final class CodexBarInstallationTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    UUID().uuidString)

  override func setUpWithError() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: root)
  }

  private func executable(_ path: String, output: String, exit: Int = 0) throws -> URL {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let script = """
      #!/bin/sh
      [ "$#" = 1 ] && [ "$1" = '--version' ] || exit 64
      echo '\(output)'
      exit \(exit)
      """
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
  }

  func testPrefersRunningThenInstalledThenPathAndHonoursExplicitSelection() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let running = root.appendingPathComponent("Running Copy.app")
    let installed = root.appendingPathComponent("Installed.app")
    let helper = "Contents/Helpers/CodexBarCLI"
    let first = try executable("Running Copy.app/\(helper)", output: "CodexBar 0.87.0")
    let second = try executable("Installed.app/\(helper)", output: "CodexBar 0.88.0")
    let cli = try executable("bin/codexbar", output: "CodexBar 0.89.0")
    func discover(selected: URL? = nil) async -> CodexBarInstallation.Discovery {
      await CodexBarInstallation.discover(
        minimum: minimum, selected: selected, running: [running], installed: [installed, running],
        path: cli.deletingLastPathComponent().path)
    }
    let preferred = await discover()
    XCTAssertEqual(
      preferred, .found(.init(executable: first, source: .runningApp, version: minimum)))
    let selected = await discover(selected: cli)
    let cliVersion = try XCTUnwrap(SemanticVersion("0.89.0"))
    XCTAssertEqual(selected, .found(.init(executable: cli, source: .selected, version: cliVersion)))
    try FileManager.default.removeItem(at: first)
    let missing = await discover(selected: first)
    XCTAssertEqual(missing, .missing)
    let fallback = await discover()
    let installedVersion = try XCTUnwrap(SemanticVersion("0.88.0"))
    XCTAssertEqual(
      fallback, .found(.init(executable: second, source: .installedApp, version: installedVersion)))
    try FileManager.default.removeItem(at: second)
    let standalone = await discover()
    XCTAssertEqual(standalone, .found(.init(executable: cli, source: .path, version: cliVersion)))
  }

  func testSkipsIncompatibleCandidatesButReportsAnOldVersionIfNoneQualify() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let old = try executable("old/codexbar", output: "CodexBar 0.87.0-beta.1")
    let good = try executable("current/CodexBarCLI", output: "CodexBar 0.87.0")
    let link = root.appendingPathComponent("current/codexbar")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
    let path = "\(old.deletingLastPathComponent().path):\(link.deletingLastPathComponent().path)"
    let found = await CodexBarInstallation.discover(
      minimum: minimum, running: [], installed: [], path: path)
    XCTAssertEqual(found, .found(.init(executable: link, source: .path, version: minimum)))
    try FileManager.default.removeItem(at: good)
    let outdated = await CodexBarInstallation.discover(
      minimum: minimum, running: [], installed: [], path: path)
    let beta = try XCTUnwrap(SemanticVersion("0.87.0-beta.1"))
    XCTAssertEqual(outdated, .outdated(.init(executable: old, source: .path, version: beta)))
  }

  func testDoesNotAcceptUnversionedOrFailedCommands() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    for url in [
      try executable("unknown", output: "CodexBar"),
      try executable("wrong", output: "AnotherTool 1.0.0"),
      try executable("failed", output: "CodexBar 0.87.0", exit: 1),
    ] {
      let result = await CodexBarInstallation.discover(
        minimum: minimum, selected: url, running: [], installed: [], path: "")
      XCTAssertEqual(result, .probeFailed(url))
    }
  }
}
