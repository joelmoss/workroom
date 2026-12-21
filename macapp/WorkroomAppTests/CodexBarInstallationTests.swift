import Foundation
import XCTest

@testable import Workroom

/// Use real executable fixtures so the tests exercise helper paths, symlinks and --version
/// without consulting Launch Services, the user's PATH or any provider.
final class CodexBarInstallationTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    UUID().uuidString)

  @MainActor
  func testDevConnectsToCodexBarExceptInTestProcesses() {
    let select = AppEnvironment.select
    XCTAssertTrue(CodexBarConnection.usesLiveDashboard(in: select(false, false, false)))
    XCTAssertFalse(CodexBarConnection.usesLiveDashboard(in: select(true, false, false)))
    XCTAssertFalse(CodexBarConnection.usesLiveDashboard(in: select(false, true, false)))
    XCTAssertNil(CodexBarConnection.live)
  }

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
      echo "$*" >> "$0.invoked"
      [ "$#" = 1 ] && [ "$1" = '--version' ] || exit 64
      echo '\(output)'
      exit \(exit)
      """
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
  }

  @MainActor
  func testSetupDiagnosticsNeverCopyTheSelectedPathOrFreeFormVersionSuffix() async throws {
    let cli = URL(fileURLWithPath: "/Users/private@example.org/codexbar")
    let version = try XCTUnwrap(SemanticVersion("0.88.0-private+secret"))
    let connection = CodexBarConnection(selected: cli) { _, _, _ in
      .found(.init(executable: cli, source: .selected, version: version))
    }
    await connection.check().value
    let report = DashboardDiagnostics(connection: connection).text
    XCTAssertTrue(report.contains("Source: Selected CLI"))
    XCTAssertTrue(report.contains("Version: 0.88.0"))
    XCTAssertTrue(report.contains("Accounts: Not checked"))
    XCTAssertFalse(report.contains("Last check: Never"))
    XCTAssertFalse(report.contains("private"))
    XCTAssertFalse(report.contains("secret"))
    XCTAssertFalse(report.contains("/"))
  }

  @MainActor
  func testSkipsOldRunningCopyUntilRetryOrUpgradeEvenWhenAnotherCopyWorks() async throws {
    let app = root.appendingPathComponent("Running.app")
    let helper = "Running.app/Contents/Helpers/CodexBarCLI"
    let old = try executable(helper, output: "CodexBar 0.86.0")
    let cli = try executable("bin/codexbar", output: "CodexBar 0.87.0")
    let connection = CodexBarConnection { selected, rejections, _ in
      await CodexBarInstallation.discover(
        minimum: CodexBarConnection.minimum, selected: selected, running: [app], installed: [],
        path: { @Sendable in cli.deletingLastPathComponent().path }, verifyApp: { _ in true },
        rejections: rejections)
    }
    await connection.check().value
    XCTAssertEqual(connection.installation?.source, .path)
    try FileManager.default.removeItem(at: cli)
    await connection.check().value
    guard case .outdated(let copy) = connection.discovery else { return XCTFail("Expected update") }
    XCTAssertEqual(copy.source, .runningApp)
    XCTAssertEqual(
      try String(contentsOfFile: old.path + ".invoked", encoding: .utf8), "--version\n")
    await connection.check(retry: true).value
    XCTAssertEqual(
      try String(contentsOfFile: old.path + ".invoked", encoding: .utf8),
      "--version\n--version\n")
    _ = try executable(helper, output: "CodexBar 0.88.0")
    await connection.check().value
    XCTAssertEqual(connection.installation?.source, .runningApp)
  }

  @MainActor
  func testConnectionNoticesMovesAndRemovalButNeverSubstitutesForASelection() async throws {
    let bin = root.appendingPathComponent("bin")
    let connection = CodexBarConnection { selected, rejections, _ in
      await CodexBarInstallation.discover(
        minimum: CodexBarConnection.minimum, selected: selected, running: [], installed: [],
        path: { @Sendable in bin.path }, rejections: rejections)
    }
    await connection.check().value
    XCTAssertEqual(connection.discovery, .missing)
    let cli = try executable("bin/codexbar", output: "CodexBar 0.87.0")
    await connection.check().value
    XCTAssertEqual(connection.installation?.source, .path)
    let custom = try executable("custom", output: "CodexBar 0.88.0")
    await connection.select(custom).value
    XCTAssertEqual(connection.installation?.executable, custom)
    let moved = root.appendingPathComponent("moved")
    try FileManager.default.moveItem(at: custom, to: moved)
    await connection.executableFailed(custom)?.value
    XCTAssertEqual(connection.discovery, .missing)
    await connection.select(moved).value
    XCTAssertEqual(connection.installation?.executable, moved)
    await connection.select(nil).value
    XCTAssertEqual(connection.installation?.executable, cli)
    try FileManager.default.removeItem(at: cli)
    await connection.check().value
    XCTAssertEqual(connection.discovery, .missing)
    XCTAssertEqual(
      try String(contentsOfFile: cli.path + ".invoked", encoding: .utf8),
      "--version\n--version\n")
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
        path: { cli.deletingLastPathComponent().path },
        verifyApp: { $0.path == running.path || $0.path == installed.path })
    }
    let preferred = await discover()
    XCTAssertEqual(
      preferred, .found(.init(executable: first, source: .runningApp, version: minimum)),
      "Expected the running app's --version probe to succeed")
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

  func testUnsignedHelperIsNeverProbedAutomaticallyEvenThroughPath() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let app = root.appendingPathComponent("Unsigned.app")
    let helper = try executable(
      "Unsigned.app/Contents/Helpers/CodexBarCLI", output: "CodexBar 0.87.0")
    let link = root.appendingPathComponent("codexbar")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
    let standalone = try executable("bin/codexbar", output: "CodexBar 0.87.0")
    let path = "\(root.path):\(standalone.deletingLastPathComponent().path)"
    let automatic = await CodexBarInstallation.discover(
      minimum: minimum, running: [app], installed: [app], path: { path })
    XCTAssertEqual(
      automatic, .found(.init(executable: standalone, source: .path, version: minimum)),
      "Only the standalone CLI should answer --version")
    let unregistered = await CodexBarInstallation.discover(
      minimum: minimum, running: [], installed: [], path: { self.root.path })
    guard case .untrusted = unregistered else { return XCTFail("Expected an untrusted app") }
    for url in [helper, link] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".invoked"))
    }
    let selected = await CodexBarInstallation.discover(
      minimum: minimum, selected: helper, running: [], installed: [],
      path: {
        XCTFail("Explicit selection must not start a login shell")
        return path
      })
    XCTAssertEqual(
      selected, .found(.init(executable: helper, source: .selected, version: minimum)),
      "Explicit selection should allow the custom build's --version probe")
    XCTAssertTrue(FileManager.default.fileExists(atPath: helper.path + ".invoked"))
  }

  func testPathLinkToAppMainExecutableNeverLaunchesIt() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let main = try executable("Other.app/Contents/MacOS/Other", output: "CodexBar 0.87.0")
    let link = root.appendingPathComponent("codexbar")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: main)
    let result = await CodexBarInstallation.discover(
      minimum: minimum, running: [], installed: [], path: { self.root.path },
      verifyApp: { _ in true })
    guard case .untrusted = result else { return XCTFail("Only a verified helper may run") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: link.path + ".invoked"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: main.path + ".invoked"))
  }

  func testOfficialReleaseAndHelperPassPublisherVerification() throws {
    guard let path = ProcessInfo.processInfo.environment["WR_CODEXBAR_SIGNED_APP"] else {
      throw XCTSkip("Set TEST_RUNNER_WR_CODEXBAR_SIGNED_APP to an extracted official CodexBar.app")
    }
    XCTAssertTrue(CodexBarInstallation.verifiedApp(URL(fileURLWithPath: path)))
  }

  func testCheckingAgainReadsTheUpdatedLoginPath() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let cli = try executable("new/bin/codexbar", output: "CodexBar 0.87.0")
    let pathFile = root.appendingPathComponent("path")
    func check() async -> CodexBarInstallation.Discovery {
      await CodexBarInstallation.discover(
        minimum: minimum, running: [], installed: [],
        path: { (try? String(contentsOf: pathFile, encoding: .utf8)) ?? "" })
    }
    let before = await check()
    XCTAssertEqual(before, .missing)
    try Data(cli.deletingLastPathComponent().path.utf8).write(to: pathFile)
    let after = await check()
    XCTAssertEqual(after, .found(.init(executable: cli, source: .path, version: minimum)))
  }

  func testCancelledSearchDoesNotReportAMissingInstallation() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let result = await Task {
      await CodexBarInstallation.discover(
        minimum: minimum, running: [], installed: [],
        path: {
          withUnsafeCurrentTask { $0?.cancel() }
          return ""
        })
    }.value
    XCTAssertEqual(result, .cancelled)
  }

  func testSkipsIncompatibleCandidatesButReportsAnOldVersionIfNoneQualify() async throws {
    let minimum = try XCTUnwrap(SemanticVersion("0.87.0"))
    let old = try executable("old/codexbar", output: "CodexBar 0.87.0-beta.1")
    let good = try executable("current/CodexBarCLI", output: "CodexBar 0.87.0")
    let link = root.appendingPathComponent("current/codexbar")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
    let path = "\(old.deletingLastPathComponent().path):\(link.deletingLastPathComponent().path)"
    let found = await CodexBarInstallation.discover(
      minimum: minimum, running: [], installed: [], path: { path })
    XCTAssertEqual(found, .found(.init(executable: link, source: .path, version: minimum)))
    try FileManager.default.removeItem(at: good)
    let outdated = await CodexBarInstallation.discover(
      minimum: minimum, running: [], installed: [], path: { path })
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
        minimum: minimum, selected: url, running: [], installed: [], path: { "" })
      XCTAssertEqual(result, .probeFailed(url))
    }
  }
}
