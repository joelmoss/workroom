import DaemonConnection
import WorkroomDomain
import XCTest

@testable import Workroom

/// Builders for an Agents session as the directory keeps it.
enum AgentFixtures {
  static let base = Date(timeIntervalSince1970: 1_795_780_800)

  static func ms(_ date: Date) -> UInt64 { UInt64(date.timeIntervalSince1970 * 1000) }

  static func record(
    _ state: ProgramStatusState, kind: ProgramStatusKind = .none, message: String = "",
    title: String = "", app: String = "claude-code", changedAt: Date? = nil, exitCode: Int32? = nil
  ) -> ProgramStatusRecord {
    ProgramStatusRecord(
      id: "", state: state, kind: kind, app: app, title: title, message: message, episode: 1,
      exitCode: exitCode, changedAt: changedAt.map(ms) ?? 0)
  }

  static func session(
    id: UUID = UUID(), host: HostID = .local, blocked: [ProgramStatusRecord] = [],
    error: ProgramStatusRecord? = nil, working: Bool = false, done: ProgramStatusRecord? = nil,
    reporting: Bool = true, stale: Bool = false, blockedSince: Date? = nil, app: String? = nil,
    changedAt: Date? = nil, agent: ProgramStatusAgent? = nil, held: ProgramStatusHeld? = nil,
    backgroundWork: [ProgramStatusBackgroundWork] = [],
    workroom: String? = TargetID.workroom(project: "/src/acme-app", name: "vivid-wheat").encoded,
    project: String? = "/src/acme-app", label: String? = "Terminal 1"
  ) -> AgentSession {
    AgentSession(
      id: id, host: host,
      rollup: ProgramStatusRollup(
        reporting: reporting, blocked: blocked, error: error, working: working, done: done,
        revision: 1, stale: stale, blockedSince: blockedSince, app: app),
      workroom: workroom, project: project, label: label, name: label,
      workingDirectory: "/src/acme-app/.workrooms/vivid-wheat",
      detail: ProgramStatusDetail(
        changedAt: changedAt.map(ms) ?? 0, agent: agent, held: held,
        backgroundWork: backgroundWork))
  }

  static func work(_ kind: String, _ description: String = "") -> ProgramStatusBackgroundWork {
    ProgramStatusBackgroundWork(
      id: UUID().uuidString, kind: kind, description: description, since: 0, tracked: true)
  }

  static func row(_ session: AgentSession, hasTab: Bool = true, liveTitle: String? = nil)
    -> AgentRow
  {
    AgentRow(
      session: session, place: AgentPlace.fallback(for: session, hasTab: hasTab),
      liveTitle: liveTitle)
  }
}

final class AgentRowTests: XCTestCase {
  typealias F = AgentFixtures

  struct ScreenReader: RightNowReader {
    let line: String?
    func rightNow(for session: AgentSession) -> String? { line }
  }

  // MARK: Groups

  func testGroupsFollowThePrecedenceAndAHeldRequestNeedsYou() {
    XCTAssertEqual(F.row(F.session(blocked: [F.record(.blocked)], working: true)).group, .needsYou)
    XCTAssertEqual(
      F.row(F.session(working: true, held: ProgramStatusHeld(id: "h"))).group, .needsYou,
      "a held request needs you even before its record arrives")
    XCTAssertEqual(F.row(F.session(error: F.record(.error), working: true)).group, .failed)
    XCTAssertEqual(F.row(F.session(working: true, done: F.record(.done))).group, .working)
    XCTAssertEqual(F.row(F.session(done: F.record(.done))).group, .finished)
    XCTAssertEqual(F.row(F.session()).group, .idle)
    XCTAssertEqual(
      F.row(F.session(agent: ProgramStatusAgent(program: "claude", ended: true))).group, .ended)
    XCTAssertEqual(
      F.row(
        F.session(
          done: F.record(.done), agent: ProgramStatusAgent(program: "claude", ended: true))
      ).group, .finished, "Ended only when nothing else is left to show")
  }

  /// A shell's command result (#473) is not a coding agent's: it isn't listed, and in an agent's
  /// session it doesn't make the row Failed.
  func testACommandResultIsNotAnAgentsState() {
    let command = F.record(.error, message: "npm test", app: "", exitCode: 1)
    XCTAssertFalse(AgentRow.isAgent(F.session(error: command, reporting: false)))
    XCTAssertFalse(AgentRow.isAgent(F.session(reporting: false)))
    XCTAssertTrue(AgentRow.isAgent(F.session(reporting: true)))
    XCTAssertTrue(
      AgentRow.isAgent(F.session(reporting: false, agent: ProgramStatusAgent(program: "codex"))))
    let agent = ProgramStatusAgent(program: "claude")
    XCTAssertEqual(F.row(F.session(error: command, agent: agent)).group, .idle)
  }

  // MARK: Program and title

  func testProgramComesFromTheHookElseTheRecordsApp() {
    XCTAssertEqual(
      F.row(F.session(agent: ProgramStatusAgent(program: "codex"))).program, .agent(.codex))
    XCTAssertEqual(
      F.row(F.session(done: F.record(.done))).program, .agent(.claude), "claude-code")
    XCTAssertEqual(
      F.row(F.session(done: F.record(.done, app: "aider"))).program, .other("aider"))
    XCTAssertEqual(
      F.row(F.session(working: true, app: "claude-code")).program, .agent(.claude),
      "a working report, with no hooks, still names Claude Code")
  }

  /// The rollup names the program its latest program record does, whatever its state; a
  /// command's result (the shell's) names none.
  func testTheRollupKeepsTheReportingProgramsApp() {
    let session = ProgramStatusSession(
      host: .local, boot: "b", revision: 1, reporting: true,
      records: [
        F.record(.working, app: "claude-code"),
        F.record(.done, message: "make", app: "zsh", exitCode: 0),
      ])
    XCTAssertEqual(session.rollup(stale: false).app, "claude-code")
  }

  func testTitleIsTheInProgressTodoWithItsPlaceInTheList() {
    let agent = ProgramStatusAgent(
      program: "claude", title: "Fix the login test",
      todos: [
        ProgramStatusTodo(subject: "Reproduce it", status: "completed"),
        ProgramStatusTodo(subject: "Find the race", status: "completed"),
        ProgramStatusTodo(subject: "Fix the wait", status: "in_progress"),
        ProgramStatusTodo(subject: "Run the suite", status: "pending"),
      ])
    XCTAssertEqual(
      F.row(F.session(working: true, agent: agent)).title,
      AgentRow.Title(text: "Fix the wait (3 of 4)"))
  }

  func testTitleFallsBackToALiveTitleThatIsMoreThanTheProgramsName() {
    var agent = ProgramStatusAgent(
      program: "claude", title: "Fix the login test",
      todos: [ProgramStatusTodo(subject: "Done already", status: "completed")])
    XCTAssertEqual(F.row(F.session(agent: agent)).title.text, "Fix the login test")
    agent.title = nil
    XCTAssertEqual(
      F.row(F.session(agent: agent), liveTitle: "Session_manager.rb LIMIT comment").title.text,
      "Session_manager.rb LIMIT comment")
    let codex = ProgramStatusAgent(program: "codex")
    XCTAssertEqual(
      F.row(F.session(agent: codex), liveTitle: "codex").title,
      AgentRow.Title(text: "vivid-wheat", isWeak: true), "Codex titles its terminal 'codex'")
    XCTAssertEqual(
      F.row(F.session(agent: agent), liveTitle: "Claude Code").title.isWeak, true)
  }

  // MARK: Right now

  func testAWaitingRowSaysWhatTheRequestIs() {
    XCTAssertEqual(
      F.row(
        F.session(
          blocked: [F.record(.blocked, kind: .permission, message: "approve Fetch: https://x.dev")])
      ).rightNow, AgentRow.RightNow(tone: .waiting, text: "Wants to Fetch: https://x.dev"))
    XCTAssertEqual(
      F.row(
        F.session(blocked: [
          F.record(
            .blocked, kind: .question, message: "answer: Do you prefer red or blue? (Red · Blue)")
        ])
      ).rightNow?.text, "Asks: Do you prefer red or blue?")
    let held = ProgramStatusHeld(id: "h", tool: "Bash", summary: "git push origin main")
    XCTAssertEqual(
      F.row(F.session(blocked: [F.record(.blocked, message: "Apply?")], held: held)).rightNow?.text,
      "Wants to Bash: git push origin main", "the held request is the one being answered")
    let question = ProgramStatusHeld(id: "q", summary: "500 or 1000?", kind: .question)
    XCTAssertEqual(F.row(F.session(held: question)).rightNow?.text, "Asks: 500 or 1000?")
  }

  func testAWaitingRowWithNoMessageReadsTheScreenElseSaysItWaits() {
    let session = F.session(blocked: [F.record(.blocked, kind: .permission)])
    XCTAssertEqual(
      AgentRow(
        session: session, place: .fallback(for: session, hasTab: true),
        reader: ScreenReader(line: "Allow command? git push")
      ).rightNow?.text, "Allow command? git push")
    XCTAssertEqual(F.row(session).rightNow?.text, "Waiting for your permission")
  }

  /// With no message, their section's heading says it all, so the row doesn't say it again.
  func testFailedAndFinishedRowsSayTheirMessageElseNothing() {
    XCTAssertEqual(
      F.row(F.session(error: F.record(.error, message: "API Error: 529"))).rightNow,
      AgentRow.RightNow(tone: .failed, text: "API Error: 529"))
    XCTAssertNil(F.row(F.session(error: F.record(.error))).rightNow)
    XCTAssertEqual(
      F.row(F.session(done: F.record(.done, message: "Opened PR #212"))).rightNow?.text,
      "Opened PR #212")
    XCTAssertNil(F.row(F.session(done: F.record(.done))).rightNow)
  }

  /// Claude Code's hooks clear its tool after each one: between tools the row keeps the last one,
  /// dimmed, so its line doesn't come and go and move every row under it.
  func testAWorkingRowBetweenToolsShowsItsLastToolDimmed() {
    let bash = ProgramStatusAgentTool(name: "Bash", summary: "npm test")
    var session = F.session(working: true, agent: ProgramStatusAgent(program: "claude"))
    session.lastTool = bash
    let row = F.row(session)
    XCTAssertEqual(
      row.rightNow, AgentRow.RightNow(tone: .tool, text: "Bash: npm test", isLast: true))
    XCTAssertEqual(row.rightNow?.spoken, "Last ran Bash: npm test")
    XCTAssertTrue(row.accessibilityLabel(now: F.base).contains("Last ran Bash: npm test"))
    // The Agents panel's list can't dim it, so it says it ran there too.
    XCTAssertTrue(row.panelLine.hasSuffix(" · Last ran Bash: npm test"), row.panelLine)

    // A tool running now is said as running, not as the last.
    session.detail.agent?.tool = ProgramStatusAgentTool(name: "Read", summary: "README.md")
    XCTAssertEqual(F.row(session).rightNow, AgentRow.RightNow(tone: .tool, text: "Read: README.md"))
  }

  /// The directory keeps the last tool between tools of a working turn, and drops it once the
  /// turn stops, so the next turn never starts with the last one's tool.
  func testTheLastToolIsKeptWhileWorkingAndDroppedAfter() {
    let bash = ProgramStatusAgentTool(name: "Bash", summary: "npm test")
    let running = F.session(
      working: true, agent: ProgramStatusAgent(program: "claude", tool: bash))
    var before = running
    before.lastTool = AgentsDirectory.lastTool(running, before: nil)
    XCTAssertEqual(before.lastTool, bash, "the tool running now")

    let between = F.session(working: true, agent: ProgramStatusAgent(program: "claude"))
    XCTAssertEqual(AgentsDirectory.lastTool(between, before: before), bash, "kept between tools")

    let stopped = F.session(done: F.record(.done), agent: ProgramStatusAgent(program: "claude"))
    XCTAssertNil(AgentsDirectory.lastTool(stopped, before: before), "dropped when the turn stops")
  }

  /// An ended conversation's section says it ended, so the row doesn't say it again.
  func testAnEndedRowHasNoRightNowLine() {
    let agent = ProgramStatusAgent(program: "claude", ended: true)
    let row = F.row(F.session(agent: agent))
    XCTAssertEqual(row.group, .ended)
    XCTAssertNil(row.rightNow)
  }

  func testAWorkingRowSaysItsToolElseASubagentsElseTheScreenElseNothing() {
    let sub = ProgramStatusSubagent(
      id: "a1", type: "Explore", tool: ProgramStatusAgentTool(name: "Grep", summary: "waitForURL"))
    var agent = ProgramStatusAgent(
      program: "claude", tool: ProgramStatusAgentTool(name: "Bash", summary: "npm test"),
      subagents: [sub])
    XCTAssertEqual(
      F.row(F.session(working: true, agent: agent)).rightNow,
      AgentRow.RightNow(tone: .tool, text: "Bash: npm test"))
    agent.tool = nil
    let row = F.row(F.session(working: true, agent: agent))
    XCTAssertEqual(row.rightNow?.text, "Explore: Grep: waitForURL")
    XCTAssertEqual(
      row.subagents, [AgentRow.Subagent(id: "a1", type: "Explore", tool: "Grep: waitForURL")])
    agent.subagents = []
    let session = F.session(working: true, agent: agent)
    XCTAssertEqual(
      AgentRow(
        session: session, place: .fallback(for: session, hasTab: true),
        reader: ScreenReader(line: "Running cargo test")
      ).rightNow?.text, "Running cargo test")
    XCTAssertNil(F.row(session).rightNow, "its Working section says it already")
    XCTAssertEqual(
      AgentRow.toolLine(ProgramStatusAgentTool(name: "TodoWrite", summary: "TodoWrite")),
      "TodoWrite", "a summary that is only the tool's name")
  }

  /// Its section says it is at its prompt, so the row doesn't say it again.
  func testAnIdleRowHasNoRightNowLineAndShowsTheLastPromptOnOneLine() {
    let agent = ProgramStatusAgent(program: "claude", prompt: "Fix the\nlogin test")
    let row = F.row(F.session(agent: agent))
    XCTAssertEqual(row.group, .idle)
    XCTAssertNil(row.rightNow)
    XCTAssertEqual(row.prompt, "Fix the login test")
  }

  // MARK: Background work

  /// A stopped turn's background subagent wakes the agent when it ends, so the row is Working,
  /// finished and seen alike, and says what runs; a held request or an error still outranks it.
  func testABackgroundSubagentKeepsTheRowWorking() {
    let review = F.work("subagent", "Review the diff")
    let finished = F.row(F.session(done: F.record(.done), backgroundWork: [review]))
    XCTAssertEqual(finished.group, .working)
    XCTAssertEqual(
      finished.rightNow,
      AgentRow.RightNow(tone: .tool, text: "1 subagent running: Review the diff"))
    XCTAssertNil(finished.message, "a Working row has no message")
    XCTAssertEqual(F.row(F.session(backgroundWork: [review])).group, .working, "seen: idle root")
    XCTAssertEqual(
      F.row(F.session(backgroundWork: [review, F.work("subagent", "Run the\ntests")])).rightNow?
        .text, "2 subagents running: Review the diff, Run the tests")
    XCTAssertEqual(
      F.row(F.session(blocked: [F.record(.blocked)], backgroundWork: [review])).group, .needsYou)
    XCTAssertEqual(
      F.row(F.session(error: F.record(.error), backgroundWork: [review])).group, .failed)
  }

  /// Background shells may never end (a dev server), so they leave the row Finished, then Idle,
  /// and only name themselves on a line of its own.
  func testBackgroundShellsLeaveTheRowIdleAndAreNamed() {
    let server = F.work("shell", "npm run dev")
    let watch = F.work("shell", "Watch PR 847's checks")
    let idle = F.row(F.session(backgroundWork: [server, watch]))
    XCTAssertEqual(idle.group, .idle)
    XCTAssertNil(idle.rightNow, "the shells line takes the right-now line's place")
    XCTAssertEqual(idle.backgroundShells, "2 shells running: npm run dev, Watch PR 847's checks")
    XCTAssertTrue(idle.tooltip.contains("2 shells running"), idle.tooltip)
    XCTAssertTrue(idle.accessibilityLabel(now: F.base).contains("2 shells running"))
    XCTAssertTrue(idle.matches("watch pr"))

    let finished = F.row(F.session(done: F.record(.done), backgroundWork: [server]))
    XCTAssertEqual(finished.group, .finished)
    XCTAssertEqual(finished.backgroundShells, "1 shell running: npm run dev")
    XCTAssertEqual(
      F.row(F.session(backgroundWork: [F.work("shell")])).backgroundShells, "1 shell running",
      "one with no description is only counted")
    XCTAssertNil(F.row(F.session()).backgroundShells)
    XCTAssertEqual(
      F.row(F.session(backgroundWork: [server, F.work("monitor", "Tail the log")]))
        .backgroundShells,
      "2 background tasks running: npm run dev, Tail the log",
      "a kind that isn't a shell isn't called one, and doesn't make the row Working")

    // A subagent the daemon doesn't follow may have ended: named, but not proof of Working.
    var untracked = F.work("subagent", "Review the diff")
    untracked.tracked = false
    let unsure = F.row(F.session(backgroundWork: [untracked]))
    XCTAssertEqual(unsure.group, .idle)
    XCTAssertEqual(unsure.backgroundShells, "1 background task running: Review the diff")

    let both = F.row(F.session(backgroundWork: [server, F.work("subagent", "Review the diff")]))
    XCTAssertEqual(both.group, .working, "a subagent alongside makes it Working")
    XCTAssertEqual(both.backgroundShells, "1 shell running: npm run dev")
  }

  // MARK: Time, place, answers

  /// The time column counts from the daemon's stamp of the state, on this Mac's clock; a waiting
  /// row from its oldest request.
  func testSinceIsWhenTheStateBegan() {
    let early = F.base
    let late = F.base.addingTimeInterval(30)
    XCTAssertEqual(
      F.row(
        F.session(
          blocked: [F.record(.blocked, changedAt: late), F.record(.blocked, changedAt: early)],
          changedAt: late)
      ).since, early)
    XCTAssertEqual(
      F.row(F.session(blocked: [F.record(.blocked)], blockedSince: late)).since, late,
      "no stamp: when this app first saw it")
    XCTAssertEqual(
      F.row(F.session(done: F.record(.done, changedAt: early), changedAt: late)).since, early)
    XCTAssertEqual(F.row(F.session(working: true, changedAt: late)).since, late)
    XCTAssertNil(F.row(F.session(working: true)).since, "0 is not known")

    var skewed = F.session(working: true, changedAt: early)
    skewed.clock = ProgramStatusClock(offset: -120)
    XCTAssertEqual(F.row(skewed).since, early.addingTimeInterval(-120))
  }

  func testPlaceLineNamesProjectWorkroomTerminalHostAndNoTab() {
    let session = F.session()
    XCTAssertEqual(
      AgentPlace.fallback(for: session, hasTab: true).line, "acme-app / vivid-wheat · Terminal 1")
    XCTAssertEqual(
      AgentPlace.fallback(for: session, hasTab: false, host: "boxd").line,
      "acme-app / vivid-wheat · Terminal 1 · boxd · no tab open")
    let root = F.session(workroom: TargetID.root(project: "/src/codaset").encoded)
    XCTAssertEqual(
      AgentPlace.fallback(for: root, hasTab: true).workroomPath, "codaset / codaset")
  }

  func testTheSidebarTitleNamesProjectAndWorkroomInPlaceOfAWeakTitle() {
    let codex = ProgramStatusAgent(program: "codex")
    XCTAssertEqual(F.row(F.session(agent: codex)).sidebarTitle, "acme-app / vivid-wheat")
    let root = F.session(
      agent: codex, workroom: TargetID.root(project: "/src/codaset").encoded)
    XCTAssertEqual(F.row(root).sidebarTitle, "codaset", "a root's workroom is its project")
    let titled = ProgramStatusAgent(program: "claude", title: "Fix the login test")
    XCTAssertEqual(F.row(F.session(agent: titled)).sidebarTitle, "Fix the login test")
  }

  func testAnswersComeFromTheHeldRequestOnlyWhenItCanBeAnsweredHere() {
    let permission = ProgramStatusHeld(id: "h", tool: "Bash", alwaysLabel: "Always allow")
    XCTAssertEqual(
      F.row(F.session(held: permission)).answers.map(\.label),
      ["Allow", "Always Allow", "Deny"])
    XCTAssertEqual(
      F.row(F.session(held: permission)).answers.map(\.decision), [.allow, .always, .deny])
    XCTAssertEqual(F.row(F.session(held: permission)).answers.first?.isPrimary, true)
    XCTAssertEqual(F.row(F.session(held: permission)).answers.first?.heldID, "h")
    XCTAssertEqual(
      F.row(F.session(held: ProgramStatusHeld(id: "h"))).answers.map(\.label), ["Allow", "Deny"])
    let question = ProgramStatusHeld(
      id: "q", kind: .question,
      options: [ProgramStatusHeldOption(label: "500"), ProgramStatusHeldOption(label: "1000")])
    XCTAssertEqual(
      F.row(F.session(held: question)).answers.map(\.decision), [.option(0), .option(1)])
    var terminalOnly = question
    terminalOnly.answerable = false
    XCTAssertEqual(F.row(F.session(held: terminalOnly)).answers, [])
    XCTAssertEqual(
      F.row(F.session(blocked: [F.record(.blocked)])).answers, [], "nothing held, nothing to send")
    XCTAssertEqual(F.row(F.session(error: F.record(.error))).answers, [])
  }

  /// The Always button carries what it covers beyond the request, so the row never offers a
  /// prefix rule as if it were this command alone; an exact rule carries nothing.
  func testAlwaysAnswerCarriesWhatItCovers() {
    let prefix = ProgramStatusHeld(
      id: "h", tool: "Bash", alwaysLabel: "Always allow", alwaysScope: "Bash(git commit:*)")
    let always = F.row(F.session(held: prefix)).answers.first { $0.decision == .always }
    XCTAssertEqual(always?.detail, "Bash(git commit:*)")
    let edits = ProgramStatusHeld(
      id: "e", tool: "Edit", alwaysLabel: "Allow all edits",
      alwaysScope: "every edit this session")
    XCTAssertEqual(
      F.row(F.session(held: edits)).answers.first { $0.decision == .always }?.detail,
      "every edit this session")
    let exact = ProgramStatusHeld(id: "x", tool: "Bash", alwaysLabel: "Always allow")
    XCTAssertEqual(
      F.row(F.session(held: exact)).answers.map(\.detail), [nil, nil, nil],
      "an exact rule, and Allow and Deny, carry nothing")
  }

  func testTooltipAndVoiceOverLabel() {
    let since = F.base
    let row = F.row(
      F.session(
        blocked: [
          F.record(.blocked, kind: .permission, message: "approve Edit: a.rb", changedAt: since)
        ],
        stale: true, agent: ProgramStatusAgent(program: "claude", title: "Session limit")),
      hasTab: false)
    XCTAssertEqual(
      row.tooltip,
      """
      Waiting for your permission
      Edit: a.rb
      \(ProgramStatusPresentation.staleLine)
      Terminal 1 in vivid-wheat · no tab open
      """)
    XCTAssertEqual(
      row.accessibilityLabel(now: since.addingTimeInterval(360)),
      "Claude Code, Session limit, waiting for your permission, Wants to Edit: a.rb, "
        + "for 6 minutes, disconnected, reconnecting, "
        + "acme-app / vivid-wheat · Terminal 1 · no tab open")
  }

  /// A request Workroom holds with no record of its own, as Codex's are, still says what it asks
  /// in the tooltip, after the headline.
  func testAHeldOnlyRequestsTooltipCarriesItsSummary() {
    let held = ProgramStatusHeld(id: "h", tool: "Bash", summary: "cargo test")
    let row = F.row(F.session(working: true, held: held), hasTab: false)
    XCTAssertEqual(
      row.tooltip,
      """
      Waiting for your permission
      Wants to Bash: cargo test
      Terminal 1 in vivid-wheat · no tab open
      """)
  }

  func testFilterMatchesEveryWordAnywhere() {
    let row = F.row(
      F.session(working: true, agent: ProgramStatusAgent(program: "codex", prompt: "bump the VAT")))
    XCTAssertTrue(row.matches("acme vat"))
    XCTAssertTrue(row.matches("CODEX"))
    XCTAssertTrue(row.matches("Terminal"))
    XCTAssertTrue(row.matches("  "))
    XCTAssertFalse(row.matches("acme billing"))
  }

  /// Value: protects=a kept Ended row's card shows the whole title, as a live row's does, while
  /// the row itself cuts it; fails_when=the record keeps only the row's cut title, so the card
  /// shows it cut too; seam=EndedAgent.init + AgentRow.init?(ended:)
  func testAKeptEndedRowsCardHasTheWholeTitle() throws {
    let title = String(
      repeating: "Make the session limit warning say which limit was hit ", count: 3
    )
    .trimmingCharacters(in: .whitespaces)
    let session = F.session(
      agent: ProgramStatusAgent(
        program: "claude", sessionId: "6F1C9C55-8F0A-4B8E-9E0B-3F3C3B0B8B11", title: title,
        ended: true))
    let place = AgentPlace(
      project: "acme-app", workroom: "vivid-wheat", terminal: "Terminal 1", host: nil,
      hasTab: false)
    let record = try XCTUnwrap(EndedAgent(session, place: place))
    let row = try XCTUnwrap(AgentRow(ended: record))
    XCTAssertEqual(row.fullTitle, title)
    XCTAssertEqual(row.title.text.count, ProgramStatusPresentation.messageLimit, "the row cuts it")
    XCTAssertTrue(row.title.text.hasSuffix("…"))
  }
}

final class AgentDurationTests: XCTestCase {
  func testShortAndSpoken() {
    let start = Date(timeIntervalSince1970: 0)
    func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
    XCTAssertEqual(AgentDuration.short(from: start, to: at(6.9)), "6s")
    XCTAssertEqual(AgentDuration.short(from: start, to: at(59)), "59s")
    XCTAssertEqual(AgentDuration.short(from: start, to: at(60)), "1m")
    XCTAssertEqual(AgentDuration.short(from: start, to: at(6 * 60 + 59)), "6m")
    XCTAssertEqual(AgentDuration.short(from: start, to: at(64 * 60)), "1h 4m")
    XCTAssertEqual(AgentDuration.short(from: start, to: at(-5)), "0s", "a clock that moved back")
    XCTAssertEqual(AgentDuration.spoken(from: start, to: at(1)), "1 second")
    XCTAssertEqual(AgentDuration.spoken(from: start, to: at(360)), "6 minutes")
    XCTAssertEqual(AgentDuration.spoken(from: start, to: at(3600)), "1 hour")
    XCTAssertEqual(AgentDuration.spoken(from: start, to: at(64 * 60)), "1 hour 4 minutes")
  }

  /// One timer however many surfaces show rows: it runs from the first `begin` to the last `end`,
  /// and each tick moves the one `now` every row reads.
  @MainActor
  func testOneTickerRunsWhileAnySurfaceShowsRows() async {
    var time = Date(timeIntervalSince1970: 0)
    let ticker = AgentsTicker(
      clock: { time }, sleep: { try await Task.sleep(for: .milliseconds(5)) })
    XCTAssertFalse(ticker.isTicking)
    ticker.begin()
    ticker.begin()
    XCTAssertTrue(ticker.isTicking)
    time = time.addingTimeInterval(1)
    for _ in 0..<200 where ticker.now != time { try? await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(ticker.now, time)
    ticker.end()
    XCTAssertTrue(ticker.isTicking, "another surface still shows rows")
    ticker.end()
    XCTAssertFalse(ticker.isTicking)
    ticker.end()
    XCTAssertEqual(ticker.viewers, 0)
  }
}
