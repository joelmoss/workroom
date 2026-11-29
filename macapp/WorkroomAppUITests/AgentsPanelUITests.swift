import XCTest

/// The Agents panel (#764), over the fixture's coding agents (`-WorkroomUITestAgents 1`,
/// `UITestFixture.agentSessions`) with no daemon, their screens the fixture's canned ones
/// (`UITestFixture.AgentsScreens`). Opened from **Go ▸ Agents Panel** (⌥⌘A). Run in a VM
/// (`make app-uitest-vm`).
final class AgentsPanelUITests: XCTestCase {
  private var app: XCUIApplication!

  /// `UITestFixture.AgentID`'s.
  private enum Agent {
    static let permission = "00000000-0000-0000-0000-000000000761"
    static let question = "00000000-0000-0000-0000-000000000762"
    static let working = "00000000-0000-0000-0000-000000000763"
    static let failed = "00000000-0000-0000-0000-000000000765"
  }

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-WorkroomUITestAgentsLab", "1"]
    app.launchArguments += ["-WorkroomUITestAgents", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    app.activate()
    XCTAssertTrue(element("terminal.surface").waitForExistence(timeout: 20))
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func row(_ id: String) -> XCUIElement { element("agents.panel.row.\(id)") }

  private func poll(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }

  /// Through **Go ▸ Agents Panel**, which carries ⌥⌘A: the key itself is global, so on a Mac with
  /// a Release Workroom running it would summon that app's panel instead.
  private func openPanel() {
    app.menuBars.menuBarItems["Go"].click()
    let item = app.menuBars.menuItems["Agents Panel"]
    XCTAssertTrue(item.waitForExistence(timeout: 2), "Go ▸ Agents Panel, with the lab on")
    item.click()
    XCTAssertTrue(element("agents.panel.content").waitForExistence(timeout: 5), "it opens")
    XCTAssertTrue(element("agents.panel.filter").waitForExistence(timeout: 2))
  }

  private func isSelected(_ element: XCUIElement) -> Bool { element.isSelected }

  /// What an element says: a SwiftUI text's string arrives as its value or its label, depending
  /// on the element, so both.
  private func text(of element: XCUIElement) -> String {
    [element.label, element.value as? String ?? ""].joined(separator: "\n")
  }

  /// The panel lists every agent grouped by status, the first (longest waiting) chosen, with its
  /// screen live on the right and its answers; Escape closes it.
  func testItOpensOnTheFirstAgentWithItsScreenAndEscapeCloses() {
    openPanel()
    let first = row(Agent.question)
    XCTAssertTrue(first.waitForExistence(timeout: 5))
    XCTAssertTrue(first.label.contains("Backfill user_sessions.region"), first.label)
    XCTAssertTrue(poll { self.isSelected(first) }, "the longest waiting is chosen")
    XCTAssertTrue(row(Agent.failed).exists)
    let screen = element("agents.panel.screen")
    XCTAssertTrue(screen.waitForExistence(timeout: 5), "its screen is read")
    XCTAssertTrue(
      poll { self.text(of: screen).contains("batches of 500 or 1000") },
      element("agents.panel.preview").debugDescription)
    XCTAssertTrue(element("agents.panel.answer.500").exists)
    XCTAssertTrue(element("agents.panel.goToTerminal").exists)

    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(poll { !self.element("agents.panel.content").isHittable }, "Escape closes it")
  }

  /// Typing filters the list; ↑↓ choose and the preview follows.
  func testTypingFiltersAndArrowsChoose() {
    openPanel()
    XCTAssertTrue(row(Agent.question).waitForExistence(timeout: 5))
    app.typeKey(.downArrow, modifierFlags: [])
    XCTAssertTrue(poll { self.isSelected(self.row(Agent.permission)) }, "↓ chooses the next")
    XCTAssertTrue(
      poll {
        self.element("agents.panel.preview.title").label.contains("Fix the flaky login test")
      })
    app.typeKey(.upArrow, modifierFlags: [])
    XCTAssertTrue(poll { self.isSelected(self.row(Agent.question)) }, "↑ chooses it again")

    app.typeText("reattach")
    XCTAssertTrue(poll { !self.row(Agent.question).exists }, "the filter hides the rest")
    XCTAssertTrue(row(Agent.failed).exists)
    XCTAssertTrue(poll { self.isSelected(self.row(Agent.failed)) }, "the match is chosen")
  }

  /// ↩ brings Workroom forward to the chosen agent's terminal, a new tab attached to it, and the
  /// panel goes.
  func testReturnGoesToTheChosenTerminal() {
    openPanel()
    XCTAssertTrue(row(Agent.question).waitForExistence(timeout: 5))
    app.typeKey(.return, modifierFlags: [])
    XCTAssertTrue(poll { !self.element("agents.panel.content").isHittable }, "the panel goes")
    let tab = app.staticTexts.matching(
      NSPredicate(
        format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "terminal.tab.",
        "Backfill")
    ).firstMatch
    XCTAssertTrue(tab.waitForExistence(timeout: 10), "a tab onto its session")
  }

  /// The chosen agent's Always allow says what it covers, its whole request opens from the
  /// preview's header in a popover that Escape takes down without closing the panel, and its Allow
  /// button, in the panel however tall its screen, answers it.
  func testTheChosenAgentsAnswersSayWhatTheyCoverAndAnswer() {
    openPanel()
    let permission = row(Agent.permission)
    XCTAssertTrue(permission.waitForExistence(timeout: 5))
    permission.click()
    XCTAssertTrue(poll { self.isSelected(permission) })
    let scope = element("agents.panel.alwaysScope")
    XCTAssertTrue(scope.waitForExistence(timeout: 3))
    XCTAssertTrue(scope.label.contains("Bash(npm test:*)"), scope.label)
    element("agents.panel.requestDetail").click()
    let detail = element("agents.panel.requestDetail.text")
    XCTAssertTrue(detail.waitForExistence(timeout: 3))
    XCTAssertTrue(element("agents.panel.content").isHittable, "its popover keeps the panel up")
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(poll { !detail.exists }, "Escape takes the popover down")
    XCTAssertTrue(element("agents.panel.content").isHittable, "and leaves the panel up")
    let allow = element("agents.panel.answer.Allow")
    XCTAssertTrue(allow.waitForExistence(timeout: 3))
    XCTAssertTrue(
      allow.isHittable, "the answers sit inside the panel, whatever the screen's height")
    allow.click()
    XCTAssertTrue(poll { permission.label.contains("working") }, permission.label)
  }

  /// The preview's reply field is off while the chosen agent waits on a request, and sends a
  /// reply to one that doesn't.
  func testThePreviewsReplyField() {
    openPanel()
    XCTAssertTrue(row(Agent.question).waitForExistence(timeout: 5))
    let reply = element("agents.panel.reply")
    XCTAssertTrue(reply.waitForExistence(timeout: 3))
    XCTAssertFalse(reply.isEnabled, "the question is answered by its options")
    row(Agent.working).click()
    XCTAssertTrue(poll { reply.isEnabled })
    reply.click()
    reply.typeText("cap it at 30s\n")
    XCTAssertTrue(element("agents.panel.reply.sent").waitForExistence(timeout: 3))
    XCTAssertTrue(element("agents.panel.content").isHittable, "the panel stays up")
  }

  /// Pressing 1 answers the chosen agent's first answer: its request goes and it works again.
  func testADigitAnswersTheChosenAgent() {
    openPanel()
    XCTAssertTrue(row(Agent.question).waitForExistence(timeout: 5))
    app.typeKey("1", modifierFlags: [])
    XCTAssertTrue(
      poll { self.row(Agent.question).label.contains("working") }, row(Agent.question).label)
  }
}
