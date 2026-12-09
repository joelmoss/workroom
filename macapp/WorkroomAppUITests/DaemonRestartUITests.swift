import XCTest

/// Workroom ▸ Restart Daemon… and Settings ▸ About ▸ Daemon (`DaemonRestart`), against the
/// fixture's restart (`-WorkroomUITestDaemonRestart kept|ended|failed`): no daemon is involved.
/// Each CLI call takes two seconds. The fixture counts Claude Code resuming, two shells and a run.
/// Run in the VM, this class only (`make app-uitest-vm`).
final class DaemonRestartUITests: XCTestCase {
  private static let firstTitle = "Restart the daemon?"
  private static let firstConfirm = "Restart Daemon"
  private static let title = "Restart the daemon and end its terminals?"
  private static let confirm = "End Terminals and Restart"
  private static let restarting = "Restarting the daemon…"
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

  /// The sheet on a window that says `text`: every question and the progress are sheets.
  private func sheet(_ app: XCUIApplication, containing text: String) -> XCUIElement? {
    app.sheets.allElementsBoundByIndex.first { $0.staticTexts[text].exists }
  }

  /// A sheet or, with no window to hold it, an app-modal dialog that says `text`.
  private func alert(_ app: XCUIApplication, containing text: String) -> XCUIElement? {
    sheet(app, containing: text)
      ?? app.dialogs.allElementsBoundByIndex.first { $0.staticTexts[text].exists }
  }

  private func waitForSheet(_ app: XCUIApplication, containing text: String) -> XCUIElement {
    var found: XCUIElement?
    XCTAssertTrue(
      poll(timeout: 10) {
        found = sheet(app, containing: text)
        return found != nil
      },
      "a sheet saying “\(text)” should show; dialogs: \(app.dialogs.count)")
    return found!
  }

  /// Answers the first question, which every restart asks.
  private func confirmTheRestart(_ app: XCUIApplication) {
    let question = waitForSheet(app, containing: Self.firstTitle)
    XCTAssertTrue(
      question.staticTexts[
        "Your terminals keep running. They pause for a moment while a new daemon takes them over."
      ].exists, "it says the terminals keep running")
    XCTAssertTrue(question.buttons["Cancel"].exists)
    question.buttons[Self.firstConfirm].click()
  }

  /// The menu's progress alert: restarting, with Done off; then the result, with Done on.
  private func waitForResult(
    _ app: XCUIApplication, title: String, detail: String, shot: String? = nil
  ) -> XCUIElement {
    let progress = waitForSheet(app, containing: Self.restarting)
    XCTAssertTrue(progress.buttons["Done"].exists)
    XCTAssertFalse(progress.buttons["Done"].isEnabled, "Done waits for the result")
    if let shot { keep(app, shot) }
    let result = waitForSheet(app, containing: title)
    XCTAssertTrue(result.staticTexts[detail].exists, "it says \(detail)")
    XCTAssertTrue(poll(timeout: 2) { result.buttons["Done"].isEnabled })
    return result
  }

  func testTheMenuAsksShowsItsProgressAndStaysUntilDone() throws {
    let app = launchedApp("kept")
    appMenuItem(app, "Restart Daemon…").click()
    keep(app, "Menu restart question")
    confirmTheRestart(app)
    let started = Date()
    let result = waitForResult(
      app, title: "Daemon restarted.", detail: "Terminals kept.", shot: "Menu restart progress")
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 1.5, "shown at least 1.5 s")
    keep(app, "Menu restart done")
    // Nothing closes it on its own.
    RunLoop.current.run(until: Date().addingTimeInterval(2))
    XCTAssertTrue(result.exists, "the result stays until Done")
    result.buttons["Done"].click()
    XCTAssertTrue(poll(timeout: 5) { self.alert(app, containing: "Daemon restarted.") == nil })
  }

  func testTheMenuAsksAgainBeforeEndingTerminalsThenSaysHowItWent() throws {
    let app = launchedApp("ended")
    appMenuItem(app, "Restart Daemon…").click()
    confirmTheRestart(app)
    XCTAssertNotNil(waitForSheet(app, containing: Self.restarting))

    let question = waitForSheet(app, containing: Self.title)
    // Longer than a string query may be, so matched by predicate; NSAlert's texts carry it as
    // their value.
    let message = question.staticTexts.matching(
      NSPredicate(format: "value == %@ OR label == %@", Self.message, Self.message))
    XCTAssertTrue(
      message.firstMatch.exists,
      "it says why and what happens: "
        + "\(question.staticTexts.allElementsBoundByIndex.map { "\($0.value ?? $0.label)" })")
    XCTAssertTrue(question.buttons["Cancel"].exists)
    XCTAssertNil(sheet(app, containing: Self.restarting), "the progress made way for it")
    keep(app, "Restart confirmation")
    question.buttons[Self.confirm].click()

    let result = waitForResult(app, title: "Daemon restarted.", detail: "1 agent resuming.")
    keep(app, "Restart result")
    result.buttons["Done"].click()
    XCTAssertTrue(poll(timeout: 5) { self.alert(app, containing: "Daemon restarted.") == nil })
  }

  func testTheMenuSaysWhyARestartFailed() throws {
    let app = launchedApp("failed")
    appMenuItem(app, "Restart Daemon…").click()
    confirmTheRestart(app)
    let result = waitForResult(
      app, title: "Couldn't restart the daemon",
      detail: "Nothing is listening on the daemon's socket.")
    keep(app, "Menu restart failed")
    result.buttons["Done"].click()
    XCTAssertTrue(
      poll(timeout: 5) { self.alert(app, containing: "Couldn't restart the daemon") == nil })
  }

  func testCancelAtTheFirstQuestionRestartsNothing() throws {
    let app = launchedApp("kept")
    appMenuItem(app, "Restart Daemon…").click()
    let question = waitForSheet(app, containing: Self.firstTitle)
    question.buttons["Cancel"].click()
    XCTAssertTrue(poll(timeout: 5) { self.alert(app, containing: Self.firstTitle) == nil })
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    XCTAssertNil(alert(app, containing: Self.restarting), "nothing restarts")
  }

  func testAboutShowsTheRestartInItsRowUntilDone() throws {
    let app = launchedApp("kept")
    let button = aboutRestartButton(app)
    let status = app.staticTexts["about.daemonStatus"]
    XCTAssertTrue(poll(timeout: 5) { self.text(status) == "Running" }, "status: \(text(status))")
    button.click()
    confirmTheRestart(app)

    let title = app.staticTexts["about.daemonRestartTitle"]
    let detail = app.staticTexts["about.daemonRestartDetail"]
    XCTAssertTrue(
      poll(timeout: 2) { self.text(title) == Self.restarting && !button.isEnabled },
      "it says it is restarting, with Restart… disabled: \(text(title))")
    XCTAssertFalse(status.exists, "the restart takes the status's place in the one row")
    XCTAssertEqual(text(detail), "Handing terminals over…")
    XCTAssertTrue(app.descendants(matching: .any)["about.restartDaemonProgress"].exists)
    XCTAssertTrue(app.sheets.count == 0, "no alert: Settings shows it in its row")
    keep(app, "About while restarting")

    XCTAssertTrue(
      poll(timeout: 10) { self.text(title) == "Daemon restarted." }, "title: \(text(title))")
    XCTAssertEqual(text(detail), "Terminals kept.")
    let done = app.buttons["about.daemonRestartDone"]
    XCTAssertTrue(done.exists, "Done replaces Restart…")
    // Let the symbol's change settle for the screenshot.
    RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    keep(app, "About after a restart")

    done.click()
    XCTAssertTrue(poll(timeout: 3) { !title.exists }, "Done puts the result away")
    XCTAssertTrue(button.waitForExistence(timeout: 3))
    XCTAssertTrue(button.isEnabled)
    XCTAssertTrue(poll(timeout: 3) { self.text(status) == "Running" }, "status: \(text(status))")
  }

  func testAboutAsksOnItsWindowAndCancelLeavesItAsItWas() throws {
    let app = launchedApp("ended")
    let button = aboutRestartButton(app)
    keep(app, "About")
    button.click()
    confirmTheRestart(app)
    let question = waitForSheet(app, containing: Self.title)
    XCTAssertEqual(
      text(app.staticTexts["about.daemonStatus"]), "Running",
      "nothing restarts while the question is up")
    keep(app, "Restart confirmation in Settings")
    question.buttons["Cancel"].click()
    XCTAssertTrue(poll(timeout: 5) { self.alert(app, containing: Self.title) == nil })
    XCTAssertFalse(app.staticTexts["about.daemonRestartTitle"].exists, "nothing restarted")
    XCTAssertTrue(button.isEnabled)
  }
}
