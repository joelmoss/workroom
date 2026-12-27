import DaemonConnection
import Defaults
import TerminalModel
import WorkroomDomain
import WorkroomVCS
import WorkroomWire
import XCTest

@testable import Workroom

/// One window's terminal tabs, held as plain values for a pane collaborator (`PaneLiveState`,
/// `ProgramStatusBinding`, `RemotePaneLinks`) to drive with no `TerminalPanes`: the states by
/// tab, and the events the collaborator raised.
@MainActor
private final class FakePaneTabs {
  private(set) var held: [TerminalTab.ID: (target: TerminalTarget.ID, state: TerminalState)] = [:]
  private(set) var events: [TerminalPanes.Event] = []
  var surfaces: [TerminalTab.ID: GhosttySurfaceView] = [:]

  func add(
    to target: TerminalTarget.ID, launch: TerminalLaunch = .shell, sessionID: UUID? = nil
  ) -> TerminalTab.ID {
    let id = UUID()
    held[id] = (
      target,
      TerminalState(
        defaultTitle: "Terminal", launch: launch, launchDirectory: "/start", sessionID: sessionID)
    )
    return id
  }

  /// The tab leaves the window: closed, reaped or handed to another.
  func remove(_ id: TerminalTab.ID) { held[id] = nil }

  func state(_ id: TerminalTab.ID) -> TerminalState? { held[id]?.state }

  var access: TerminalTabAccess {
    TerminalTabAccess(
      state: { [weak self] tabID, targetID in
        self?.held[tabID].flatMap { $0.target == targetID ? $0.state : nil }
      },
      mutate: { [weak self] tabID, targetID, body in
        guard var entry = self?.held[tabID], entry.target == targetID else { return }
        body(&entry.state)
        self?.held[tabID] = entry
      },
      terminals: { [weak self] in
        (self?.held ?? [:]).map { (target: $0.value.target, tab: $0.key, state: $0.value.state) }
      },
      surface: { [weak self] in self?.surfaces[$0] },
      raise: { [weak self] event in self?.events.append(event) })
  }
}

/// Holds whoever waits until it is opened.
private actor OpenGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    for waiter in waiters { waiter.resume() }
    waiters = []
  }
}

/// Keep the collaborator alive until the superseded task has had a chance to publish. Otherwise
/// releasing its weak owner would drop the result even if cancellation broke.
@MainActor
private func waitForLateAnswer(_ task: Task<Void, Never>, keeping owner: AnyObject) async {
  await task.value
  withExtendedLifetime(owner) {}
}

@MainActor
final class PaneLiveStateTests: XCTestCase {
  private let target = TerminalTarget.ID.quickTerminal

  private func makeLiveState(_ tabs: FakePaneTabs) -> PaneLiveState {
    let service = isolatedPaneSessionService()
    let live = PaneLiveState(
      access: tabs.access, codingAgentManager: TerminalCodingAgentManager(),
      sessionService: { service })
    live.readsPaneBranches = true
    live.recordUnrecognizedTool = { _ in }
    return live
  }

  func testFallbackReadsItsOwnPTYWhileAnOlderAttachedDaemonLeavesTheHomeUnknown() async {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.programReadDelay = .zero
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    let view = GhosttySurfaceView(workingDirectory: "/", spawnsSurface: false)
    tabs.surfaces[tab] = view
    view.recordLaunch(startedPersistent: false)
    var relayFellBack = false
    live.localForeground = { _, requiringFallback in
      if requiringFallback && !relayFellBack { return nil }
      return ("codex", "/local")
    }
    var reads = 0
    live.localSessions = {
      reads += 1
      var metadata = [SessionEnvironmentEntry(key: "command", value: "codex")]
      if view.usesLocalPTY { metadata.append(.init(key: "codex_profile", value: "/orphan")) }
      return [
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/", isAttached: true, metadata: metadata)
      ]
    }
    live.reattaching(tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.sessionID, session)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/local")
    XCTAssertEqual(reads, 0)

    view.recordLaunch(startedPersistent: true)
    live.reattaching(tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(tabs.state(tab)?.activeCodingAgentBackend, .codex)
    XCTAssertNil(tabs.state(tab)?.codexHome)

    // A directory title alone cannot displace an attached daemon that predates profiles.
    live.readsPaneBranches = false
    live.cwdChanged("/start", tab: tab, target: target)
    live.titleChanged("/start", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertFalse(view.usesLocalPTY)
    XCTAssertEqual(tabs.state(tab)?.activeCodingAgentBackend, .codex)
    XCTAssertNil(tabs.state(tab)?.codexHome)
    XCTAssertEqual(reads, 2)

    relayFellBack = true
    live.refreshForegroundProgram(forTab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/local")
    XCTAssertTrue(view.usesLocalPTY)
  }

  func testOnlyAPendingRestoreCanRecogniseAnUntitledAgentAtTheFirstDirectory() async {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.programReadDelay = .zero
    live.readsPaneBranches = false
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    live.localSessions = {
      [
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/start", isAttached: true,
          metadata: [
            .init(key: "command", value: "codex"), .init(key: "codex_profile", value: "/work"),
          ])
      ]
    }
    live.cwdChanged("/start", tab: tab, target: target)
    live.titleChanged("/start", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertNil(tabs.state(tab)?.activeCodingAgentBackend)
    XCTAssertNil(tabs.state(tab)?.codexHome)

    // No suspension between these events: the first title cancels the pending restore.
    live.reattaching(tab: tab, target: target)
    live.titleChanged("/start", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.liveTitle, "codex")
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/work")

    live.reattaching(tab: tab, target: target)
    live.commandFinished(tab: tab, target: target, exitCode: 0)
    live.titleChanged("/start", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertNil(tabs.state(tab)?.liveTitle)
    XCTAssertNil(tabs.state(tab)?.codexHome)
  }

  func testForegroundMissDropsTheOldProfileAndRetriesOnlyOnceWithoutAnotherTitle() async {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.programReadDelay = .zero
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    var reads = 0
    live.localSessions = {
      reads += 1
      guard reads == 1 || reads == 3 else { return [] }
      if reads == 3 { XCTAssertNil(tabs.state(tab)?.codexHome) }
      let home = reads == 1 ? "/old" : "/new"
      return [
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/", isAttached: true,
          metadata: [
            .init(key: "command", value: "codex"), .init(key: "codex_profile", value: home),
          ])
      ]
    }
    live.titleChanged("codex", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/old")
    live.refreshForegroundProgram(forTab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(reads, 3)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/new")
    live.refreshForegroundProgram(forTab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(reads, 5)
    XCTAssertNil(tabs.state(tab)?.codexHome)
  }

  func testRestoredCodexGivesWayToTheAttachedShellAtItsFirstPrompt() async {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.programReadDelay = .zero
    live.readsPaneBranches = false
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    let view = GhosttySurfaceView(workingDirectory: "/start", spawnsSurface: false)
    tabs.surfaces[tab] = view
    view.recordLaunch(startedPersistent: true)
    live.localForeground = { _, _ in nil }
    var attached = false
    live.localSessions = {
      var metadata = [SessionEnvironmentEntry(key: "command", value: TerminalState.shellName)]
      if !attached {
        metadata = [
          .init(key: "command", value: "codex"), .init(key: "codex_profile", value: "/old"),
        ]
      }
      return [
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/start", isAttached: attached, metadata: metadata)
      ]
    }
    live.reattaching(tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/old")

    attached = true
    live.cwdChanged("/start", tab: tab, target: target)
    live.titleChanged("/start", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertFalse(view.usesLocalPTY)
    XCTAssertEqual(tabs.state(tab)?.foregroundProgram, TerminalState.shellName)
    XCTAssertNil(tabs.state(tab)?.liveTitle)
    XCTAssertNil(tabs.state(tab)?.activeCodingAgentBackend)
    XCTAssertNil(tabs.state(tab)?.codexHome)
  }

  func testRestoredCodexKeepsTheLoginItStartedWithUntilANewCommand() async throws {
    let saved = Defaults[.codexSessionLogins]
    defer { Defaults[.codexSessionLogins] = saved }
    let session = UUID()
    let unseen = UUID()
    let started = try login("a")
    Defaults[.codexSessionLogins][session] = started
    Defaults[.codexSessionLogins][unseen] = nil

    for (id, expected) in [(session, started), (unseen, nil)] {
      let tabs = FakePaneTabs()
      let live = makeLiveState(tabs)
      live.programReadDelay = .zero
      live.readsPaneBranches = false
      live.localForeground = { _, _ in nil }
      let tab = tabs.add(to: target, sessionID: id)
      let now = try login("b")
      var asked = 0
      live.codexLogin = { _ in
        asked += 1
        return now
      }
      var command = "codex"
      live.localSessions = {
        [
          SessionDescriptor(
            identifier: SessionIdentifier(id), shellProcessID: 1, ttyDevice: 0,
            workingDirectory: "/start", isAttached: true,
            metadata: [
              .init(key: "command", value: command), .init(key: "codex_profile", value: "/work"),
            ])
        ]
      }
      live.reattaching(tab: tab, target: target)
      await live.programRead(forTab: tab)
      // A running Codex repaints its own title, which looks like a new command.
      live.titleChanged("codex: thinking", tab: tab, target: target)
      await live.programRead(forTab: tab)
      XCTAssertEqual(tabs.state(tab)?.codexHome, "/work")
      XCTAssertEqual(tabs.state(tab)?.codexLogin, expected)
      XCTAssertEqual(asked, 0, "the folder's login now says nothing about an older command")

      // The next command belongs to the current login, and only once.
      live.commandFinished(tab: tab, target: target, exitCode: 0)
      XCTAssertNil(tabs.state(tab)?.codexLogin)
      live.titleChanged("codex", tab: tab, target: target)
      await live.programRead(forTab: tab)
      try await waitFor { tabs.state(tab)?.codexLogin == now }
      XCTAssertEqual(Defaults[.codexSessionLogins][id], now)
      XCTAssertEqual(asked, 1)

      // A pane joined at its prompt has no older command.
      live.commandFinished(tab: tab, target: target, exitCode: 0)
      command = TerminalState.shellName
      live.reattaching(tab: tab, target: target)
      await live.programRead(forTab: tab)
      command = "codex"
      live.titleChanged("codex", tab: tab, target: target)
      await live.programRead(forTab: tab)
      try await waitFor { tabs.state(tab)?.codexLogin == now }
      XCTAssertEqual(asked, 2)
    }
  }

  private func login(_ user: String) throws -> CodexLogin {
    let json = #"{"tokens":{"account_id":"\#(user)","login_owner_id":"\#(user)"}}"#
    return try XCTUnwrap(CodexLogin(Data(json.utf8)))
  }

  func testRestoredCodexGivesWayToTheRelayShellAtItsFirstPrompt() async throws {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.programReadDelay = .zero
    live.readsPaneBranches = false
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    let view = GhosttySurfaceView(workingDirectory: "/start", spawnsSurface: false)
    tabs.surfaces[tab] = view
    view.recordLaunch(startedPersistent: true)
    var reads = 0
    live.localSessions = {
      reads += 1
      return [
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/start", isAttached: false,
          metadata: [
            .init(key: "command", value: "codex"), .init(key: "codex_profile", value: "/old"),
          ])
      ]
    }
    var foregroundPID: pid_t?
    live.localForeground = { _, requiringFallback in
      guard requiringFallback else { return ("codex", "/new") }
      guard let foregroundPID else { return nil }
      return ProcessEnvironment.foreground(pid: foregroundPID, requiringFallback: true)
    }
    live.reattaching(tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/old")
    XCTAssertEqual(tabs.state(tab)?.liveTitle, "codex")

    // Match shell.rs's argv exactly. macOS can hide a platform binary's environment, so leave
    // the marker out even on a host that would expose it. Hold the shell on stdin until teardown.
    let input = Pipe()
    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/bash")
    shell.arguments = ["--noprofile", "--norc", "-c", "exec -a -zsh /bin/zsh"]
    shell.environment = ["HOME": "/var/empty", "ZDOTDIR": "/var/empty"]
    shell.standardInput = input
    shell.standardOutput = FileHandle.nullDevice
    shell.standardError = FileHandle.nullDevice
    try shell.run()
    defer {
      input.fileHandleForWriting.closeFile()
      shell.waitUntilExit()
    }
    let pid = shell.processIdentifier
    try await waitFor { ProcessEnvironment.command(pid: pid) == "-zsh" }
    XCTAssertEqual(ProcessEnvironment.command(pid: pid), "-zsh")
    foregroundPID = pid
    let generation = try XCTUnwrap(tabs.state(tab)?.commandFinishGeneration)
    live.cwdChanged("/start", tab: tab, target: target)
    live.titleChanged("/start", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertTrue(view.usesLocalPTY)
    XCTAssertEqual(tabs.state(tab)?.commandFinishGeneration, generation + 1)
    XCTAssertEqual(tabs.state(tab)?.foregroundProgram, "zsh")
    XCTAssertNil(tabs.state(tab)?.liveTitle)
    XCTAssertNil(tabs.state(tab)?.activeCodingAgentBackend)
    XCTAssertNil(tabs.state(tab)?.activeTool)
    XCTAssertNil(tabs.state(tab)?.codexHome)

    live.titleChanged("codex", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.activeCodingAgentBackend, .codex)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/new")
    XCTAssertEqual(tabs.state(tab)?.sessionID, session)
    XCTAssertEqual(reads, 1)
  }

  func testLateCodexRetryCannotReplaceTheNextCommandsHome() async throws {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.readsPaneBranches = false
    live.programReadDelay = .zero
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    let started = expectation(description: "retry after missing foreground")
    let release = OpenGate()
    var reads = 0
    live.localSessions = {
      reads += 1
      if reads == 1 { return [] }
      let home = reads == 2 ? "/old" : "/new"
      if reads == 2 {
        started.fulfill()
        await release.wait()
      }
      return [
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/", isAttached: true,
          metadata: [
            .init(key: "command", value: "codex"), .init(key: "codex_profile", value: home),
          ])
      ]
    }
    live.titleChanged("codex", tab: tab, target: target)
    await fulfillment(of: [started], timeout: 5)
    let old = try XCTUnwrap(live.programQuery(forTab: tab))
    live.commandFinished(tab: tab, target: target, exitCode: 0)
    live.titleChanged("work-wrapper", tab: tab, target: target)
    await live.programRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/new")
    await release.open()
    await waitForLateAnswer(old, keeping: live)
    XCTAssertEqual(tabs.state(tab)?.codexHome, "/new")
  }

  /// Value: protects=a branch read in flight for a tab that left the window (close, reap, hand-off)
  /// lands nowhere; fails_when=`forget` stops cancelling the tab's branch read; why_new=the read
  /// is owned by `PaneLiveState` now, with no `TerminalPanes` to drop the tab first;
  /// seam=`resolveBranch` held on a gate. The tab is still held, so only the cancel can drop it.
  func testAForgottenTabsBranchReadLandsNowhere() async throws {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    let gate = OpenGate()
    live.resolveBranch = { path in
      await gate.wait()
      return "branch\(path)"
    }
    let tab = tabs.add(to: target)

    live.refreshBranch(forTab: tab, target: target)
    let old = try XCTUnwrap(live.branchQuery(forTab: tab))
    live.forget(tab)
    await gate.open()
    await waitForLateAnswer(old, keeping: live)

    XCTAssertNil(tabs.state(tab)?.liveBranch, "a forgotten tab's branch read still landed")
  }

  /// Negative control for the test above: the same read, not forgotten, lands.
  func testABranchReadLandsOnItsTab() async {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    live.resolveBranch = { "branch\($0)" }
    let tab = tabs.add(to: target)

    live.refreshBranch(forTab: tab, target: target)
    await live.branchRead(forTab: tab)

    XCTAssertEqual(tabs.state(tab)?.liveBranch, "branch/start")
  }

  /// Value: protects=a slow branch read for a folder the pane has left never lands on top of the
  /// newer folder's; fails_when=a newer read stops replacing an older one; why_new=covered only
  /// through `TerminalPanes` before; seam=the first folder's read held on a gate.
  func testANewerFoldersBranchWinsOverAnOlderSlowerRead() async throws {
    let tabs = FakePaneTabs()
    let live = makeLiveState(tabs)
    let gate = OpenGate()
    live.resolveBranch = { path in
      if path == "/start" { await gate.wait() }
      return "branch\(path)"
    }
    let tab = tabs.add(to: target)

    live.refreshBranch(forTab: tab, target: target)
    let old = try XCTUnwrap(live.branchQuery(forTab: tab))
    live.cwdChanged("/elsewhere", tab: tab, target: target)
    await live.branchRead(forTab: tab)
    XCTAssertEqual(tabs.state(tab)?.liveBranch, "branch/elsewhere")

    await gate.open()
    await waitForLateAnswer(old, keeping: live)
    XCTAssertEqual(tabs.state(tab)?.liveBranch, "branch/elsewhere", "the older read landed last")
  }
}

@MainActor
final class ProgramStatusBindingTests: XCTestCase {
  private let target = TerminalTarget.ID.workroom(project: "/p", name: "foo")

  /// Value: protects=a session's rollup lands on the tabs attached to it and no other, by way of
  /// the monitor's listener; fails_when=`follow` stops listening, or the rollup lands by target
  /// rather than by session; why_new=the binding can now be driven alone; seam=a seeded monitor.
  func testASessionsRollupLandsOnlyOnTheTabsAttachedToIt() {
    let tabs = FakePaneTabs()
    let service = isolatedPaneSessionService()
    let binding = ProgramStatusBinding(access: tabs.access, sessionService: { service })
    let monitor = ProgramStatusMonitor()
    binding.monitor = monitor
    let session = UUID()
    let attached = tabs.add(to: target, sessionID: session)
    let other = tabs.add(to: target, sessionID: UUID())
    binding.follow(.local)

    monitor.seed(session, records: [ProgramStatusRecord(id: "", state: .done)])

    XCTAssertEqual(tabs.state(attached)?.programStatus, monitor.rollup(for: session))
    XCTAssertNotNil(tabs.state(attached)?.programStatus?.done)
    XCTAssertNil(tabs.state(other)?.programStatus)
  }

  /// Value: protects=a run tab is reported gone only from its own host's snapshot (#522), never
  /// from another host's or from an event that does not name it; fails_when=the host or
  /// snapshot check goes; why_new=the binding can now be driven alone; seam=an empty monitor.
  func testARunTabIsGoneOnlyWhenItsOwnHostsSnapshotLeavesItOut() {
    let tabs = FakePaneTabs()
    let service = isolatedPaneSessionService()
    let binding = ProgramStatusBinding(access: tabs.access, sessionService: { service })
    binding.monitor = ProgramStatusMonitor()
    let run = tabs.add(to: target, launch: .runSession, sessionID: UUID())
    _ = tabs.add(to: target, sessionID: UUID())

    binding.applyRunStatus(
      .init(host: .remote(UUID()), sessions: [], isLaunchSnapshot: false, isSnapshot: true))
    binding.applyRunStatus(.init(host: .local, sessions: [], isLaunchSnapshot: false))
    XCTAssertEqual(tabs.events, [])

    binding.applyRunStatus(
      .init(host: .local, sessions: [], isLaunchSnapshot: false, isSnapshot: true))
    XCTAssertEqual(tabs.events, [.runSessionGone(target, run)])
  }

  /// Value: protects=a declined or failed resume (#825) forgetting the old daemon's record the tab
  /// kept, so it doesn't resume again after the next restart, while keeping one the session's
  /// daemon holds now; fails_when=the old record survives, or a started program's new record is
  /// lost; why_new=new (#825 review); seam=a seeded monitor
  func testAForgottenResumeKeepsOnlyWhatTheDaemonHoldsNow() {
    let tabs = FakePaneTabs()
    let service = isolatedPaneSessionService()
    let binding = ProgramStatusBinding(access: tabs.access, sessionService: { service })
    let monitor = ProgramStatusMonitor()
    binding.monitor = monitor
    binding.follow(.local)
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    let old = ResumeRecord(
      argv: ["claude", "--resume", "a"], cwd: "/w", reportedAt: 1, boot: "old")
    tabs.access.mutate(tab, target) { $0.resume = old }
    monitor.seed(session, records: [], boot: "new", resume: .none)
    XCTAssertEqual(tabs.state(tab)?.resume, old, "a new daemon's none leaves the old record")

    binding.forgetResume(tab: tab, target: target)
    XCTAssertNil(tabs.state(tab)?.resume)

    let reported = ProgramResumeRecord(argv: ["claude", "--resume", "b"], cwd: "/w", reportedAt: 2)
    monitor.seed(session, records: [], boot: "new", resume: .record(reported))
    binding.forgetResume(tab: tab, target: target)
    XCTAssertEqual(tabs.state(tab)?.resume?.argv, reported.argv, "the daemon's own is kept")
  }

  /// Value: protects=a resume the daemon declined (#825) leaving the tab no record to retry at the
  /// next restart: the record it seeded the new session with goes with its `resumeDeclined`
  /// event, and forgetting finds none to keep; fails_when=the seeded record survives the decline,
  /// or forgetting adopts it again; why_new=#825's second review (a declined resume never forgot
  /// its record); seam=a seeded monitor
  func testADeclinedResumeLeavesTheTabNoRecord() {
    let tabs = FakePaneTabs()
    let service = isolatedPaneSessionService()
    let binding = ProgramStatusBinding(access: tabs.access, sessionService: { service })
    let monitor = ProgramStatusMonitor()
    binding.monitor = monitor
    binding.follow(.local)
    let session = UUID()
    let tab = tabs.add(to: target, sessionID: session)
    tabs.access.mutate(tab, target) {
      $0.resume = ResumeRecord(
        argv: ["claude", "--resume", "a"], cwd: "/w", reportedAt: 1, boot: "old")
    }
    let seeded = ProgramResumeRecord(argv: ["claude", "--resume", "a"], cwd: "/w", reportedAt: 1)
    monitor.seed(session, records: [], boot: "new", resume: .record(seeded))
    XCTAssertEqual(tabs.state(tab)?.resume?.boot, "new", "the session was seeded with it")

    monitor.seed(session, records: [], boot: "new", resume: .none, resumeDeclined: true)
    XCTAssertTrue(monitor.resumeDeclined(for: session))
    XCTAssertNil(tabs.state(tab)?.resume, "the decline took the seeded record")
    binding.forgetResume(tab: tab, target: target)
    XCTAssertNil(tabs.state(tab)?.resume)
  }
}

@MainActor
final class RemotePaneLinksTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "remote"), title: "remote", path: "/home/workroom/repo",
    unavailability: .remote, remoteHost: UUID())

  private func hostFiles(_ location: RepositoryLocation) -> FileProviding {
    HostFiles(
      context: FileContext(location: location, sharedLocation: nil),
      files: ["a.rb": Data("a\n".utf8), "b.rb": Data("b\n".utf8)])
  }

  /// #788: a remote pane can't check a wrapped-path join on this Mac, so the click hands the host
  /// every join in order, and the word the user clicked opens when the longer join is no file there.
  func testARemoteClickFallsBackToTheClickedWordWhenTheJoinIsNoFileOnTheHost() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    links.remoteFiles = { self.hostFiles($0) }
    let found = await links.remoteFile(["a.rbtoday,", "a.rb"], cwd: nil, target: target)
    XCTAssertEqual(found, .init(path: "a.rb", line: nil, column: nil))
  }

  /// Value: protects=a ⌘-click whose pane closed while the host answered opens nothing (#254);
  /// fails_when=the answer stops checking that the pane is still held; why_new=the click is
  /// owned by `RemotePaneLinks` now; seam=the host's answer held on a gate.
  func testAClickWhosePaneClosedWhileTheHostAnsweredOpensNothing() async throws {
    let tabs = FakePaneTabs()
    var opened: [String] = []
    let links = RemotePaneLinks(access: tabs.access) { hit, _, _ in
      if case .file(let path, _, _) = hit { opened.append(path) }
    }
    let gate = OpenGate()
    links.remoteFiles = { location in
      await gate.wait()
      return self.hostFiles(location)
    }
    let tab = tabs.add(to: target.id, sessionID: UUID())

    links.open(["a.rb"], tab: tab, target: target)
    let old = try XCTUnwrap(links.pendingOpen(for: target.id))
    tabs.remove(tab)
    await gate.open()
    await waitForLateAnswer(old, keeping: links)

    XCTAssertEqual(opened, [], "a closed pane's click opened a file")
  }

  /// Negative control for the test above: the same click, from a pane still open, opens.
  func testAClickFromAnOpenPaneOpensTheFile() async throws {
    let tabs = FakePaneTabs()
    var opened: [String] = []
    let links = RemotePaneLinks(access: tabs.access) { hit, _, _ in
      if case .file(let path, _, _) = hit { opened.append(path) }
    }
    links.remoteFiles = { self.hostFiles($0) }
    let tab = tabs.add(to: target.id, sessionID: UUID())

    links.open(["a.rb"], tab: tab, target: target)
    let click = try XCTUnwrap(links.pendingOpen(for: target.id))
    await click.value

    XCTAssertEqual(opened, ["/home/workroom/repo/a.rb"])
  }

  /// Value: protects=a slow answer never retargets the preview after a newer click's;
  /// fails_when=a newer click stops replacing the one in flight; why_new=the click is owned by
  /// `RemotePaneLinks` now; seam=the first click's answer held on a gate.
  func testANewerClickReplacesAnOlderSlowerOne() async throws {
    let tabs = FakePaneTabs()
    var opened: [String] = []
    let links = RemotePaneLinks(access: tabs.access) { hit, _, _ in
      if case .file(let path, _, _) = hit { opened.append(path) }
    }
    let gate = OpenGate()
    let started = expectation(description: "first click requested host files")
    var asks = 0
    links.remoteFiles = { location in
      asks += 1
      if asks == 1 {
        started.fulfill()
        await gate.wait()
      }
      return self.hostFiles(location)
    }
    let tab = tabs.add(to: target.id, sessionID: UUID())

    links.open(["a.rb"], tab: tab, target: target)
    let old = try XCTUnwrap(links.pendingOpen(for: target.id))
    await fulfillment(of: [started], timeout: 5)
    links.open(["b.rb"], tab: tab, target: target)
    let latest = try XCTUnwrap(links.pendingOpen(for: target.id))
    await latest.value
    await gate.open()
    await waitForLateAnswer(old, keeping: links)

    XCTAssertEqual(opened, ["/home/workroom/repo/b.rb"])
  }

  // MARK: Any file on the host (#906)

  /// Each folder's files on the host, for a click that names a path outside the workroom: a
  /// path outside it is asked of its own folder.
  private func host(_ folders: [String: HostFiles]) -> (RepositoryLocation) -> FileProviding {
    { location in
      folders[location.path]
        ?? HostFiles(context: FileContext(location: location, sharedLocation: nil), files: [:])
    }
  }

  private func files(
    _ path: String, _ files: [String: Data] = [:], folders: Set<String> = []
  ) -> HostFiles {
    let location = try! RepositoryLocation.remote(host: target.remoteHost!, path: path)
    var host = HostFiles(
      context: FileContext(location: location, sharedLocation: nil), files: files)
    host.folders = folders
    return host
  }

  /// A file outside the workroom is any file on the host: it opens by its path there, with its
  /// position.
  func testAFileOutsideTheWorkroomIsFoundOnTheHost() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    links.remoteFiles = host([
      "/home/workroom/repo": files("/home/workroom/repo"),
      "/etc": files("/etc", ["hosts": Data("127.0.0.1\n".utf8)]),
    ])
    let hit = await links.remoteHit(["/etc/hosts:3:2"], cwd: nil, target: target)
    XCTAssertEqual(hit, .file(path: "/etc/hosts", line: 3, column: 2))
    let relative = await links.remoteHit(["../../../etc/hosts"], cwd: nil, target: target)
    XCTAssertEqual(relative, .file(path: "/etc/hosts", line: nil, column: nil))
  }

  /// A `..` after a link outside the workroom is taken where the link leads, on the host, as the
  /// program that printed it read it: `/srv/current/../config.yml`, with `current` leading to
  /// `/releases/v1`, is `/releases/config.yml`, not `/srv/config.yml`.
  func testADotDotAfterALinkOutsideTheWorkroomIsResolvedOnTheHost() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    var srv = files("/srv", ["config.yml": Data("wrong\n".utf8)], folders: ["current"])
    srv.reals = ["current": "/releases/v1"]
    links.remoteFiles = host([
      "/home/workroom/repo": files("/home/workroom/repo"),
      "/srv": srv,
      "/releases": files("/releases", ["config.yml": Data("right\n".utf8)]),
    ])
    let hit = await links.remoteHit(["/srv/current/../config.yml:2"], cwd: nil, target: target)
    XCTAssertEqual(hit, .file(path: "/releases/config.yml", line: 2, column: nil))
  }

  /// A link in the working tree that leads out of it opens by where it leads, which a file tab can
  /// read; one that stays in it, or in a root reached through a link, opens by its path in it.
  func testALinkThatLeadsOutOfTheTreeOpensByWhereItLeads() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    var repo = files(
      "/home/workroom/repo",
      ["out.yml": Data("x\n".utf8), "in.rb": Data("y\n".utf8), "plain.rb": Data("z\n".utf8)])
    repo.reals = [
      "out.yml": "/etc/app.yml", "in.rb": "/home/workroom/repo/lib/in.rb",
      "plain.rb": "/data/repo/plain.rb",
    ]
    var home = files("/home/workroom", folders: ["repo"])
    links.remoteFiles = host(["/home/workroom/repo": repo, "/home/workroom": home])
    let out = await links.remoteHit(["out.yml:4"], cwd: nil, target: target)
    XCTAssertEqual(out, .file(path: "/etc/app.yml", line: 4, column: nil))
    let inside = await links.remoteHit(["in.rb"], cwd: nil, target: target)
    XCTAssertEqual(inside, .file(path: "/home/workroom/repo/in.rb", line: nil, column: nil))
    // The root itself is a link to /data/repo: its files are still in it.
    home.reals = ["repo": "/data/repo"]
    links.remoteFiles = host(["/home/workroom/repo": repo, "/home/workroom": home])
    let plain = await links.remoteHit(["plain.rb"], cwd: nil, target: target)
    XCTAssertEqual(plain, .file(path: "/home/workroom/repo/plain.rb", line: nil, column: nil))
    // The root's own real path can't be told (its parent refuses): the file still opens, by
    // where it leads.
    home.folders = []
    home.failing = ["repo": FileServiceError.failed("permission denied")]
    links.remoteFiles = host(["/home/workroom/repo": repo, "/home/workroom": home])
    let refused = await links.remoteHit(["plain.rb"], cwd: nil, target: target)
    XCTAssertEqual(refused, .file(path: "/data/repo/plain.rb", line: nil, column: nil))
    home.failing = ["repo": FileServiceError.busy(DaemonFileProvider.filesystemOperationsBusy)]
    links.remoteFiles = host(["/home/workroom/repo": repo, "/home/workroom": home])
    let stuck = await links.remoteHit(["plain.rb"], cwd: nil, target: target)
    XCTAssertNil(stuck, "a stuck root mustn't open the link as an outside file")
  }

  /// A folder in the working tree is one the Files tree can reveal; the tree itself is "".
  func testAFolderInTheWorkroomIsRevealable() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    links.remoteFiles = host(["/home/workroom/repo": files("/home/workroom/repo", folders: ["lib"])]
    )
    let lib = await links.remoteHit(["lib/"], cwd: nil, target: target)
    XCTAssertEqual(lib, .folder(path: "/home/workroom/repo/lib", relative: "lib"))
    let root = await links.remoteHit(["."], cwd: "/home/workroom/repo", target: target)
    XCTAssertEqual(root, .folder(path: "/home/workroom/repo", relative: ""))
  }

  /// A folder outside the working tree, or inside its `.git`, has no place in the Files tree.
  func testAFolderOutsideTheTreeOrInGitIsNot() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    links.remoteFiles = host([
      "/home/workroom/repo": files("/home/workroom/repo", folders: [".git/hooks"]),
      "/var": files("/var", folders: ["log"]),
    ])
    let outside = await links.remoteHit(["/var/log"], cwd: nil, target: target)
    XCTAssertEqual(outside, .folder(path: "/var/log", relative: nil))
    let git = await links.remoteHit([".git/hooks"], cwd: nil, target: target)
    XCTAssertEqual(git, .folder(path: "/home/workroom/repo/.git/hooks", relative: nil))
  }

  /// A path with nothing there opens nothing.
  func testNothingThereIsNoHit() async {
    let links = RemotePaneLinks(access: FakePaneTabs().access) { _, _, _ in }
    links.remoteFiles = host(["/home/workroom/repo": files("/home/workroom/repo")])
    let missing = await links.remoteHit(
      ["/opt/nowhere.rb", "nowhere.rb"], cwd: nil, target: target)
    XCTAssertNil(missing)
  }
}
