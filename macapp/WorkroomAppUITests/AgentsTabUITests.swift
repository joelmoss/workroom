import XCTest

/// The Agents tab and the sidebar's Agents list (#761, #763), over the fixture's coding agents
/// (`-WorkroomUITestAgents 1`, `UITestFixture.agentSessions`): one waiting for permission, one
/// asking a question, one working with subagents, one on a host whose link is down, one failed,
/// one finished, two idle (one with background shells running) and one ended, with no daemon. Answering one does what the daemon would:
/// it goes back to work. Run in a VM (`make app-uitest-vm`).
final class AgentsTabUITests: XCTestCase {
  private var app: XCUIApplication!

  /// `UITestFixture.AgentID`'s.
  private enum Agent {
    static let permission = "00000000-0000-0000-0000-000000000761"
    static let question = "00000000-0000-0000-0000-000000000762"
    static let working = "00000000-0000-0000-0000-000000000763"
    static let stale = "00000000-0000-0000-0000-000000000764"
    static let failed = "00000000-0000-0000-0000-000000000765"
    static let finished = "00000000-0000-0000-0000-000000000766"
    static let idle = "00000000-0000-0000-0000-000000000767"
    static let backgroundShells = "00000000-0000-0000-0000-000000000771"
  }

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  /// Launches the fixture with the lab on, and its coding agents unless `agents` is false, and
  /// opens the Agents tab (⇧⌘A).
  private func openTab(agents: Bool = true) {
    launch(agents: agents)
    app.typeKey("a", modifierFlags: [.command, .shift])
    XCTAssertTrue(element("agents.tab").waitForExistence(timeout: 5), "⇧⌘A opens the tab")
    assertTheTabFitsItsWindow()
  }

  /// Launches the fixture with the lab on, and its coding agents unless `agents` is false, on the
  /// fixture's terminal.
  private func launch(agents: Bool = true) {
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-WorkroomUITestAgentsLab", "1"]
    if agents { app.launchArguments += ["-WorkroomUITestAgents", "1"] }
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    app.activate()
    XCTAssertTrue(element("terminal.surface").waitForExistence(timeout: 20))
  }

  /// The activity bar's Agents button, first on the rail, opens the tab standalone in the title
  /// bar, and a second click leaves it there: it shows, it never hides.
  func testTheActivityBarsAgentsButtonOpensTheTabStandalone() {
    launch()
    XCTAssertFalse(element("agents.tab").exists, "the fixture starts on its terminal")
    let button = element("activityBar.agents")
    XCTAssertTrue(button.waitForExistence(timeout: 5), "no Agents button on the activity bar")
    button.click()
    XCTAssertTrue(
      element("agents.tab").waitForExistence(timeout: 5), "the Agents button opens the tab")
    XCTAssertTrue(
      standaloneTitleBarTab.waitForExistence(timeout: 5), "a title-bar tab of its own")
    button.click()
    XCTAssertTrue(element("agents.tab").exists, "a second click leaves it where it is")
  }

  /// ⌘W closes the Agents tab as it closes any tab, its title-bar tab with it, and ⇧⌘A opens a
  /// new one.
  func testCommandWClosesItAndShiftCommandAOpensItAgain() {
    openTab()
    XCTAssertTrue(standaloneTitleBarTab.waitForExistence(timeout: 5))
    app.typeKey("w", modifierFlags: .command)
    XCTAssertTrue(element("agents.tab").waitForNonExistence(timeout: 5), "⌘W closes it")
    XCTAssertTrue(standaloneTitleBarTab.waitForNonExistence(timeout: 5), "its title-bar tab too")
    app.typeKey("a", modifierFlags: [.command, .shift])
    XCTAssertTrue(element("agents.tab").waitForExistence(timeout: 5), "⇧⌘A opens a new one")
  }

  /// A standalone tab's title-bar tab: the fixture has no other standalone terminal.
  private var standaloneTitleBarTab: XCUIElement {
    app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "workroom.tab.standalone:")
    ).firstMatch
  }

  /// The tab sits inside its window: it once outgrew it, clipping the header and the last groups.
  private func assertTheTabFitsItsWindow() {
    let window = app.windows.firstMatch.frame
    let tab = element("agents.tab").frame
    XCTAssertTrue(
      poll { window.insetBy(dx: -1, dy: -1).contains(self.element("agents.tab").frame) },
      "the tab \(tab) overflows its window \(window)")
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func row(_ id: String) -> XCUIElement { element("agents.row.\(id)") }

  /// Scrolls the tab's list until `element` is built and in view: the VM's window shows only the
  /// first groups, and the list's stack builds a row only as it nears the visible area.
  private func reveal(_ element: XCUIElement) {
    let list = self.element("agents.tab").scrollViews.firstMatch
    XCTAssertTrue(list.waitForExistence(timeout: 5), "the tab's list scrolls")
    element.scrollIntoExistence(scrolling: list)
  }

  private func poll(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }

  // MARK: Rows

  /// Each row says what its agent is doing and what it waits on, in words VoiceOver reads; a
  /// waiting row offers its answers, and no row a Go to Terminal button: a click on the row goes
  /// there.
  func testRowsSayEachAgentsStateAndRequest() {
    openTab()
    let permission = row(Agent.permission)
    XCTAssertTrue(permission.waitForExistence(timeout: 5))
    XCTAssertTrue(permission.label.contains("Fix the flaky login test"), permission.label)
    XCTAssertTrue(permission.label.contains("waiting for your permission"), permission.label)
    XCTAssertTrue(permission.label.contains("Wants to Bash: npm test"), permission.label)
    XCTAssertTrue(permission.label.contains("no tab open"), permission.label)
    for answer in ["Allow", "Always Allow", "Deny"] {
      XCTAssertTrue(
        permission.descendants(matching: .any)["agents.row.answer.\(answer)"].exists, answer)
    }
    XCTAssertFalse(permission.descendants(matching: .any)["agents.row.goToTerminal"].exists)

    let question = row(Agent.question)
    XCTAssertTrue(question.label.contains("waiting for your answer"), question.label)
    XCTAssertTrue(question.descendants(matching: .any)["agents.row.answer.500"].exists)

    let failed = row(Agent.failed)
    reveal(failed)
    XCTAssertTrue(failed.label.contains("API Error: 529"), failed.label)
    XCTAssertFalse(failed.descendants(matching: .any)["agents.row.goToTerminal"].exists)
    XCTAssertFalse(failed.descendants(matching: .any)["agents.row.answer.Allow"].exists)

    // The groups above fill the VM's window: the rest are below the fold.
    let working = row(Agent.working)
    reveal(working)
    XCTAssertTrue(working.label.contains("Grep: waitForURL"), working.label)
    XCTAssertTrue(working.descendants(matching: .any)["agents.row.subagents"].exists)
    reveal(row(Agent.stale))
    XCTAssertTrue(row(Agent.stale).label.contains("disconnected"), "the stale row says so")

    reveal(row(Agent.finished))
    let idle = element("agents.section.status.idle")
    reveal(idle)
    XCTAssertTrue(row(Agent.idle).waitForExistence(timeout: 3), "Idle starts open")
    idle.click()
    XCTAssertTrue(row(Agent.idle).waitForNonExistence(timeout: 3), "its heading folds it")
  }

  /// An agent whose stopped turn left background shells running stays Idle, and its row names
  /// them in place of the right-now line an Idle row doesn't have, which its label reads out too.
  func testAnIdleRowNamesItsBackgroundShells() {
    openTab()
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 5))
    let shells = row(Agent.backgroundShells)
    reveal(shells)
    let text = "2 shells running: npm run dev, Watch PR 847's checks"
    XCTAssertTrue(shells.label.contains(", idle,"), shells.label)
    XCTAssertTrue(shells.label.contains(text), shells.label)
    let line = shells.descendants(matching: .any)["agents.row.backgroundShells"]
    XCTAssertTrue(line.exists, "the row draws the shells line")
    XCTAssertEqual(line.label, text)
    XCTAssertFalse(
      shells.descendants(matching: .any)["agents.row.rightNow"].exists,
      "an idle row has no right-now line")
    let idle = row(Agent.idle)
    XCTAssertFalse(
      idle.descendants(matching: .any)["agents.row.backgroundShells"].exists,
      "an idle row with no background work has no shells line")
    XCTAssertFalse(
      idle.descendants(matching: .any)["agents.row.rightNow"].exists,
      "nor a right-now line")
  }

  // MARK: Keys

  /// ↓ selects the rows in order, and 1 answers the selected one: its request goes and it is
  /// working again.
  func testArrowsSelectAndADigitAnswersTheSelectedRow() {
    openTab()
    let question = row(Agent.question)
    let permission = row(Agent.permission)
    XCTAssertTrue(question.waitForExistence(timeout: 5))
    app.typeKey(.downArrow, modifierFlags: [])
    XCTAssertTrue(poll { question.isSelected }, "↓ selects the longest waiting first")
    app.typeKey(.downArrow, modifierFlags: [])
    XCTAssertTrue(poll { permission.isSelected && !question.isSelected })
    app.typeKey("1", modifierFlags: [])
    XCTAssertTrue(
      poll { permission.label.contains(", working,") }, "1 allows it: \(permission.label)")
  }

  /// Typing on the list filters it; Escape clears the filter.
  func testTypingFiltersAndEscapeClears() {
    openTab()
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 5))
    app.typeText("ledger")
    XCTAssertTrue(poll { !self.row(Agent.permission).exists }, "only matches stay")
    XCTAssertTrue(row(Agent.stale).exists)
    XCTAssertEqual(element("agents.filter").value as? String, "ledger", "typed on, not over")
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 3), "Escape clears it")
  }

  /// A filter that matches nothing says so and offers to clear it.
  func testAFilterWithNoMatchesOffersToClearIt() {
    openTab()
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 5))
    element("agents.filter").click()
    app.typeText("zzzz")
    XCTAssertTrue(element("agents.noMatches").waitForExistence(timeout: 3))
    element("agents.noMatches.clear").click()
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 3))
  }

  // MARK: Menu and clicks

  /// A row's menu offers Go to Terminal, Open in New Window, Clear Status and Show Workroom; Clear
  /// Status takes a finished row's report away, so it leaves Finished.
  func testTheRowsMenuOffersItsActions() {
    openTab()
    let finished = row(Agent.finished)
    XCTAssertTrue(row(Agent.permission).waitForExistence(timeout: 5))
    reveal(finished)
    finished.rightClick()
    for item in ["Go to Terminal", "Open in New Window", "Clear Status", "Show Workroom"] {
      XCTAssertTrue(app.menuItems[item].waitForExistence(timeout: 3), item)
    }
    app.menuItems["Clear Status"].click()
    XCTAssertTrue(poll { finished.label.contains(", idle,") }, "it goes Idle")
  }

  /// Clicking a row goes to its terminal: a new tab onto its session, in its workroom.
  func testClickingARowGoesToItsTerminal() {
    openTab()
    let permission = row(Agent.permission)
    XCTAssertTrue(permission.waitForExistence(timeout: 5))
    permission.descendants(matching: .any)["agents.row.title"].click()
    XCTAssertTrue(poll { !self.element("agents.tab").exists }, "the tab gives way")
    XCTAssertTrue(element("terminal.surface").waitForExistence(timeout: 10))
  }

  // MARK: Answering and replying (#770, #754)

  /// Always allow says what it covers beside its button, and the request's whole text opens from
  /// the row; clicking Allow answers it, and the row goes back to work.
  func testAnsweringFromARowSaysWhatAlwaysCoversAndAnswers() {
    openTab()
    let permission = row(Agent.permission)
    XCTAssertTrue(permission.waitForExistence(timeout: 5))
    let scope = permission.descendants(matching: .any)["agents.row.alwaysScope"]
    XCTAssertTrue(scope.exists, "Always allow's scope shows beside it")
    XCTAssertTrue(scope.label.contains("Bash(npm test:*)"), scope.label)
    let always = permission.descendants(matching: .any)["agents.row.answer.Always Allow"]
    XCTAssertTrue(always.label.contains("covers Bash(npm test:*)"), always.label)

    permission.descendants(matching: .any)["agents.row.requestDetail"].click()
    let detail = element("agents.row.requestDetail.text")
    XCTAssertTrue(detail.waitForExistence(timeout: 3), "the whole request in a popover")
    XCTAssertTrue(
      app.staticTexts.containing(NSPredicate(format: "value CONTAINS 'the login suite again'"))
        .firstMatch.exists
        || detail.staticTexts.firstMatch.label.contains("the login suite again"))
    app.typeKey(.escape, modifierFlags: [])

    permission.descendants(matching: .any)["agents.row.answer.Allow"].click()
    XCTAssertTrue(poll { permission.label.contains(", working,") }, permission.label)
  }

  /// A waiting row offers no reply: its answers are how to answer it. Tab on another row opens
  /// its reply field with the keys; it sends the text, then Return, and its digits type rather
  /// than answer anything.
  func testTabOpensAReplyOnlyWhereNoRequestIsHeldAndItSends() {
    openTab()
    let permission = row(Agent.permission)
    let working = row(Agent.working)
    XCTAssertTrue(permission.waitForExistence(timeout: 5))
    XCTAssertFalse(
      permission.descendants(matching: .any)["agents.row.replyButton"].exists,
      "a held request is answered by its answers")
    XCTAssertFalse(
      app.descendants(matching: .any)["agents.row.reply"].exists, "every reply field starts shut")

    // Question, permission, failed, then the first working row.
    for _ in 0..<4 { app.typeKey(.downArrow, modifierFlags: []) }
    XCTAssertTrue(poll { working.isSelected }, "↓ walks to the working row")
    app.typeKey(.tab, modifierFlags: [])
    let reply = working.descendants(matching: .any)["agents.row.reply"]
    XCTAssertTrue(reply.waitForExistence(timeout: 3), "Tab opens its reply field")
    reply.typeText("use 1000 rows\n")
    XCTAssertTrue(
      poll {
        working.descendants(matching: .any)["agents.row.prompt"].label.contains("use 1000 rows")
      }, "the reply reaches it as a prompt")
    XCTAssertTrue(
      row(Agent.question).label.contains("waiting for your answer"),
      "a digit typed in a reply answers nothing")
    XCTAssertTrue(element("agents.tab").exists, "replying never opens the terminal")
  }

  // MARK: Empty

  /// With no coding agent anywhere, the tab says so.
  func testWithNoAgentsTheTabSaysSo() {
    openTab(agents: false)
    XCTAssertTrue(element("agents.empty").waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["No coding agents running"].exists)
  }

  // MARK: Sidebar

  /// The sidebar's Agents view lists them compactly, grouped by status, Idle open.
  func testTheSidebarListsTheAgentsByStatus() {
    openTab()
    element("sidebar.view.agents").click()
    XCTAssertTrue(element("sidebar.agents.overview").waitForExistence(timeout: 5))
    let permission = element("sidebar.agents.row.\(Agent.permission)")
    XCTAssertTrue(permission.waitForExistence(timeout: 5))
    XCTAssertTrue(permission.label.contains("waiting for your permission"), permission.label)
    XCTAssertTrue(element("sidebar.agents.section.status.needsYou").exists)
    // Overview sits above the list, not in it: find the list by its first heading.
    let list = app.scrollViews.containing(
      .any, identifier: "sidebar.agents.section.status.needsYou"
    )
    .firstMatch
    XCTAssertTrue(
      element("sidebar.agents.row.\(Agent.idle)").scrollIntoExistence(scrolling: list),
      "Idle starts open")
  }
}
