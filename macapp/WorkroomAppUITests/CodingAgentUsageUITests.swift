import AppKit
import XCTest

final class CodingAgentUsageUITests: XCTestCase {
  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  private func launchedApp(
    agent: String? = nil, terminalTabs: Int? = nil, usageUnavailable: Bool = false,
    dashboard: URL? = nil, scenario: String = "reset", extraArguments: [String] = []
  ) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += extraArguments
    app.launchArguments += ["-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES"]
    if let agent { app.launchArguments += ["-WorkroomUITestUsageCodingAgent", agent] }
    if let dashboard {
      app.launchArguments += ["-WorkroomDashboardOnce", dashboard.path]
      app.launchEnvironment["WR_DASHBOARD_FIXTURE"] = scenario
    }
    if let terminalTabs {
      app.launchArguments += ["-WorkroomUITestTerminalTabs", String(terminalTabs)]
    }
    if usageUnavailable {
      app.launchArguments += ["-WorkroomUITestUsageUnavailable", "1"]
    }
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "Workroom to launch")
    return app
  }

  private func matchingText(in app: XCUIApplication) -> (String) -> XCUIElement {
    { value in
      app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", value)).firstMatch
    }
  }

  private func capture(_ app: XCUIApplication, _ name: String) {
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  private func openDiagnostics(in settings: XCUIElement) -> XCUIElement {
    let diagnostics = settings.buttons["usage.diagnostics"]
    XCTAssertTrue(diagnostics.waitForExistence(timeout: 5), "Diagnostics disclosure")
    let form = settings.scrollViews.containing(.any, identifier: "usage.diagnostics").firstMatch
    // A partly visible disclosure can put its centre on the window's resize border.
    diagnostics.scrollIntoExistence(scrolling: form, fullyVisible: true)
    diagnostics.click()
    return form
  }

  private func copyDiagnostics(in app: XCUIApplication) throws -> String {
    app.buttons["dashboard.settings"].click()
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Usage settings")
    let form = openDiagnostics(in: settings)
    let copy = settings.buttons["dashboard.copyDiagnostics"]
    XCTAssertTrue(copy.waitForExistence(timeout: 5), "Copy Diagnostics button")
    copy.scrollIntoExistence(scrolling: form, fullyVisible: true)
    copy.click()
    XCTAssertTrue(
      settings.staticTexts["Diagnostics copied"].waitForExistence(timeout: 5),
      "Diagnostics copy confirmation")
    return try XCTUnwrap(NSPasteboard.general.string(forType: .string))
  }

  private func scheduledApp() -> XCUIApplication {
    launchedApp(extraArguments: ["-WorkroomUITestScheduledDashboard", "1"])
  }

  func testScheduledDashboardSharesOneAlarmAndPausesWithoutVisibleWindows() {
    let app = scheduledApp()
    defer { app.terminate() }
    let meters = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    XCTAssertTrue(meters.firstMatch.waitForExistence(timeout: 15), "First scheduled meter")
    let menu = app.menuBars.menuBarItems["Window"]
    menu.menuItems["New Window"].click()
    XCTAssertTrue(poll(timeout: 10) { meters.count == 2 }, "Meters in both windows")
    let front = app.windows.firstMatch.descendants(matching: .any)
    front["terminal.statusBar.codingAgentUsage"].click()
    let advance = app.buttons["Advance after request 1"]
    XCTAssertTrue(advance.waitForExistence(timeout: 5), "First request completed")
    advance.click()
    XCTAssertTrue(
      app.buttons["Advance after request 2"].waitForExistence(timeout: 5),
      "Second request completed")
    let updated = meters.matching(NSPredicate(format: "label CONTAINS '64% used'"))
    XCTAssertTrue(poll(timeout: 5) { updated.count == 2 }, "Both windows show 64%")
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(
      app.buttons["dashboard.refresh"].waitForNonExistence(timeout: 5), "Details dismissed")

    menu.menuItems["Minimize"].click()
    menu.menuItems["Minimize"].click()
    app.typeKey(",", modifierFlags: .command)
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings window")
    settings.buttons["settingsPane.agent"].click()
    settings.buttons["agent.usage"].click()
    let form = openDiagnostics(in: settings)
    let paused = settings.staticTexts["Paused after request 2"]
    XCTAssertTrue(paused.waitForExistence(timeout: 5), "Polling paused after request 2")
    settings.buttons["Advance one minute"].scrollIntoExistence(scrolling: form, fullyVisible: true)
    settings.buttons["Advance one minute"].click()
    XCTAssertTrue(paused.exists)
    settings.buttons[XCUIIdentifierCloseWindow].click()

    menu.menuItems["New Window"].click()
    let meter = front["terminal.statusBar.codingAgentUsage"]
    XCTAssertTrue(meter.waitForExistence(timeout: 10), "Meter after reopening")
    meter.click()
    XCTAssertTrue(
      app.buttons["Advance after request 3"].waitForExistence(timeout: 5), "Polling resumed")
  }

  func testScheduledDashboardRefreshRetainsReadingUntilRetryInOpenDetails() throws {
    let app = scheduledApp()
    defer { app.terminate() }
    let meter = app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"]
    XCTAssertTrue(meter.waitForExistence(timeout: 15), "Initial scheduled meter")
    XCTAssertTrue(meter.label.contains("27% used"), meter.label)
    meter.click()
    let text = matchingText(in: app)
    let time = text("Last reading:")
    XCTAssertTrue(time.waitForExistence(timeout: 5), "Measurement time")
    let original = try XCTUnwrap(time.value as? String)
    XCTAssertTrue(text("Session 27% used").exists)
    XCTAssertFalse(app.buttons["Open CodexBar"].exists)
    capture(app, "Current scheduled reading")

    let refresh = app.buttons["dashboard.refresh"]
    XCTAssertTrue(refresh.isEnabled)
    refresh.click()
    let progress = app.descendants(matching: .any)["dashboard.refreshing"]
    XCTAssertTrue(progress.waitForExistence(timeout: 5), "Refresh progress")
    XCTAssertFalse(refresh.isEnabled)
    XCTAssertTrue(meter.label.contains("Checking usage"), meter.label)
    XCTAssertTrue(text("Session 27% used").exists)
    app.buttons["Fail request 2"].click()

    let detail = app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage.detail"]
    let message = "Check your internet connection"
    let warning = detail.descendants(matching: .any).matching(
      NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", message, message)
    ).firstMatch
    XCTAssertTrue(warning.waitForExistence(timeout: 5), message)
    XCTAssertFalse(progress.exists)
    XCTAssertTrue(text("Session 27% used").exists)
    XCTAssertEqual(time.value as? String, original)
    XCTAssertTrue(meter.label.contains("Check your internet connection"), meter.label)
    XCTAssertTrue(meter.label.contains("27% used"), meter.label)
    XCTAssertLessThan(detail.frame.height, 400)
    XCTAssertTrue(refresh.isHittable)
    capture(app, "Dimmed retained reading after failure")

    app.buttons["Advance after request 2"].click()
    XCTAssertTrue(text("Session 64% used").waitForExistence(timeout: 5), "Recovered reading")
    XCTAssertFalse(warning.exists)
    XCTAssertNotEqual(try XCTUnwrap(time.value as? String), original)
    XCTAssertTrue(refresh.isEnabled)
    XCTAssertTrue(meter.label.contains("64% used"), meter.label)
    XCTAssertFalse(meter.label.contains("Check your internet connection"))
    XCTAssertTrue(app.buttons["Advance after request 3"].exists)
    XCTAssertLessThan(detail.frame.height, 400)
    XCTAssertTrue(refresh.isHittable)
    capture(app, "Recovered scheduled reading")

    let report = try copyDiagnostics(in: app)
    for line in [
      "Connection: Connected", "Source: Synthetic dashboard", "Version: 0.87.0",
      "Mode: Cached", "Accounts: 1 available, 0 unavailable",
    ] {
      XCTAssertTrue(report.contains(line), report)
    }
    XCTAssertFalse(report.contains("Last check: Never"))
    XCTAssertFalse(report.contains("fixture:"))
  }

  func testDashboardDetailsDistinguishZeroUnknownStaleAndExpired() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(dashboard: cli, scenario: "details")
    defer { app.terminate() }
    let meters = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    let text = matchingText(in: app)
    XCTAssertTrue(meters.firstMatch.waitForExistence(timeout: 15), "Dashboard meters")
    let first = meters.element(boundBy: 0)
    XCTAssertTrue(first.label.contains("stale"), first.label)
    first.click()
    XCTAssertTrue(text("Session 0% used").waitForExistence(timeout: 5), "Zero usage reading")
    for value in [
      "Daily unknown", "Weekly 33% used", "On pace", "Resets", "redacted@example.org", "Pro",
      "Saved Codex account", "Usage by model is unavailable", "reading is stale",
    ] {
      XCTAssertTrue(text(value).exists, value)
    }
    XCTAssertFalse(text("Private").exists)
    XCTAssertTrue(app.buttons["dashboard.settings"].exists)
    XCTAssertFalse(app.buttons["dashboard.refresh"].isEnabled)
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(text("Session 0% used").waitForNonExistence(timeout: 5), "Zero reading dismissed")
    let expired = meters.element(boundBy: 1)
    XCTAssertFalse(expired.label.contains("92%"))
    expired.click()
    XCTAssertTrue(text("Last reading:").waitForExistence(timeout: 5), "Expired measurement time")
    XCTAssertTrue(text("Weekly unknown").exists)
    XCTAssertFalse(text("92%").exists)
    XCTAssertFalse(text("private@example.org").exists)
    let report = try copyDiagnostics(in: app)
    XCTAssertTrue(report.contains("Version: 0.87.0"))
    XCTAssertTrue(report.contains("Mode: One shot"))
    XCTAssertTrue(report.contains("Accounts: 1 available, 1 unavailable"))
    XCTAssertFalse(report.contains("@"))
    XCTAssertFalse(report.contains("/"))
  }

  func testDashboardScrollsLongReadings() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(dashboard: cli, scenario: "long")
    defer { app.terminate() }
    let meters = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    XCTAssertTrue(meters.firstMatch.waitForExistence(timeout: 15), "Missing dashboard meter")
    meters.firstMatch.click()
    let first = matchingText(in: app)("First 10% used")
    XCTAssertTrue(first.waitForExistence(timeout: 5), "Missing first quota")
    let last = matchingText(in: app)("Last 20% used")
    XCTAssertFalse(last.isHittable)
    first.scroll(byDeltaX: 0, deltaY: -900)
    XCTAssertTrue(poll(timeout: 5) { last.isHittable }, "Last quota should scroll into view")
    XCTAssertTrue(app.buttons["dashboard.settings"].isHittable)
  }

  func testDashboardGroupsAccountsAndKeepsHealthySiblings() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(dashboard: cli, scenario: "mixed")
    defer { app.terminate() }
    let meters = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    XCTAssertTrue(meters.firstMatch.waitForExistence(timeout: 15), "Missing dashboard meters")
    let expected = [
      ("Codex Default", "69% remaining"), ("Codex Account 1", "73% remaining"),
      ("Codex Account 2", "37% remaining"), ("Claude Account 1", "86% remaining"),
      ("Claude Account 2", "unavailable"), ("Claude Account 3", "58% remaining"),
      ("Other", "39% remaining"),
    ]
    XCTAssertEqual(meters.count, expected.count)
    var previous: CGFloat = 0
    for (name, value) in expected {
      let meter = meters.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
      XCTAssertTrue(meter.label.contains(value), meter.label)
      XCTAssertFalse(meter.label.contains("stale"), meter.label)
      XCTAssertFalse(meter.label.localizedCaseInsensitiveContains("private"))
      XCTAssertGreaterThan(meter.frame.minX, previous)
      previous = meter.frame.minX
    }
    meters.element(boundBy: 1).click()
    XCTAssertTrue(
      app.staticTexts.matching(NSPredicate(format: "value CONTAINS 'Session 73% remaining'"))
        .firstMatch.waitForExistence(timeout: 5), "Missing managed Codex session details")
    XCTAssertFalse(matchingText(in: app)("reading is stale").exists)
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = "Grouped dashboard accounts"
    shot.lifetime = .keepAlways
    add(shot)
    meters.element(boundBy: 1).click()
    let window = app.windows.firstMatch
    let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
    edge.click(forDuration: 0.3, thenDragTo: edge.withOffset(CGVector(dx: -900, dy: 0)))
    XCTAssertEqual(meters.count, expected.count)
    XCTAssertTrue(
      meters.element(boundBy: 6).isHittable, "Last provider is clipped beside free space")
    let narrow = XCTAttachment(screenshot: window.screenshot())
    narrow.name = "Narrow dashboard"
    narrow.lifetime = .keepAlways
    add(narrow)
  }

  func testDashboardOverflowKeepsOrderAndOpensDetailsFromTheKeyboard() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(dashboard: cli, scenario: "overflow")
    defer { app.terminate() }
    let window = app.windows.firstMatch
    let meters = window.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    XCTAssertTrue(meters.firstMatch.waitForExistence(timeout: 15), "Dashboard before resizing")
    func resize(by delta: CGFloat) {
      let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
      edge.click(forDuration: 0.3, thenDragTo: edge.withOffset(CGVector(dx: delta, dy: 0)))
    }
    resize(by: 900 - window.frame.width)
    let more = window.descendants(matching: .any)["terminal.statusBar.codingAgentUsage.more"]
    XCTAssertTrue(more.waitForExistence(timeout: 5), "Overflow button")
    XCTAssertTrue(more.isHittable)
    let inline = meters.allElementsBoundByIndex.map(\.label)
    XCTAssertEqual(more.title, "\(21 - inline.count) more accounts")
    XCTAssertTrue(inline.first?.hasPrefix("Codex Account 1 quota") == true)
    XCTAssertFalse(inline.joined().contains("Private"))
    more.click()
    let items = app.menuItems.matching(NSPredicate(format: "title CONTAINS 'used'"))
    XCTAssertTrue(items.firstMatch.waitForExistence(timeout: 5), "Overflow menu accounts")
    XCTAssertEqual(items.count + inline.count, 21)
    XCTAssertTrue(items.element(boundBy: 0).title.contains("Account \(inline.count + 1) "))
    XCTAssertTrue(items.element(boundBy: items.count - 1).title.contains("77% used"))
    app.typeKey(.upArrow, modifierFlags: [])
    capture(app, "Keyboard selection in grouped dashboard overflow")
    app.typeKey(.return, modifierFlags: [])
    let daily = app.staticTexts["Daily 77% used"]
    XCTAssertTrue(daily.waitForExistence(timeout: 5), "Daily usage details")
    XCTAssertTrue(app.buttons["dashboard.settings"].exists)
    XCTAssertFalse(app.buttons["dashboard.refresh"].isEnabled)
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(daily.waitForNonExistence(timeout: 5), "Daily usage details dismissed")
    resize(by: 600)
    XCTAssertGreaterThan(meters.count, inline.count)
    XCTAssertEqual(Array(meters.allElementsBoundByIndex.prefix(inline.count).map(\.label)), inline)
    capture(app, "Wider dashboard after keyboard selection")
  }

  func testEmptyDashboardExplainsSetup() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(dashboard: cli, scenario: "empty")
    defer { app.terminate() }
    let message = app.staticTexts.matching(
      NSPredicate(format: "value CONTAINS 'Add accounts in CodexBar'")
    ).firstMatch
    XCTAssertTrue(message.waitForExistence(timeout: 15), "Missing empty dashboard guidance")
    XCTAssertFalse(app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"].exists)
    let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
    shot.name = "Empty dashboard"
    shot.lifetime = .keepAlways
    add(shot)
  }

  func testClaudePaneLinksFollowFocusAndAreSharedWithQuickTerminal() throws {
    try checkPaneLinks(scenario: "profiles", provider: "Claude")
  }

  func testCodexPaneLinksFollowFocusAndAreSharedWithQuickTerminal() throws {
    try checkPaneLinks(scenario: "codex-profiles", provider: "Codex")
  }

  private func checkPaneLinks(scenario: String, provider: String) throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(
      dashboard: cli, scenario: scenario,
      extraArguments: [
        "-WorkroomUITestPaneUsage", "1",
        "-WorkroomUITestResetDashboardLinks", "1",
      ])
    defer { app.terminate() }
    let window = app.windows.firstMatch
    let links = window.descendants(matching: .any).matching(identifier: "dashboard.link")
    XCTAssertTrue(poll(timeout: 15) { links.count == 2 }, "Two Link Account buttons")
    func topIndex(_ elements: XCUIElementQuery) -> Int {
      let y = elements.element(boundBy: 0).frame.minY
      return y < elements.element(boundBy: 1).frame.minY ? 0 : 1
    }
    links.element(boundBy: topIndex(links)).click()
    let choices = app.descendants(matching: .any).matching(identifier: "dashboard.choice")
    XCTAssertTrue(poll(timeout: 5) { choices.count == 2 }, "First pane account choices")
    choices.element(boundBy: 0).click()
    XCTAssertTrue(poll(timeout: 5) { links.count == 1 }, "One unlinked pane left")
    links.firstMatch.click()
    XCTAssertTrue(poll(timeout: 5) { choices.count == 2 }, "Second pane account choices")
    choices.element(boundBy: 1).click()

    let panes = window.descendants(matching: .any).matching(identifier: "terminal.pane")
    let meters = window.descendants(matching: .any).matching(identifier: "dashboard.paneMeter")
    XCTAssertTrue(poll(timeout: 5) { meters.count == 2 }, "Both linked pane meters")
    let footer = window.descendants(matching: .any)["window.footer"]
    let focused = footer.descendants(matching: .any).matching(
      NSPredicate(format: "label CONTAINS 'Focused pane'"))
    let first = topIndex(panes)
    let positions = [0, 1].map { panes.element(boundBy: $0) }
    for (pane, reading) in [(positions[first], "17% used"), (positions[1 - first], "58% used")] {
      let meter = pane.descendants(matching: .any)["dashboard.paneMeter"]
      XCTAssertTrue(meter.label.contains(reading), meter.label)
      pane.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
      XCTAssertTrue(
        poll(timeout: 5) {
          focused.count == 1 && focused.firstMatch.label.contains(reading)
        }, "Focused account showing \(reading)")
    }
    app.menuBars.menuBarItems["File"].menuItems["Quick Terminal"].click()
    let quick = app.dialogs.matching(NSPredicate(format: "title == 'Quick Terminal'")).firstMatch
    let shared = quick.descendants(matching: .any)["dashboard.paneMeter"]
    XCTAssertTrue(shared.waitForExistence(timeout: 15), "Quick Terminal meter")
    XCTAssertTrue(shared.label.contains("\(provider) Account 1"), shared.label)
    XCTAssertTrue(shared.label.contains("17% used"), shared.label)
    app.terminate()

    let restored = launchedApp(
      dashboard: cli, scenario: scenario,
      extraArguments: ["-WorkroomUITestPaneUsage", "1", "-WorkroomUITestHideWindowUsage", "1"])
    defer { restored.terminate() }
    let readings = restored.descendants(matching: .any).matching(identifier: "dashboard.paneMeter")
    XCTAssertTrue(poll(timeout: 15) { readings.count == 2 }, "Restored pane meters")
    XCTAssertFalse(
      restored.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"].exists)
    let labels = readings.allElementsBoundByIndex.map(\.label)
    XCTAssertTrue(
      labels.contains { $0.contains("\(provider) Account 1") && $0.contains("17% used") })
    XCTAssertTrue(
      labels.contains { $0.contains("\(provider) Account 2") && $0.contains("58% used") })
  }

  func testChooseCodexAccountForDefaultProfile() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(
      dashboard: cli, scenario: "preferences",
      extraArguments: ["-WorkroomUITestResetDashboardLinks", "1", "-appearance", "dark"])
    defer { app.terminate() }
    app.typeKey(",", modifierFlags: .command)
    let settings = app.windows["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings window for Codex profiles")
    settings.buttons["settingsPane.agent"].click()
    XCTAssertEqual(settings.buttons["agent.usage"].label, "Usage")
    let overview = XCTAttachment(screenshot: settings.screenshot())
    overview.name = "AI Agents in dark mode"
    overview.lifetime = .keepAlways
    add(overview)
    settings.buttons["agent.usage"].click()
    let addProfile = settings.buttons["dashboard.addProfile"]
    XCTAssertTrue(addProfile.waitForExistence(timeout: 5), "Add Profile button in Usage")
    addProfile.scrollIntoView(in: app)
    addProfile.click()
    let account = settings.popUpButtons["dashboard.profileAccount"]
    XCTAssertTrue(account.waitForExistence(timeout: 5), "Account picker for the default profile")
    account.scrollIntoView(in: app)
    account.click()
    app.menuItems["Account 3"].click()
    for delta in [300, -700] {
      let corner = settings.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
        .withOffset(CGVector(dx: -2, dy: -2))
      corner.click(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: delta, dy: delta)))
      let form = settings.scrollViews.containing(.any, identifier: "dashboard.addAccount")
        .firstMatch
      settings.buttons["dashboard.addAccount"].scrollIntoExistence(
        scrolling: form, fullyVisible: true)
      let shot = XCTAttachment(screenshot: settings.screenshot())
      shot.name = "Codex profile \(settings.frame.size)"
      shot.lifetime = .keepAlways
      add(shot)
      XCTAssertTrue(form.frame.contains(account.frame))
      XCTAssertTrue(form.frame.contains(settings.buttons["dashboard.addAccount"].frame))
    }
    settings.buttons["dashboard.addAccount"].click()
    XCTAssertTrue(
      settings.staticTexts["Manual: Account 3"].waitForExistence(timeout: 5),
      "Manual link from the default Codex profile to Account 3")
    XCTAssertFalse(settings.buttons["Ignore Profile"].exists)
    XCTAssertFalse(settings.descendants(matching: .any)["Relink Account…"].exists)
    capture(app, "Manual Codex profile at minimum width")
    settings.buttons["dashboard.removeLink"].click()
  }

  func testManageDashboardProfilesWithoutRunningAnAgent() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(
      dashboard: cli, scenario: "associations",
      extraArguments: [
        "-WorkroomUITestResetDashboardLinks", "1", "-WorkroomUITestHideWindowUsage", "1",
      ])
    defer { app.terminate() }
    app.menuBarItems.element(boundBy: 1).click()
    app.menuItems["Settings…"].click()
    func control(_ id: String) -> XCUIElement {
      let element = app.descendants(matching: .any).matching(identifier: id).firstMatch
      XCTAssertTrue(element.waitForExistence(timeout: 10), id)
      element.scrollIntoView(in: app)
      return element
    }
    control("settingsPane.agent").click()
    let settings = app.windows["Settings"]
    let usage = settings.buttons["agent.usage"]
    XCTAssertTrue(usage.waitForExistence(timeout: 5), "Usage row")
    usage.click()
    XCTAssertTrue(
      app.staticTexts["Automatic: Account 1"].waitForExistence(timeout: 10), "Automatic link")
    control("dashboard.addProfile").click()
    let link = control("dashboard.addAccount")
    XCTAssertFalse(link.isEnabled)
    let folder = app.descendants(matching: .any)["Custom Folder"]
    folder.click()
    let path = control("dashboard.profileDirectory")
    path.click()
    path.typeText("relative")
    XCTAssertTrue(
      app.staticTexts["Start the folder path with /."].waitForExistence(timeout: 5),
      "Validation error for a relative profile folder path")
    capture(app, "Custom profile path validation")
    settings.radioButtons["Default"].click()
    control("dashboard.profileAccount").click()
    app.menuItems["Account 1"].click()
    XCTAssertTrue(link.isEnabled)
    capture(app, "Link a default profile")
    control("dashboard.addAccount").click()
    XCTAssertTrue(app.staticTexts["Manual: Account 1"].waitForExistence(timeout: 5), "Manual link")
    capture(app, "Pane Links with automatic and manual links")
    XCTAssertEqual(
      settings.buttons.matching(NSPredicate(format: "label == 'Ignore Profile'")).count, 1)
    control("dashboard.ignoreAutomatic").click()
    XCTAssertFalse(app.staticTexts["Automatic: Account 1"].exists)
    XCTAssertTrue(app.staticTexts["Manual: Account 1"].exists)
    control("dashboard.undoIgnore").click()
    XCTAssertTrue(
      app.staticTexts["Automatic: Account 1"].waitForExistence(timeout: 5),
      "Restored automatic link")
    control("dashboard.removeLink").click()
    XCTAssertFalse(app.staticTexts["Manual: Account 1"].exists)
    XCTAssertTrue(app.staticTexts["Automatic: Account 1"].exists)
  }

  func testDashboardWindowMetersAcrossReset() throws {
    let cli = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "SyntheticCodexBar", withExtension: "sh"))
    let app = launchedApp(dashboard: cli)
    defer { app.terminate() }
    let meters = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    let codex = meters.matching(NSPredicate(format: "label CONTAINS 'Codex quota'")).firstMatch
    let claude = meters.matching(NSPredicate(format: "label CONTAINS 'Claude'")).firstMatch
    XCTAssertTrue(codex.waitForExistence(timeout: 15), "Missing Codex meter from \(cli.path)")
    XCTAssertEqual(meters.count, 2)
    XCTAssertTrue(codex.label.contains("Codex quota. Default"), codex.label)
    XCTAssertTrue(claude.label.contains("wk quota 32% used"), claude.label)
    XCTAssertTrue(claude.label.contains("Reading age unverified"))
    XCTAssertTrue(codex.label.contains("5h quota 47% used"), codex.label)
    XCTAssertTrue(codex.label.contains("wk quota 63% used"), codex.label)
    XCTAssertTrue(codex.label.contains("Reading age unverified"))
    codex.click()
    let text = matchingText(in: app)
    XCTAssertTrue(text("Session 47% used").waitForExistence(timeout: 5), "Pre-reset usage")
    XCTAssertTrue(text("Reading age unverified").waitForExistence(timeout: 5), "Unverified age")
    capture(app, "Dashboard before reset")
    // The footer and the pinned popover tick independently every minute.
    XCTAssertTrue(
      text("Nothing read since the reset").waitForExistence(timeout: 95),
      "Pinned details should drop the expired session on the next minute tick")
    XCTAssertTrue(
      poll(timeout: 70) { codex.label.contains("5h quota reset") }, "Session reset in footer")
    XCTAssertFalse(codex.label.contains("5h quota 0% used"), codex.label)
    XCTAssertTrue(codex.label.contains("wk quota 63% used"), codex.label)
    XCTAssertTrue(text("Weekly 63% used").exists)
    XCTAssertFalse(text("Session 0% used").exists)
    capture(app, "Dashboard after reset")
  }

  /// An ordinary terminal (no usage agent) must not show quota usage, and the sidebar's settings
  /// button must open Settings. The read-only footer checks run first; opening Settings is last.
  func testOrdinaryTerminalHidesQuotaUsageAndSettingsButtonOpensSettings() {
    let app = launchedApp()
    XCTAssertTrue(
      app.descendants(matching: .any)["terminal.statusBar"].waitForExistence(timeout: 15),
      "Terminal status bar")
    XCTAssertTrue(app.descendants(matching: .any)["window.footer"].exists)
    XCTAssertTrue(app.buttons["activityBar.settings"].exists)
    XCTAssertTrue(app.buttons["activityBar.notifications"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"].exists)

    let settingsButton = app.buttons["activityBar.settings"]
    XCTAssertTrue(settingsButton.waitForExistence(timeout: 15), "Settings button")
    settingsButton.click()
    let settings = app.windows.matching(NSPredicate(format: "title CONTAINS %@", "Settings"))
    XCTAssertTrue(settings.firstMatch.waitForExistence(timeout: 8), "Settings window")
  }

  /// One launch with `-WorkroomUITestUsageCodingAgent codex`, as an ordered chain: the footer's label and
  /// accessibility detail, the detail popover (opened, then closed), a split (which must neither
  /// duplicate nor resize the window's provider quota controls), and last a second window, which
  /// shows the running agent from the first. New Window is last because it makes
  /// `app.windows.firstMatch` ambiguous.
  func testCodexQuotaLabelPopoverSplitAndSecondWindow() {
    let app = launchedApp(agent: "codex")
    let usage = app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"]
    let usageSegments = app.descendants(matching: .any).matching(
      identifier: "terminal.statusBar.codingAgentUsage")
    XCTAssertTrue(usage.waitForExistence(timeout: 15), "Codex usage")

    // Step 1: both quota windows and the accessibility detail.
    XCTAssertTrue(usage.label.contains("Codex quota"))
    XCTAssertTrue(usage.label.contains("5h quota 42% used"), usage.label)
    XCTAssertTrue(usage.label.contains("wk quota 61% used"), usage.label)
    XCTAssertTrue(usage.label.contains("resets in"))
    XCTAssertFalse(usage.label.contains("second"))
    let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
    screenshot.name = "Window footer"
    screenshot.lifetime = .keepAlways
    add(screenshot)

    // Step 2: the detail popover, which had no coverage at all before issue #168 — its identifier
    // had zero references outside its own definition. It matters more now: the shared `QuotaBar`
    // renders in both places, and with the footer showing bars alone this popover is where the
    // numbers live.
    usage.click()

    let detail = app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage.detail"]
    XCTAssertTrue(detail.waitForExistence(timeout: 5), "Codex details")

    // Assert on the ROWS, and on their `value` rather than their `label` — two separate XCUITest
    // quirks stack here. The container is `.accessibilityElement(children: .contain)`, which keeps
    // its children queryable but does NOT fold them into its own label, so `detail.label` is empty
    // (unlike the footer segment, which is `.ignore` + an explicit label). And each `windowRow` is
    // `.combine`d, which surfaces as a `StaticText` carrying the row's whole sentence in `value`,
    // with an empty `label` — the same shape `PlainFileViewer`'s content assertions hit.
    for expected in ["Session 42% used", "Weekly 61% used"] {
      let row = detail.descendants(matching: .staticText).matching(
        NSPredicate(format: "value CONTAINS %@", expected)
      ).firstMatch
      XCTAssertTrue(row.waitForExistence(timeout: 5), "no popover row for '\(expected)'")
    }

    // A second click unpins it, which is the documented dismissal alongside clicking away. The
    // popover must be gone before the split, so it cannot affect the measured width.
    usage.click()
    XCTAssertTrue(detail.waitForNonExistence(timeout: 5), "Codex details dismissed")

    // Step 3: splitting a pane must neither duplicate nor resize the window's provider quota
    // controls.
    XCTAssertEqual(usageSegments.count, 1)
    let wideWidth = usage.frame.width

    app.menuBars.menuBarItems["View"].menuItems["Split Right"].click()
    // Wait for the split to render: the segment already existed before it, so without this the
    // width and count checks below could read the unsplit window and pass for nothing.
    let panes = app.descendants(matching: .any).matching(identifier: "terminal.pane")
    XCTAssertTrue(poll(timeout: 10) { panes.count == 2 }, "Two panes after splitting")
    let split = usageSegments.firstMatch
    XCTAssertTrue(split.waitForExistence(timeout: 10), "Usage after splitting")
    XCTAssertTrue(split.label.contains("42%"), split.label)
    XCTAssertTrue(split.label.contains("61%"), split.label)

    XCTAssertEqual(split.frame.width, wideWidth, accuracy: 1)
    XCTAssertEqual(usageSegments.count, 1)
    XCTAssertTrue(
      app.windows.firstMatch.frame.contains(split.frame),
      "the usage segment overflowed its window instead of stepping down a rung")

    // Step 4 (last): an empty second window shows the running agent from the first window.
    app.menuBars.menuBarItems["Window"].menuItems["New Window"].click()
    XCTAssertTrue(poll(timeout: 10) { usageSegments.count == 2 }, "Usage in both windows")
    XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "window.footer").count, 2)
  }

  func testClaudeOffersOptInWithoutChangingDeveloperSettings() {
    let app = launchedApp(agent: "claude")
    let enable = app.descendants(matching: .any)[
      "terminal.statusBar.codingAgentUsage.enableClaude"]
    XCTAssertTrue(enable.waitForExistence(timeout: 15), "Claude usage opt-in")
    enable.click()
    XCTAssertTrue(app.sheets.buttons["Enable"].waitForExistence(timeout: 5), "Enable confirmation")
    XCTAssertTrue(app.sheets.buttons["Cancel"].exists)
  }

  /// A running agent with no reading yet shows nothing in the footer until its first one (#480):
  /// no spinner, no "unavailable" text, so a refresh never moves the row.
  func testDetectedAgentWithoutSnapshotShowsNothingUntilItsFirstReading() {
    let app = launchedApp(agent: "codex", usageUnavailable: true)
    XCTAssertTrue(
      app.descendants(matching: .any)["window.footer"].waitForExistence(timeout: 15),
      "Window footer")
    XCTAssertFalse(app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"].exists)
    XCTAssertFalse(
      app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage.unavailable"].exists)
  }

  func testNonAgentTabKeepsRunningAgentQuotaSegment() {
    let app = launchedApp(agent: "codex", terminalTabs: 2)
    // A chip's identifier is its terminal's default title (b5e44d4d); the seeded agent title is
    // in its label, which is how this is known to be the agent's tab.
    let agentTab = app.descendants(matching: .any).matching(identifier: "terminal.tab.Terminal 1")
      .firstMatch
    XCTAssertTrue(agentTab.waitForExistence(timeout: 15), "Agent tab")
    XCTAssertTrue(agentTab.label.contains("Codex"), "the agent's tab: \(agentTab.label)")
    agentTab.click()
    XCTAssertTrue(
      app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"].waitForExistence(
        timeout: 15), "Agent tab usage"
    )
    let otherTab = app.descendants(matching: .any).matching(identifier: "terminal.tab.Terminal 2")
      .firstMatch
    otherTab.click()
    // The segment is already up from the agent's tab, so a bare wait for it returns before the
    // footer redraws for this tab and passes whatever this tab shows. Wait for the switch, then
    // for the footer to have had time to redraw, and only then look.
    XCTAssertTrue(poll(timeout: 5) { otherTab.isSelected }, "the second tab never took focus")
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    let usage = app.descendants(matching: .any)["terminal.statusBar.codingAgentUsage"]
    XCTAssertTrue(usage.exists, "a non-agent tab dropped the running agent's quota")
    XCTAssertTrue(usage.label.contains("Codex quota"), usage.label)
  }

  private func poll(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }
}
