import AppKit
import XCTest

final class CodingAgentUsageUITests: XCTestCase {
  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  private func launchedApp(
    dashboard: URL? = nil, scenario: String = "reset", extraArguments: [String] = []
  ) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += extraArguments
    app.launchArguments += ["-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES"]
    if let dashboard {
      app.launchArguments += ["-WorkroomDashboardOnce", dashboard.path]
      app.launchEnvironment["WR_DASHBOARD_FIXTURE"] = scenario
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
      "Connection: Connected", "Source: Synthetic dashboard", "Version: 0.88.0",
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
      "Daily unknown", "Weekly 33% used", "On pace", "Resets", "redacted@example.org",
      "Pro · oauth", "Usage by model is unavailable", "reading is stale",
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
    XCTAssertTrue(report.contains("Version: 0.88.0"))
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
      ("Codex Account 1", "73% remaining"), ("Codex Account 2", "37% remaining"),
      ("Claude Account 1", "86% remaining"), ("Claude Account 2", "unavailable"),
      ("Claude Account 3", "58% remaining"), ("Other", "39% remaining"),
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
    meters.firstMatch.click()
    XCTAssertTrue(
      app.staticTexts.matching(NSPredicate(format: "value CONTAINS 'Session 73% remaining'"))
        .firstMatch.waitForExistence(timeout: 5), "Missing managed Codex session details")
    XCTAssertFalse(matchingText(in: app)("reading is stale").exists)
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = "Grouped dashboard accounts"
    shot.lifetime = .keepAlways
    add(shot)
    meters.firstMatch.click()
    let window = app.windows.firstMatch
    let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
    edge.click(forDuration: 0.3, thenDragTo: edge.withOffset(CGVector(dx: -900, dy: 0)))
    XCTAssertEqual(meters.count, expected.count)
    XCTAssertTrue(
      meters.element(boundBy: 5).isHittable, "Last provider is clipped beside free space")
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

  /// Without CodexBar nothing shows quota usage, and the sidebar's settings button must open
  /// Settings. The read-only footer checks run first; opening Settings is last.
  func testNoCodexBarHidesQuotaUsageAndSettingsButtonOpensSettings() {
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

  private func poll(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }
}
