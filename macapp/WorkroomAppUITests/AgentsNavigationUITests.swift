import XCTest

/// With Settings ▸ Labs ▸ Agents on (#760), ⇧⌘M reaches a program waiting in a session no tab
/// shows, and opens it as a new tab attached to that session. Through a REAL daemon, as
/// `ProgramStatusLiveDaemonUITests` runs: a scratch daemon of its own (`-WorkroomUITestLiveDaemon`),
/// with `testdata/program-status/mock-claude-code.sh` playing back what Claude Code sends. The
/// session loses its tab the way it does in use: its window closes, and its shell runs on.
/// Run in a VM (`make app-uitest-vm`).
final class AgentsNavigationUITests: XCTestCase {
  private var app: XCUIApplication!

  private var mock: String {
    guard
      let url = Bundle(for: Self.self).url(
        forResource: "mock-claude-code", withExtension: "sh")
    else {
      XCTFail("mock-claude-code.sh is missing from the UI-test bundle (macapp/project.yml)")
      return ""
    }
    return url.path
  }

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-WorkroomUITestTerminalTabs", "2"]
    app.launchArguments += ["-WorkroomUITestAgentsLab", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.useScratchDaemon()
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  private var chips: XCUIElementQuery {
    app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "terminal.tab."))
  }

  private var panes: XCUIElementQuery {
    app.descendants(matching: .any).matching(identifier: "terminal.pane")
  }

  private func surface() -> XCUIElement {
    let surface = app.descendants(matching: .any).matching(identifier: "terminal.surface")
      .firstMatch
    XCTAssertTrue(surface.waitForExistence(timeout: 10))
    return surface
  }

  private func poll(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }
    return condition()
  }

  private func waitingChip() -> XCUIElement? {
    (0..<chips.count).map { chips.element(boundBy: $0) }
      .first { ($0.value as? String) == "Waiting for your permission" }
  }

  /// The program waits in Terminal 1; its window closes, leaving the session running with no tab
  /// anywhere; from a new window, ⇧⌘M opens a tab onto that session, still waiting.
  func testShiftCommandMReachesAWaitingSessionWhoseTabWasClosed() {
    app.activate()
    let one = chips.element(boundBy: 0)
    XCTAssertTrue(one.waitForExistence(timeout: 20), "the fixture has two terminals")
    one.click()
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    app.typeText("echo WRREADY$((1+1))")
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    app.typeText("\r")
    XCTAssertTrue(
      poll(timeout: 30) { ((surface().value as? String) ?? "").contains("WRREADY2") },
      "Terminal 1's shell never came up through the scratch daemon")
    app.typeText("MOCK_STEP=2 MOCK_HOLD=90 MOCK_ALERT_DELAY=1 sh '\(mock)' --auto")
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    app.typeText("\r")
    XCTAssertTrue(
      poll(timeout: 30) { (one.value as? String) == "Waiting for your permission" },
      "Terminal 1 never reported waiting: got \(one.value ?? "<nil>")")

    // A second window, blank, then the first one closes: the session runs on with no tab. The
    // launch window is the one with the panes: `windows.firstMatch` resolves when used, and by
    // then the new window is in front, so it named the wrong one.
    let launchWindow = app.windows.containing(.any, identifier: "terminal.pane").firstMatch
    XCTAssertTrue(launchWindow.exists, "no window shows the terminals")
    let windowsBefore = app.windows.count
    app.menuBars.menuBarItems["Window"].menuItems["New Window"].click()
    XCTAssertTrue(poll(timeout: 6) { app.windows.count == windowsBefore + 1 })
    launchWindow.buttons[XCUIIdentifierCloseWindow].click()
    XCTAssertTrue(
      poll(timeout: 10) { app.windows.count == windowsBefore && panes.count == 0 },
      "the launch window did not close, or a pane is still open")

    app.typeKey("m", modifierFlags: [.command, .shift])
    XCTAssertTrue(
      poll(timeout: 15) { waitingChip() != nil },
      "⇧⌘M did not open the waiting session as a tab")
    XCTAssertTrue(
      poll(timeout: 5) { waitingChip()?.isSelected == true }, "its new tab is not the focused one")
    // Reattached, not restarted: the mock's request is still there, and a fresh shell would not
    // be waiting on anything.
    XCTAssertEqual(panes.count, 1, "one tab, onto the session")
  }
}
