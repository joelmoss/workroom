import AppKit
import Combine
import Defaults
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

  func testLiveDashboardWaitsForInstallationAndDropsRemovedAccounts() async throws {
    let window = Defaults[.usageInWindowFooter]
    let terminal = Defaults[.usageInPaneFooter]
    defer {
      Defaults[.usageInWindowFooter] = window
      Defaults[.usageInPaneFooter] = terminal
    }
    Defaults.reset(.usageInWindowFooter, .usageInPaneFooter)
    let connection = CodexBarConnection { selected, _, retry in
      guard let selected else { return .missing }
      return .found(
        .init(
          executable: selected, source: retry ? .installedApp : .runningApp,
          version: CodexBarConnection.minimum))
    }
    let snapshot = try dashboard(38)
    var reads: [URL] = []
    let monitor = CodingAgentUsageMonitor.connected(to: connection) { installation in
      reads.append(installation.executable)
      return snapshot
    }
    let id = UUID()
    monitor.setDashboardWindow(id, visible: true)
    defer { monitor.setDashboardWindow(id, visible: false) }
    XCTAssertFalse(monitor.canRefreshDashboard)
    XCTAssertFalse(monitor.isPolling)
    let cli = root.appendingPathComponent("codexbar")
    await connection.select(cli).value
    await waitForPoll(monitor)
    let report = monitor.dashboardDiagnostics
    XCTAssertEqual(report.mode, "Live")
    XCTAssertEqual(report.source, "Installed app")
    XCTAssertEqual(report.accounts, "1 available, 0 unavailable")
    XCTAssertNotNil(report.checked)
    await connection.check().value
    XCTAssertEqual(monitor.dashboardDiagnostics.source, "Running app")
    XCTAssertEqual(monitor.dashboardLastCheck?.date, report.checked)
    XCTAssertNotNil(monitor.dashboardFooter)
    await connection.select(nil).value
    XCTAssertNil(monitor.dashboardFooter)
    XCTAssertFalse(monitor.canRefreshDashboard)
    XCTAssertTrue(monitor.usesDashboard)
    XCTAssertEqual(reads, [cli])
  }

  func testDashboardWaitsForOptInWithoutChangingNativeDefaults() async throws {
    let window = Defaults[.usageInWindowFooter]
    let terminal = Defaults[.usageInPaneFooter]
    defer {
      Defaults[.usageInWindowFooter] = window
      Defaults[.usageInPaneFooter] = terminal
    }
    Defaults.reset(.usageInWindowFooter, .usageInPaneFooter)
    let native = CodingAgentUsageMonitor(startAutomatically: false)
    XCTAssertTrue(native.showsWindowUsage(Defaults[.usageInWindowFooter]))
    XCTAssertFalse(native.showsWindowUsage(false))
    let clock = DashboardClock()
    let snapshot = try dashboard(38)
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, schedule: clock.schedule) { _ in snapshot })
    let main = UUID()
    monitor.setDashboardWindow(main, visible: true)
    XCTAssertFalse(monitor.isPolling)
    XCTAssertFalse(monitor.showsWindowUsage(Defaults[.usageInWindowFooter]))
    monitor.setDashboardWindow(main, visible: false)
    Defaults[.usageInPaneFooter] = true
    monitor.setDashboardWindow(main, visible: true)
    await waitForPoll(monitor)
    XCTAssertNotNil(monitor.dashboardFooter)
    XCTAssertFalse(monitor.showsWindowUsage(Defaults[.usageInWindowFooter]))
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

  private func snapshot(_ providers: String) throws -> CodexBarDashboard {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":[\(providers)]}
      """
    return try CodexBarDashboard.decode(Data(json.utf8))
  }

  func testProfileChangeWaitsForItsOwnSuccessfulRefreshAcrossRetainedReadings() async throws {
    let saved = Defaults[.dashboardPaneLinks]
    defer { Defaults[.dashboardPaneLinks] = saved }
    Defaults[.dashboardPaneLinks] = DashboardPaneLinks()
    let clock = DashboardClock()
    let profile = try XCTUnwrap(DashboardProfile(local: .claude, directory: "/fixture/work"))
    let blue = DashboardFooter.Entry.ID(provider: "claude", account: "fixture:blue")
    let green = DashboardFooter.Entry.ID(provider: "claude", account: "fixture:green")
    func accounts(_ used: Int) throws -> CodexBarDashboard {
      try snapshot(
        """
        {"id":"claude","name":"Claude","enabled":true,"accounts":[
          {"id":"fixture:blue","active":true,"windows":[{"kind":"weekly","usedPercent":17}]},
          {"id":"fixture:green","active":false,"windows":[{"kind":"weekly","usedPercent":\(used)}]}]}
        """)
    }
    let original = try accounts(58)
    let updated = try accounts(72)
    var replies: [CodexBarDashboard?] = [original, nil, updated, updated]
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, filtering: .entry, schedule: clock.schedule) { _ in
        replies.removeFirst()
      }, pollingEnabled: { true })
    monitor.observeDashboardProfile(profile, evidence: .verified("fixture:blue"))
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    func pane() throws -> DashboardFooter.Entry? {
      let footer = try XCTUnwrap(monitor.dashboardFooter)
      return Defaults[.dashboardPaneLinks].meter(for: profile, in: footer)?.entry
    }
    XCTAssertEqual(try pane()?.id, blue)
    monitor.observeDashboardProfile(profile, evidence: .verified("fixture:green"))
    XCTAssertNil(try pane())
    await waitForPoll(monitor, count: 2)
    XCTAssertEqual(monitor.dashboardLastCheck?.request.scope, .entry(green))
    XCTAssertNil(try pane())
    monitor.refreshDashboard(for: blue)
    await waitForPoll(monitor, count: 3)
    XCTAssertNil(try pane())
    let retained = monitor.dashboardFooter?.groups.first?.entries.last
    XCTAssertEqual(retained?.windows.first?.percentage(at: clock.now), 58)
    monitor.refreshDashboard(for: green)
    await waitForPoll(monitor, count: 4)
    XCTAssertEqual(try pane()?.windows.first?.percentage(at: clock.now), 72)
  }

  func testDashboardRetainsOnlyFailedReadingsAcrossPartialAndAllErrorSnapshots() async throws {
    let clock = DashboardClock()
    let healthy = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"windows":[{"kind":"weekly","usedPercent":23}]},
        {"id":"b","active":false,"windows":[{"kind":"weekly","usedPercent":51}]}]},
      {"id":"q","name":"Q","enabled":true,"windows":[{"kind":"daily","usedPercent":4}]}
      """)
    let partial = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"error":"private@example.org"},
        {"id":"b","active":false,"windows":[{"kind":"weekly","usedPercent":72}]}]},
      {"id":"q","name":"Q","enabled":true,"error":{"kind":"network"}}
      """)
    let failed = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accountsError":"no inventory"},
      {"id":"q","name":"Q","enabled":true,"error":{"kind":"network"}}
      """)
    var replies = [healthy, partial, failed, healthy]
    let stable: Set<DashboardFooter.Entry.ID> = [
      .init(provider: "p", account: "a"), .init(provider: "p", account: "b"),
      .init(provider: "q", account: nil),
    ]
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .live, stableIDs: stable, schedule: clock.schedule) { _ in
        replies.removeFirst()
      },
      pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    func rows() -> [DashboardFooter.Entry] {
      monitor.dashboardFooter?.groups.flatMap(\.entries) ?? []
    }
    monitor.refreshDashboard()
    await waitForPoll(monitor, count: 2)
    XCTAssertEqual(rows().map(\.failed), [true, false, true])
    XCTAssertEqual(rows().map { $0.windows.first?.percentage(at: clock.now) }, [23, 72, 4])
    XCTAssertTrue(rows().last?.warning(at: clock.now)?.contains("internet connection") == true)
    monitor.refreshDashboard()
    await waitForPoll(monitor, count: 3)
    XCTAssertEqual(monitor.dashboardLastCheck?.outcome, .success)
    XCTAssertEqual(rows().map(\.failed), [true, true, true])
    XCTAssertEqual(rows().map { $0.windows.first?.percentage(at: clock.now) }, [23, 72, 4])
    monitor.refreshDashboard()
    await waitForPoll(monitor, count: 4)
    XCTAssertEqual(rows().map(\.failed), [false, false, false])
    XCTAssertEqual(monitor.dashboardFooter?.partial, false)
  }

  func testDashboardOnlyRetainsReliableReadingsAndTheirOriginalTimeUntilRecovery() async throws {
    let clock = DashboardClock()
    let measured = clock.now
    let id = "codex-managed:556BDF68-3C5F-43B2-941D-71ED2A5EE0EC"
    let healthy = try snapshot(
      """
      {"id":"codex","name":"Codex","enabled":true,"accounts":[
        {"id":"\(id)","active":true,"updatedAt":"\(measured.ISO8601Format())",
         "windows":[{"kind":"weekly","usedPercent":43}]}]},
      {"id":"claude","name":"Claude","enabled":true,"accounts":[
        {"id":"claude-swap:2","active":true,"windows":[{"kind":"weekly","usedPercent":91}]}]}
      """)
    let omitted = try snapshot(
      """
      {"id":"codex","name":"Codex","enabled":true,"accounts":[],"accountsError":"offline"},
      {"id":"claude","name":"Claude","enabled":true,"accounts":[
        {"id":"claude-swap:2","active":true,"error":"unavailable"}]}
      """)
    let failed = try snapshot(
      """
      {"id":"codex","name":"Codex","enabled":true,"accounts":[
        {"id":"\(id)","active":true,"updatedAt":"2026-10-16T19:46:45Z","error":"unavailable"}]}
      """)
    var replies: [CodexBarDashboard?] = [healthy, omitted, failed, nil, healthy]
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .live, schedule: clock.schedule) { _ in replies.removeFirst() },
      pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    for count in 2...4 {
      clock.advance(10)
      monitor.refreshDashboard()
      await waitForPoll(monitor, count: count)
      let rows = try XCTUnwrap(monitor.dashboardFooter?.groups.flatMap(\.entries))
      let saved = try XCTUnwrap(rows.first { $0.id.account == id })
      XCTAssertEqual(saved.measuredAt, measured)
      XCTAssertEqual(saved.windows.first?.percentage(at: clock.now), 43)
      XCTAssertTrue(saved.dimmed(at: clock.now))
      XCTAssertTrue(saved.warning(at: clock.now)?.contains("unavailable") == true)
      XCTAssertNil(rows.first { $0.id.account == "claude-swap:2" }?.windows.first)
    }
    monitor.refreshDashboard()
    await waitForPoll(monitor, count: 5)
    let recovered = try XCTUnwrap(monitor.dashboardFooter?.groups.first?.entries.first)
    XCTAssertFalse(recovered.dimmed(at: clock.now))
    XCTAssertNil(recovered.warning(at: clock.now))
    monitor.replaceDashboardSource(.init(mode: .cached, schedule: clock.schedule) { _ in failed })
    await waitForPoll(monitor, count: 6)
    XCTAssertNil(monitor.dashboardFooter?.groups.first?.entries.first?.windows.first)
  }

  func testDashboardRetriesAllErrorsWithCappedBackoffAndResetsOnSuccess() async throws {
    let clock = DashboardClock()
    let failed = try snapshot(
      """
      {"id":"codex","name":"Codex","enabled":true,"error":{"kind":"network"}}
      """)
    let healthy = try dashboard(15)
    var checks = 0
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, schedule: clock.schedule) { _ in
        checks += 1
        return checks == 7 ? healthy : failed
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    for (index, minutes) in [3, 6, 12, 24, 30, 30, 1, 3].enumerated() {
      clock.advance(TimeInterval(minutes * 60 - 1))
      monitor.refreshDashboardIfDue()
      XCTAssertFalse(monitor.isPolling)
      clock.advance(1)
      await waitForPoll(monitor, count: index + 2)
    }
  }

  func testStaleDetailsAndUpcomingResetRefreshOnceEvenWithAnUnchangedSnapshot() async throws {
    let clock = DashboardClock()
    let id = DashboardFooter.Entry.ID(provider: "p", account: "a")
    let measured = clock.now.addingTimeInterval(-350).ISO8601Format()
    let reset = clock.now.addingTimeInterval(25).ISO8601Format()
    let reading = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"updatedAt":"\(measured)","windows":[
          {"kind":"session","usedPercent":20,"resetAt":"\(reset)"}]}]}
      """)
    var scopes: [DashboardSource.Scope] = []
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .live, filtering: .entry, schedule: clock.schedule) { request in
        scopes.append(request.scope)
        XCTAssertFalse(request.manual)
        return reading
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    let opened = try XCTUnwrap(monitor.dashboardDetailActions.opened)
    clock.advance(10)
    opened(id)
    await waitForPoll(monitor, count: 2)
    clock.advance(14)
    XCTAssertFalse(monitor.isPolling)
    clock.advance(1)
    await waitForPoll(monitor, count: 3)
    clock.advance(1)
    XCTAssertFalse(monitor.isPolling)
    XCTAssertEqual(scopes, [.all, .entry(id), .entry(id)])
  }

  func testScopedReadsCannotPostponeInventoryDuringAnAccountOutage() async throws {
    let clock = DashboardClock()
    let b = DashboardFooter.Entry.ID(provider: "p", account: "b")
    let outage = """
      {"id":"a","active":true,"error":"offline"},
      {"id":"b","active":false,"windows":[{"kind":"weekly","usedPercent":51}]}
      """
    let initial = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[\(outage)]}
      """)
    let expanded = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[\(outage),
        {"id":"c","active":false,"windows":[{"kind":"weekly","usedPercent":18}]}]}
      """)
    var scopes: [DashboardSource.Scope] = []
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, filtering: .entry, schedule: clock.schedule) {
        request in
        scopes.append(request.scope)
        return scopes.count == 1 ? initial : expanded
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    clock.advance(60)
    await waitForPoll(monitor, count: 2)
    clock.advance(90)
    await waitForPoll(monitor, count: 3)
    XCTAssertEqual(monitor.dashboardFooter?.groups.first?.entries.count, 2)
    clock.advance(30)
    await waitForPoll(monitor, count: 4)
    XCTAssertEqual(scopes, [.all, .entry(b), .entry(b), .all])
    XCTAssertEqual(
      monitor.dashboardFooter?.groups.first?.entries.map(\.failed), [true, false, false])
  }

  func testNewFailureRetriesIndependentlyWithoutStarvingInventory() async throws {
    let clock = DashboardClock()
    let b = DashboardFooter.Entry.ID(provider: "p", account: "b")
    let first = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"error":"offline"}]}
      """)
    let both = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"error":"offline"},
        {"id":"b","active":false,"error":"offline"}]}
      """)
    var scopes: [DashboardSource.Scope] = []
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, filtering: .entry, schedule: clock.schedule) {
        request in
        scopes.append(request.scope)
        return scopes.count < 5 ? first : both
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    for (index, minutes) in [3, 6, 12, 24].enumerated() {
      clock.advance(TimeInterval(minutes * 60))
      await waitForPoll(monitor, count: index + 2)
    }
    // A is now backing off for 30 minutes. B has only just failed for the first time.
    for (index, minutes) in [3, 6, 12].enumerated() {
      clock.advance(TimeInterval(minutes * 60 - 1))
      XCTAssertFalse(monitor.isPolling)
      clock.advance(1)
      await waitForPoll(monitor, count: index + 6)
      XCTAssertEqual(scopes.last, .entry(b))
    }
    // B's next retry is at minute 45, but inventory must still run at minute 30.
    clock.advance(9 * 60)
    await waitForPoll(monitor, count: 9)
    XCTAssertEqual(scopes.last, .all)
  }

  func testBroadReadExtendsCooldownWithoutCountingAnIncidentalFailure() async throws {
    let deadline = now.addingTimeInterval(40 * 60)
    let mixed = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"error":{"kind":"network"}},
      {"id":"q","name":"Q","enabled":true,"windows":[{"kind":"daily","usedPercent":5}]}
      """)
    let failed = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"error":{"kind":"network"}}
      """)
    var schedule = DashboardSchedule()
    let request = DashboardSource.Request(mode: .cached, manual: false, entry: nil, scope: .all)
    func record(_ result: CodexBarDashboard, at date: Date, retryAfter: Date? = nil) {
      let source = DashboardSource(
        mode: .cached, failure: { _ in .init(reason: .offline, retryAfter: retryAfter) },
        read: { _ in result })
      schedule.record(
        request, result: result, footer: DashboardFooter(result), source: source, at: date)
    }
    record(mixed, at: now)
    let siblingDue = now.addingTimeInterval(60)
    XCTAssertEqual(schedule.next(filtering: .none, now: now).date, siblingDue)
    record(mixed, at: siblingDue, retryAfter: deadline)
    XCTAssertEqual(schedule.cooldown(.provider("p")), deadline)
    XCTAssertEqual(schedule.next(filtering: .none, now: siblingDue).date, deadline)
    record(failed, at: deadline)
    XCTAssertEqual(
      schedule.next(filtering: .none, now: deadline).date, deadline.addingTimeInterval(6 * 60))
  }

  func testOpeningStaleDetailsAndResetCannotBypassProviderCooldown() async throws {
    let clock = DashboardClock()
    let id = DashboardFooter.Entry.ID(provider: "p", account: "a")
    let measured = clock.now.addingTimeInterval(-360).ISO8601Format()
    let reset = clock.now.addingTimeInterval(20).ISO8601Format()
    let deadline = clock.now.addingTimeInterval(240)
    let reading = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accountsError":"offline","accounts":[
        {"id":"a","active":true,"updatedAt":"\(measured)","windows":[
          {"kind":"session","usedPercent":20,"resetAt":"\(reset)"}]}]}
      """)
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(
        mode: .cached, filtering: .entry, schedule: clock.schedule,
        failure: { _ in .init(reason: .offline, retryAfter: deadline) }
      ) { _ in reading }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    let opened = try XCTUnwrap(monitor.dashboardDetailActions.opened)
    opened(id)
    clock.advance(20)
    XCTAssertFalse(monitor.isPolling)
    clock.advance(219)
    XCTAssertFalse(monitor.isPolling)
    clock.advance(1)
    await waitForPoll(monitor, count: 2)
    XCTAssertEqual(monitor.dashboardLastCheck?.date, deadline)
    XCTAssertFalse(monitor.isPolling)
  }

  func testDashboardScopesRetriesAndHonoursDeadlinesEvenForManualRefresh() async throws {
    let clock = DashboardClock()
    let a = DashboardFooter.Entry.ID(provider: "p", account: "a")
    let b = DashboardFooter.Entry.ID(provider: "p", account: "b")
    let initial = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"error":"private@example.org"},
        {"id":"b","active":false,"windows":[{"kind":"weekly","usedPercent":51}]}]}
      """)
    let sibling = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"b","active":false,"windows":[{"kind":"weekly","usedPercent":68}]}]}
      """)
    let recovered = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[
        {"id":"a","active":true,"windows":[{"kind":"weekly","usedPercent":9}]},
        {"id":"b","active":false,"windows":[{"kind":"weekly","usedPercent":68}]}]}
      """)
    var scopes: [DashboardSource.Scope] = []
    let deadline = clock.now.addingTimeInterval(240)
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(
        mode: .cached, filtering: .entry, schedule: clock.schedule,
        failure: { _ in .init(reason: .authentication, retryAfter: deadline) }
      ) { request in
        scopes.append(request.scope)
        if scopes.count == 1 { return initial }
        return request.scope == .all ? recovered : sibling
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    monitor.refreshDashboard(for: a)
    XCTAssertFalse(monitor.isPolling)
    clock.advance(60)
    await waitForPoll(monitor, count: 2)
    let rows = try XCTUnwrap(monitor.dashboardFooter?.groups.first?.entries)
    XCTAssertEqual(rows.map(\.failed), [true, false])
    XCTAssertEqual(rows.last?.windows.first?.percentage(at: clock.now), 68)
    XCTAssertTrue(rows.first?.warning(at: clock.now)?.contains("Sign in") == true)
    clock.advance(179)
    await waitForPoll(monitor, count: 3)
    monitor.refreshDashboard(for: a)
    XCTAssertFalse(monitor.isPolling)
    clock.advance(1)
    await waitForPoll(monitor, count: 4)
    XCTAssertEqual(scopes, [.all, .entry(b), .entry(b), .all])
    XCTAssertEqual(monitor.dashboardFooter?.partial, false)
    XCTAssertEqual(monitor.dashboardFooter?.groups.first?.entries.map(\.failed), [false, false])
  }

  func testDashboardDiagnosticsOnlyCopySafeFieldsAndDistinguishMissingInventory() async throws {
    let clock = DashboardClock()
    let mixed = try CodexBarDashboard.decode(
      Data(
        """
        {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z",
         "host":{"codexBarVersion":"0.87.0-token+private"},"providers":[
          {"id":"p","name":"Private","enabled":true,"source":"/Users/me",
           "accounts":[{"id":"private@example.org","active":true,"error":"Bearer token"},
                       {"id":"b","active":false,"windows":[{"kind":"daily","usedPercent":31}]}]}]}
        """.utf8))
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(mode: .cached, schedule: clock.schedule) { _ in mixed },
      pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    XCTAssertEqual(
      monitor.dashboardDiagnostics.text,
      """
      Connection: Partial
      Source: Synthetic dashboard
      Version: 0.87.0
      Mode: Cached
      Last check: \(clock.now.ISO8601Format())
      Accounts: 1 available, 1 unavailable
      """)
    let missing = try snapshot(
      """
      {"id":"p","name":"P","enabled":true}
      """)
    monitor.replaceDashboardSource(.init(mode: .cached, schedule: clock.schedule) { _ in missing })
    await waitForPoll(monitor, count: 2)
    XCTAssertTrue(monitor.dashboardDiagnostics.text.contains("Accounts: Inventory unavailable"))
    let empty = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"accounts":[]}
      """)
    monitor.replaceDashboardSource(.init(mode: .cached, schedule: clock.schedule) { _ in empty })
    await waitForPoll(monitor, count: 3)
    XCTAssertTrue(
      monitor.dashboardDiagnostics.text.contains("Accounts: 0 available, 0 unavailable"))
    monitor.replaceDashboardSource(
      .init(mode: .sharingDisabled) { _ in
        XCTFail("Disabled sharing must never collect")
        return nil
      })
    XCTAssertTrue(monitor.dashboardDiagnostics.guidance?.contains("sharing") == true)
  }

  func testProviderCooldownBlocksBroaderRequestsButOtherProvidersContinue() async throws {
    let clock = DashboardClock()
    let initial = try snapshot(
      """
      {"id":"p","name":"P","enabled":true,"error":{"kind":"network"}},
      {"id":"codex","name":"Codex","enabled":true,"windows":[{"kind":"daily","usedPercent":5}]}
      """)
    let healthy = try dashboard(13)
    let deadline = clock.now.addingTimeInterval(600)
    var scopes: [DashboardSource.Scope] = []
    let monitor = CodingAgentUsageMonitor(
      now: { clock.now }, startAutomatically: false,
      dashboardSource: .init(
        mode: .live, filtering: .provider, schedule: clock.schedule,
        failure: { _ in .init(reason: .offline, retryAfter: deadline) }
      ) { request in
        scopes.append(request.scope)
        return scopes.count == 1 ? initial : healthy
      }, pollingEnabled: { true })
    monitor.setDashboardWindow(UUID(), visible: true)
    await waitForPoll(monitor)
    monitor.refreshDashboard()
    XCTAssertFalse(monitor.isPolling)
    clock.advance(180)
    await waitForPoll(monitor, count: 2)
    XCTAssertEqual(scopes, [.all, .provider("codex")])
    XCTAssertTrue(monitor.dashboardDiagnostics.guidance?.contains("internet connection") == true)
    XCTAssertEqual(monitor.dashboardFooter?.partial, true)
    monitor.refreshDashboard(for: .init(provider: "codex", account: nil))
    XCTAssertTrue(monitor.isPolling)
    await waitForPoll(monitor, count: 3)
    XCTAssertEqual(scopes.last, .provider("codex"))
  }

  func testHungManualDashboardRefreshTimesOutAndCannotOverwriteTheNextReading() async throws {
    let clock = DashboardClock()
    let id = "codex-managed:84A73458-CF7F-4B22-A1AE-E469F505BFB5"
    func readingSnapshot(_ used: Int) throws -> CodexBarDashboard {
      try snapshot(
        """
        {"id":"codex","name":"Codex","enabled":true,"accounts":[
          {"id":"\(id)","active":true,"updatedAt":"\(clock.now.ISO8601Format())",
           "windows":[{"kind":"weekly","usedPercent":\(used)}]}]}
        """)
    }
    let first = try readingSnapshot(22)
    let next = try readingSnapshot(55)
    let entry = DashboardFooter.Entry.ID(provider: "codex", account: id)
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
    let retained = try XCTUnwrap(monitor.dashboardFooter?.groups.first?.entries.first)
    XCTAssertTrue(retained.dimmed(at: clock.now))
    XCTAssertTrue(retained.warning(at: clock.now)?.contains("unavailable") == true)
    monitor.refreshDashboard()
    await waitForPoll(monitor, count: 3)
    hung?.resume()
    await waitFor("obsolete poll to return") { cancelled }
    XCTAssertEqual(requests, [false, true, true])
    XCTAssertEqual(reading(), 55)
    let recovered = try XCTUnwrap(monitor.dashboardFooter?.groups.first?.entries.first)
    XCTAssertFalse(recovered.dimmed(at: clock.now))
    XCTAssertNil(recovered.warning(at: clock.now))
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
