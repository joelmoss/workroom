import DaemonConnection
import WorkroomDomain
import XCTest

@testable import Workroom

/// The Agents list (#761, #763): groups, order, filter, By project, the hover pause, Clear All and
/// counts; and the hook detail reaching it through the monitor and the directory.
@MainActor
final class AgentsListTests: XCTestCase {
  typealias F = AgentFixtures

  private func at(_ seconds: TimeInterval) -> Date { F.base.addingTimeInterval(seconds) }

  private func list() -> AgentsList {
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    return list
  }

  private func ids(_ list: AgentsList) -> [[UUID]] { list.sections.map { $0.rows.map(\.id) } }

  private func until(
    _ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  // MARK: Groups and order

  /// Groups in order, empty ones left out; Needs you longest waiting first, every other group most
  /// recent change first; only Ended collapsed; counts per status.
  func testGroupsInOrderSortedAndCounted() {
    let oldWait = F.session(blocked: [F.record(.blocked, changedAt: at(0))])
    let newWait = F.session(blocked: [F.record(.blocked, changedAt: at(60))])
    let oldWork = F.session(working: true, changedAt: at(0))
    let newWork = F.session(working: true, changedAt: at(60))
    let unknown = F.session(working: true)
    let failed = F.session(error: F.record(.error, changedAt: at(10)))
    let idle = F.session(changedAt: at(5))
    let ended = F.session(agent: ProgramStatusAgent(program: "claude", ended: true))
    let shell = F.session(reporting: false)
    let list = list()
    list.update([newWork, idle, ended, oldWait, unknown, failed, newWait, oldWork, shell])

    XCTAssertEqual(
      list.sections.map(\.title), ["Needs you", "Failed", "Working", "Idle", "Ended"])
    XCTAssertEqual(
      ids(list),
      [
        [oldWait.id, newWait.id], [failed.id], [newWork.id, oldWork.id, unknown.id], [idle.id],
        [ended.id],
      ])
    XCTAssertEqual(list.sections.map(\.isCollapsed), [false, false, false, false, true])
    XCTAssertEqual(
      list.counts, [.needsYou: 2, .failed: 1, .working: 3, .idle: 1, .ended: 1],
      "a plain shell is not an agent")

    list.toggleCollapsed(AgentsList.sectionID(.idle))
    list.setCollapsed(AgentsList.sectionID(.needsYou), true)
    XCTAssertEqual(list.sections.map(\.isCollapsed), [true, false, false, true, true])
  }

  /// The filter narrows the sections but never the counts.
  func testFilterMatchesTitleProjectWorkroomTerminalProgramMessageAndPrompt() {
    let login = F.session(
      working: true, agent: ProgramStatusAgent(program: "claude", title: "Fix the login test"))
    let codex = F.session(
      done: F.record(.done, message: "Opened PR #212"),
      agent: ProgramStatusAgent(program: "codex", prompt: "bump the VAT table"),
      workroom: TargetID.workroom(project: "/src/billing", name: "tax-rates").encoded,
      project: "/src/billing", label: "Codex")
    let list = list()
    list.update([login, codex])
    func shown(_ query: String) -> Set<UUID> {
      list.filter = query
      return Set(list.sections.flatMap(\.rows).map(\.id))
    }
    XCTAssertEqual(shown("login"), [login.id], "title")
    XCTAssertEqual(shown("billing"), [codex.id], "project")
    XCTAssertEqual(shown("tax-rates"), [codex.id], "workroom")
    XCTAssertEqual(shown("terminal 1"), [login.id], "terminal")
    XCTAssertEqual(shown("claude"), [login.id], "program")
    XCTAssertEqual(shown("PR #212"), [codex.id], "message")
    XCTAssertEqual(shown("vat"), [codex.id], "prompt")
    XCTAssertEqual(shown("nothing like it"), [])
    XCTAssertEqual(list.counts, [.working: 1, .finished: 1])
    XCTAssertEqual(shown(""), [login.id, codex.id])
  }

  /// By project: one section per project by name, rows in status order inside, a terminal in no
  /// project last.
  func testByProjectGroupsByProjectNameInStatusOrder() {
    func session(_ project: String?, working: Bool = false, blocked: Bool = false)
      -> AgentSession
    {
      F.session(
        blocked: blocked ? [F.record(.blocked)] : [], working: working,
        workroom: project.map { TargetID.workroom(project: "/src/\($0)", name: "w").encoded },
        project: project.map { "/src/\($0)" })
    }
    let zWork = session("zeta", working: true)
    let zWait = session("zeta", blocked: true)
    let acme = session("acme", working: true)
    var loose = session(nil, working: true)
    loose.isUnscopedNew = true
    let list = list()
    list.grouping = .byProject
    list.update([zWork, loose, acme, zWait])
    XCTAssertEqual(list.sections.map(\.title), ["acme", "zeta", AgentsList.noProject])
    XCTAssertEqual(ids(list), [[acme.id], [zWait.id, zWork.id], [loose.id]])
    XCTAssertEqual(list.sections.map(\.isCollapsed), [false, false, false])
    list.grouping = .byStatus
    XCTAssertEqual(list.sections.map(\.title), ["Needs you", "Working"])
  }

  /// A project's heading names no status, so under it a Working, Finished or Failed row with
  /// nothing more to say says its state in words; By status, its heading says it, and the row
  /// doesn't again.
  func testByProjectRowsSayTheirStateInWords() {
    let workroom = TargetID.workroom(project: "/src/acme", name: "w").encoded
    let working = F.session(working: true, workroom: workroom, project: "/src/acme")
    let finished = F.session(done: F.record(.done), workroom: workroom, project: "/src/acme")
    let failed = F.session(error: F.record(.error), workroom: workroom, project: "/src/acme")
    // Negative control: a row with something of its own to say keeps it.
    let opened = F.session(
      done: F.record(.done, message: "Opened PR #212"), workroom: workroom, project: "/src/acme")
    let list = list()
    list.grouping = .byProject
    list.update([working, finished, failed, opened])
    let lines = Dictionary(
      uniqueKeysWithValues: list.sections.flatMap(\.rows).map { ($0.id, $0.rightNow?.text) })
    XCTAssertEqual(lines[working.id], AgentRow.working)
    XCTAssertEqual(lines[finished.id], AgentRow.finishedItsTurn)
    XCTAssertEqual(lines[failed.id], AgentRow.reportedAnError)
    XCTAssertEqual(lines[opened.id], "Opened PR #212")

    list.grouping = .byStatus
    let byStatus = list.sections.flatMap(\.rows)
    XCTAssertTrue(
      byStatus.filter { $0.id != opened.id }.allSatisfy { $0.rightNow == nil },
      "under a status heading the row doesn't say it again")
  }

  /// By project lists Ended after the projects, as By status does (2026-11-28): an ended row
  /// leaves its project for Ended, which keeps its id (so its fold), starts folded, and filters.
  func testByProjectListsEndedAfterTheProjects() {
    let acme = F.session(
      working: true,
      workroom: TargetID.workroom(project: "/src/acme", name: "w").encoded, project: "/src/acme")
    let ended = F.session(
      agent: ProgramStatusAgent(program: "claude", title: "Port the parser", ended: true),
      workroom: TargetID.workroom(project: "/src/acme", name: "w").encoded, project: "/src/acme")
    let list = list()
    list.grouping = .byProject
    list.update([ended, acme])
    XCTAssertEqual(list.sections.map(\.title), ["acme", "Ended"])
    XCTAssertEqual(ids(list), [[acme.id], [ended.id]])
    XCTAssertEqual(list.sections.last?.id, AgentsList.sectionID(.ended))
    XCTAssertEqual(list.sections.last?.status, .ended)
    XCTAssertEqual(list.sections.map(\.isCollapsed), [false, true], "Ended starts folded")
    XCTAssertEqual(list.counts, [.working: 1, .ended: 1])

    list.filter = "parser"
    XCTAssertEqual(ids(list), [[ended.id]], "a match only in Ended")
    list.filter = ""
    list.grouping = .byStatus
    XCTAssertEqual(list.sections.map(\.title), ["Working", "Ended"])
  }

  /// With the pointer over the list, an update refreshes rows where they are: a row that changed
  /// status stays put, a new one joins the end, a gone one drops. Leaving applies the order.
  func testTheOrderHoldsWhileThePointerIsInsideAndCatchesUpOnExit() {
    let first = F.session(blocked: [F.record(.blocked, changedAt: at(0))])
    let second = F.session(blocked: [F.record(.blocked, changedAt: at(10))])
    let working = F.session(working: true, changedAt: at(0))
    let gone = F.session(working: true, changedAt: at(5))
    let list = list()
    list.update([first, second, working, gone])
    list.isPointerInside = true

    // `first` is answered and goes back to work; a new request arrives; `gone` ends.
    var answered = first
    answered.rollup.blocked = []
    answered.rollup.working = true
    answered.detail.changedAt = F.ms(at(100))
    let newcomer = F.session(blocked: [F.record(.blocked, changedAt: at(-50))])
    list.update([answered, second, working, newcomer])
    XCTAssertEqual(ids(list), [[first.id, second.id, newcomer.id], [working.id]])
    XCTAssertEqual(list.sections[0].rows[0].group, .working, "its content is fresh")
    XCTAssertEqual(list.sections[0].rows[0].rightNow?.text, AgentRow.working)

    list.isPointerInside = false
    XCTAssertEqual(ids(list), [[newcomer.id, second.id], [first.id, working.id]])
  }

  func testRowsSayTheirNewStatusWhileHeldUnderWorking() {
    let finished = F.session(working: true)
    let failed = F.session(working: true)
    let opened = F.session(working: true)
    let working = F.session(working: true)
    let list = list()
    list.update([finished, failed, opened, working])
    list.isPointerInside = true
    list.update([
      F.session(id: finished.id, done: F.record(.done)),
      F.session(id: failed.id, error: F.record(.error)),
      F.session(id: opened.id, done: F.record(.done, message: "Opened PR #212")),
      working,
    ])

    XCTAssertEqual(list.sections.map(\.status), [.working])
    let held = list.sections.flatMap(\.rows)
    XCTAssertEqual(held.first { $0.id == finished.id }?.rightNow?.text, AgentRow.finishedItsTurn)
    XCTAssertEqual(held.first { $0.id == failed.id }?.rightNow?.text, AgentRow.reportedAnError)
    XCTAssertEqual(held.first { $0.id == opened.id }?.rightNow?.text, "Opened PR #212")
    XCTAssertNil(held.first { $0.id == working.id }?.rightNow)

    list.isPointerInside = false
    XCTAssertEqual(list.sections.map(\.status), [.failed, .working, .finished])
    XCTAssertEqual(
      list.sections.flatMap(\.rows).compactMap(\.rightNow).map(\.text), ["Opened PR #212"])
  }

  // MARK: Clear All

  /// Clear All tells the daemon the finished rows shown were seen, `done` only, as focusing their
  /// terminal does; a waiting or failed row is left alone.
  func testClearAllMarksTheFinishedRowsSeen() async {
    let monitor = ProgramStatusMonitor()
    monitor.watchesHosts = true
    monitor.sleep = { _ in try await Task.sleep(for: .milliseconds(5)) }
    monitor.reconnected = { _ in try? await Task.sleep(for: .seconds(3600)) }
    let connection = FakeProgramStatusConnection()
    monitor.connect = { _ in connection }
    monitor.watch(.local)
    await until(
      {
        connection.push(.snapshotComplete(boot: "b", sessions: []))
        return monitor.hosts[.local] == .live
      }())
    let finished = UUID()
    let waiting = UUID()
    connection.push(
      .status(
        boot: "b", session: finished, revision: 4, reporting: true, records: [F.record(.done)]))
    connection.push(
      .status(
        boot: "b", session: waiting, revision: 2, reporting: true, records: [F.record(.blocked)]))
    await until(monitor.hasSession(finished) && monitor.hasSession(waiting))

    let list = AgentsList(directory: AgentsDirectory(), monitor: monitor)
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    list.update([
      F.session(id: finished, done: F.record(.done)),
      F.session(id: waiting, blocked: [F.record(.blocked)]),
    ])
    XCTAssertEqual(list.sections.map(\.offersClearAll), [false, true])
    list.clearFinished()
    await until(connection.requests == ["seen 4 [\"done\"]"])
  }

  // MARK: Through the monitor

  /// A hook report that changes nothing but the agent still reaches the directory's session, with
  /// the daemon's clock, so the row's tool and time follow it.
  func testHookDetailReachesTheDirectoryThroughTheMonitor() async {
    let monitor = ProgramStatusMonitor()
    monitor.watchesHosts = true
    monitor.sleep = { _ in try await Task.sleep(for: .milliseconds(5)) }
    monitor.reconnected = { _ in try? await Task.sleep(for: .seconds(3600)) }
    monitor.now = { Date(timeIntervalSince1970: 1_000) }
    let connection = FakeProgramStatusConnection()
    monitor.connect = { _ in connection }
    let directory = AgentsDirectory()
    directory.monitor = monitor
    directory.listSessions = { _ in [] }
    directory.setActive(true)
    monitor.watch(.local)
    await until(
      {
        connection.push(.snapshotComplete(boot: "b", sessions: []))
        return monitor.hosts[.local] == .live
      }())

    let id = UUID()
    let working = [F.record(.working)]
    func push(_ tool: String, revision: UInt64) {
      connection.push(
        .status(
          boot: "b", session: id, revision: revision, reporting: true, records: working,
          detail: ProgramStatusDetail(
            changedAt: 1_060_000, now: 1_120_000,
            agent: ProgramStatusAgent(
              program: "claude", tool: ProgramStatusAgentTool(name: "Bash", summary: tool)))))
    }
    push("npm test", revision: 1)
    await until(directory.session(id)?.detail.agent?.tool?.summary == "npm test")
    push("npm run lint", revision: 2)
    await until(directory.session(id)?.detail.agent?.tool?.summary == "npm run lint")

    // A started list follows the directory, and `refresh` picks up a tab opening.
    var hasTab = false
    let list = AgentsList(directory: directory, monitor: monitor)
    list.place = { AgentPlace.fallback(for: $0, hasTab: hasTab) }
    list.start()
    XCTAssertEqual(list.sections.first?.rows.first?.rightNow?.text, "Bash: npm run lint")
    push("swift build", revision: 3)
    await until(list.sections.first?.rows.first?.rightNow?.text == "Bash: swift build")
    XCTAssertEqual(list.sections.first?.rows.first?.place.hasTab, false)
    hasTab = true
    list.refresh()
    XCTAssertEqual(list.sections.first?.rows.first?.place.hasTab, true)
    list.stop()

    let session = try? XCTUnwrap(directory.session(id))
    XCTAssertNil(session?.detail.now, "the clock is kept apart, so a new `now` alone is no change")
    let row = session.map { F.row($0) }
    XCTAssertEqual(row?.rightNow?.text, "Bash: swift build")
    XCTAssertEqual(
      row?.since, Date(timeIntervalSince1970: 940),
      "a minute before the host's now, counted from when this Mac received it")

    // Its PostToolUse clears the tool while the turn works on: the directory keeps the last one.
    connection.push(
      .status(
        boot: "b", session: id, revision: 4, reporting: true, records: working,
        detail: ProgramStatusDetail(
          changedAt: 1_060_000, now: 1_120_000, agent: ProgramStatusAgent(program: "claude"))))
    await until(directory.session(id)?.detail.agent?.tool == nil)
    let between = directory.session(id).map { F.row($0) }
    XCTAssertEqual(
      between?.rightNow,
      AgentRow.RightNow(tone: .tool, text: "Bash: swift build", isLast: true))
  }
}
