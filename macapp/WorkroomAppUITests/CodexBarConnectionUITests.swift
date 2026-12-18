import XCTest

final class CodexBarConnectionUITests: XCTestCase {
  func testSetupFindsAnInstallationAndRestoresTheDismissedPrompt() throws {
    continueAfterFailure = false
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = XCUIApplication()
    let fixture = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    app.launchEnvironment["WR_CODEXBAR_SETUP_CLI"] = fixture.path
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
    let marker = root.appendingPathComponent("installed")
    try Data().write(to: marker)
    retry.click()
    XCTAssertTrue(settings.staticTexts["usage.compatible"].waitForExistence(timeout: 5))
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
    try FileManager.default.removeItem(at: marker)
    retry.click()
    XCTAssertTrue(prompt.waitForExistence(timeout: 5))
  }
}
