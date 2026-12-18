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
    settings.buttons["agent.integrations"].click()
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

  func testDetectionShowsAccountsWithoutEnablingEitherFooter() throws {
    continueAfterFailure = false
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = XCUIApplication()
    let suite = try XCTUnwrap(UserDefaults(suiteName: "com.developwithstyle.workroom.tests"))
    let keys = ["usageInWindowFooter", "usageInPaneFooter"]
    let previous = keys.map { suite.object(forKey: $0) }
    defer {
      app.terminate()
      for (key, value) in zip(keys, previous) { suite.set(value, forKey: key) }
    }
    for key in keys { suite.removeObject(forKey: key) }
    let fixture = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    app.launchEnvironment["WR_CODEXBAR_SETUP_CLI"] = fixture.path
    app.launchEnvironment["WR_DASHBOARD_FIXTURE"] = "preferences"
    app.launchArguments += [
      "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
      "-WorkroomCodexBarSetup", root.path,
    ]
    app.launch()
    XCTAssertTrue(app.buttons["usage.setup"].waitForExistence(timeout: 15), "Usage setup prompt")
    app.typeKey(",", modifierFlags: .command)
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings window")
    settings.buttons["settingsPane.agent"].click()
    let parent = settings.buttons["settings.breadcrumb.parent"]
    for page in ["commands", "integrations", "usage"] {
      settings.buttons["agent.\(page)"].click()
      XCTAssertTrue(parent.waitForExistence(timeout: 5), "Parent breadcrumb on \(page)")
      XCTAssertEqual(parent.label, "AI Agents")
      if page != "usage" { parent.click() }
    }
    let retry = settings.buttons["usage.check"]
    XCTAssertTrue(retry.waitForExistence(timeout: 5), "Check Again button before installation")
    try Data().write(to: root.appendingPathComponent("installed"))
    retry.click()
    XCTAssertTrue(
      settings.buttons["dashboard.account.Codex Account 1"].waitForExistence(timeout: 10),
      "Codex Account 1 after detecting CodexBar")
    XCTAssertFalse(retry.exists)
    for key in keys {
      let toggle = settings.descendants(matching: .any).matching(
        identifier: "settings.control.\(key)"
      ).firstMatch
      XCTAssertTrue(toggle.isEnabled)
      XCTAssertTrue(["0", "false"].contains("\(toggle.value ?? "")"), key)
      toggle.click()
      XCTAssertTrue(["1", "true"].contains("\(toggle.value ?? "")"), key)
      toggle.click()
      XCTAssertTrue(["0", "false"].contains("\(toggle.value ?? "")"), key)
    }
  }

  func testSetupFindsAnInstallationAndAllowsDismissingThePromptAfterRemoval() throws {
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
      "-WorkroomCodexBarSetup", root.path, "-appearance", "dark",
    ]
    app.launch()
    defer { app.terminate() }
    let prompt = app.buttons["usage.setup"]
    XCTAssertTrue(prompt.waitForExistence(timeout: 15), "Show Agent Usage prompt")
    prompt.click()
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Usage settings")
    let terminal = settings.descendants(matching: .any).matching(
      identifier: "settings.control.usageInPaneFooter"
    ).firstMatch
    let retry = settings.buttons["usage.check"]
    XCTAssertTrue(retry.waitForExistence(timeout: 5), "Check Again button")
    let toggle = settings.descendants(matching: .any).matching(
      identifier: "settings.control.usageInWindowFooter"
    ).firstMatch
    XCTAssertFalse(toggle.exists)
    XCTAssertFalse(terminal.exists)
    XCTAssertTrue(
      settings.staticTexts["CodexBar is required in order to show your agent usage"].exists)
    XCTAssertTrue(settings.descendants(matching: .any)["Get CodexBar for free"].exists)
    let retryFrame = retry.frame
    retry.click()
    XCTAssertEqual(retry.frame, retryFrame)
    XCTAssertTrue(settings.descendants(matching: .any)["Get CodexBar for free"].exists)
    let shot = XCTAttachment(screenshot: settings.screenshot())
    shot.name = "CodexBar not installed"
    shot.lifetime = .keepAlways
    add(shot)
    let diagnostics = settings.buttons["usage.diagnostics"]
    let copy = settings.buttons["dashboard.copyDiagnostics"]
    diagnostics.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)).click()
    XCTAssertTrue(copy.waitForExistence(timeout: 5), "Clicking the text expands diagnostics")
    diagnostics.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).click()
    XCTAssertTrue(copy.waitForNonExistence(timeout: 5), "Clicking the caret collapses diagnostics")
    for delta in [-400, 500] {
      let corner = settings.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
        .withOffset(CGVector(dx: -2, dy: -2))
      corner.click(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: delta, dy: delta)))
      let resized = XCTAttachment(screenshot: settings.screenshot())
      resized.name = "Missing CodexBar \(settings.frame.size)"
      resized.lifetime = .keepAlways
      add(resized)
      XCTAssertTrue(settings.frame.contains(diagnostics.frame))
    }
    let marker = root.appendingPathComponent("installed")
    try Data().write(to: marker)
    retry.click()
    XCTAssertTrue(
      settings.staticTexts["usage.compatible"].waitForExistence(timeout: 5), "Compatible CLI")
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5), "Setup prompt hidden after discovery")
    XCTAssertTrue(toggle.isEnabled)
    XCTAssertTrue(terminal.isEnabled)
    XCTAssertTrue(["1", "true"].contains("\(toggle.value ?? "")"), "Saved preference restored")
    try FileManager.default.removeItem(at: marker)
    retry.click()
    XCTAssertTrue(prompt.waitForExistence(timeout: 5), "Setup prompt after removal")
    XCTAssertFalse(toggle.exists)
    XCTAssertFalse(terminal.exists)
    settings.buttons[XCUIIdentifierCloseWindow].click()
    app.buttons["usage.dismiss"].click()
    XCTAssertTrue(prompt.waitForNonExistence(timeout: 5), "Dismissal of setup prompt")
  }
}
