import DaemonConnection
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// What an agent card says of one session (#923): everything its row cuts short, and what matters
/// for its status, already worded.
final class AgentCardTests: XCTestCase {
  typealias F = AgentFixtures

  private func card(
    _ session: AgentSession, hasTab: Bool = true, status: WorkroomStatus? = nil
  ) -> AgentCard {
    AgentCard(row: F.row(session, hasTab: hasTab), session: session, workroomStatus: status)
  }

  // MARK: Needs you

  /// Value: protects=a held request shows in full, its command uncut, with the answers the Agents
  /// tab offers and a two-line screen tail; fails_when=the command is cut to one line, or the
  /// answers differ from the tab's; seam=AgentCard.init
  func testANeedsYouCardLeadsWithTheHeldRequestInFull() {
    let command = "git commit -m 'Fix the flaky login test'\n  && git push origin main"
    let held = ProgramStatusHeld(
      id: "h", tool: "Bash", summary: "git commit -m 'Fix the flaky login test'",
      alwaysLabel: "Always allow", detail: ProgramStatusHeldDetail(text: command))
    let card = card(
      F.session(
        blocked: [F.record(.blocked, kind: .permission)],
        agent: ProgramStatusAgent(program: "claude"), held: held))

    XCTAssertEqual(card.group, .needsYou)
    XCTAssertEqual(card.status, "Waiting for your permission")
    guard case .needsYou(let request) = card.content else {
      return XCTFail("\(card.content)")
    }
    XCTAssertEqual(request.line, "Wants to Bash: git commit -m 'Fix the flaky login test'")
    XCTAssertEqual(request.command, command)
    XCTAssertEqual(request.answers.map(\.label), ["Allow", "Always Allow", "Deny"])
    XCTAssertFalse(request.answerInTerminal)
    XCTAssertEqual(card.screenTailLines, 2)
    XCTAssertEqual(
      request.onScreen, [command, "git commit -m 'Fix the flaky login test'"],
      "what the program's dialog shows of it, which the screen's lines stop above")
  }

  /// Value: protects=a request only the terminal can answer says so in place of buttons, as the
  /// Agents tab does, and a question is shown whole, never cut at a row's 120 characters;
  /// fails_when=the card offers answers Workroom can't send, or cuts the question;
  /// seam=AgentCard.init
  func testATerminalOnlyRequestSaysToAnswerItInTheTerminal() {
    let question = String(repeating: "Which of these should the migration keep? ", count: 4)
      .trimmingCharacters(in: .whitespaces)
    let held = ProgramStatusHeld(
      id: "q", summary: question, kind: .question,
      options: [ProgramStatusHeldOption(label: "A"), ProgramStatusHeldOption(label: "B")],
      answerable: false)
    guard case .needsYou(let request) = card(F.session(held: held)).content else {
      return XCTFail("not Needs you")
    }
    XCTAssertEqual(request.line, "Asks: \(question)")
    XCTAssertNil(request.command)
    XCTAssertEqual(request.answers, [])
    XCTAssertTrue(request.answerInTerminal)

    // A waiting record with no request held (an older daemon, or a sign-in): only the terminal.
    let blocked = F.session(
      blocked: [F.record(.blocked, kind: .permission, message: "approve Fetch: https://x.dev")])
    guard case .needsYou(let record) = card(blocked).content else {
      return XCTFail("not Needs you")
    }
    XCTAssertEqual(record.line, "Wants to Fetch: https://x.dev")
    XCTAssertTrue(record.answerInTerminal)
    XCTAssertEqual(record.onScreen, ["https://x.dev"], "its record's text")
  }

  // MARK: Working

  /// Value: protects=a Working card shows how far through its to-do list it is, its running
  /// subagents with their tools, and a four-line screen tail; fails_when=the progress counts the
  /// wrong item or a subagent is lost; seam=AgentCard.init
  func testAWorkingCardShowsToDoProgressAndSubagents() {
    let agent = ProgramStatusAgent(
      program: "claude",
      tool: ProgramStatusAgentTool(name: "Bash", summary: "npm test"),
      subagents: [
        ProgramStatusSubagent(
          id: "a1", type: "Explore", tool: ProgramStatusAgentTool(name: "Grep", summary: "login")),
        ProgramStatusSubagent(id: "a2", type: "general-purpose"),
      ],
      todos: [
        ProgramStatusTodo(subject: "Reproduce it", status: "completed"),
        ProgramStatusTodo(subject: "Find the race", status: "completed"),
        ProgramStatusTodo(subject: "Fix the wait", status: "in_progress"),
        ProgramStatusTodo(subject: "Run the suite", status: "pending"),
        ProgramStatusTodo(subject: "Open a PR", status: "pending"),
      ])
    let card = card(F.session(working: true, agent: agent))
    XCTAssertEqual(card.group, .working)
    XCTAssertEqual(card.status, "Working")
    XCTAssertEqual(card.title, "Fix the wait (3 of 5)")
    XCTAssertEqual(
      card.content,
      .working(
        progress: AgentCard.Progress(position: 3, count: 5),
        subagents: [
          AgentRow.Subagent(id: "a1", type: "Explore", tool: "Grep: login"),
          AgentRow.Subagent(id: "a2", type: "general-purpose", tool: nil),
        ], background: []))
    XCTAssertEqual(card.screenTailLines, 4)

    let plain = self.card(F.session(working: true, agent: ProgramStatusAgent(program: "codex")))
    XCTAssertEqual(
      plain.content, .working(progress: nil, subagents: [], background: []),
      "no list, no progress")

    let todos = ProgramStatusAgent(
      program: "claude",
      todos: [
        ProgramStatusTodo(subject: "Reproduce it", status: "completed"),
        ProgramStatusTodo(subject: "Find the race", status: "pending"),
      ])
    guard
      case .working(let progress, _, _) = self.card(F.session(working: true, agent: todos))
        .content
    else { return XCTFail("not Working") }
    XCTAssertEqual(progress, AgentCard.Progress(position: 1, count: 2), "none in progress: done")
  }

  /// Value: protects=a turn that stopped with background subagents running is Working, and its
  /// card names each one as its row does; fails_when=the card shows less than its row;
  /// seam=AgentCard.init
  func testAWorkingCardNamesItsBackgroundSubagents() {
    let review = ProgramStatusBackgroundWork(
      id: "b1", kind: "subagent", description: "Review the diff", since: F.ms(F.base),
      tracked: true)
    let card = card(F.session(done: F.record(.done), backgroundWork: [review]))
    XCTAssertEqual(
      card.content,
      .working(
        progress: nil, subagents: [],
        background: [
          AgentCard.Background(
            id: "b1", description: "Review the diff", since: F.base, isTracked: true)
        ]))
    XCTAssertEqual(card.shells, [], "a running subagent is not a shell")
  }

  // MARK: Finished

  private func pullRequest(state: PullRequestInfo.State = .open) -> PullRequestInfo {
    PullRequestInfo(
      number: 212, title: "Fix the flaky login test", state: state, isDraft: false,
      url: "https://github.com/acme/app/pull/212", reviewDecision: nil, reviewers: [])
  }

  private func check(_ state: CICheck.State) -> CICheck {
    CICheck(name: "test", state: state, workflow: "CI", link: nil)
  }

  /// Value: protects=a Finished card shows its final message, its diffstat and its pull request
  /// with the checks' state and the link Open PR goes to; fails_when=the message is cut to a
  /// row's line or the checks are lost; seam=AgentCard.init
  func testAFinishedCardShowsItsMessageDiffstatAndPullRequestWithChecks() {
    let session = F.session(
      done: F.record(.done, message: "Opened PR #212.\nThe login test waits for the URL now."))
    var status = WorkroomStatus(insertions: 48, deletions: 12, ci: .passing, pr: pullRequest())
    let card = card(session, status: status)
    XCTAssertEqual(card.status, "Turn finished")
    XCTAssertEqual(card.screenTailLines, 0)
    guard case .finished(let message, let changes) = card.content else {
      return XCTFail("\(card.content)")
    }
    XCTAssertEqual(message, "Opened PR #212.\nThe login test waits for the URL now.")
    XCTAssertEqual(changes.lines?.insertions, 48)
    XCTAssertEqual(changes.lines?.deletions, 12)
    XCTAssertEqual(changes.pullRequest?.number, 212)
    XCTAssertEqual(changes.pullRequest?.url, "https://github.com/acme/app/pull/212")
    XCTAssertEqual(changes.pullRequest?.checks, .passing, "the branch's checks before the PR's")

    // Once the PR's own checks are read, they say: one failing fails it.
    status.checks = [check(.passing), check(.failing)]
    status.checksCheckedAt = F.base
    guard case .finished(_, let read) = self.card(session, status: status).content else {
      return XCTFail("not Finished")
    }
    XCTAssertEqual(read.pullRequest?.checks, .failing)

    guard case .finished(let none, let empty) = self.card(F.session(done: F.record(.done))).content
    else { return XCTFail("not Finished") }
    XCTAssertNil(none, "Claude Code's turn carries no message")
    XCTAssertTrue(empty.isEmpty, "no workroom status, no changes")
  }

  // MARK: Idle

  /// Value: protects=an Idle card lists each background shell by its description and since when it
  /// runs, marks one the daemon no longer follows "may have ended", and shows the last prompt;
  /// fails_when=an untracked shell reads as running, or the shells are only counted;
  /// seam=AgentCard.init
  func testAnIdleCardListsItsShellsAndMarksOnesThatMayHaveEnded() {
    let started = F.base
    let server = ProgramStatusBackgroundWork(
      id: "s1", kind: "shell", description: "npm run dev", since: F.ms(started), tracked: true)
    let watch = ProgramStatusBackgroundWork(
      id: "s2", kind: "shell", description: "Watch PR 847's checks", since: 0, tracked: false)
    let unnamed = ProgramStatusBackgroundWork(
      id: "s3", kind: "shell", description: " ", since: 0, tracked: true)
    let card = card(
      F.session(
        agent: ProgramStatusAgent(program: "claude", prompt: "Start the dev server"),
        backgroundWork: [server, watch, unnamed]))
    XCTAssertEqual(card.group, .idle)
    XCTAssertEqual(card.content, .idle)
    XCTAssertEqual(
      card.shells,
      [
        AgentCard.Background(
          id: "s1", description: "npm run dev", since: started, isTracked: true),
        AgentCard.Background(
          id: "s2", description: "Watch PR 847's checks", since: nil, isTracked: false),
        AgentCard.Background(
          id: "s3", description: "Background shell", since: nil, isTracked: true),
      ])
    XCTAssertNil(card.shells[0].note)
    XCTAssertEqual(card.shells[1].note, "may have ended")
    XCTAssertEqual(card.prompt, "Start the dev server")
    XCTAssertEqual(card.screenTailLines, 0)
  }

  // MARK: Failed and Ended

  /// Value: protects=a Failed card shows the error in full, every line, and a four-line screen
  /// tail; fails_when=the error is cut to the row's one line; seam=AgentCard.init
  func testAFailedCardShowsTheErrorInFull() {
    let error = "API Error: 529 Overloaded.\nRetried 10 times over 4 minutes, then gave up."
    let card = card(F.session(error: F.record(.error, message: error)))
    XCTAssertEqual(card.status, "The program reported an error")
    XCTAssertEqual(card.content, .failed(error: error))
    XCTAssertEqual(card.screenTailLines, 4)
    XCTAssertEqual(
      self.card(F.session(error: F.record(.error))).content,
      .failed(error: "The program reported an error"), "an error with no message")
  }

  /// Value: protects=an Ended card says its conversation can be resumed from the Agents tab, for a
  /// live session and for one the app keeps after its terminal ended; fails_when=an ended card
  /// offers no way back, or one that can't be resumed claims it can; seam=AgentCard.init
  func testAnEndedCardSaysWhereToResumeIt() throws {
    let agent = ProgramStatusAgent(
      program: "claude", sessionId: "6F1C9C55-8F0A-4B8E-9E0B-3F3C3B0B8B11", prompt: "Fix it",
      ended: true)
    let card = card(F.session(agent: agent))
    XCTAssertEqual(card.status, "Conversation ended")
    XCTAssertEqual(
      card.content, .ended(message: nil, resume: "Resume it from the Agents tab"))
    XCTAssertEqual(card.screenTailLines, 0)

    var anonymous = agent
    anonymous.sessionId = ""
    XCTAssertEqual(
      self.card(F.session(agent: anonymous)).content, .ended(message: nil, resume: nil),
      "no conversation id, nothing to resume")

    let kept = EndedAgent(
      id: UUID(), host: "local", program: "claude",
      conversation: "6f1c9c55-8f0a-4b8e-9e0b-3f3c3b0b8b11", title: "Fix the login test",
      prompt: "Fix the login test", terminal: "Terminal 1", endedAt: F.base)
    let row = try XCTUnwrap(AgentRow(ended: kept))
    let keptCard = AgentCard(row: row, session: nil)
    XCTAssertEqual(keptCard.title, "Fix the login test")
    XCTAssertEqual(keptCard.prompt, "Fix the login test")
    XCTAssertEqual(
      keptCard.content, .ended(message: nil, resume: "Resume it from the Agents tab"))
    XCTAssertEqual(keptCard.placeLine, "Terminal 1 · no tab open")
  }

  /// Value: protects=an Ended card whose conversation runs again in another terminal says where it
  /// runs, as its row's Resume does, instead of offering a resume that would start it twice;
  /// fails_when=the card says "Resume it from the Agents tab" while it runs elsewhere;
  /// seam=AgentCard.init(runningAgain:)
  func testAnEndedCardRunningAgainSaysWhereItRuns() throws {
    let kept = EndedAgent(
      id: UUID(), host: "local", program: "claude",
      conversation: "6f1c9c55-8f0a-4b8e-9e0b-3f3c3b0b8b11", title: "Fix the login test",
      terminal: "Terminal 1", endedAt: F.base)
    let row = try XCTUnwrap(AgentRow(ended: kept))
    XCTAssertEqual(
      AgentCard(row: row, session: nil, runningAgain: .workroom(session: UUID())).content,
      .ended(message: nil, resume: "Running again in a Workroom terminal. Resume it there."))
    XCTAssertEqual(
      AgentCard(row: row, session: nil, runningAgain: .elsewhere).content,
      .ended(message: nil, resume: "Running in a terminal outside Workroom. Resume it there."))
  }

  // MARK: Every card

  /// Value: protects=every card says its program, since when it has been in its state (a date,
  /// never a counted duration), the full title a row cuts, and where it runs, with "no tab open";
  /// fails_when=a long title is cut at the row's 120 characters, or a tabless session reads as
  /// shown; seam=AgentCard.init
  func testEveryCardHasItsProgramTimeFullTitleAndPlace() {
    let title = String(
      repeating: "Make the session limit warning say which limit was hit ", count: 3
    )
    .trimmingCharacters(in: .whitespaces)
    let session = F.session(
      working: true, changedAt: F.base,
      agent: ProgramStatusAgent(program: "codex", title: title))
    let card = card(session, hasTab: false)
    XCTAssertEqual(card.program, .agent(.codex))
    XCTAssertEqual(card.since, F.base)
    XCTAssertEqual(card.title, title)
    XCTAssertGreaterThan(card.title.count, 120)
    XCTAssertEqual(card.placeLine, "acme-app / vivid-wheat · Terminal 1 · no tab open")
    XCTAssertEqual(self.card(session).placeLine, "acme-app / vivid-wheat · Terminal 1")
  }

  /// Value: protects=a card whose host's link is down says it may be out of date;
  /// fails_when=a stale card reads as live; seam=AgentCard.init
  func testAStaleCardSaysItMayBeOutOfDate() {
    let stale = card(F.session(working: true, stale: true))
    XCTAssertTrue(stale.isStale)
    XCTAssertEqual(stale.staleNote, "May be out of date")
    let live = card(F.session(working: true))
    XCTAssertFalse(live.isStale)
    XCTAssertNil(live.staleNote)
  }

  /// Value: protects=the last prompt and the final message show up to 6 lines, ending in "…" when
  /// longer; fails_when=a long prompt grows the card without limit, or a 6-line one gains "…";
  /// seam=AgentCard.init
  func testThePromptAndFinalMessageAreCappedAtSixLines() {
    let six = (1...6).map { "Line \($0)" }.joined(separator: "\n")
    let seven = six + "\nLine 7"
    let shown = card(
      F.session(
        done: F.record(.done, message: seven),
        agent: ProgramStatusAgent(program: "claude", prompt: six)))
    XCTAssertEqual(shown.prompt, six, "exactly 6 lines: shown whole")
    guard case .finished(let message, _) = shown.content else { return XCTFail("not Finished") }
    XCTAssertEqual(message, six + "…")

    let cut = card(F.session(agent: ProgramStatusAgent(program: "claude", prompt: seven + "\n")))
    XCTAssertEqual(cut.prompt, six + "…", "a trailing line break is not a line")
    XCTAssertNil(
      card(F.session(agent: ProgramStatusAgent(program: "claude", prompt: " \n"))).prompt)
  }
}
