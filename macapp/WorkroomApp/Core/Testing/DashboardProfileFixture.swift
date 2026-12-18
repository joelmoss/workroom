#if DEBUG
  import Defaults
  import Foundation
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

    /// Seed confirmed foreground reports directly, without launching Claude or probing a shell.
    @MainActor static func seedDashboardProfiles(in panes: TerminalPanes, target: TerminalTarget) {
      guard fixtureFlag, ProcessInfo.processInfo.environment["WR_DASHBOARD_FIXTURE"] == "profiles",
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
        state.activeCodingAgentBackend = .claude
        state.claudeProfile = .reported(index == 0 ? "" : "/fixture/.claude")
        var tab = original
        tab.content = .terminal(state)
        panes.replace(tab, for: target)
      }
    }
  }
#endif
