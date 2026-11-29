import DaemonConnection
import Synchronization
import WorkroomDomain
import WorkroomVCS
import WorkroomWire
import XCTest

@testable import Workroom

/// Where a session's terminal opens (#760, `AgentsNavigator.plan`): the tab that last focused
/// it, else a new tab in the window showing its workroom, else in the current window.
final class AgentsNavigatorPlanTests: XCTestCase {
  private let workroom = TerminalTarget.ID.workroom(project: "/p", name: "fix-auth")
  private let other = TerminalTarget.ID.workroom(project: "/p", name: "other")

  private func window(
    _ index: Int, target: TerminalTarget.ID?, shows: Bool = false, holds: Bool = false,
    current: Bool = false
  ) -> AgentsNavigatorWindow {
    AgentsNavigatorWindow(
      window: index, target: target, showsWorkroom: shows, holdsWorkroom: holds,
      isCurrent: current)
  }

  func testTheTabThatLastFocusedItComesFirst() {
    let tab = UUID()
    let pane = AgentPane(holder: ObjectIdentifier(self), target: other, tab: tab)
    let plan = AgentsNavigator.plan(
      lastPane: pane,
      windows: [window(0, target: workroom, shows: true, current: true)],
      standaloneOnThisMac: false)
    XCTAssertEqual(plan, .pane(target: other, tab: tab))
  }

  func testWithNoTabTheWindowShowingItsWorkroomBeatsTheCurrentOne() {
    let windows = [
      window(0, target: workroom, current: true),
      window(1, target: workroom, shows: true),
    ]
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: windows, standaloneOnThisMac: false),
      .newTab(window: 1, target: workroom))
  }

  func testOfTwoWindowsShowingItsWorkroomTheCurrentOneWins() {
    let windows = [
      window(0, target: workroom, shows: true),
      window(1, target: workroom, shows: true, current: true),
    ]
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: windows, standaloneOnThisMac: false),
      .newTab(window: 1, target: workroom))
  }

  /// A window with the workroom's tabs open, though another workroom is selected, shows it more
  /// than one that has none.
  func testAWindowHoldingItsWorkroomsTabsComesBeforeTheCurrentWindow() {
    let windows = [
      window(0, target: workroom, current: true),
      window(1, target: workroom, holds: true),
    ]
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: windows, standaloneOnThisMac: false),
      .newTab(window: 1, target: workroom))
  }

  func testOtherwiseANewTabInTheCurrentWindow() {
    let windows = [window(0, target: workroom), window(1, target: workroom, current: true)]
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: windows, standaloneOnThisMac: false),
      .newTab(window: 1, target: workroom))
  }

  /// A session `workroom new` made from no pane on this Mac becomes a standalone terminal there;
  /// one whose workroom no window lists opens nowhere, as does any with no window open.
  func testASessionOfNoWorkroomIsAStandaloneTerminalElseNowhere() {
    let windows = [window(0, target: nil, current: true)]
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: windows, standaloneOnThisMac: true),
      .standalone(window: 0))
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: windows, standaloneOnThisMac: false),
      .nowhere)
    XCTAssertEqual(
      AgentsNavigator.plan(lastPane: nil, windows: [], standaloneOnThisMac: true), .nowhere)
  }
}

/// Watching every connected host while Settings ▸ Labs ▸ Agents is on (#760), and only the hosts
/// panes ask for while it is off.
@MainActor
final class AgentsHostWatchingTests: XCTestCase {
  private let session = UUID()
  private let remote = HostID.remote(UUID())
  private let connects = ConnectLog()

  private func blocked() -> ProgramStatusRecord {
    ProgramStatusRecord(
      id: "", state: .blocked, kind: .permission, app: "claude-code", message: "Apply?",
      episode: 1, notify: true)
  }

  /// A monitor whose hosts connect to `connections`, each once: a second connect fails, so a
  /// dropped link stays down.
  private func makeMonitor(
    _ connections: [HostID: FakeProgramStatusConnection], hosts: AsyncStream<HostID>
  ) -> ProgramStatusMonitor {
    let monitor = ProgramStatusMonitor()
    monitor.watchesHosts = true
    monitor.sleep = { _ in try await Task.sleep(for: .milliseconds(5)) }
    monitor.reconnected = { _ in try? await Task.sleep(for: .seconds(3600)) }
    let connects = self.connects
    monitor.connect = { host in
      let first = connects.first(host)
      guard first, let connection = connections[host] else { throw VCSError.io("down") }
      return connection
    }
    monitor.connectedHosts = { hosts }
    return monitor
  }

  private func until(
    _ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  private func live(
    _ connection: FakeProgramStatusConnection, _ host: HostID, in monitor: ProgramStatusMonitor
  ) async {
    await until(
      {
        connection.push(.snapshotComplete(boot: "b", sessions: []))
        return monitor.hosts[host] == .live
      }())
  }

  /// Off: a host the app is connected to, with no pane on it, is never watched.
  func testWithTheSwitchOffOnlyHostsAPaneAskedForAreWatched() async {
    let (hosts, feed) = AsyncStream<HostID>.makeStream()
    let monitor = makeMonitor([remote: FakeProgramStatusConnection()], hosts: hosts)
    feed.yield(remote)
    monitor.watchEveryConnectedHost(false)
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(monitor.hosts.isEmpty)
    XCTAssertTrue(connects.hosts.isEmpty)
  }

  /// On: this Mac's daemon at once, and a remote host as the app connects to it, pane or not; a
  /// remote host whose link drops keeps its last records, marked out of date.
  func testWithTheSwitchOnEveryConnectedHostIsWatchedAndADroppedLinkGoesStale() async {
    let (hosts, feed) = AsyncStream<HostID>.makeStream()
    let local = FakeProgramStatusConnection()
    let far = FakeProgramStatusConnection()
    let monitor = makeMonitor([.local: local, remote: far], hosts: hosts)
    monitor.watchEveryConnectedHost(true)
    await live(local, .local, in: monitor)
    XCTAssertNil(monitor.hosts[remote], "not connected yet: not asked")

    feed.yield(remote)
    await live(far, remote, in: monitor)
    far.push(
      .status(boot: "b", session: session, revision: 1, reporting: true, records: [blocked()]))
    await until(monitor.rollup(for: session)?.blocked.count == 1)

    far.push(.lost)
    await until(monitor.hosts[remote] == .stale)
    XCTAssertEqual(monitor.rollup(for: session)?.stale, true)
    XCTAssertEqual(monitor.rollup(for: session)?.blocked.count, 1, "its last records stay")
  }

  /// Off after on: the hosts only the switch watched go, with their records; a host a pane asked
  /// for keeps its subscription and records, as it had before the switch.
  func testTurningItOffForgetsOnlyTheHostsNoPaneAskedFor() async {
    let (hosts, feed) = AsyncStream<HostID>.makeStream()
    let local = FakeProgramStatusConnection()
    let far = FakeProgramStatusConnection()
    let monitor = makeMonitor([.local: local, remote: far], hosts: hosts)
    monitor.watch(.local)
    monitor.watchEveryConnectedHost(true)
    feed.yield(remote)
    await live(local, .local, in: monitor)
    await live(far, remote, in: monitor)
    let mine = UUID()
    local.push(
      .status(boot: "b", session: mine, revision: 1, reporting: true, records: [blocked()]))
    far.push(
      .status(boot: "b", session: session, revision: 1, reporting: true, records: [blocked()]))
    await until(monitor.rollup(for: mine) != nil && monitor.rollup(for: session) != nil)

    monitor.watchEveryConnectedHost(false)
    XCTAssertNil(monitor.hosts[remote])
    XCTAssertNil(monitor.rollup(for: session))
    XCTAssertEqual(monitor.hosts[.local], .live)
    XCTAssertEqual(monitor.rollup(for: mine)?.blocked.count, 1)
    // A later connect is not followed any more.
    feed.yield(remote)
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(monitor.hosts[remote])
  }
}

/// ⇧⌘M and the directory with the switch on and off (#760).
@MainActor
final class AgentsWaitingSessionsTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "ag"), title: "ag", path: "/tmp", isMissing: false)
  private var monitor: ProgramStatusMonitor!
  private var alerts: ProgramStatusAlerts!
  private var store: AppStore!
  private var labOn = false
  private var opened: [UUID] = []
  private var clock = Date(timeIntervalSince1970: 1000)

  override func setUp() async throws {
    monitor = ProgramStatusMonitor()
    monitor.now = { [unowned self] in clock }
    store = AppStore()
    store.services.notifier = SilentNotifier()
    store.terminals.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    store.terminals.programStatus = monitor
    alerts = ProgramStatusAlerts()
    alerts.monitor = monitor
    alerts.notifyingHosts = { [unowned self] in [store] }
    alerts.isEnabled = { true }
    alerts.isFinishEnabled = { true }
    alerts.now = { [unowned self] in clock }
    alerts.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
    alerts.reachesSessionsWithNoTab = { [unowned self] in labOn }
    alerts.openSession = { [unowned self] in
      opened.append($0)
      return true
    }
  }

  private func blocked() -> ProgramStatusRecord {
    ProgramStatusRecord(
      id: "", state: .blocked, kind: .permission, message: "Apply?", episode: 1, notify: true)
  }

  /// Off, as before: a waiting session no tab shows is skipped, and ⇧⌘M has nowhere to go.
  func testWithTheSwitchOffShiftCommandMSkipsASessionWithNoTab() {
    alerts.start()
    let orphan = UUID()
    monitor.seed(orphan, records: [blocked()])
    XCTAssertTrue(alerts.waitingSessions.isEmpty)
    XCTAssertFalse(alerts.goToNextWaiting(from: nil))
    XCTAssertTrue(opened.isEmpty)
  }

  /// On: it is reached, longest waiting first, beside one a tab shows, and opened through the
  /// shared path; the badge's list still counts only what a tab shows.
  func testWithTheSwitchOnShiftCommandMReachesASessionWithNoTabLongestWaitingFirst() {
    labOn = true
    alerts.start()
    let orphan = UUID()
    monitor.seed(orphan, records: [blocked()])
    clock += 10
    let tabbed = store.terminals.sessionID(
      forTab: store.terminals.addTab(for: target).id, inTarget: target.id)!
    monitor.seed(tabbed, records: [blocked()])
    XCTAssertEqual(alerts.waitingSessions, [orphan, tabbed])
    XCTAssertEqual(alerts.waiting.map(\.session), [tabbed], "the badge counts tabs only")

    XCTAssertTrue(alerts.goToNextWaiting(from: nil))
    XCTAssertEqual(opened, [orphan])
  }

  /// Turning it off takes the session with no tab back out at the next recompute.
  func testTurningItOffDropsSessionsWithNoTab() {
    labOn = true
    alerts.start()
    let orphan = UUID()
    monitor.seed(orphan, records: [blocked()])
    XCTAssertEqual(alerts.waitingSessions, [orphan])
    labOn = false
    alerts.recomputeWaiting()
    XCTAssertTrue(alerts.waitingSessions.isEmpty)
  }

  // MARK: The directory

  private func descriptor(_ id: UUID, title: String?) -> SessionDescriptor {
    var metadata = [
      SessionEnvironmentEntry(key: SessionMetadataKey.project, value: "/p"),
      SessionEnvironmentEntry(key: SessionMetadataKey.workroom, value: target.sessionWorkroomKey),
    ]
    if let title {
      metadata.append(SessionEnvironmentEntry(key: SessionMetadataKey.title, value: title))
    }
    return SessionDescriptor(
      identifier: SessionIdentifier(id), shellProcessID: 1, ttyDevice: 0,
      workingDirectory: "/tmp/ag", isAttached: false, metadata: metadata)
  }

  private func until(
    _ condition: @autoclosure () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  /// A session no tab shows is listed with its rollup and its identity from its host's list, and
  /// no pane; one a tab shows names the tab that last focused it.
  func testTheDirectoryListsEverySessionWithItsIdentityAndLastPane() async {
    let directory = AgentsDirectory()
    directory.monitor = monitor
    directory.holders = { [unowned self] in [store] }
    directory.paneRecency = { [] }
    let orphan = UUID()
    let tab = store.terminals.addTab(for: target)
    let tabbed = store.terminals.sessionID(forTab: tab.id, inTarget: target.id)!
    directory.listSessions = { [unowned self] _ in
      [descriptor(orphan, title: "reviewer"), descriptor(tabbed, title: nil)]
    }
    monitor.seed(orphan, records: [blocked()])
    XCTAssertTrue(directory.sessions.isEmpty, "off: nothing kept")

    directory.setActive(true)
    monitor.seed(tabbed, records: [ProgramStatusRecord(id: "", state: .working)])
    await until(directory.session(orphan)?.label == "reviewer")
    let entry = directory.session(orphan)
    XCTAssertEqual(entry?.workroom, target.sessionWorkroomKey)
    XCTAssertEqual(entry?.project, "/p")
    XCTAssertEqual(entry?.name, "reviewer")
    XCTAssertEqual(entry?.rollup.blocked.count, 1)
    XCTAssertEqual(directory.sessions.first?.id, orphan, "waiting first")
    XCTAssertNil(directory.lastFocusedPane(of: orphan))
    XCTAssertEqual(directory.lastFocusedPane(of: tabbed)?.tab, tab.id)

    directory.setActive(false)
    XCTAssertTrue(directory.sessions.isEmpty)
  }

  /// A host list that couldn't be read (its connection dropped) doesn't count its sessions as
  /// unlisted: the next update reads it again, and the session gets its identity.
  func testAFailedListReadIsTriedAgainAtTheNextUpdate() async {
    let directory = AgentsDirectory()
    directory.monitor = monitor
    directory.holders = { [] }
    directory.paneRecency = { [] }
    let orphan = UUID()
    let reads = Mutex(0)
    directory.listSessions = { [unowned self] _ in
      let read = reads.withLock { reads in
        reads += 1
        return reads
      }
      return read == 1 ? nil : [descriptor(orphan, title: "reviewer")]
    }
    directory.setActive(true)
    monitor.seed(orphan, records: [blocked()])
    await until(reads.withLock { $0 } == 1)
    try? await Task.sleep(for: .milliseconds(30))
    XCTAssertNil(directory.session(orphan)?.label, "the failed read named nothing")

    monitor.seed(orphan, records: [ProgramStatusRecord(id: "", state: .working)])
    await until(directory.session(orphan)?.label == "reviewer")
    directory.setActive(false)
  }

  /// The window lookup a new tab uses: a local session's tag is its target's encoded id.
  func testALocalSessionsTagResolvesToItsTargetInAWindow() {
    XCTAssertNil(store.agentsTarget(forSessionWorkroom: "nonsense", on: .local))
    XCTAssertNil(
      store.agentsTarget(forSessionWorkroom: target.sessionWorkroomKey, on: .remote(UUID())),
      "a remote session never resolves to a local target")
  }
}

/// Which hosts a test monitor connected, in order.
private final class ConnectLog: Sendable {
  private let done = Mutex<[HostID]>([])

  var hosts: [HostID] { done.withLock { $0 } }

  /// Records `host`; true the first time.
  func first(_ host: HostID) -> Bool {
    done.withLock { done in
      defer { done.append(host) }
      return !done.contains(host)
    }
  }
}
