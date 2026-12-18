#if DEBUG
  import Defaults
  import Foundation
  import WorkroomDomain

  extension UITestFixture {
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
