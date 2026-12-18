import XCTest

final class CodexBarConnectionUITests: XCTestCase {
  func testSetupFindsAnInstallationAndRestoresTheDismissedPrompt() throws {
    continueAfterFailure = false
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = XCUIApplication()
    app.launchArguments += [
      "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
      "-WorkroomCodexBarSetup", root.path,
    ]
    app.launch()
    defer { app.terminate() }
    let prompt = app.buttons["usage.setup"]
    XCTAssertTrue(prompt.waitForExistence(timeout: 15))
    app.buttons["usage.dismiss"].click()
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
    app.typeKey(",", modifierFlags: .command)
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    settings.buttons["settingsPane.agent"].click()
    settings.buttons["usage.restore"].click()
    XCTAssertTrue(prompt.waitForExistence(timeout: 5))
    settings.buttons[XCUIIdentifierCloseWindow].click()
    prompt.click()
    let retry = settings.buttons["usage.check"]
    XCTAssertTrue(retry.waitForExistence(timeout: 5))
    let fixture = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let cli = root.appendingPathComponent("codexbar")
    try FileManager.default.copyItem(at: fixture, to: cli)
    retry.click()
    XCTAssertTrue(settings.staticTexts["usage.compatible"].waitForExistence(timeout: 5))
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
    try FileManager.default.removeItem(at: cli)
    retry.click()
    XCTAssertTrue(prompt.waitForExistence(timeout: 5))
  }
}
