import XCTest

/// The sidebar Agents view's agent card and peek (#922, #925), over the fixture's coding agents
/// (`-WorkroomUITestAgents 1`, `UITestFixture.agentSessions`) with no daemon, their screens the
/// fixture's canned ones (`UITestFixture.AgentsScreens`). Answering one does what the daemon
/// would: its request goes and it is working again. Run in a VM (`make app-uitest-vm`): the card
/// opens on `hover()`, which only the VM's pointer drives.
final class AgentCardUITests: XCTestCase {
  private var app: XCUIApplication!

  /// `UITestFixture.AgentID`'s.
  private enum Agent {
    static let permission = "00000000-0000-0000-0000-000000000761"
    static let question = "00000000-0000-0000-0000-000000000762"
  }

  /// `UITestFixture.permissionTitle`: longer than the sidebar's row shows.
  private let permissionTitle =
    "Fix the flaky login test that fails one run in five on CI before the release"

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

  // MARK: Helpers

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func row(_ id: String) -> XCUIElement { element("sidebar.agents.row.\(id)") }

  private var card: XCUIElement { element("agents.card") }
  private var peek: XCUIElement { element("agents.card.peek") }

  private func poll(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }

  /// What an element says: a SwiftUI text's string arrives as its value or its label, depending
  /// on the element, so both.
  private func text(of element: XCUIElement) -> String {
    [element.label, element.value as? String ?? ""].joined(separator: "\n")
  }

  /// Shows the sidebar's Agents view, its rows listed.
  private func showAgentsView() {
    let agents = element("sidebar.view.agents")
    XCTAssertTrue(agents.waitForExistence(timeout: 10), "the switcher has the Agents tab")
    agents.click()
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 5), app.debugDescription)
  }

  /// The open card is `row`'s, beside the sidebar with its top level with the row's, and shown:
  /// its window fades in once the card has laid out.
  private func assertTheCardIsBeside(_ row: XCUIElement, titled title: String) {
    let titleText = element("agents.card.title")
    XCTAssertTrue(
      poll { titleText.exists && self.text(of: titleText).contains(title) },
      "the card's title is \(title): \(app.debugDescription)")
    let rowFrame = row.frame
    let titleFrame = titleText.frame
    XCTAssertGreaterThan(titleFrame.width, 0, "the card is laid out")
    XCTAssertGreaterThanOrEqual(
      titleFrame.minX, rowFrame.maxX, "the card is trailing of the sidebar: \(titleFrame)")
    XCTAssertLessThan(
      abs(titleFrame.minY - rowFrame.minY), 80, "its top is level with the row's: \(titleFrame)")
  }

  // MARK: Keyboard

  /// ⌃⌘A gives the Agents view's list the keyboard; ↓ chooses the first row and opens its card,
  /// and the next ↓ the next row's; Space grows it into the peek, with the agent's screen in it,
  /// and back; Esc closes it.
  func testArrowsOpenTheChosenRowsCardSpacePeeksAndEscapeCloses() {
    giveTheListTheKeyboard()

    assertTheCardIsBeside(row(Agent.question), titled: "Backfill user_sessions.region")
    app.typeKey(.downArrow, modifierFlags: [])
    assertTheCardIsBeside(row(Agent.permission), titled: permissionTitle)

    app.typeKey(" ", modifierFlags: [])
    XCTAssertTrue(peek.waitForExistence(timeout: 3), "Space grows it: \(app.debugDescription)")
    let screen = element("agents.card.peekScreen")
    XCTAssertTrue(
      poll { screen.exists && self.text(of: screen).contains("Do you want to proceed?") },
      "the peek shows the agent's screen: \(app.debugDescription)")
    // The request in full, not only its line: nothing is allowed from the peek unseen.
    let command = element("agents.card.command")
    XCTAssertTrue(
      poll { command.exists && self.text(of: command).contains("# then the login suite again") },
      "the peek shows the request's whole command: \(app.debugDescription)")
    app.typeKey(" ", modifierFlags: [])
    XCTAssertTrue(card.waitForExistence(timeout: 3), "Space again shrinks it")
    XCTAssertFalse(peek.exists)

    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(card.waitForNonExistence(timeout: 3), "Esc closes it")
  }

  /// Folding the section the open card's row is in closes the card: it never floats beside rows
  /// it doesn't describe.
  func testFoldingTheCardsSectionClosesIt() {
    giveTheListTheKeyboard()
    assertTheCardIsBeside(row(Agent.question), titled: "Backfill user_sessions.region")
    let needsYou = element("sidebar.agents.section.status.needsYou")
    XCTAssertTrue(needsYou.exists, app.debugDescription)
    needsYou.click()
    XCTAssertTrue(
      row(Agent.question).waitForNonExistence(timeout: 3),
      "the section folds: \(app.debugDescription)")
    XCTAssertTrue(card.waitForNonExistence(timeout: 3), "the card goes with its row")
  }

  /// View ▸ Sidebar ▸ Agents (⌃⌘A) shows the Agents view and gives its list the keyboard: the
  /// keyboard's way in. The fixture starts on the Open view, so the rows showing says it fired.
  private func giveTheListTheKeyboard() {
    XCTAssertFalse(row(Agent.permission).exists, "the fixture starts on another view")
    app.typeKey("a", modifierFlags: [.control, .command])
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 5), "⌃⌘A shows the view")
    let focusedTerminal = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier == %@ AND hasKeyboardFocus == true", "terminal.surface"))
    XCTAssertTrue(poll { focusedTerminal.count == 0 }, "the terminal gives the list the keyboard")
    app.typeKey(.downArrow, modifierFlags: [])
  }

  // MARK: Pointer

  /// Resting the pointer on a row opens its card with the whole title the row cuts short; Allow
  /// in the card answers the request, and the card stays, its agent working again.
  func testHoverOpensTheCardAndAllowAnswersIt() {
    showAgentsView()
    let permission = row(Agent.permission)
    permission.hover()
    assertTheCardIsBeside(permission, titled: permissionTitle)
    XCTAssertTrue(
      text(of: element("agents.card.status")).contains("Waiting for your permission"),
      text(of: element("agents.card.status")))

    let allow = element("agents.card.answer.Allow")
    XCTAssertTrue(allow.waitForExistence(timeout: 3), app.debugDescription)

    // The pointer moving off the row into the card keeps it open past the leave grace.
    element("agents.card.title").hover()
    RunLoop.current.run(until: Date().addingTimeInterval(1))
    XCTAssertTrue(card.exists, "the card stays while the pointer is on it")

    allow.click()
    let status = element("agents.card.status")
    XCTAssertTrue(
      poll { self.text(of: status).contains("Working") },
      "the card stays and shows it working: \(app.debugDescription)")
    XCTAssertTrue(
      poll { permission.label.contains(", working,") }, "it is answered: \(permission.label)")
    let tabs = app.staticTexts.matching(
      NSPredicate(
        format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "terminal.tab.", "Login")
    )
    XCTAssertEqual(tabs.count, 0, "Allow only answers: it doesn't go to the terminal")

    element("terminal.surface").coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).hover()
    XCTAssertTrue(card.waitForNonExistence(timeout: 3), "leaving the row and card closes it")
  }
}
