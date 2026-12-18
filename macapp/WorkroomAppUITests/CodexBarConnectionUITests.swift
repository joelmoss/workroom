import XCTest

final class CodexBarConnectionUITests: XCTestCase {
  func testSettingsRecoversClaudeWithoutUsageOrCodexBar() throws {
    continueAfterFailure = false
    let id = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "workroom-agent-usage-ui-\(id)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    // A skipped upgrade: Claude still points at the missing wrapper and the original record
    // survives. No rate-limit cache, provider process or CodexBar executable.
    let installed = [
      "type": "command", "command": "'\(root.path)/claude-status-line-bridge.sh'",
    ]
    let record: [String: Any] = [
      "version": 1, "installedStatusLine": installed,
      "priorStatusLine": ["type": "command", "command": "echo previous"],
    ]
    try JSONSerialization.data(withJSONObject: ["statusLine": installed])
      .write(to: root.appendingPathComponent("settings.json"), options: .withoutOverwriting)
    try JSONSerialization.data(withJSONObject: record)
      .write(
        to: root.appendingPathComponent("claude-status-line-metadata.json"),
        options: .withoutOverwriting)

    let app = XCUIApplication()
    app.launchEnvironment["WORKROOM_UI_CLAUDE_BRIDGE_ID"] = id
    app.launchArguments += [
      "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
      "-WorkroomCodexBarSetup", root.path,
    ]
    app.launch()
    defer { app.terminate() }
    XCTAssertTrue(app.buttons["usage.setup"].waitForExistence(timeout: 15), "Usage setup prompt")
    app.typeKey(",", modifierFlags: .command)
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings for Claude recovery")
    settings.buttons["settingsPane.agent"].click()
    let repair = settings.buttons["settings.control.repairClaudeBridge"]
    let remove = settings.buttons["settings.control.removeClaudeBridge"]
    XCTAssertTrue(repair.waitForExistence(timeout: 5), "Claude repair button")
    XCTAssertTrue(repair.scrollIntoView(in: app))
    XCTAssertTrue(repair.isEnabled)
    XCTAssertTrue(remove.isEnabled && remove.isHittable)
    let shot = XCTAttachment(screenshot: settings.screenshot())
    shot.name = "Claude status line recovery without CodexBar or usage"
    shot.lifetime = .keepAlways
    add(shot)

    repair.click()
    XCTAssertTrue(repair.wait(for: \.isEnabled, toEqual: false, timeout: 5), "Repair to finish")
    remove.click()
    XCTAssertTrue(remove.waitForNonExistence(timeout: 5), "Remove button to disappear")
    XCTAssertFalse(repair.exists)
  }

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
    XCTAssertTrue(prompt.waitForExistence(timeout: 15), "Show Agent Usage prompt")
    app.buttons["usage.dismiss"].click()
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5), "Dismissal of setup prompt")
    app.typeKey(",", modifierFlags: .command)
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Usage settings")
    settings.buttons["settingsPane.agent"].click()
    settings.buttons["usage.restore"].click()
    XCTAssertTrue(prompt.waitForExistence(timeout: 5), "Restored setup prompt")
    settings.buttons[XCUIIdentifierCloseWindow].click()
    prompt.click()
    let retry = settings.buttons["usage.check"]
    XCTAssertTrue(retry.waitForExistence(timeout: 5), "Check Again button")
    let marker = root.appendingPathComponent("installed")
    try Data().write(to: marker)
    retry.click()
    XCTAssertTrue(
      settings.staticTexts["usage.compatible"].waitForExistence(timeout: 5), "Compatible CLI")
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5), "Setup prompt hidden after discovery")
    try FileManager.default.removeItem(at: marker)
    retry.click()
    XCTAssertTrue(prompt.waitForExistence(timeout: 5), "Setup prompt after removal")
  }
}
