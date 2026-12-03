import Foundation
import SwiftUI
import WorkroomDomain

/// The Agents tab (#754): a tab like any other (`TabContent.agents`), listing every coding agent.
/// A window holds at most one, wherever it is: in a workroom's strip, in a split, popped out, or
/// standalone in the title bar, where it is a standalone entry of its own (ADR 0077) that the
/// sidebar lists as one Agents row with every other window's. It and the sidebar's Agents view
/// exist only while Settings ▸ Labs ▸ Agents is on.
extension AppStore {
  /// Whether the window's selected target shows its Agents tab as its focused tab: what the
  /// Overview row and the rail's Agents button show selected.
  var showsAgentsTab: Bool {
    guard let target = selectedTarget else { return false }
    return terminals.focusedTab(for: target)?.content.agentsState != nil
  }

  /// Whether `targetID` is this window's standalone Agents tab's: a standalone entry it holds its
  /// Agents tab in.
  func isAgentsStandalone(_ targetID: TargetID) -> Bool {
    guard case .standalone = targetID else { return false }
    return terminals.holdsAgentsTab(targetID)
  }

  /// ⇧⌘A, Go ▸ Agents, the rail's Agents button, the Agents view's Overview row and the sidebar's
  /// Agents row: this window's Agents tab, focused wherever it is (raised in its own window when
  /// popped out). With none, a new one, standalone in the title bar, listed with the Agents row,
  /// else just after the Quick Terminal. Recorded in back/forward history as focusing any tab is.
  /// Does nothing while it is already the focused tab, and while the lab is off. The sidebar keeps
  /// its view.
  func showAgentsTab() {
    guard agentsLab.isOn else { return }
    if let held = terminals.agentsTab {
      guard !showsAgentsTab || terminals.detachedTabIDs.contains(held.tabID) else { return }
      revealTerminal(held.tabID, inTarget: held.targetID)
      return
    }
    let id = terminalsSection.addStandalone(after: terminalsSection.agentsAnchor)
    guard let sid = id.sidebarID, let target = target(for: sid) else { return }
    selectedTargetID = sid
    // From the past conversations the window's last Agents tab read, which its sidebar still shows.
    terminals.addAgentsTab(for: target, state: AgentsTabState(past: agentsPastSessions))
    refreshSelectionHasTabs()
    markSessionDirty()
  }

  /// The lab was turned on or off. Off, everything of it leaves this window at once: the Agents view
  /// falls back to Open Tabs, and its Agents tab closes, wherever it is.
  func agentsLabDidChange() {
    guard !agentsLab.isOn else { return }
    pendingRestoreAgentsTab = false
    if sidebarView == .agents { sidebarView = .open }
    closeAgentsTabs(keeping: nil)
  }

  /// Closes this window's Agents tabs but `kept`: what keeps it to one when a move or a restore
  /// lands a second (the tab that came last is kept), and what the lab going off does (none kept).
  func closeAgentsTabs(keeping kept: TerminalTab.ID?) {
    for held in terminals.agentsTabs where held.tabID != kept {
      guard let target = terminalTarget(forID: held.targetID) else { continue }
      terminals.closeTab(held.tabID, for: target)
    }
  }

  /// Follows the lab for every window, and for the shortcuts it adds: started once, at launch.
  static func followAgentsLab(_ lab: AgentsLab = .shared) {
    Task { @MainActor in
      for await on in lab.updates() {
        Shortcuts.shared.setAgentsLab(on)
        for store in WindowRegistry.shared.allStores { store.agentsLabDidChange() }
        (TerminalsSection.shared.quickTerminalHolder as? QuickTerminalHost)?
          .agentsLabDidChange(on)
      }
    }
  }
}

/// Where an Agents tab keeps its grouping and collapsed groups, so leaving the tab and coming back
/// finds them as they were (`AgentsTabState.layout`).
struct AgentsTabLayout {
  let grouping: @MainActor () -> AgentsList.Grouping
  let setGrouping: @MainActor (AgentsList.Grouping) -> Void
  let collapsed: @MainActor () -> Set<String>?
  let setCollapsed: @MainActor (Set<String>) -> Void
}
