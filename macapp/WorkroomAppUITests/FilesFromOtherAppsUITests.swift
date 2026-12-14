import AppKit
import XCTest

/// Opening a file from another app (#949, ADR 0092), as Finder and `open` do it: Launch Services
/// launches Workroom with the file, rather than `XCUIApplication.launch()` starting it bare. A file
/// handed over that way once went into the restored window before it was on screen, and its tab
/// never loaded. Run in the VM, this class only (`make app-uitest-vm`).
final class FilesFromOtherAppsUITests: XCTestCase {
  private var app: XCUIApplication?
  private var folder: URL?

  override func setUpWithError() throws {
    continueAfterFailure = false
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("files-from-other-apps-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    self.folder = folder
  }

  override func tearDownWithError() throws {
    app?.terminate()
    if let folder { try? FileManager.default.removeItem(at: folder) }
  }

  /// The app under test, beside this test's runner in the build products.
  private func appURL() throws -> URL {
    // …/Products/Debug/WorkroomAppUITests-Runner.app/Contents/PlugIns/WorkroomAppUITests.xctest
    let products = Bundle(for: Self.self).bundleURL
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let apps = try FileManager.default.contentsOfDirectory(
      at: products, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "app" && !$0.lastPathComponent.hasSuffix("-Runner.app") }
    return try XCTUnwrap(
      apps.first {
        Bundle(url: $0)?.bundleIdentifier?.hasPrefix("com.developwithstyle.workroom") == true
      }, "no app beside the runner in \(products.path)")
  }

  /// A text file holding `marker`, outside every project.
  private func file(_ name: String, marker: String) throws -> URL {
    let url = try XCTUnwrap(folder).appendingPathComponent(name)
    try "\(marker)\n".write(to: url, atomically: true, encoding: .utf8)
    return url
  }

  /// Hands `url` to the app as Finder does, launching it when it isn't running.
  private func open(_ url: URL, with appURL: URL) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = [
      "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
    ]
    configuration.activates = true
    let opened = expectation(description: "Launch Services opened \(url.lastPathComponent)")
    NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) {
      _, error in
      XCTAssertNil(error, "Launch Services couldn't open \(url.lastPathComponent)")
      opened.fulfill()
    }
    wait(for: [opened], timeout: 30)
  }

  private func shows(_ app: XCUIApplication, _ marker: String) -> XCUIElement {
    app.textViews.matching(NSPredicate(format: "value CONTAINS %@", marker)).firstMatch
  }

  /// Workroom launched by opening a file shows the file's text in a file tab, and a file opened
  /// into it after that does too.
  func testAFileThatLaunchesWorkroomOpensAndLoads() throws {
    let appURL = try appURL()
    let id = try XCTUnwrap(Bundle(url: appURL)?.bundleIdentifier)
    let app = XCUIApplication(bundleIdentifier: id)
    self.app = app
    app.terminate()

    open(try file("first.txt", marker: "FIRST_FROM_FINDER"), with: appURL)
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "Workroom didn't come up")
    XCTAssertTrue(
      shows(app, "FIRST_FROM_FINDER").waitForExistence(timeout: 30),
      "the file that launched Workroom never loaded in its tab")

    open(try file("second.txt", marker: "SECOND_FROM_FINDER"), with: appURL)
    XCTAssertTrue(
      shows(app, "SECOND_FROM_FINDER").waitForExistence(timeout: 20),
      "a file opened into the running app never loaded")
  }
}
