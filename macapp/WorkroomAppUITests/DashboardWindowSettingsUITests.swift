import XCTest

final class DashboardWindowSettingsUITests: XCTestCase {
  func testWindowAccountsUpdateLivePersistAndRestoreCodexBarOrder() throws {
    continueAfterFailure = false
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = XCUIApplication()
    app.launchArguments += [
      "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
      "-WorkroomDashboardOnce", cli.path,
    ]
    app.launchEnvironment["WR_DASHBOARD_FIXTURE"] = "preferences"

    // DefaultsSuite keeps this domain across UI test launches. Borrow only the window choices.
    let suite = try XCTUnwrap(UserDefaults(suiteName: "com.developwithstyle.workroom.tests"))
    let key = "dashboardWindowPreferences"
    let previous = suite.object(forKey: key)
    defer {
      app.terminate()
      suite.set(previous, forKey: key)
    }
    suite.removeObject(forKey: key)

    let meters = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    func meter(_ name: String) -> XCUIElement {
      meters.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name) quota")).firstMatch
    }
    func assertOrder(_ names: [String], line: UInt = #line) {
      var left: CGFloat = -.infinity
      for name in names {
        let item = meter(name)
        XCTAssertTrue(item.waitForExistence(timeout: 15), name, line: line)
        XCTAssertGreaterThan(item.frame.minX, left, name, line: line)
        left = item.frame.minX
        XCTAssertFalse(item.label.localizedCaseInsensitiveContains("private"), line: line)
        XCTAssertFalse(item.label.contains("codex-managed:"), line: line)
      }
      XCTAssertEqual(meters.count, names.count, line: line)
    }

    let settings = app.windows["Settings"]
    func openSettings() {
      meter("Codex Account 2").click()
      let button = app.buttons["dashboard.settings"]
      XCTAssertTrue(button.waitForExistence(timeout: 5), "Settings button in account details")
      button.click()
      XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings window")
    }
    func click(_ control: XCUIElement) {
      let form = settings.scrollViews.containing(
        .any, identifier: "settings.control.usageInWindowFooter"
      ).firstMatch
      XCTAssertTrue(form.waitForExistence(timeout: 5), "Window usage settings form")
      control.scrollIntoExistence(scrolling: form)
      control.click()
    }

    app.launch()
    let original = ["Codex Account 1", "Codex Account 2", "Codex Account 3", "Claude"]
    assertOrder(original)
    openSettings()
    let visibility = settings.checkBoxes["Show Codex Account 3 in the window footer"]
    click(visibility)
    XCTAssertTrue(meter("Codex Account 3").waitForNonExistence(timeout: 5), "Account 3 hidden")
    assertOrder(["Codex Account 1", "Codex Account 2", "Claude"])

    let label = settings.textFields["dashboard.windowLabel.Codex Account 1"]
    click(label)
    // The footer shortens labels over eight characters, but accessibility keeps the full name.
    let customLabel = "Blue Team"
    let renamed = "Codex \(customLabel)"
    label.typeText(customLabel)
    assertOrder([renamed, "Codex Account 2", "Claude"])
    XCTAssertTrue(meter(renamed).label.contains("17% used"))
    click(settings.buttons["Move Codex Account 2 Up"])
    assertOrder(["Codex Account 2", renamed, "Claude"])
    click(settings.buttons["Move Claude Up"])
    let customized = ["Claude", "Codex Account 2", renamed]
    assertOrder(customized)

    app.terminate()
    app.launch()
    assertOrder(customized)
    openSettings()
    let restore = settings.buttons["Restore CodexBar Order"]
    click(restore)
    assertOrder([renamed, "Codex Account 2", "Claude"])
    XCTAssertFalse(restore.isEnabled)
    click(visibility)
    assertOrder([renamed, "Codex Account 2", "Codex Account 3", "Claude"])
    click(label)
    label.typeKey("a", modifierFlags: .command)
    label.typeKey(.delete, modifierFlags: [])
    assertOrder(original)
  }
}
