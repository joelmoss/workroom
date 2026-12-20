import XCTest

final class DashboardWindowSettingsUITests: XCTestCase {
  func testWindowAccountsUpdateLivePersistAndRestoreCodexBarOrder() throws {
    continueAfterFailure = false
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = XCUIApplication()
    app.launchArguments += [
      "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
      "-WorkroomDashboardOnce", cli.path, "-appearance", "dark",
    ]
    app.launchEnvironment["WR_DASHBOARD_FIXTURE"] = "preferences"

    // DefaultsSuite keeps this domain across UI test launches. Borrow only the window choices.
    let suite = try XCTUnwrap(UserDefaults(suiteName: "com.developwithstyle.workroom.tests"))
    let key = "dashboardWindowPreferences"
    let previous = suite.object(forKey: key)
    let previousVisibility = suite.object(forKey: "usageInWindowFooter")
    defer {
      app.terminate()
      suite.set(previous, forKey: key)
      suite.set(previousVisibility, forKey: "usageInWindowFooter")
    }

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
    func openSettings(from name: String, account: Int) {
      meter(name).click()
      let button = app.buttons["dashboard.settings"]
      XCTAssertTrue(button.waitForExistence(timeout: 5), "Settings button in account details")
      button.click()
      XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings window")
      let field = settings.textFields["dashboard.windowLabel.Codex Account \(account)"]
      XCTAssertTrue(field.waitForExistence(timeout: 5), "Inspector for \(name)")
      let fields = settings.textFields.matching(
        NSPredicate(format: "identifier BEGINSWITH 'dashboard.windowLabel.'"))
      XCTAssertEqual(fields.count, 1, "Only the selected account has an editor")
    }
    func click(_ control: XCUIElement) {
      let form = settings.scrollViews.containing(
        .any, identifier: "settings.control.usageInWindowFooter"
      ).firstMatch
      XCTAssertTrue(form.waitForExistence(timeout: 5), "Window usage settings form")
      control.scrollIntoExistence(scrolling: form)
      control.click()
    }
    func selectAccount(_ number: Int) {
      click(settings.buttons["dashboard.account.Codex Account \(number)"])
    }

    // Seed the app's own suite before its first window, then exercise saved choices on relaunch.
    app.launchArguments += ["-WorkroomUITestResetWindowAccounts", "1"]
    app.launch()
    app.launchArguments.removeLast(2)
    let original = ["Codex Account 1", "Codex Account 2", "Codex Account 3", "Claude"]
    assertOrder(original)
    openSettings(from: "Codex Account 2", account: 2)
    let inspector = XCTAttachment(screenshot: settings.screenshot())
    inspector.name = "Account inspector opened from Codex Account 2"
    inspector.lifetime = .keepAlways
    add(inspector)
    let diagnostics = settings.buttons["usage.diagnostics"]
    let form = settings.scrollViews.containing(.any, identifier: "usage.diagnostics").firstMatch
    diagnostics.scrollIntoExistence(scrolling: form, fullyVisible: true)
    let copy = settings.buttons["dashboard.copyDiagnostics"]
    let lastCheck = settings.descendants(matching: .any).matching(
      NSPredicate(format: "label BEGINSWITH 'Last check' OR value BEGINSWITH 'Last check'")
    ).firstMatch
    let collapsedFrame = diagnostics.frame
    XCTAssertFalse(settings.staticTexts["Workroom reads account usage from CodexBar."].exists)
    XCTAssertFalse(lastCheck.exists)
    diagnostics.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5)).click()
    XCTAssertTrue(copy.waitForExistence(timeout: 5), "Clicking the text expands diagnostics")
    XCTAssertEqual(diagnostics.frame, collapsedFrame)
    XCTAssertTrue(lastCheck.exists)
    let expanded = XCTAttachment(screenshot: settings.screenshot())
    expanded.name = "Installed CodexBar diagnostics"
    expanded.lifetime = .keepAlways
    add(expanded)
    diagnostics.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).click()
    XCTAssertTrue(copy.waitForNonExistence(timeout: 5), "Clicking the caret collapses diagnostics")
    XCTAssertEqual(diagnostics.frame, collapsedFrame)
    XCTAssertFalse(lastCheck.exists)
    let toggle = settings.descendants(matching: .any).matching(
      identifier: "settings.control.usageInWindowFooter"
    ).firstMatch
    toggle.scrollIntoView(in: app)
    toggle.click()
    XCTAssertTrue(
      meter("Codex Account 2").waitForNonExistence(timeout: 5),
      "Codex Account 2 meter hidden after disabling window footer usage")
    let hidden = XCTAttachment(screenshot: settings.screenshot())
    hidden.name = "Window footer disabled"
    hidden.lifetime = .keepAlways
    add(hidden)
    XCTAssertTrue(settings.textFields["dashboard.windowLabel.Codex Account 2"].isEnabled)
    toggle.click()
    assertOrder(original)
    settings.buttons["Back"].click()
    XCTAssertTrue(
      settings.buttons["agent.usage"].waitForExistence(timeout: 5),
      "Usage row after navigating back to AI Agents")
    settings.buttons["Forward"].click()
    XCTAssertTrue(settings.textFields["dashboard.windowLabel.Codex Account 2"].exists)
    selectAccount(3)
    let visibility = settings.checkBoxes["Show Codex Account 3 in the window footer"]
    click(visibility)
    XCTAssertTrue(meter("Codex Account 3").waitForNonExistence(timeout: 5), "Account 3 hidden")
    assertOrder(["Codex Account 1", "Codex Account 2", "Claude"])

    selectAccount(1)
    let label = settings.textFields["dashboard.windowLabel.Codex Account 1"]
    click(label)
    // The footer shortens labels over eight characters, but accessibility keeps the full name.
    let customLabel = "Blue Team"
    let renamed = "Codex \(customLabel)"
    label.typeText(customLabel)
    assertOrder([renamed, "Codex Account 2", "Claude"])
    XCTAssertTrue(meter(renamed).label.contains("17% used"))
    selectAccount(2)
    settings.buttons["dashboard.account.Codex Account 2"].rightClick()
    app.menuItems["Move Up"].click()
    assertOrder(["Codex Account 2", renamed, "Claude"])
    click(settings.buttons["Move Claude Up"])
    let customized = ["Claude", "Codex Account 2", renamed]
    assertOrder(customized)

    app.terminate()
    app.launch()
    assertOrder(customized)
    openSettings(from: renamed, account: 1)
    XCTAssertEqual(label.value as? String, customLabel)
    let restore = settings.buttons["Restore CodexBar Order"]
    click(restore)
    assertOrder([renamed, "Codex Account 2", "Claude"])
    XCTAssertFalse(restore.isEnabled)
    selectAccount(3)
    click(visibility)
    assertOrder([renamed, "Codex Account 2", "Codex Account 3", "Claude"])
    selectAccount(1)
    click(label)
    label.typeKey("a", modifierFlags: .command)
    label.typeKey(.delete, modifierFlags: [])
    assertOrder(original)
    settings.buttons["settingsPane.general"].click()
    settings.buttons["settingsPane.agent"].click()
    settings.buttons["agent.usage"].click()
    let first = settings.buttons["dashboard.account.Codex Account 1"]
    let second = settings.buttons["dashboard.account.Codex Account 2"]
    first.click(forDuration: 0.3, thenDragTo: second)
    assertOrder(["Codex Account 2", "Codex Account 1", "Codex Account 3", "Claude"])
    XCTAssertTrue(label.exists)
    click(restore)
    for delta in [-400, 500] {
      let width = settings.frame.width
      let corner = settings.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
        .withOffset(CGVector(dx: -2, dy: -2))
      corner.click(
        forDuration: 0.2,
        thenDragTo: corner.withOffset(
          CGVector(dx: delta, dy: delta)))
      let form = settings.scrollViews.containing(.any, identifier: label.identifier).firstMatch
      label.scrollIntoExistence(scrolling: form, fullyVisible: true)
      let shot = XCTAttachment(screenshot: settings.screenshot())
      shot.name = "Inspector \(settings.frame.size)"
      shot.lifetime = .keepAlways
      add(shot)
      XCTAssertTrue(delta < 0 ? settings.frame.width < width : settings.frame.width > width)
      if delta < 0 { XCTAssertEqual(settings.frame.width, 720, accuracy: 1) }
      XCTAssertTrue(settings.frame.contains(label.frame))
      settings.buttons["Back"].click()
      let overview = XCTAttachment(screenshot: settings.screenshot())
      overview.name = "AI Agents \(settings.frame.size)"
      overview.lifetime = .keepAlways
      add(overview)
      for row in ["usage", "commands", "integrations"] {
        let button = settings.buttons["agent.\(row)"]
        XCTAssertTrue(button.exists && settings.frame.contains(button.frame))
      }
      settings.buttons["Forward"].click()
    }
  }
}
