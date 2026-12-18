import AppKit
import Combine
import SwiftUI
import XCTest

@testable import Workroom

/// When the usage monitor starts cswap and the Codex app server, and what it does with what they
/// return (#480). The file-based sources (bridge file, Codex rollouts) refresh on their own
/// schedule and must never start either process.
@MainActor
final class CodingAgentUsagePollingTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 1_792_180_000)
  private var root: URL!

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("usage-polling-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func window(_ used: Double, resetsIn seconds: TimeInterval = 3600)
    -> CodingAgentQuotaWindow
  {
    CodingAgentQuotaWindow(
      kind: .fiveHour, usedPercentage: used, duration: 5 * 3600,
      resetsAt: now.addingTimeInterval(seconds))
  }

  private func account(_ slot: Int, used: Double) -> ClaudeAccountUsage {
    ClaudeAccountUsage(
      account: ClaudeAccount(
        slot: slot, alias: nil, email: "\(slot)@example.com", organizationName: nil),
      snapshot: CodingAgentQuotaSnapshot(
        backend: .claude, windows: [window(used)], capturedAt: now),
      unavailableReason: nil)
  }

  private func monitor(
    _ pollers: CodingAgentUsagePollers, enabled: Bool = true, interval: TimeInterval = 180,
    start: Bool = false, initialDelay: TimeInterval = 1
  ) -> CodingAgentUsageMonitor {
    CodingAgentUsageMonitor(
      codexSessionsURL: root.appendingPathComponent("sessions", isDirectory: true),
      claudeCacheURL: root.appendingPathComponent("claude-rate-limits.json"),
      now: { self.now }, startAutomatically: start, pollers: pollers, pollInterval: interval,
      initialPollDelay: initialDelay,
      pollingEnabled: { enabled })
  }

  private func waitFor(_ description: String, until condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
      guard ContinuousClock.now < deadline else {
        XCTFail("Timed out waiting for \(description)")
        return
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  private func waitForPoll(_ monitor: CodingAgentUsageMonitor, count: Int = 1) async {
    await waitFor("usage poll \(count) to finish") { monitor.completedPollCount >= count }
  }

  @MainActor
  private final class DashboardClock {
    var now = Date(timeIntervalSince1970: 1_792_180_000)
    var enabled = true
    private var alarms: [UUID: (Date, @MainActor () -> Void)] = [:]

    func schedule(after delay: TimeInterval, fire: @escaping @MainActor () -> Void)
      -> AnyCancellable
    {
      let id = UUID()
      alarms[id] = (now.addingTimeInterval(delay), fire)
      return AnyCancellable { [weak self] in self?.alarms[id] = nil }
    }

    func advance(_ seconds: TimeInterval) {
      now.addTimeInterval(seconds)
      for (id, alarm) in alarms where alarm.0 <= now {
        alarms.removeValue(forKey: id)?.1()
      }
    }
  }

  private func dashboard(_ used: Int) throws -> CodexBarDashboard {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":[
        {"id":"codex","name":"Codex","enabled":true,
         "windows":[{"kind":"weekly","usedPercent":\(used)}]}]}
      """
    return try CodexBarDashboard.decode(Data(json.utf8))
  }

  func testDashboardWindowsShareOneScheduleAndPauseWhenHiddenOrDisabled() async throws {
    for mode in [DashboardSource.Mode.cached, .live] {
      let clock = DashboardClock()
      let snapshot = try dashboard(38)
      var requests: [DashboardSource.Mode] = []
      let monitor = CodingAgentUsageMonitor(
        now: { clock.now }, startAutomatically: false,
        dashboardSource: .init(mode: mode, schedule: clock.schedule) { request in
          requests.append(request.mode)
          return snapshot
        }, pollingEnabled: { clock.enabled })
      let main = UUID()
      let quick = UUID()
      XCTAssertFalse(monitor.isPolling)
      monitor.setDashboardWindow(main, visible: true)
      monitor.setDashboardWindow(quick, visible: true)
      await waitForPoll(monitor)
      XCTAssertEqual(requests, [mode])
      let reading = monitor.dashboardFooter?.groups.first?.entries.first?.windows.first
      XCTAssertEqual(reading?.percentage(at: clock.now), 38)
      monitor.setDashboardWindow(main, visible: false)
      clock.advance(mode == .cached ? 59 : 179)
      XCTAssertFalse(monitor.isPolling)
      clock.advance(1)
      await waitForPoll(monitor, count: 2)
      monitor.setDashboardWindow(quick, visible: false)
      clock.advance(300)
      XCTAssertFalse(monitor.isPolling)
      monitor.setDashboardWindow(main, visible: true)
      await waitForPoll(monitor, count: 3)
      clock.enabled = false
      monitor.refreshDashboardIfDue()
      clock.advance(300)
      XCTAssertFalse(monitor.isPolling)
      XCTAssertEqual(requests, [mode, mode, mode])
      clock.enabled = true
      monitor.refreshDashboardIfDue()
      await waitForPoll(monitor, count: 4)
      XCTAssertEqual(requests, [mode, mode, mode, mode])
    }
  }

  func testHungManualDashboardRefreshTimesOutAndCannotOverwriteTheNextReading() async throws {
    let clock = DashboardClock()
    let first = try dashboard(22)
    let next = try dashboard(55)
    let entry = DashboardFooter.Entry.ID(provider: "codex", account: nil)
    var requests: [Bool] = []
    var hung: CheckedContinuation<Void, Never>?
    var cancelled = false
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, schedule: clock.schedule) { request in
        requests.append(request.manual)
        if requests.count == 2 {
          XCTAssertEqual(request.entry, entry)
          await withCheckedContinuation { hung = $0 }
          cancelled = Task.isCancelled
          return first
        }
        return requests.count == 1 ? first : next
      }, pollingEnabled: { true })
    func reading() -> Double? {
      monitor.dashboardFooter?.groups.first?.entries.first?.windows.first?.percentage(at: clock.now)
    }
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    let actions = monitor.dashboardDetailActions
    let opened = try XCTUnwrap(actions.opened)
    let refresh = try XCTUnwrap(actions.refresh)
    opened(entry)
    XCTAssertFalse(monitor.isPolling)
    refresh(entry)
    await waitFor("manual request") { hung != nil }
    monitor.refreshDashboard(for: entry)
    XCTAssertTrue(monitor.isPolling)
    XCTAssertEqual(reading(), 22)
    clock.advance(30)
    XCTAssertFalse(monitor.isPolling)
    XCTAssertEqual(monitor.dashboardLastCheck?.outcome, .timedOut)
    XCTAssertEqual(reading(), 22)
    monitor.refreshDashboard()
    await waitForPoll(monitor, count: 3)
    hung?.resume()
    await waitFor("obsolete poll to return") { cancelled }
    XCTAssertEqual(requests, [false, true, true])
    XCTAssertEqual(reading(), 55)
    XCTAssertEqual(monitor.dashboardLastCheck?.outcome, .success)
  }

  func testDashboardWakeChecksDueTimeAndReplacingAccountRejectsLateReply() async throws {
    let clock = DashboardClock()
    let old = try dashboard(92)
    let new = try dashboard(3)
    var requests = 0
    var late: CheckedContinuation<Void, Never>?
    var returned = false
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .live, schedule: clock.schedule) { _ in
        requests += 1
        if requests == 2 {
          await withCheckedContinuation { late = $0 }
          returned = true
        }
        return old
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    // Sleep advances wall time without servicing timers.
    clock.now.addTimeInterval(179)
    monitor.refreshDashboardIfDue()
    XCTAssertFalse(monitor.isPolling)
    clock.now.addTimeInterval(1)
    let opened = try XCTUnwrap(monitor.dashboardDetailActions.opened)
    opened(.init(provider: "codex", account: nil))
    await waitFor("wake refresh") { late != nil }
    monitor.replaceDashboardSource(
      .init(mode: .sharingDisabled, schedule: clock.schedule) { _ in
        XCTFail("Sharing disabled must never fall back to live")
        return nil
      })
    monitor.refreshDashboard()
    XCTAssertNil(monitor.dashboardDetailActions.opened)
    XCTAssertNil(monitor.dashboardDetailActions.refresh)
    XCTAssertNil(monitor.dashboardFooter)
    XCTAssertFalse(monitor.isPolling)
    monitor.replaceDashboardSource(.init(mode: .cached, schedule: clock.schedule) { _ in new })
    await waitForPoll(monitor, count: 2)
    late?.resume()
    await waitFor("superseded reply") { returned }
    let reading = monitor.dashboardFooter?.groups.first?.entries.first?.windows.first
    XCTAssertEqual(reading?.percentage(at: clock.now), 3)
    XCTAssertEqual(monitor.dashboardLastCheck?.request.mode, .cached)
    XCTAssertEqual(requests, 2)
  }

  func testUncooperativeDashboardReadsStayBoundedAndResumeWhenCapacityReturns() async throws {
    let clock = DashboardClock()
    var blocked: [CheckedContinuation<Void, Never>] = []
    var requests = 0
    let snapshot = try dashboard(44)
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, schedule: clock.schedule) { _ in
        requests += 1
        if requests <= 2 {
          await withCheckedContinuation { blocked.append($0) }
        }
        return snapshot
      }, pollingEnabled: { true })
    let window = UUID()
    monitor.setDashboardWindow(window, visible: true)
    await waitFor("first read") { blocked.count == 1 }
    monitor.setDashboardWindow(window, visible: false)
    XCTAssertFalse(monitor.isPolling)
    monitor.setDashboardWindow(window, visible: true)
    await waitFor("replacement read") { blocked.count == 2 }
    XCTAssertNil(monitor.dashboardDetailActions.opened)
    XCTAssertNil(monitor.dashboardDetailActions.refresh)
    clock.advance(30)
    clock.advance(300)
    monitor.refreshDashboard()
    XCTAssertFalse(monitor.isPolling)
    for continuation in blocked { continuation.resume() }
    await waitForPoll(monitor, count: 2)
    XCTAssertEqual(requests, 3)
    let reading = monitor.dashboardFooter?.groups.first?.entries.first?.windows.first
    XCTAssertEqual(reading?.percentage(at: clock.now), 44)
  }

  private func dashboardCLI(_ body: String) throws -> URL {
    let cli = root.appendingPathComponent("fixture cli")
    let script = """
      #!/bin/sh
      if [ "$*" = "--version" ]; then echo 'CodexBar 0.87.0'; exit; fi
      [ "$*" = "dashboard --no-cost --identity redacted" ] || exit 64
      echo read >> "$0.calls"
      \(body)
      """
    try Data(script.utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    return cli
  }

  func testDashboardReadsAmbientAndSavedAccountsOnceForTheWindow() async throws {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("CodexBarDashboardV1.json")
    let cli = try dashboardCLI("cat \"$0.json\"")
    try FileManager.default.copyItem(at: fixture, to: cli.appendingPathExtension("json"))
    let clock = try XCTUnwrap(CodingAgentUsageDecoding.parseISO8601("2026-07-16T12:00:00Z"))
    let monitor = CodingAgentUsageMonitor(
      codexSessionsURL: root, claudeCacheURL: root.appendingPathComponent("cache"),
      now: { clock },
      pollers: .init(
        cswap: { _ in
          XCTFail("Unexpected cswap")
          return .notInstalled
        },
        codexServer: { _ in
          XCTFail("Unexpected Codex server")
          return .notInstalled
        }),
      dashboardExecutable: cli, pollingEnabled: { true })
    XCTAssertNil(monitor.dashboardDetailActions.opened)
    XCTAssertNil(monitor.dashboardDetailActions.refresh)
    monitor.startPollingAfterDisplay()
    await waitForPoll(monitor)
    monitor.refresh()
    monitor.poll()
    monitor.setDashboardWindow(UUID(), visible: true)
    monitor.refreshDashboardIfDue()
    monitor.refreshDashboard()
    XCTAssertFalse(monitor.isPolling)
    XCTAssertEqual(monitor.completedReadCount, 0)
    XCTAssertTrue(monitor.watchedDirectoryPaths.isEmpty)
    let footer = try XCTUnwrap(monitor.dashboardFooter)
    XCTAssertEqual(footer.groups.map(\.id), ["codex", "claude"])
    XCTAssertFalse(footer.showUsed)
    let codex = try XCTUnwrap(footer.groups.first).entries
    XCTAssertEqual(codex.count, 3)
    XCTAssertEqual(Set(codex.map(\.id)).count, 3)
    XCTAssertNil(codex[0].id.account)
    XCTAssertNil(codex[0].measuredAt)
    XCTAssertEqual(codex[0].windows.first?.percentage(at: clock), 72)
    XCTAssertEqual(codex[1].windows.first?.percentage(at: clock), 60.5)
    XCTAssertEqual(codex[1].measuredAt, clock.addingTimeInterval(-299.5))
    XCTAssertTrue(codex[2].windows.isEmpty)
    XCTAssertTrue(footer.partial)
    XCTAssertEqual(footer.groups.last?.entries.first?.windows.first?.percentage(at: clock), 100)
    XCTAssertTrue(monitor.snapshots.isEmpty)
    XCTAssertNil(
      PaneUsageSlot.item(
        backend: .codex, claudeProfile: nil, monitor: monitor, bridgeState: .enabled))
    XCTAssertEqual(
      try String(contentsOf: cli.appendingPathExtension("calls"), encoding: .utf8), "read\n")
  }

  func testDashboardDoesNotRepeatExpandedSelectionOrMergeMatchingAccounts() async throws {
    let cli = try dashboardCLI(
      """
      cat <<'EOF'
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":[
        {"id":"hidden","name":"Hidden","enabled":false,
         "windows":[{"kind":"weekly","usedPercent":12}]},
        {"id":"other","name":"Other","enabled":true,"display":{"sortKey":2},
         "windows":[{"kind":"daily","usedPercent":81}],"accounts":[
           {"id":"same","label":"Work","identity":{"accountEmail":"same@example.org"},
            "active":false,"windows":[{"kind":"model-a","idle":true},
              {"kind":"model-b","idle":true},{"kind":"daily","usedPercent":0},
              {"kind":"monthly","usedPercent":23}]},
           {"id":"selected","label":"Work","identity":{"accountEmail":"same@example.org"},
            "active":true,"windows":[{"kind":"daily","usedPercent":81}]}]},
        {"id":"codex","name":"Codex","enabled":true,"display":{"sortKey":1},
         "updatedAt":"2026-07-16T11:59:00Z","accounts":[null,
           {"id":"same","active":true,"windows":[{"kind":"weekly","usedPercent":15}]}]}]}
      EOF
      """)
    let monitor = CodingAgentUsageMonitor(dashboardExecutable: cli)
    await waitForPoll(monitor)
    let footer = try XCTUnwrap(monitor.dashboardFooter)
    XCTAssertEqual(footer.groups.map(\.id), ["codex", "other"])
    let entries = footer.groups.flatMap(\.entries)
    XCTAssertEqual(entries.map(\.id.account), ["same", "same", "selected"])
    XCTAssertEqual(Set(entries.map(\.id)).count, 3)
    XCTAssertTrue(entries.allSatisfy { $0.measuredAt == nil })
    XCTAssertEqual(entries.compactMap { $0.windows.first?.percentage(at: now) }, [15, 0, 81])
    XCTAssertEqual(entries[1].windows.compactMap { $0.percentage(at: now) }, [0, 23])
    XCTAssertTrue(footer.partial)
  }

  func testDashboardNeverInventsUsageFromBadOrFailedReads() async throws {
    let header = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":
      """
    let summary = """
      {"id":"claude","name":"Claude","enabled":true,"updatedAt":"2026-07-16T11:59:00Z",
       "windows":[{"kind":"weekly","remainingPercent":65,"resetAt":"2026-07-18T12:00:00Z"}]}
      """
    let valid = "\(header)[\(summary)]}"
    let clock = try XCTUnwrap(CodingAgentUsageDecoding.parseISO8601("2026-07-16T12:00:00Z"))
    for command in [
      "echo '\(header)[]}'", "echo broken", "echo '\(valid)'; exit 1",
      "echo '\(valid.replacingOccurrences(of: "Version\":1", with: "Version\":2"))'",
      "echo '\(valid.replacingOccurrences(of: "65", with: "105"))'",
      "echo '\(valid.replacingOccurrences(of: "65", with: "65,\"usedPercent\":80"))'",
      "echo '\(valid.replacingOccurrences(of: "true", with: "true,\"error\":{}"))'",
    ] {
      let cli = try dashboardCLI(command)
      let monitor = CodingAgentUsageMonitor(now: { clock }, dashboardExecutable: cli)
      await waitForPoll(monitor)
      XCTAssertEqual(monitor.completedPollCount, 1)
      XCTAssertTrue(monitor.dashboardFooter?.groups.isEmpty ?? true, command)
    }
    let undated = valid.replacingOccurrences(of: "\"2026-07-16T11:59:00Z\"", with: "null")
    let cli = try dashboardCLI("echo '\(undated)'")
    let monitor = CodingAgentUsageMonitor(now: { clock }, dashboardExecutable: cli)
    await waitForPoll(monitor)
    let footer = try XCTUnwrap(monitor.dashboardFooter)
    XCTAssertTrue(footer.showUsed)
    let row = try XCTUnwrap(footer.groups.first?.entries.first)
    XCTAssertNil(row.measuredAt)
    XCTAssertEqual(row.windows.first?.percentage(at: clock), 35)
    XCTAssertNil(row.windows.first?.percentage(at: clock.addingTimeInterval(172800)))
  }

  func testCancellingDashboardReadStopsProcessWithoutPublishing() async throws {
    let cli = try dashboardCLI("echo $$ > \"$0.pid\"; exec /bin/sleep 10")
    let pidFile = cli.appendingPathExtension("pid")
    let monitor = CodingAgentUsageMonitor(dashboardExecutable: cli)
    await waitFor("dashboard fixture to write its PID") {
      (try? String(contentsOf: pidFile, encoding: .utf8).isEmpty) == false
    }
    let text = try String(contentsOf: pidFile, encoding: .utf8)
    let pid = try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertTrue(monitor.isPolling)
    monitor.cancelDashboardRead()
    await waitFor("cancelled dashboard process to exit") { kill(pid, 0) == -1 && errno == ESRCH }
    XCTAssertFalse(monitor.isPolling)
    XCTAssertEqual(monitor.completedPollCount, 0)
    XCTAssertNil(monitor.dashboardFooter)
    XCTAssertTrue(monitor.snapshots.isEmpty)
  }

  func testFileRefreshesNeverStartCswapOrTheCodexServer() async {
    let calls = PollCounter()
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in
          await calls.bump()
          return .notInstalled
        },
        codexServer: { _ in
          await calls.bump()
          return .notInstalled
        }))
    for _ in 0..<3 { monitor.refresh() }
    for _ in 0..<200 where monitor.completedReadCount == 0 {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertGreaterThan(monitor.completedReadCount, 0)
    let count = await calls.value
    XCTAssertEqual(count, 0)
  }

  func testAPollAlreadyRunningIsJoinedNotRepeated() async {
    let calls = PollCounter()
    let gate = PollGate()
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in
          await calls.bump()
          await gate.wait()
          return .notInstalled
        },
        codexServer: { _ in
          await calls.bump()
          await gate.wait()
          return .notInstalled
        }))
    monitor.poll()
    monitor.poll()
    try? await Task.sleep(nanoseconds: 50_000_000)
    await gate.open()
    await waitForPoll(monitor)
    let count = await calls.value
    XCTAssertEqual(count, 2, "one cswap and one Codex read, not two of each")
  }

  func testNothingPollsWhileNoFooterShowsUsage() async {
    let calls = PollCounter()
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in
          await calls.bump()
          return .notInstalled
        },
        codexServer: { _ in
          await calls.bump()
          return .notInstalled
        }),
      enabled: false, interval: 0.05, start: true, initialDelay: 0.01)
    monitor.startPollingAfterDisplay()
    monitor.poll()
    try? await Task.sleep(nanoseconds: 300_000_000)
    let count = await calls.value
    XCTAssertEqual(count, 0)
  }

  func testADisplayedWindowStartsOneAutomaticPollingCadence() async throws {
    let monitor = monitor(
      CodingAgentUsagePollers(cswap: { _ in .notInstalled }, codexServer: { _ in .notInstalled }),
      interval: 0.05, start: true, initialDelay: 0.01)
    let hosting = NSHostingView(
      rootView: Text("Usage polling fixture").frame(width: 300, height: 100)
        .background(WindowDisplayObserver { monitor.startPollingAfterDisplay() }))
    let window = NSWindow(
      contentRect: NSRect(x: 100, y: 100, width: 300, height: 100),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = hosting
    defer { window.close() }
    hosting.layoutSubtreeIfNeeded()
    hosting.displayIfNeeded()
    NSApp.updateWindows()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(monitor.completedPollCount, 0, "a hidden window cannot release the pollers")
    showTestWindow(window, makeKey: true)
    window.displayIfNeeded()
    NSApp.updateWindows()
    await waitForPoll(monitor, count: 2)
    XCTAssertGreaterThanOrEqual(monitor.completedPollCount, 2)
  }

  func testAManualReadSupersedesTheDelayedFirstPoll() async {
    for displayFirst in [false, true] {
      let monitor = monitor(
        CodingAgentUsagePollers(cswap: { _ in .notInstalled }, codexServer: { _ in .notInstalled }),
        start: true, initialDelay: 0.05)
      if displayFirst { monitor.startPollingAfterDisplay() }
      monitor.poll()
      await waitForPoll(monitor)
      if !displayFirst { monitor.startPollingAfterDisplay() }
      // Another restored window must not start a second timer or reset the first deadline.
      monitor.startPollingAfterDisplay()
      try? await Task.sleep(for: .milliseconds(150))
      XCTAssertEqual(monitor.completedPollCount, 1)
    }
  }

  func testDroppingTheMonitorCancelsThePendingFirstPoll() async {
    let calls = PollCounter()
    var usage: CodingAgentUsageMonitor? = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in
          await calls.bump()
          return .notInstalled
        },
        codexServer: { _ in
          await calls.bump()
          return .notInstalled
        }),
      start: true, initialDelay: 0.05)
    weak var released = usage
    usage?.startPollingAfterDisplay()
    usage = nil
    try? await Task.sleep(for: .milliseconds(150))
    XCTAssertNil(released)
    let count = await calls.value
    XCTAssertEqual(count, 0)
  }

  func testCswapAccountsStandInForTheBridgeAndAFailureKeepsThem() async {
    let replies = PollReplies<CswapUsage.Read>([
      .accounts([account(1, used: 9), account(2, used: 92)], activeSlot: 2),
      .failed("cswap took longer than 30 seconds."),
      .notInstalled,
    ])
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in await replies.next() }, codexServer: { _ in .notInstalled }))

    monitor.poll()
    await waitForPoll(monitor, count: 1)
    XCTAssertEqual(monitor.claudeAccounts?.map(\.account.slot), [1, 2])
    XCTAssertEqual(monitor.claudeActiveSlot, 2)

    monitor.poll()
    await waitForPoll(monitor, count: 2)
    XCTAssertEqual(
      monitor.claudeAccounts?.map(\.account.slot), [1, 2], "a failed poll keeps the last accounts")

    monitor.poll()
    await waitForPoll(monitor, count: 3)
    XCTAssertNil(monitor.claudeAccounts, "without cswap, Claude usage comes from the bridge")
    XCTAssertTrue(monitor.claudeUsesBridge)
  }

  /// Until cswap has answered once, Claude shows nothing: neither the bridge's reading nor its
  /// "Enable usage…" may flash up for a cswap user at launch. A first poll that fails falls back.
  func testClaudeWaitsForCswapThenFallsBackIfItNeverAnswered() async {
    let replies = PollReplies<CswapUsage.Read>([
      .accounts([account(1, used: 9)], activeSlot: 1), .failed("cswap exited with status 1."),
    ])
    let withCswap = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in await replies.next() }, codexServer: { _ in .notInstalled }))
    XCTAssertFalse(withCswap.claudeUsesBridge, "nothing is known before the first poll")
    withCswap.poll()
    await waitForPoll(withCswap)
    XCTAssertFalse(withCswap.claudeUsesBridge)
    withCswap.poll()
    await waitForPoll(withCswap, count: 2)
    XCTAssertFalse(withCswap.claudeUsesBridge, "a later failure keeps the accounts")

    let failing = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in .failed("cswap exited with status 1.") }, codexServer: { _ in .notInstalled })
    )
    failing.poll()
    await waitForPoll(failing)
    XCTAssertNil(failing.claudeAccounts)
    XCTAssertTrue(failing.claudeUsesBridge, "a cswap that never answered falls back to the bridge")
  }

  func testCodexShowsTheNewerOfTheServerAndTheRollouts() async throws {
    let older = CodingAgentQuotaSnapshot(
      backend: .codex, windows: [window(20)], capturedAt: now.addingTimeInterval(-600))
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in .notInstalled }, codexServer: { _ in .snapshot(older) }))
    monitor.poll()
    await waitForPoll(monitor)
    XCTAssertEqual(monitor.snapshot(for: .codex)?.windows.map(\.usedPercentage), [20])
  }

  func testAWindowPastItsResetIsKeptNotDropped() async {
    let expired = CodingAgentQuotaSnapshot(
      backend: .codex, windows: [window(70, resetsIn: -60)],
      capturedAt: now.addingTimeInterval(-7200))
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in .notInstalled }, codexServer: { _ in .snapshot(expired) }))
    monitor.poll()
    await waitForPoll(monitor)
    XCTAssertEqual(monitor.snapshot(for: .codex)?.windows.count, 1)
    XCTAssertTrue(monitor.snapshot(for: .codex)?.isStale(at: now) ?? false)
  }

  /// Without cswap and with the bridge off, the footer offers "Enable usage…" once Claude has run,
  /// until the user enables it or chooses "Don't Ask Again" (#480).
  func testTheEnableOfferStopsAfterDontAskAgain() async {
    let monitor = monitor(
      CodingAgentUsagePollers(cswap: { _ in .notInstalled }, codexServer: { _ in .notInstalled }))
    monitor.poll()
    await waitForPoll(monitor)
    XCTAssertEqual(
      CodingAgentUsageSegment.items(
        monitor: monitor, bridgeState: .disabled, claudeSeen: true, enableDeclined: false),
      [.enableClaude])
    XCTAssertEqual(
      CodingAgentUsageSegment.items(
        monitor: monitor, bridgeState: .disabled, claudeSeen: true, enableDeclined: true),
      [])
    XCTAssertEqual(
      CodingAgentUsageSegment.items(
        monitor: monitor, bridgeState: .disabled, claudeSeen: false, enableDeclined: false),
      [], "nothing is offered before Claude has run")
  }

  func testRemovingBridgeHidesRetainedReadingInClaudePane() async throws {
    let bridge = ClaudeUsageBridge(
      settingsURL: root.appendingPathComponent("settings.json"), directoryURL: root)
    try bridge.enable()
    try Data(#"{"five_hour":{"used_percentage":10,"resets_at":2000003600}}"#.utf8).write(
      to: bridge.cacheURL)
    let monitor = monitor(
      CodingAgentUsagePollers(cswap: { _ in .notInstalled }, codexServer: { _ in .notInstalled }))
    monitor.refresh()
    await waitFor("Claude cache") { monitor.completedReadCount == 1 }
    monitor.poll()
    await waitForPoll(monitor)
    func reading() -> CodingAgentUsageItem? {
      PaneUsageSlot.item(
        backend: .claude, claudeProfile: .reported(""), monitor: monitor, bridgeState: bridge.state)
    }
    XCTAssertNotNil(reading())
    try bridge.disable()
    XCTAssertNotNil(monitor.snapshot(for: .claude))
    XCTAssertNil(reading())
  }

  /// Value: protects=a pane footer showing the right account (or nothing) for the running Claude and
  /// the poll failure reason reaching the popover; fails_when=a pane without a read profile shows
  /// some account, the default login stops mapping to cswap's active slot, an unmatched profile
  /// guesses, a failed Codex poll leaves no reason or keeps it after recovery;
  /// why_new=ClaudeProfileResolution is tested alone, nothing exercises PaneUsageSlot.item or
  /// applyPoll's failure bookkeeping; seam=none; no_claim=drawing or fitting.
  func testAPaneShowsItsProfilesAccountAndAFailedPollSaysWhy() async {
    let replies = PollReplies<CodexAppServerUsage.Read>([
      .failed("The Codex app server didn't answer in time."),
      .notInstalled,
    ])
    let accounts = [account(1, used: 9), account(2, used: 92)]
    let monitor = monitor(
      CodingAgentUsagePollers(
        cswap: { _ in .accounts(accounts, activeSlot: 2) },
        codexServer: { _ in await replies.next() }))
    monitor.poll()
    await waitForPoll(monitor)

    func used(_ profile: PaneClaudeProfile?) -> [Double]? {
      guard
        case .reading(let snapshot, _, _, _)? = PaneUsageSlot.item(
          backend: .claude, claudeProfile: profile, monitor: monitor, bridgeState: .disabled)
      else { return nil }
      return snapshot.windows.map(\.usedPercentage)
    }
    XCTAssertNil(used(nil), "a profile not read yet shows nothing")
    XCTAssertEqual(used(.reported("")), [92], "unset is the active account")
    XCTAssertEqual(used(.reported("/b/sessions/1-a_example.com")), [9])
    XCTAssertNil(used(.reported("/elsewhere/.claude-work")), "an unknown profile is not guessed")
    XCTAssertNil(used(.notReported))

    XCTAssertEqual(monitor.pollFailures[.codex], "The Codex app server didn't answer in time.")
    monitor.poll()
    await waitForPoll(monitor, count: 2)
    XCTAssertNil(monitor.pollFailures[.codex], "a later poll that does not fail clears the reason")
  }
}

private actor PollCounter {
  private(set) var value = 0
  func bump() { value += 1 }
}

/// Holds every waiter until `open`.
private actor PollGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }
  func open() {
    isOpen = true
    for waiter in waiters { waiter.resume() }
    waiters.removeAll()
  }
}

/// Hands out a fixed sequence of replies, repeating the last.
private actor PollReplies<Value: Sendable> {
  private var values: [Value]
  init(_ values: [Value]) { self.values = values }
  func next() -> Value { values.count > 1 ? values.removeFirst() : values[0] }
}
