import Combine
import DaemonConnection
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// The Agents tab's keys (#761): ↑↓ through the rows shown, ↩ to open, 1–3 to answer, typing to
/// filter; the answer keys; and what the rows draw besides the list itself: the window keeping the
/// tab's collapsed groups, the change chips' reading of a workroom's status, and the rebuild when
/// tabs change.
@MainActor
final class AgentsKeyboardTests: XCTestCase {
  typealias F = AgentFixtures
  typealias K = AgentsKeyboard

  private let permission = ProgramStatusHeld(
    id: "p", tool: "Bash", summary: "npm test", alwaysLabel: "always allow")
  private let question = ProgramStatusHeld(
    id: "q", summary: "Which?", kind: .question,
    options: ["A", "B", "C", "D"].map { ProgramStatusHeldOption(label: $0) })

  private func rows() -> (waiting: AgentRow, working: AgentRow, finished: AgentRow) {
    (
      F.row(F.session(held: permission)), F.row(F.session(working: true)),
      F.row(F.session(done: F.record(.done)))
    )
  }

  // MARK: Selection

  /// Value: protects=↑↓ walk the rows shown and stop at the ends, starting from the top or the
  /// bottom; fails_when=a key wraps, skips a row, or does nothing with no selection;
  /// seam=AgentsKeyboard.action
  func testArrowsWalkTheShownRowsAndStopAtTheEnds() {
    let (a, b, c) = rows()
    let shown = [a, b, c]
    func act(_ key: K.Key, _ selected: UUID?) -> K.Action {
      K.action(for: key, rows: shown, selected: selected, filter: "", inFilter: false)
    }
    XCTAssertEqual(act(.down, nil), .select(a.id), "↓ with nothing selected takes the first")
    XCTAssertEqual(act(.up, nil), .select(c.id), "↑ with nothing selected takes the last")
    XCTAssertEqual(act(.down, a.id), .select(b.id))
    XCTAssertEqual(act(.down, c.id), .select(c.id), "no wrap at the bottom")
    XCTAssertEqual(act(.up, a.id), .select(a.id), "no wrap at the top")
    XCTAssertEqual(act(.up, c.id), .select(b.id))
    XCTAssertEqual(
      act(.down, UUID()), .select(a.id), "a selection whose row is not shown counts as none")
    XCTAssertEqual(
      K.action(for: .down, rows: [], selected: nil, filter: "", inFilter: false), .pass)
  }

  /// Value: protects=Tab opens the selected row's reply field, only where it takes one;
  /// fails_when=Tab opens a reply on a row waiting on a request or an ended one, acts with
  /// nothing selected, or is taken in the filter; seam=AgentsKeyboard.action
  func testTabOpensTheSelectedRowsReplyWhereItTakesOne() {
    let (waiting, working, _) = rows()
    let ended = F.row(F.session(agent: ProgramStatusAgent(program: "claude", ended: true)))
    let shown = [waiting, working, ended]
    func act(_ selected: UUID?, inFilter: Bool = false) -> K.Action {
      K.action(for: .tab, rows: shown, selected: selected, filter: "", inFilter: inFilter)
    }
    XCTAssertEqual(act(working.id), .reply(working.id))
    XCTAssertEqual(act(waiting.id), .pass, "a held request is answered by its answers")
    XCTAssertEqual(act(ended.id), .pass, "an ended program takes no reply")
    XCTAssertEqual(act(nil), .pass)
    XCTAssertEqual(act(working.id, inFilter: true), .pass, "the filter's Tab is its own")
  }

  /// Value: protects=↩ opens the selected row's terminal and Escape drops the selection;
  /// fails_when=↩ opens another row, or acts with nothing selected; seam=AgentsKeyboard.action
  func testReturnOpensTheSelectedRowAndEscapeDeselects() {
    let (a, b, _) = rows()
    XCTAssertEqual(
      K.action(for: .return, rows: [a, b], selected: b.id, filter: "", inFilter: false),
      .open(b.id))
    XCTAssertEqual(
      K.action(for: .return, rows: [a, b], selected: nil, filter: "", inFilter: false), .pass)
    XCTAssertEqual(
      K.action(for: .escape, rows: [a, b], selected: b.id, filter: "", inFilter: false),
      .select(nil))
  }

  /// Value: protects=the selection holds through a re-sort and goes with its row;
  /// fails_when=a re-sort moves the selection to whatever is at its old index;
  /// seam=AgentsKeyboard.repaired
  func testTheSelectionIsByIDAndSurvivesAReSort() {
    let (a, b, c) = rows()
    XCTAssertEqual(K.repaired(b.id, in: [c, b, a]), b.id)
    XCTAssertNil(K.repaired(b.id, in: [c, a]))
    XCTAssertNil(K.repaired(nil, in: [a]))
  }

  /// Value: protects=a collapsed group's rows are not stepped through; fails_when=↓ selects a row
  /// the user can't see; seam=AgentsKeyboard.shownRows
  func testACollapsedGroupsRowsAreNotShown() {
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    let working = F.session(working: true)
    let idle = F.session()
    list.update([working, idle])
    XCTAssertEqual(K.shownRows(list.sections).map(\.id), [working.id, idle.id], "Idle starts open")
    list.toggleCollapsed(AgentsList.sectionID(.idle))
    XCTAssertEqual(K.shownRows(list.sections).map(\.id), [working.id], "a folded group is skipped")
  }

  /// Value: protects=By project, ↑↓ step through the projects' rows, then Ended's once it is
  /// open, as By status does; fails_when=an ended row is stepped to inside its project, or Ended's
  /// fold is ignored; seam=AgentsKeyboard.shownRows
  func testByProjectStepsIntoEndedLastOnceItIsOpen() {
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    list.grouping = .byProject
    let working = F.session(working: true)
    let ended = F.session(agent: ProgramStatusAgent(program: "claude", ended: true))
    list.update([ended, working])
    XCTAssertEqual(K.shownRows(list.sections).map(\.id), [working.id], "Ended starts collapsed")
    list.toggleCollapsed(AgentsList.sectionID(.ended))
    XCTAssertEqual(K.shownRows(list.sections).map(\.id), [working.id, ended.id])
  }

  // MARK: Answering

  /// Value: protects=1–3 answer the selected row with its first three answers, in button order, and
  /// a fourth option has no key; fails_when=a digit answers another row, the wrong answer, or one
  /// past the third; seam=AgentAnswerKeys
  func testTheFirstThreeAnswersHaveKeysOneToThree() {
    let waiting = F.row(F.session(held: permission))
    XCTAssertEqual(waiting.answers.map(\.label), ["Allow", "Always Allow", "Deny"])
    XCTAssertEqual((0..<4).map(AgentAnswerKeys.key(at:)), ["1", "2", "3", nil])
    XCTAssertEqual(AgentAnswerKeys.answer(forDigit: 1, in: waiting)?.decision, .allow)
    XCTAssertEqual(AgentAnswerKeys.answer(forDigit: 2, in: waiting)?.decision, .always)
    XCTAssertEqual(AgentAnswerKeys.answer(forDigit: 3, in: waiting)?.decision, .deny)
    XCTAssertNil(AgentAnswerKeys.answer(forDigit: 0, in: waiting))

    let asked = F.row(F.session(held: question))
    XCTAssertEqual(AgentAnswerKeys.answer(forDigit: 3, in: asked)?.decision, .option(2))
    XCTAssertNil(AgentAnswerKeys.answer(forDigit: 4, in: asked), "a fourth option has no key")
  }

  /// Value: protects=a digit on a waiting row answers it, one past its answers does nothing, and
  /// elsewhere a digit filters; fails_when=a digit answers a row that isn't selected, types into the
  /// filter over a waiting row, or is lost on a row with nothing to answer;
  /// seam=AgentsKeyboard.action
  func testDigitsAnswerTheSelectedRowElseFilter() {
    let (waiting, working, _) = rows()
    let twoAnswers = F.row(F.session(held: ProgramStatusHeld(id: "p2", tool: "Bash")))
    let shown = [waiting, working, twoAnswers]
    func act(_ digit: Int, _ selected: UUID?) -> K.Action {
      K.action(for: .digit(digit), rows: shown, selected: selected, filter: "", inFilter: false)
    }
    XCTAssertEqual(act(1, waiting.id), .answer(waiting.answers[0], row: waiting.id))
    XCTAssertEqual(act(3, waiting.id), .answer(waiting.answers[2], row: waiting.id))
    XCTAssertEqual(act(3, twoAnswers.id), .nothing, "Allow and Deny only: 3 answers nothing")
    XCTAssertEqual(act(2, working.id), .type("2"), "a working row has nothing to answer")
    XCTAssertEqual(act(1, nil), .type("1"))
  }

  // MARK: The filter

  /// Value: protects=typing on the list starts the filter, and in the filter ↓ goes back to the
  /// list, ↩ opens the first match and Escape clears then leaves; fails_when=typing is lost, the
  /// filter swallows ↓, or Escape leaves with text still in it; seam=AgentsKeyboard.action
  func testTypingFiltersAndTheFilterHandsBackToTheList() {
    let (a, b, _) = rows()
    XCTAssertEqual(
      K.action(for: .text("lo"), rows: [a, b], selected: a.id, filter: "", inFilter: false),
      .type("lo"))
    func inFilter(_ key: K.Key, _ selected: UUID? = nil, filter: String = "log") -> K.Action {
      K.action(for: key, rows: [a, b], selected: selected, filter: filter, inFilter: true)
    }
    XCTAssertEqual(inFilter(.down), .focusList(select: a.id))
    XCTAssertEqual(inFilter(.down, b.id), .focusList(select: b.id), "keeps a shown selection")
    XCTAssertEqual(inFilter(.return), .open(a.id), "↩ opens the first match")
    XCTAssertEqual(inFilter(.escape), .clearFilter)
    XCTAssertEqual(inFilter(.escape, filter: ""), .focusList(select: nil))
    XCTAssertEqual(inFilter(.text("x")), .pass, "the field types its own text")
    XCTAssertEqual(inFilter(.digit(1)), .pass)
    XCTAssertEqual(
      K.action(for: .return, rows: [], selected: nil, filter: "zzz", inFilter: true), .pass)
  }

  // MARK: What the rows draw

  /// Value: protects=the window's kept collapsed groups come back when the tab does;
  /// fails_when=restoring them leaves the sections drawn as they were; seam=AgentsList.restoreCollapsed
  func testRestoredCollapsedGroupsApplyToTheSections() {
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    list.update([F.session(working: true), F.session()])
    list.restoreCollapsed([AgentsList.sectionID(.working)])
    XCTAssertEqual(list.sections.map(\.isCollapsed), [true, false], "Working folded, Idle open")
  }

  /// Value: protects=a row's chips read its workroom's line counts and pull request, and show
  /// nothing for a clean tree or an unread one; fails_when=a clean workroom shows "+0 −0" or the PR
  /// is lost; seam=AgentChanges.init
  func testChangesComeFromTheWorkroomsStatus() {
    let pr = PullRequestInfo(
      number: 42, title: "Add session login", state: .open, isDraft: false, url: "",
      reviewDecision: nil, reviewers: [])
    let changes = AgentChanges(WorkroomStatus(insertions: 411, deletions: 222, pr: pr))
    XCTAssertEqual(changes.lines?.insertions, 411)
    XCTAssertEqual(changes.lines?.deletions, 222)
    XCTAssertEqual(changes.pullRequest?.number, 42)
    XCTAssertNil(AgentChanges(WorkroomStatus(insertions: 0, deletions: 0)).lines)
    XCTAssertTrue(AgentChanges(nil).isEmpty)
  }

  /// Value: protects=a local session's chips read the row of the workroom its tag names;
  /// fails_when=a workroom session reads no status, or a standalone terminal reads a workroom's;
  /// seam=AgentChanges.workroomRow
  func testALocalSessionsWorkroomRowIsTheOneItsTagNames() {
    XCTAssertEqual(
      AgentChanges.workroomRow(of: F.session()),
      .workroom(project: "/src/acme-app", name: "vivid-wheat"))
    XCTAssertEqual(
      AgentChanges.workroomRow(
        of: F.session(workroom: TargetID.root(project: "/src/acme-app").encoded)),
      .root(project: "/src/acme-app"))
    XCTAssertNil(
      AgentChanges.workroomRow(of: F.session(workroom: TargetID.standalone(UUID()).encoded)))
    XCTAssertNil(AgentChanges.workroomRow(of: F.session(workroom: nil)))
  }

  /// Value: protects="no tab open" follows the tabs: a pane change rebuilds the rows a turn later,
  /// once it has landed, and a stopped follower rebuilds nothing; fails_when=a tab opening leaves
  /// the row saying "no tab open", or the rebuild reads the panes before they change;
  /// seam=AgentsTabsFollower
  func testTabChangesRebuildTheRowsATurnLater() async {
    // The directory is empty, so a rebuild leaves no rows: what the list shows says whether one ran.
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    let panes = TerminalPanes()
    let host = FakeTabsHolder(terminals: panes)
    let follower = AgentsTabsFollower(list: list)
    follower.holders = { [host] }
    let windows = PassthroughSubject<Void, Never>()
    follower.windowsChanged = { windows.eraseToAnyPublisher() }
    list.update([F.session(working: true)])
    follower.start()
    panes.paneWillChange.send()
    panes.paneWillChange.send()
    XCTAssertEqual(list.rows.count, 1, "not until the change has landed")
    for _ in 0..<5 { await Task.yield() }
    XCTAssertTrue(list.rows.isEmpty, "rebuilt from the directory")
    follower.stop()
    list.update([F.session(working: true)])
    panes.paneWillChange.send()
    for _ in 0..<5 { await Task.yield() }
    XCTAssertEqual(list.rows.count, 1, "a stopped follower rebuilds nothing")
  }
}

/// A holder of tabs with nothing else: what `AgentsTabsFollower` follows.
@MainActor
private final class FakeTabsHolder: NotifyingHost {
  let terminals: TerminalPanes
  init(terminals: TerminalPanes) { self.terminals = terminals }
  var focusedTerminalSession: UUID? { nil }
  let systemNotifier: SystemNotifying = SilentNotifier()
  func terminalPlace(targetID: TerminalTarget.ID, tabID: TerminalTab.ID) -> String { "" }
  func enqueueToast(_ note: WorkroomNotification) {}
  func raiseNeedsYou(
    targetID: TerminalTarget.ID, tabID: TerminalTab.ID, episode: String,
    record: ProgramStatusRecord, detail: String?, stillWanted: @escaping () -> Bool
  ) {}
  func raiseFinished(
    targetID: TerminalTarget.ID, tabID: TerminalTab.ID, record: ProgramStatusRecord,
    detail: String?
  ) {}
  func mergeIntoNeedsYou(episode: String, body: String?) {}
  func withdrawNeedsYou(episode: String) {}
}
