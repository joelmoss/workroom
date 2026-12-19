import Defaults
import DesignSystem
import SwiftUI

/// Everything in the Quick Terminal's window: a workroom's own terminals view (tab strip, pane
/// tree, title bars, footers) over its one target, with the strip where the titlebar would be.
struct QuickTerminalContent: View {
  let host: QuickTerminalHost
  /// Read here so a changed "Opens in" applies to the next tab, not only the next window.
  @Default(.newTerminalDirectory) private var directory
  var body: some View {
    let _ = directory
    WorkroomTerminalsView(target: host.target, panes: host.terminals)
      // Clear of the window's rounded corners: the first tab and the panes' bottoms touched them.
      .padding(8)
      // Toasts while it is the front window (#573 D2). `.pointerStyle`: the arrow over a toast,
      // not a terminal's cursor rect beneath it (#466).
      .overlay(alignment: .bottomTrailing) {
        ToastStackAdapter().pointerStyle(.default).padding(Spacing.m)
      }
      // Go to File's box (#903), over the panel's terminals at its top centre.
      .overlay(alignment: .top) { GoToFileSlot().pointerStyle(.default).padding(.top, 32) }
      .overlay(alignment: .top) { FindInWorkroomSlot().pointerStyle(.default).padding(.top, 32) }
      // `.ground`, as under the main window's panes: under Glass each pane and the strip carry their
      // own tint, so this draws nothing (#731).
      .background(ThemeFill.ground)
      // The tab strip takes the titlebar's place; without this the hosting view insets everything
      // below the (hidden) titlebar and leaves an empty strip above the tabs.
      .ignoresSafeArea()
      // The window follows Glass like the main window (#731). Its title bar is already chrome-less
      // (`QuickTerminalController.createWindow`), and the tab strip covers that strip, so the
      // window leaves it untinted.
      .modifier(GlassWindowRoot(titlebar: .hidden))
  }
}

extension View {
  /// The environment the Quick Terminal's window gives its content, as a detached pane's window
  /// gives its pane (`detachedPaneEnvironment`): the theme root, the pane host and every environment
  /// object a pane view can reach. `DetachedPaneEnvironmentTests` checks it against the views'
  /// declarations, so a pane view that wants a new one fails a test, not the window.
  ///
  /// No `WorkroomLifecycle`: only the main window's views read it, and this target is no workroom.
  func quickTerminalEnvironment(host: QuickTerminalHost) -> some View {
    self
      .themeTokensRoot()
      .environment(\.isQuickTerminal, true)
      .quickTerminalPaneEnvironment(host: host)
  }

  /// What a pane of the Quick Terminal's needs wherever it is shown: its panel, or a window of its
  /// own once popped out, which is no panel to drag along the screen's edges.
  func quickTerminalPaneEnvironment(host: QuickTerminalHost) -> some View {
    self
      .dashboardVisibility(CodingAgentUsageMonitor.shared)
      .paneHost(host)
      .environmentObject(host.modals)
      .environmentObject(host.runCommand)
      .environmentObject(host.notifications)
      .environmentObject(host.terminals.codingAgentManager)
      .environmentObject(CodingAgentUsageMonitor.shared)
      .environmentObject(ClaudeUsageBridge.shared)
  }
}
