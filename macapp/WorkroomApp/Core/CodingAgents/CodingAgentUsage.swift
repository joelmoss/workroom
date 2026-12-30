import Combine
import Defaults
import Foundation
import WorkroomDomain

/// How far past sustainable pace a window is, in three bands — the rule behind every quota bar's
/// fill colour. Lives here rather than in the view that draws it so the threshold below is
/// reachable by a test: it used to be a bare `> 15` inside `TerminalStatusBar.paceColor`, which no
/// test layer in this app can see.
enum PaceSeverity: Equatable, Sendable {
  case onPace
  case warning
  case critical
}

struct CodingAgentPace: Equatable, Sendable {
  /// Percentage points ahead of sustainable use. Negative means under pace.
  let percentagePoints: Double

  var roundedPoints: Int { Int(percentagePoints.rounded()) }
  var isOver: Bool { roundedPoints > 0 }

  /// Compares `roundedPoints`, not `percentagePoints`. `isOver` already rounds, and so does the
  /// popover's caption, so the severity step reads the same value the user is shown — comparing the
  /// raw double would colour a pace described as "15% in deficit" as critical.
  var severity: PaceSeverity {
    guard isOver else { return .onPace }
    return roundedPoints > 15 ? .critical : .warning
  }

  var accessibilityDescription: String {
    if roundedPoints == 0 { return "on sustainable pace" }
    if roundedPoints > 0 { return "\(roundedPoints)% in deficit" }
    return "\(abs(roundedPoints))% in reserve"
  }
}

struct CodingAgentQuotaWindow: Equatable, Sendable {
  let usedPercentage: Double
  let duration: TimeInterval
  let resetsAt: Date

  init(usedPercentage: Double, duration: TimeInterval, resetsAt: Date) {
    self.usedPercentage = min(max(usedPercentage, 0), 100)
    self.duration = duration
    self.resetsAt = resetsAt
  }

  func pace(at now: Date) -> CodingAgentPace {
    guard duration > 0 else { return CodingAgentPace(percentagePoints: usedPercentage) }
    let startsAt = resetsAt.addingTimeInterval(-duration)
    let elapsed = min(max(now.timeIntervalSince(startsAt) / duration, 0), 1) * 100
    return CodingAgentPace(percentagePoints: usedPercentage - elapsed)
  }

  /// Where a quota bar's pace pin sits: the point usage would have reached if it exactly tracked
  /// the window's elapsed time. Recovered from `pace(at:)` (`usedPercentage - percentagePoints`
  /// gives back that elapsed fraction) rather than computing elapsed a second time, so the pin and
  /// the pace figure beside it can never disagree.
  ///
  /// No clamp needed: `pace(at:)` already clamps its elapsed fraction to 0…100, and
  /// `used - (used - elapsed)` is `elapsed`, so the result is in range by construction. (The
  /// `duration <= 0` branch returns `usedPercentage`, which cancels to 0.)
  func sustainablePacePercentage(at now: Date) -> Double {
    usedPercentage - pace(at: now).percentagePoints
  }
}

enum CodingAgentTitleRecognition {
  /// Shell integration reports either the actual command line or the provider's own stable title.
  /// Only the first executable token is considered; wrappers and prose containing an agent name are
  /// deliberately rejected.
  static func backend(for title: String?) -> CodingAgent? {
    guard let title else { return nil }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    switch trimmed.lowercased() {
    case "claude code": return .claude
    case "codex": return .codex
    default: break
    }

    guard let first = trimmed.split(whereSeparator: \.isWhitespace).first else { return nil }
    let token = String(first).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    // Provider-owned display titles are handled exactly above. Command titles come from the shell
    // and use the real, lower-case executable name; keeping this comparison case-sensitive avoids
    // treating prose such as "Claude Code setup" as a running agent.
    let executable = (token as NSString).lastPathComponent
    switch executable {
    case "claude": return .claude
    case "codex": return .codex
    default: return nil
    }
  }
}

enum CodingAgentProcessRecognition {
  static func backend(forProcessName name: String?) -> CodingAgent? {
    guard let name else { return nil }
    switch (name as NSString).lastPathComponent.lowercased() {
    case "claude": return .claude
    case "codex": return .codex
    default: return nil
    }
  }
}

enum CodingAgentUsageDecoding {
  /// Cached `ISO8601FormatStyle`s, fractional seconds first. An `ISO8601DateFormatter` per call
  /// costs about 0.2 ms to build, against about 0.005 ms for the parse.
  private static let iso8601Fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  private static let iso8601 = Date.ISO8601FormatStyle()

  static func parseISO8601(_ value: String) -> Date? {
    (try? iso8601Fractional.parse(value)) ?? (try? iso8601.parse(value))
  }
}

/// Reads usage from CodexBar (ADR 0093). Without a dashboard source it reads and shows nothing.
@MainActor
final class CodingAgentUsageMonitor: ObservableObject {
  /// The app's one monitor. `WorkroomApp` injects it into every scene, and a detached pane's window
  /// (issue #172) injects it too — environment does not cross an `NSHostingView`, so that window has
  /// to reach the same instance by name rather than inherit it.
  static let shared = makeShared()

  private static func makeShared() -> CodingAgentUsageMonitor {
    #if DEBUG
      // Require a deliberate launch argument, never a persisted preference.
      if let fixture = UITestFixture.scheduledDashboard { return fixture.monitor() }
      let arguments = CommandLine.arguments
      if UITestFixture.fixtureFlag,
        let index = arguments.firstIndex(of: "-WorkroomDashboardOnce"),
        let path = arguments.dropFirst(index + 1).first, path.hasPrefix("/")
      {
        return CodingAgentUsageMonitor(dashboardExecutable: URL(fileURLWithPath: path))
      }
    #endif
    if let connection = CodexBarConnection.live {
      let monitor = connected(to: connection) { installation in
        await CodexBarDashboard.collect(installation: installation)
      }
      connection.start()
      return monitor
    }
    return CodingAgentUsageMonitor()
  }

  /// Keep the dashboard scheduler mounted while discovery runs, so already visible windows
  /// start collecting when a compatible installation appears.
  static func connected(
    to connection: CodexBarConnection,
    collect: @escaping @MainActor (CodexBarInstallation) async -> CodexBarDashboard?
  ) -> CodingAgentUsageMonitor {
    let source = DashboardSource(mode: .live) { [weak connection] _ in
      guard let connection, let installation = connection.installation else { return nil }
      let result = await collect(installation)
      if result == nil, !Task.isCancelled, !connection.checking {
        connection.check()
      }
      return result
    }
    let monitor = CodingAgentUsageMonitor(dashboardSource: source)
    monitor.dashboardConnection = connection
    connection.installationDidChange = { [weak monitor] _ in
      monitor?.replaceDashboardSource(source)
    }
    return monitor
  }

  @Published private(set) var usesDashboard: Bool
  @Published private(set) var dashboardFooter: DashboardFooter?
  @Published private(set) var dashboardLastCheck: DashboardSource.Check?
  private var dashboardSource: DashboardSource?
  private var dashboardConnection: CodexBarConnection?
  private var dashboardWindows: Set<UUID> = []
  private var dashboardSchedule = DashboardSchedule()
  private var dashboardAlarm: AnyCancellable?
  private var dashboardResume: AnyCancellable?
  private var pendingDashboard: DashboardSource.Pending?
  @Published private var dashboardReads = 0
  private var waitingForDashboardCapacity = false
  var schedulesDashboard: Bool { dashboardSource != nil }
  var dashboardMode: DashboardSource.Mode? { dashboardSource?.mode }
  private var dashboardVersion: SemanticVersion?
  private var oneShotDate: Date?
  var dashboardDiagnostics: DashboardDiagnostics {
    DashboardDiagnostics(
      mode: dashboardMode, version: dashboardVersion,
      installation: dashboardConnection?.installation,
      checked: dashboardLastCheck?.date ?? oneShotDate,
      loading: isPolling, footer: dashboardFooter, now: now(),
      recovery: dashboardFooter?.recovery ?? dashboardSchedule.recovery)
  }
  var canRefreshDashboard: Bool {
    dashboardAvailable && dashboardReads < 2
  }

  private var dashboardAvailable: Bool {
    if let dashboardConnection { return dashboardConnection.installation != nil }
    return schedulesDashboard && dashboardMode != .sharingDisabled
  }

  /// A read is running.
  @Published private(set) var isPolling = false
  /// Reads that finished. Not `@Published`; it lets a test wait for a read to land.
  private(set) var completedPollCount = 0

  private let now: () -> Date
  private let pollingOverride: (@MainActor () -> Bool)?
  private var pollTask: Task<Void, Never>?
  private var settingsObservation: Defaults.Observation?

  func showsWindowUsage(_ saved: Bool?) -> Bool {
    saved ?? (dashboardConnection != nil)
  }

  private func pollingEnabled() -> Bool {
    pollingOverride?() ?? showsWindowUsage(Defaults[.usageInWindowFooter])
  }

  init(
    now: @escaping () -> Date = Date.init, startAutomatically: Bool = true,
    dashboardExecutable: URL? = nil, dashboardSource: DashboardSource? = nil,
    pollingEnabled: (@MainActor () -> Bool)? = nil
  ) {
    precondition(dashboardExecutable == nil || dashboardSource == nil)
    self.now = now
    self.dashboardSource = dashboardSource
    pollingOverride = pollingEnabled
    usesDashboard = dashboardExecutable != nil || dashboardSource != nil
    if let dashboardExecutable {
      readDashboardOnce(dashboardExecutable)
    } else if dashboardSource != nil, startAutomatically {
      dashboardResume = DashboardSource.observeResume { [weak self] in
        self?.refreshDashboardIfDue()
      }
      settingsObservation = Defaults.observe(.usageInWindowFooter, options: []) {
        @Sendable [weak self] _ in
        Task { @MainActor in self?.refreshDashboardIfDue() }
      }
    }
  }

  deinit { pollTask?.cancel() }

  private func readDashboardOnce(_ executable: URL) {
    isPolling = true
    pollTask = Task { [weak self] in
      let dashboard = await CodexBarDashboard.readOnce(executable: executable)
      guard let self, !Task.isCancelled else { return }
      self.dashboardVersion = dashboard?.version
      self.oneShotDate = self.now()
      if let snapshot = dashboard?.snapshot { self.dashboardFooter = DashboardFooter(snapshot) }
      self.completedPollCount += 1
      self.pollTask = nil
      self.isPolling = false
    }
  }

  #if DEBUG
    func setSetupPreview(_ fixture: URL?) {
      guard UITestFixture.fixtureFlag, usesDashboard != (fixture != nil) else { return }
      if let fixture {
        usesDashboard = true
        readDashboardOnce(fixture)
      } else {
        cancelDashboardRead()
        dashboardFooter = nil
        dashboardVersion = nil
        oneShotDate = nil
        usesDashboard = false
      }
    }
  #endif

  /// The shared monitor outlives the last window, so fixture quit cannot rely on deinit.
  func cancelDashboardRead() {
    guard usesDashboard else { return }
    dashboardAlarm = nil
    waitingForDashboardCapacity = false
    pendingDashboard = nil
    pollTask?.cancel()
    pollTask = nil
    isPolling = false
  }

  /// Invalidate both the old account's readings and its pending requests. A one-shot fixture
  /// cannot switch collectors during the run.
  func replaceDashboardSource(_ source: DashboardSource) {
    guard schedulesDashboard else { return }
    cancelDashboardRead()
    dashboardSource = source
    dashboardFooter = nil
    dashboardSchedule = DashboardSchedule()
    dashboardVersion = nil
    dashboardLastCheck = nil
    refreshDashboardIfDue()
  }

  func setDashboardWindow(_ id: UUID, visible: Bool) {
    guard dashboardSource != nil else { return }
    if visible {
      guard dashboardWindows.insert(id).inserted else { return }
      refreshDashboardIfDue()
    } else {
      dashboardWindows.remove(id)
      requestDashboard(manual: false)
    }
  }

  func refreshDashboardIfDue(for entry: DashboardFooter.Entry.ID? = nil) {
    dashboardSchedule.refreshStale(
      in: dashboardFooter, scope: entry.map(DashboardSource.Scope.entry) ?? .all, now: now())
    requestDashboard(manual: false, entry: entry)
  }

  func refreshDashboard(for entry: DashboardFooter.Entry.ID? = nil) {
    requestDashboard(manual: true, entry: entry)
  }

  private func requestDashboard(manual: Bool, entry: DashboardFooter.Entry.ID? = nil) {
    guard let source = dashboardSource, dashboardAvailable else { return }
    guard pollingEnabled(), !dashboardWindows.isEmpty else {
      cancelDashboardRead()
      return
    }
    let current = now()
    if let pendingDashboard, current >= pendingDashboard.deadline {
      timeoutDashboard(pendingDashboard)
    }
    guard pollTask == nil else { return }
    let next = dashboardSchedule.next(filtering: source.filtering, now: current)
    let target = entry.map(DashboardSource.Scope.entry) ?? .all
    let scope = manual ? source.filtering.scope(for: target) : next.scope
    if manual, let cooldown = dashboardSchedule.cooldown(scope), cooldown > current { return }
    if !manual, next.date > current {
      dashboardAlarm = source.schedule(next.date.timeIntervalSince(current)) { [weak self] in
        self?.requestDashboard(manual: false)
      }
      return
    }
    // Permit one replacement while a cancelled source unwinds. If neither read cooperates,
    // suspend until one exits rather than leaking another task on every tick.
    guard dashboardReads < 2 else {
      waitingForDashboardCapacity = true
      return
    }
    let request = DashboardSource.Request(
      mode: source.mode, manual: manual, entry: entry, scope: scope)
    let pending = DashboardSource.Pending(request: request, started: current)
    pendingDashboard = pending
    // A task group would wait for an uncooperative poller even after cancelling it. Release the
    // monitor's slot independently; the cancelled task can never publish a late snapshot.
    dashboardAlarm = source.schedule(DashboardSource.Pending.timeout) { [weak self] in
      self?.timeoutDashboard(pending)
    }
    isPolling = true
    pollTask = Task { [weak self] in
      guard !Task.isCancelled else { return }
      self?.dashboardReads += 1
      let result = await source.read(request)
      guard let self else { return }
      dashboardReads -= 1
      if Task.isCancelled {
        if waitingForDashboardCapacity {
          waitingForDashboardCapacity = false
          requestDashboard(manual: false)
        }
        return
      }
      finishDashboard(pending, result: result, timedOut: now() >= pending.deadline)
    }
  }

  private func timeoutDashboard(_ pending: DashboardSource.Pending) {
    guard pendingDashboard?.id == pending.id else { return }
    pollTask?.cancel()
    finishDashboard(pending, result: nil, timedOut: true)
  }

  private func finishDashboard(
    _ pending: DashboardSource.Pending, result: CodexBarDashboard?, timedOut: Bool
  ) {
    guard let source = dashboardSource, pendingDashboard?.id == pending.id else { return }
    let request = pending.request
    pendingDashboard = nil
    let outcome: DashboardSource.Check.Outcome
    if timedOut {
      outcome = .timedOut
    } else if result != nil {
      outcome = .success
    } else {
      outcome = .failed
    }
    let snapshot = timedOut ? nil : result
    if let version = snapshot?.host.codexBarVersion { dashboardVersion = SemanticVersion(version) }
    var footer = snapshot.map(DashboardFooter.init) ?? dashboardFooter
    footer?.retainReadings(
      from: dashboardFooter, scope: request.scope, failed: snapshot == nil,
      stableIDs: source.stableIDs)
    let date = now()
    dashboardSchedule.record(request, result: snapshot, footer: footer, source: source, at: date)
    footer?.apply(dashboardSchedule, filtering: source.filtering)
    if let footer { dashboardFooter = footer }
    dashboardLastCheck = .init(request: request, date: date, outcome: outcome)
    completedPollCount += 1
    pollTask = nil
    isPolling = false
    requestDashboard(manual: false)
  }
}
