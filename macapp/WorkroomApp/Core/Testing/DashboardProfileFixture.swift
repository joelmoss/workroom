#if DEBUG
  import Combine
  import Defaults
  import Foundation
  import Observation
  import WorkroomDomain

  extension UITestFixture {
    /// A separate settings fixture, with no foreground reports. Keep the profile and its login
    /// independent of the dashboard's selected cswap slot. No access to the user's files.
    @MainActor static func dashboardAssociations() -> DashboardPaneReadings {
      var readings = DashboardPaneReadings()
      guard fixtureFlag, let scenario = ProcessInfo.processInfo.environment["WR_DASHBOARD_FIXTURE"],
        ["associations", "changed", "missing"].contains(scenario),
        let custom = DashboardProfile(local: .claude, directory: "/fixture/work"),
        let standard = DashboardProfile(local: .claude, directory: "")
      else { return readings }
      var links = Defaults[.dashboardPaneLinks]
      if CommandLine.arguments.contains("-WorkroomUITestResetDashboardLinks") {
        links = DashboardPaneLinks()
      }
      readings.observe(.verified("fixture:blue"), for: custom, links: &links)
      if scenario == "changed" {
        readings.observe(.verified("fixture:green"), for: standard, links: &links)
      } else if scenario == "missing" {
        readings.observe(.missing, for: standard, links: &links)
      }
      Defaults[.dashboardPaneLinks] = links
      return readings
    }

    @MainActor static let scheduledDashboard: ScheduledDashboardFixture? = {
      let arguments = CommandLine.arguments
      guard fixtureFlag, let index = arguments.firstIndex(of: "-WorkroomUITestScheduledDashboard"),
        arguments.dropFirst(index + 1).first == "1",
        usageCodingAgentTitle == nil, usageSnapshot == nil
      else { return nil }
      return ScheduledDashboardFixture()
    }()

    /// Seed confirmed foreground reports directly, without launching an agent or probing a shell.
    @MainActor static func seedDashboardProfiles(in panes: TerminalPanes, target: TerminalTarget) {
      guard fixtureFlag, let scenario = ProcessInfo.processInfo.environment["WR_DASHBOARD_FIXTURE"],
        ["profiles", "codex-profiles"].contains(scenario),
        CodingAgentUsageMonitor.shared.usesDashboard
      else { return }
      if target.id != .quickTerminal {
        if CommandLine.arguments.contains("-WorkroomUITestResetDashboardLinks") {
          Defaults[.dashboardPaneLinks] = DashboardPaneLinks()
        }
        // Keep both status bars wide enough for the optional meter beside the fixture's long cwd.
        panes.splitFocusedPane(for: target, edge: .bottom)
      }
      for (index, original) in panes.tabs(for: target).prefix(2).enumerated() {
        guard var state = original.terminal else { continue }
        let backend: CodingAgent = scenario == "codex-profiles" ? .codex : .claude
        state.confirmAgent(backend, profile: index == 0 ? "" : "/fixture/.\(backend.rawValue)")
        var tab = original
        tab.content = .terminal(state)
        panes.replace(tab, for: target)
      }
    }
  }

  /// Drive the monitor's actual alarms without racing XCUITest against a timer. Start four minutes
  /// behind the view clock so both the initial reading and the three-minute retry are in the past.
  @MainActor
  @Observable
  final class ScheduledDashboardFixture {
    private var now = Date().addingTimeInterval(-240)
    private var alarms: [UUID: (Date, @MainActor () -> Void)] = [:]
    private let failure = AsyncStream<Void>.makeStream()
    private(set) var requests = 0
    var paused: Bool { alarms.isEmpty }

    func monitor() -> CodingAgentUsageMonitor {
      let source = DashboardSource(
        mode: .cached, filtering: .entry,
        stableIDs: [.init(provider: "codex", account: "fixture:blue")],
        schedule: schedule, failure: { _ in .init(reason: .offline) }, read: read)
      return CodingAgentUsageMonitor(now: { self.now }, dashboardSource: source)
    }

    private func schedule(after delay: TimeInterval, fire: @escaping @MainActor () -> Void)
      -> AnyCancellable
    {
      let id = UUID()
      alarms[id] = (now.addingTimeInterval(delay), fire)
      return AnyCancellable { [weak self] in self?.alarms[id] = nil }
    }

    func advance() {
      guard let alarm = alarms.values.min(by: { $0.0 < $1.0 }) else {
        now.addTimeInterval(60)
        return
      }
      now = alarm.0
      alarm.1()
    }

    func failRequest() {
      failure.continuation.yield(())
    }

    private func read(_ request: DashboardSource.Request) async -> CodexBarDashboard? {
      requests += 1
      if request.manual {
        var iterator = failure.stream.makeAsyncIterator()
        _ = await iterator.next()
        return nil
      }
      let date = now.ISO8601Format()
      let json = """
        {"schemaVersion":1,"generatedAt":"\(date)","host":{"codexBarVersion":"0.87.0"},
         "providers":[{"id":"codex","name":"Codex","enabled":true,"accounts":[
           {"id":"fixture:blue","active":true,"updatedAt":"\(date)",
            "windows":[{"kind":"session","usedPercent":\(requests == 1 ? 27 : 64)}]}]}]}
        """
      return try? CodexBarDashboard.decode(Data(json.utf8))
    }
  }
#endif
