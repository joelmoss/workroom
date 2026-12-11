import Combine
import DaemonConnection
import WorkroomDomain
import WorkroomWire
import XCTest

@testable import Workroom

/// What an Agents row's menu does beyond Go to Terminal (#761): Open in New Window, Show Workroom
/// and Clear Status; and the UI-test fixture's agents (`-WorkroomUITestAgents 1`) that the Agents
/// UI tests and visual QA draw, checked here without a launch.
@MainActor
final class AgentsRowActionsTests: XCTestCase {
  private let workroom = "ag"
  private var monitor: ProgramStatusMonitor!
  private var directory: AgentsDirectory!
  private var navigator: AgentsNavigator!

  private func project(_ path: String) -> Project {
    Project(
      path: path, vcs: "git",
      workrooms: [
        Workroom(name: workroom, path: "\(path)/\(workroom)", vcsName: workroom, warnings: [])
      ])
  }

  override func setUp() async throws {
    monitor = ProgramStatusMonitor()
    directory = AgentsDirectory()
    directory.monitor = monitor
    directory.paneRecency = { [] }
    directory.holders = { [] }
    navigator = AgentsNavigator()
    navigator.directory = directory
    navigator.monitor = monitor
  }

  private func session(_ id: UUID = UUID(), project: String = "/p", stale: Bool = false)
    -> AgentSession
  {
    monitor.seed(id, records: [ProgramStatusRecord(id: "", state: .working)], stale: stale)
    return AgentFixtures.session(
      id: id, working: true, stale: stale,
      workroom: TargetID.workroom(project: project, name: workroom).encoded, project: project)
  }

  // MARK: Show Workroom

  /// Value: protects=Show Workroom selects the session's workroom in the window that lists it,
  /// the current one first among those, and refuses one no window lists; fails_when=it selects in a
  /// window that doesn't list the workroom, or reports success for one nowhere;
  /// seam=AgentsNavigator.showWorkroom
  func testShowWorkroomSelectsItInAWindowThatListsIt() {
    let other = makeStore([project("/q")])
    let listing = makeStore([project("/p")])
    navigator.stores = { [other, listing] }
    navigator.currentStore = { other }
    let agent = session()
    XCTAssertTrue(navigator.showWorkroom(of: agent))
    XCTAssertEqual(listing.selectedTargetID, .workroom(project: "/p", name: workroom))
    XCTAssertNotEqual(other.selectedTargetID, .workroom(project: "/p", name: workroom))

    XCTAssertFalse(navigator.showWorkroom(of: session(project: "/nowhere")))
    var loose = session()
    loose.workroom = nil
    XCTAssertFalse(navigator.showWorkroom(of: loose), "a terminal in no workroom has none")
  }

  // MARK: Open in New Window

  /// Value: protects=Open in New Window opens a window for a session no tab shows, and is not
  /// offered for one a tab shows, one its host has dropped, or before any window can open;
  /// fails_when=a second tab is attached to a session another tab already shows, or a gone session
  /// gets a new shell; seam=AgentsNavigator.canOpenInNewWindow / open(inNewWindow:)
  func testOpenInNewWindowIsForASessionNoTabShows() {
    let store = makeStore([project("/p")])
    navigator.stores = { [store] }
    navigator.currentStore = { store }
    var seeds: [WindowSeed] = []
    navigator.newWindowOpener = { nil }
    let loose = session()
    XCTAssertFalse(navigator.canOpenInNewWindow(loose), "no window can open yet")

    navigator.newWindowOpener = { { seeds.append($0) } }
    navigator.windowsChanged = { Empty().eraseToAnyPublisher() }
    XCTAssertTrue(navigator.canOpenInNewWindow(loose))
    XCTAssertTrue(navigator.open(inNewWindow: loose))
    XCTAssertEqual(seeds.count, 1)
    XCTAssertEqual(seeds.first?.restore, false, "a new window, not a restored one")

    let target = store.target(for: .workroom(project: "/p", name: workroom))!
    store.terminals.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    let tab = store.terminals.addTab(for: target)
    let shown = store.terminals.sessionID(forTab: tab.id, inTarget: target.id)!
    directory.holders = { [store] }
    let tabbed = session(shown)
    XCTAssertFalse(navigator.canOpenInNewWindow(tabbed), "a tab shows it")
    XCTAssertFalse(navigator.open(inNewWindow: tabbed))

    let gone = AgentFixtures.session()
    XCTAssertFalse(navigator.canOpenInNewWindow(gone), "its host no longer holds it")
    XCTAssertEqual(seeds.count, 1)
  }

  // MARK: Clear Status

  /// Value: protects=Clear Status drops every record of the session, and is refused while its
  /// host's link is down, which would never hear it; fails_when=a stale session's records go here
  /// and come back on reconnect, or a live one keeps them; seam=AgentsNavigator.clearStatus
  func testClearStatusDropsTheRecordsUnlessTheLinkIsDown() {
    let live = session()
    navigator.clearStatus(of: live)
    XCTAssertEqual(monitor.rollup(for: live.id)?.working, false)

    let stale = session(stale: true)
    navigator.clearStatus(of: stale)
    XCTAssertEqual(monitor.rollup(for: stale.id)?.working, true, "kept while the link is down")
  }

  // MARK: The fixture

  private func until(
    _ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  /// Value: protects=the fixture the Agents UI tests run on lists one agent in each group, waiting
  /// longest first, with the answers, place and stale host each test names, and its answerer puts
  /// an answered agent back to work; fails_when=a fixture change leaves the UI tests' rows missing
  /// or in another group, or an answer leaves the request held;
  /// seam=UITestFixture.seedAgents / UITestFixture.AgentsAnswering
  func testTheFixtureListsOneAgentInEachState() async throws {
    typealias ID = UITestFixture.AgentID
    directory.setActive(true)
    UITestFixture.seedAgents(
      projectPath: "/src/fixture", workroom: workroom, monitor: monitor, directory: directory)
    await until(directory.session(ID.permission)?.label == "Login test")
    let list = AgentsList(directory: directory, monitor: monitor)
    list.place = { AgentPlace.fallback(for: $0, hasTab: false) }
    list.update(directory.sessions)

    XCTAssertEqual(
      list.sections.map(\.status),
      [.needsYou, .failed, .working, .finished, .idle, .ended])
    XCTAssertEqual(list.sections.first?.rows.map(\.id), [ID.question, ID.permission])
    XCTAssertEqual(list.sections[2].rows.map(\.id), [ID.working, ID.stale])
    let permission = try XCTUnwrap(list.rows.first { $0.id == ID.permission })
    XCTAssertEqual(permission.answers.map(\.label), ["Allow", "Always Allow", "Deny"])
    XCTAssertEqual(permission.rightNow?.text, "Wants to Bash: npm test -- --watch=false")
    XCTAssertEqual(permission.place.workroomPath, "fixture / \(workroom)")
    XCTAssertEqual(permission.place.terminal, "Login test")
    XCTAssertEqual(list.rows.first { $0.id == ID.question }?.answers.map(\.label), ["500", "1000"])
    XCTAssertEqual(list.rows.first { $0.id == ID.working }?.subagents.count, 2)
    XCTAssertEqual(list.rows.first { $0.id == ID.stale }?.isStale, true)
    XCTAssertEqual(list.rows.first { $0.id == ID.idle }?.program, .agent(.codex))
    let shells = try XCTUnwrap(list.rows.first { $0.id == ID.backgroundShells })
    XCTAssertEqual(shells.group, .idle)
    XCTAssertEqual(
      shells.backgroundShells, "2 shells running: npm run dev, Watch PR 847's checks")

    let session = try XCTUnwrap(directory.session(ID.permission))
    UITestFixture.AgentsAnswering(monitor: monitor)
      .answer(permission.answers[0], for: session)
    // A turn later, as the daemon's status event follows its answer.
    await until(directory.session(ID.permission)?.detail.held == nil)
    list.update(directory.sessions)
    let answered = try XCTUnwrap(list.rows.first { $0.id == ID.permission })
    XCTAssertEqual(answered.group, .working)
    XCTAssertEqual(answered.rightNow?.text, "Bash: npm test -- --watch=false")
  }
}
