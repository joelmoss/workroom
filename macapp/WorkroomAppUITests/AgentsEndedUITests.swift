import XCTest

/// The Agents tab's Ended group (#772), over the fixture (`-WorkroomUITestAgents 1`): a live session
/// whose conversation ended, one the app keeps after its terminal closed
/// (`UITestFixture.seedEnded`), and the past conversations a fake `transcripts` lists
/// (`UITestFixture.pastTranscripts`): one in the fixture workroom, one repeating the live ended
/// row's conversation (left out), one in the project's root, one elsewhere, one running outside
/// Workroom (Running elsewhere) and one running in a Workroom terminal (in neither). Run in a VM
/// (`make app-uitest-vm`).
final class AgentsEndedUITests: XCTestCase {
  private var app: XCUIApplication!

  /// `UITestFixture.PastID`'s and `recordedEndedSession`.
  private enum Past {
    static let liveEnded = "77200000-0000-4000-8000-000000000001"
    static let workroom = "77200000-0000-4000-8000-000000000003"
    static let project = "77200000-0000-4000-8000-000000000004"
    static let elsewhere = "77200000-0000-4000-8000-000000000005"
    static let runningElsewhere = "77200000-0000-4000-8000-000000000006"
    static let runningInSession = "77200000-0000-4000-8000-000000000007"
    static let recordedSession = "00000000-0000-0000-0000-000000000770"
  }

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  /// Launches the fixture with the lab and its coding agents, opens the Agents tab from the
  /// fixture workroom (⇧⌘A) and opens its Ended group.
  private func openEnded() {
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
    app.typeKey("a", modifierFlags: [.command, .shift])
    XCTAssertTrue(element("agents.tab").waitForExistence(timeout: 5), "⇧⌘A opens the tab")
    // The groups above fill the VM's window, so Ended's heading is below the fold.
    let heading = element("agents.section.status.ended")
    XCTAssertTrue(reveal(heading), "Ended is there By status")
    if heading.value as? String == "collapsed" { heading.click() }
    XCTAssertTrue(poll { heading.value as? String == "expanded" })
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func pastRow(_ id: String) -> XCUIElement { element("agents.past.row.\(id)") }

  /// Scrolls the tab's list until `element` is built and in view: the VM's window shows only the
  /// first groups, and the list's stack builds a row only as it nears the visible area.
  @discardableResult
  private func reveal(_ element: XCUIElement) -> Bool {
    let list = self.element("agents.tab").scrollViews.firstMatch
    XCTAssertTrue(list.waitForExistence(timeout: 5), "the tab's list scrolls")
    return element.scrollIntoExistence(scrolling: list)
  }

  private func poll(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }

  /// The context menu of `row`, opened, says whether its Resume is on; the menu closes again.
  private func menuResumeIsEnabled(_ row: XCUIElement) -> Bool? {
    row.rightClick()
    let item = app.menuItems["Resume"]
    guard item.waitForExistence(timeout: 3) else { return nil }
    let enabled = item.isEnabled
    app.typeKey(.escape, modifierFlags: [])
    return enabled
  }

  /// The ended session the app keeps lists with when it ended in its time column, and once
  /// selected (as hovering it would), Resume in that place; Ended lists every past conversation,
  /// from any folder, with no transcript button, and no scope control or Refresh; the one a live
  /// row already shows is never listed twice.
  func testEndedListsEveryPastConversation() {
    openEnded()
    let recorded = element("agents.row.\(Past.recordedSession)")
    XCTAssertTrue(reveal(recorded), "the kept ended session lists")
    XCTAssertTrue(recorded.descendants(matching: .any)["agents.row.time"].exists)
    // A click selects a kept ended row (it has no terminal to go to), which shows its Resume.
    recorded.descendants(matching: .any)["agents.row.title"].click()
    XCTAssertTrue(poll { recorded.isSelected }, "a click selects it")
    XCTAssertTrue(recorded.descendants(matching: .any)["agents.row.resume"].exists)
    XCTAssertFalse(
      recorded.descendants(matching: .any)["agents.row.transcript"].exists,
      "an ended session's row has no transcript button")

    let elsewhere = pastRow(Past.elsewhere)
    XCTAssertTrue(reveal(elsewhere), "every folder's are listed")
    // Its folder (`/fixture/elsewhere/ledger`) isn't on this Mac: Resume is off, not a beep.
    XCTAssertEqual(
      menuResumeIsEnabled(elsewhere), false, "a conversation whose folder is gone can't resume")
    XCTAssertTrue(reveal(pastRow(Past.project)))
    let workroom = pastRow(Past.workroom)
    XCTAssertTrue(reveal(workroom))
    XCTAssertTrue(workroom.descendants(matching: .any)["agents.past.time"].exists)
    XCTAssertEqual(menuResumeIsEnabled(workroom), true, "its workroom is the fixture's")
    XCTAssertFalse(
      workroom.descendants(matching: .any)["agents.past.transcript"].exists,
      "a past row has no transcript button")
    XCTAssertFalse(pastRow(Past.liveEnded).exists, "a live row's conversation is not repeated")
    XCTAssertFalse(element("agents.past.scope").exists, "there is no scope control")
    XCTAssertFalse(element("agents.past.refresh").exists, "there is no Refresh")

    let filter = element("agents.filter")
    filter.click()
    filter.typeText("export command")
    XCTAssertTrue(poll { !pastRow(Past.workroom).exists }, "the filter covers first prompts")
    XCTAssertTrue(reveal(pastRow(Past.project)))
  }

  /// Running elsewhere sits last, after Ended, folded with its count; open, it lists the
  /// conversation running outside Workroom with no action line (no Resume, no transcript) and
  /// when it was last active. The one a Workroom terminal with no row runs stays in Ended.
  func testRunningElsewhereIsFoldedAndOffersNoResume() {
    openEnded()
    let heading = element("agents.section.past.runningElsewhere")
    XCTAssertTrue(reveal(heading), "Running elsewhere lists the fixture's running conversation")
    XCTAssertEqual(heading.value as? String, "collapsed", "it starts folded")
    XCTAssertTrue(
      (heading.label).hasSuffix(", 1"), "its heading counts its one row: \(heading.label)")
    let running = element("agents.running.row.\(Past.runningElsewhere)")
    XCTAssertFalse(running.exists, "a folded group shows no rows")

    heading.click()
    XCTAssertTrue(poll { heading.value as? String == "expanded" })
    XCTAssertTrue(reveal(running))
    XCTAssertFalse(
      running.descendants(matching: .any)["agents.past.resume"].exists, "no Resume")
    XCTAssertFalse(
      running.descendants(matching: .any)["agents.past.transcript"].exists, "no transcript")
    XCTAssertFalse(
      running.descendants(matching: .any)["agents.running.label"].exists,
      "the heading says it runs elsewhere, so the row doesn't")
    // When it was last active is in the time column, as a past row's last update is.
    let time = running.descendants(matching: .any)["agents.past.time"]
    XCTAssertTrue(time.exists, "the time column says when it was last active")
    // A static text's accessibility label can land in its value instead, so read both.
    let said = "\(time.label) \(time.value as? String ?? "")"
    XCTAssertTrue(
      said.contains("Last active"), "label \(time.label), value \(String(describing: time.value))")
    XCTAssertFalse(
      pastRow(Past.runningElsewhere).exists, "a running conversation isn't listed as ended")

    // The fixture workroom's past rows are built now. The one a Workroom terminal runs stays in
    // Ended, saying where it runs, since that terminal has no row of its own to list it (#871).
    XCTAssertTrue(reveal(pastRow(Past.workroom)))
    let inSession = pastRow(Past.runningInSession)
    XCTAssertTrue(reveal(inSession), "its terminal has no row, so Ended keeps it")
    XCTAssertTrue(
      inSession.label.contains("running again in a Workroom terminal"),
      "it says where it runs: \(inSession.label)")
    XCTAssertFalse(element("agents.running.row.\(Past.runningInSession)").exists)
  }

  /// By project lists the projects' groups, then the same Ended, with its past conversations and
  /// the kept ended session, and Running elsewhere last, as By status does (2026-11-28).
  func testByProjectListsEndedAndRunningElsewhereAfterTheProjects() {
    openEnded()
    let grouping = element("agents.grouping")
    XCTAssertTrue(grouping.waitForExistence(timeout: 5))
    // A segmented control's segments are radio buttons to XCUITest on macOS, else buttons; the
    // identifier can land on the control or on its segments, so look in the window too.
    let segment =
      [
        grouping.radioButtons["By project"], grouping.buttons["By project"],
        app.radioButtons["By project"], app.buttons["By project"],
      ].first(where: \.exists) ?? app.radioButtons["By project"]
    XCTAssertTrue(segment.exists, "the grouping offers By project")
    segment.click()

    let ended = element("agents.section.status.ended")
    XCTAssertTrue(reveal(ended), "Ended is there By project")
    XCTAssertEqual(ended.value as? String, "expanded", "it keeps the fold By status had")
    XCTAssertTrue(reveal(element("agents.row.\(Past.recordedSession)")), "the kept ended session")
    XCTAssertTrue(reveal(pastRow(Past.workroom)), "Ended lists the past conversations")
    XCTAssertTrue(reveal(element("agents.section.past.runningElsewhere")), "Running elsewhere")
  }

  /// Resume on a past conversation opens a new terminal in its workroom, leaving the tab. Its
  /// button shows only under the pointer, which a UI test can't hold there, so this goes through
  /// the row's menu, which runs the same Resume.
  func testResumeOpensATerminalInItsWorkroom() {
    openEnded()
    let row = pastRow(Past.workroom)
    XCTAssertTrue(reveal(row))
    row.rightClick()
    let resume = app.menuItems["Resume"]
    XCTAssertTrue(resume.waitForExistence(timeout: 3))
    XCTAssertTrue(resume.isEnabled, "its workroom is the fixture's")
    resume.click()
    XCTAssertTrue(poll { !element("agents.tab").exists }, "Resume goes to the new terminal")
    XCTAssertTrue(element("terminal.surface").waitForExistence(timeout: 10))
  }
}
