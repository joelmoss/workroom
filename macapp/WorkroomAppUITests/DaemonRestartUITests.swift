import XCTest

/// Workroom ▸ Restart Daemon… and Settings ▸ About ▸ Session daemon (`DaemonRestart`), against the
/// fixture's restart (`-WorkroomUITestDaemonRestart kept|ended|failed`): no daemon is involved.
/// The fixture counts Claude Code resuming, two shells and a run. Run in the VM, this class only
/// (`make app-uitest-vm`).
final class DaemonRestartUITests: XCTestCase {
  private static let title = "Restart the daemon and end its terminals?"
  private static let confirm = "End Terminals and Restart"
  private static let message =
    "A repository command is still running, or the daemon is stuck.\n\n"
    + "Restarting ends every terminal on this Mac. Claude Code will resume where it was, "
    + "2 terminals will start new shells, and 1 run command will stop."

  override func setUpWithError() throws { continueAfterFailure = false }

  private func launchedApp(_ scenario: String) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestDaemonRestart", scenario]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    app.activate()
    XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15), "a window opens")
    return app
  }

  private func appMenuItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
    let appMenu = app.menuBarItems.element(boundBy: 1)
    XCTAssertTrue(appMenu.waitForExistence(timeout: 10), "app menu should exist")
    appMenu.click()
    let item = app.menuItems[title]
    XCTAssertTrue(item.waitForExistence(timeout: 5), "\(title) should be in the app menu")
    return item
  }

  /// Settings ▸ About; returns its Restart… button.
  private func aboutRestartButton(_ app: XCUIApplication) -> XCUIElement {
    appMenuItem(app, "Settings…").click()
    let pane = app.descendants(matching: .any).matching(identifier: "settingsPane.about")
      .firstMatch
    XCTAssertTrue(pane.waitForExistence(timeout: 10), "the About row should exist")
    pane.click()
    let button = app.buttons["about.restartDaemon"]
    XCTAssertTrue(button.waitForExistence(timeout: 5), "About shows Restart…")
    button.scrollIntoView(in: app)
    return button
  }

  private func text(_ element: XCUIElement) -> String {
    let value = "\(element.value ?? "")"
    return value.isEmpty ? element.label : value
  }

  /// Polls until `condition` holds, for up to `timeout` seconds.
  private func poll(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }
    return condition()
  }

  private func keep(_ app: XCUIApplication, _ name: String) {
    let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  /// The alert the restart asks or answers with: a sheet on the key window, else a dialog.
  private func alert(_ app: XCUIApplication, containing text: String) -> XCUIElement? {
    for query in [app.sheets, app.dialogs] {
      for candidate in query.allElementsBoundByIndex where candidate.staticTexts[text].exists {
        return candidate
      }
    }
    return nil
  }

  private func waitForAlert(_ app: XCUIApplication, containing text: String) -> XCUIElement {
    var found: XCUIElement?
    XCTAssertTrue(
      poll(timeout: 10) {
        found = alert(app, containing: text)
        return found != nil
      }, "an alert saying “\(text)” should show")
    return found!
  }

  func testTheMenuAsksBeforeEndingTerminalsThenSaysHowItWent() throws {
    let app = launchedApp("ended")
    appMenuItem(app, "Restart Daemon…").click()

    let sheet = waitForAlert(app, containing: Self.title)
    // Longer than a string query may be, so matched by predicate; NSAlert's texts carry it as
    // their value.
    let message = sheet.staticTexts.matching(
      NSPredicate(format: "value == %@ OR label == %@", Self.message, Self.message))
    XCTAssertTrue(
      message.firstMatch.exists,
      "it says why and what happens: "
        + "\(sheet.staticTexts.allElementsBoundByIndex.map { "\($0.value ?? $0.label)" })")
    XCTAssertTrue(sheet.buttons["Cancel"].exists)
    keep(app, "Restart confirmation")
    sheet.buttons[Self.confirm].click()

    let result = waitForAlert(app, containing: "Daemon restarted.")
    XCTAssertTrue(result.staticTexts["1 agent resuming."].exists, "what became of the terminals")
    keep(app, "Restart result")
    result.buttons.firstMatch.click()
    XCTAssertTrue(poll(timeout: 5) { self.alert(app, containing: Self.title) == nil })
  }

  func testTheMenuSaysWhyARestartFailed() throws {
    let app = launchedApp("failed")
    appMenuItem(app, "Restart Daemon…").click()
    let result = waitForAlert(app, containing: "Couldn't restart the daemon")
    XCTAssertTrue(
      result.staticTexts["Nothing is listening on the daemon's socket."].exists,
      "the CLI's message")
    result.buttons.firstMatch.click()
  }

  func testAboutRestartsKeepingTerminalsWithNoQuestion() throws {
    let app = launchedApp("kept")
    let button = aboutRestartButton(app)
    let status = app.staticTexts["about.daemonStatus"]
    XCTAssertTrue(poll(timeout: 5) { self.text(status) == "Running" }, "status: \(text(status))")
    button.click()
    XCTAssertTrue(
      poll(timeout: 2) { self.text(status) == "Restarting…" && !button.isEnabled },
      "it says it is restarting, with Restart… disabled: \(text(status))")
    keep(app, "About while restarting")

    let result = app.staticTexts["about.daemonRestartResult"]
    XCTAssertTrue(result.waitForExistence(timeout: 10), "the result replaces the caption")
    XCTAssertEqual(text(result), "Daemon restarted. Terminals kept.")
    XCTAssertNil(alert(app, containing: Self.title), "keeping terminals asks nothing")
    XCTAssertTrue(button.isEnabled)
    XCTAssertEqual(text(status), "Running")
    keep(app, "About after a restart")
  }

  func testAboutAsksOnItsWindowAndCancelLeavesItAsItWas() throws {
    let app = launchedApp("ended")
    let button = aboutRestartButton(app)
    keep(app, "About")
    button.click()
    let sheet = waitForAlert(app, containing: Self.title)
    XCTAssertEqual(
      text(app.staticTexts["about.daemonStatus"]), "Running",
      "nothing restarts while the question is up")
    keep(app, "Restart confirmation in Settings")
    sheet.buttons["Cancel"].click()
    XCTAssertTrue(poll(timeout: 5) { self.alert(app, containing: Self.title) == nil })
    XCTAssertFalse(app.staticTexts["about.daemonRestartResult"].exists, "nothing restarted")
    XCTAssertTrue(button.isEnabled)
  }
}
