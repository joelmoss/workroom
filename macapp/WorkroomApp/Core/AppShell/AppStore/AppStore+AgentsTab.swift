import Foundation
import SwiftUI
import WorkroomDomain

/// The Agents tab (#754): a window destination that is no terminal, selected as `SidebarID.agents`
/// so that going anywhere else leaves it as selecting any other target does. It and the sidebar's
/// Agents view exist only while Settings ▸ Labs ▸ Agents is on.
extension AppStore {
  /// Whether the main area shows the Agents tab.
  var showsAgentsTab: Bool { selectedTargetID == .agents }

  /// The place the window showed before the Agents tab, still there: what Back goes to, and what
  /// the saved session names as its selection, for a launch with the lab off.
  var placeBeforeAgentsTab: SidebarID? {
    previousLiveLocation(excluding: .agents, closing: [])?.target
  }

  /// ⇧⌘A, Go ▸ Agents and the Agents view's Overview row: the Agents tab in the main area, and the
  /// sidebar's Agents view. Recorded in back/forward history as a place of its own. A no-op while
  /// the lab is off.
  func showAgentsTab() {
    guard agentsLab.isOn else { return }
    if selectedTargetID != .agents { selectedTargetID = .agents }
    showSidebarView(.agents)
  }

  /// The lab was turned on or off. Off, everything of it leaves this window at once: the Agents view
  /// falls back to Open Tabs, the Agents tab goes back to the place before it (nothing, with no such
  /// place), and its entries leave the history.
  func agentsLabDidChange() {
    guard !agentsLab.isOn else { return }
    pendingRestoreAgentsTab = false
    if sidebarView == .agents { sidebarView = .open }
    // Pruned first, so Back from where the tab was is the place before it.
    history.prune(removing: [NavLocation.agentsTabID])
    hideAgentsTab()
  }

  /// Leaves the Agents tab for the place before it, as Back does (nothing, with no such place).
  /// The sidebar keeps its view. A no-op when the tab isn't showing.
  func hideAgentsTab() {
    guard showsAgentsTab else { return }
    navigateBack()
    if showsAgentsTab { selectedTargetID = nil }
  }

  /// The rail's Agents button: shows the tab (`showAgentsTab`), or, while it shows, leaves it
  /// (`hideAgentsTab`). ⇧⌘A, Go ▸ Agents and the Overview row only show it.
  func toggleAgentsTab() {
    if showsAgentsTab { hideAgentsTab() } else { showAgentsTab() }
  }

  /// Follows the lab for every window, and for the shortcuts it adds: started once, at launch.
  static func followAgentsLab(_ lab: AgentsLab = .shared) {
    Task { @MainActor in
      for await on in lab.updates() {
        Shortcuts.shared.setAgentsLab(on)
        for store in WindowRegistry.shared.allStores { store.agentsLabDidChange() }
      }
    }
  }

  /// The Agents tab's scroll position, for `AgentsTabView` to keep across leaving it and coming
  /// back (`\.agentsTabScrollPosition`).
  var agentsTabScrollPosition: Binding<AgentSession.ID?> {
    Binding(
      get: { [weak self] in self?.agentsTabScrollAnchor },
      set: { [weak self] in self?.agentsTabScrollAnchor = $0 })
  }
}

extension AppStore {
  /// The Agents tab's grouping and collapsed groups, which the window keeps while the tab is left
  /// (`\.agentsTabLayout`).
  var agentsTabLayout: AgentsTabLayout {
    AgentsTabLayout(
      grouping: { [weak self] in self?.agentsTabGrouping ?? .byStatus },
      setGrouping: { [weak self] in self?.agentsTabGrouping = $0 },
      collapsed: { [weak self] in self?.agentsTabCollapsed },
      setCollapsed: { [weak self] in self?.agentsTabCollapsed = $0 })
  }
}

/// Where a window keeps its Agents tab's grouping and collapsed groups, so leaving the tab and
/// coming back finds them as they were. `.transient` outside a window: nothing is kept.
struct AgentsTabLayout {
  let grouping: @MainActor () -> AgentsList.Grouping
  let setGrouping: @MainActor (AgentsList.Grouping) -> Void
  let collapsed: @MainActor () -> Set<String>?
  let setCollapsed: @MainActor (Set<String>) -> Void

  static let transient = AgentsTabLayout(
    grouping: { .byStatus }, setGrouping: { _ in }, collapsed: { nil }, setCollapsed: { _ in })
}

extension EnvironmentValues {
  /// The window's keeping of its Agents tab's grouping and collapsed groups.
  @Entry var agentsTabLayout: AgentsTabLayout = .transient

  /// The window's Agents tab's past conversations, which it keeps while the tab is left; nil
  /// outside a window, where the tab keeps its own.
  @Entry var agentsPastSessions: AgentsPastSessions? = nil

  /// Where the window's Agents tab is scrolled to: the id of the coding agent at the top of its
  /// list. The tab hands it to `.scrollPosition(id:)` over its rows, so going back to the tab (⌘[
  /// from a terminal) lands where it was. The window keeps it; `.constant(nil)` outside a window.
  @Entry var agentsTabScrollPosition: Binding<AgentSession.ID?> = .constant(nil)
}
