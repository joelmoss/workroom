import Foundation
import Observation

/// What one Agents tab keeps of itself while it is off screen or moves (#754): its grouping, its
/// collapsed groups, where it is scrolled to and its past conversations. Held by the tab's content
/// (`TabContent.agents`), so it goes wherever the tab goes: another workroom, another window, the
/// Quick Terminal or a torn-off window. A reference, as `LiveTitle` is, so the tab's view writes it
/// without republishing the tab map. Grouping and collapsed groups are saved with the tab.
@MainActor
@Observable
final class AgentsTabState {
  @ObservationIgnored var grouping: AgentsList.Grouping
  /// Nil until the tab's list first sets it: the list's own defaults (Idle and Ended folded).
  @ObservationIgnored var collapsed: Set<String>?
  /// The id of the coding agent at the top of the list.
  @ObservationIgnored var scrollAnchor: AgentSession.ID?
  /// The past conversations Ended lists, read once the tab first shows them: given, the ones its
  /// window last read (`AppStore.agentsPastSessions`), so a new tab starts from them.
  @ObservationIgnored let past: AgentsPastSessions
  /// Counts ⌘F in the tab's pane, which the tab's view answers by focusing its filter.
  private(set) var findRequests = 0

  init(
    grouping: AgentsList.Grouping = .byStatus, collapsed: Set<String>? = nil,
    past: AgentsPastSessions? = nil
  ) {
    self.grouping = grouping
    self.collapsed = collapsed
    self.past = past ?? AgentsPastSessions()
  }

  /// ⌘F (Edit ▸ Find) in the tab's pane.
  func requestFind() { findRequests += 1 }

  /// The tab's grouping and collapsed groups, as `AgentsTabView` reads and writes them.
  var layout: AgentsTabLayout {
    AgentsTabLayout(
      grouping: { [weak self] in self?.grouping ?? .byStatus },
      setGrouping: { [weak self] in self?.grouping = $0 },
      collapsed: { [weak self] in self?.collapsed },
      setCollapsed: { [weak self] in self?.collapsed = $0 })
  }
}
