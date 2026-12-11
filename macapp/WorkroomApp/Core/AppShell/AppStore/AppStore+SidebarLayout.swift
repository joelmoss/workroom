import Foundation
import WorkroomDomain

/// The Agents feature's one glyph (owner, 2026-11-28): the switcher's Agents tab, the Overview row,
/// the title bar's Agents button, the empty states and the menu bar's Show All Agents…. The inline
/// `sparkles` that marks a terminal running a coding agent is another thing, and stays.
enum AgentsIcon {
  static let systemImage = "sparkles.rectangle.stack"
}

/// What the sidebar shows under its switcher (ADR 0083): one view at a time, this window's Open
/// view (its workroom tabs, #819), the Projects view (the project tree), or, while Agents is on in
/// Settings ▸ Labs, the Agents view (every coding agent, #754).
enum SidebarView: String, CaseIterable, Sendable {
  case open
  case projects
  case agents

  /// Its name, on its View ▸ Sidebar item and spoken for its tab, which shows only its glyph. Not
  /// "Open" alone, which reads as a verb.
  var title: String {
    switch self {
    case .open: "Open Tabs"
    case .projects: "Projects"
    case .agents: "Agents"
    }
  }

  /// Its tab's tooltip.
  var help: String {
    switch self {
    case .open: "Open Tabs: the workrooms and terminals open in this window"
    case .projects: "Projects: every project and its workrooms"
    case .agents: "Agents: every coding agent, in every window and on every host"
    }
  }

  /// Its tab's glyph. One weight for all three (the switcher sets it).
  var systemImage: String {
    switch self {
    case .open: "terminal"
    case .projects: "square.grid.2x2"
    case .agents: AgentsIcon.systemImage
    }
  }

  /// Its tab's accessibility identifier.
  var identifier: String { "sidebar.view.\(rawValue)" }

  /// Whether it exists: the Agents view only while Agents is on in Settings ▸ Labs.
  func isAvailable(agentsLab: Bool) -> Bool { self != .agents || agentsLab }

  /// The views the switcher shows, in its order.
  static func available(agentsLab: Bool) -> [SidebarView] {
    allCases.filter { $0.isAvailable(agentsLab: agentsLab) }
  }
}

/// Which view the sidebar shows, and whether the one it hides needs the user. The selection is
/// this window's own and is saved with its session (`WindowSession.sidebarView`), as its Open
/// rows' folds are.
extension AppStore {
  /// The views this window's switcher has now.
  var availableSidebarViews: [SidebarView] { SidebarView.available(agentsLab: agentsLab.isOn) }

  /// Show `view` in the sidebar, as its tab does. A no-op when it shows already, or when it
  /// doesn't exist (the Agents view with the lab off).
  func selectSidebarView(_ view: SidebarView) {
    guard sidebarView != view, view.isAvailable(agentsLab: agentsLab.isOn) else { return }
    sidebarView = view
  }

  /// View ▸ Sidebar's Open Tabs / Projects / Agents: `view`, in the sidebar, shown if it is hidden.
  func showSidebarView(_ view: SidebarView) {
    guard view.isAvailable(agentsLab: agentsLab.isOn) else { return }
    selectSidebarView(view)
    if sidebarHasContent, !sidebarVisible { sidebarVisible = true }
    // The keyboard's way into the Agents view's list, where ↑ and ↓ open agent cards (#922). A
    // click on the switcher's tab (`selectSidebarView`) leaves the keyboard where it is. Asked
    // only when the list is there to take it: a request left standing (a sidebar with nothing to
    // list stays hidden) would take the keyboard from a terminal on a later click on that tab.
    if view == .agents, sidebarVisible { agentsListWantsKeyboard = true }
  }

  /// Whether the Agents view's list was asked to take the keyboard (`showSidebarView(.agents)`),
  /// clearing the request: the list takes it once, as it appears or as it is asked.
  func takeAgentsListKeyboardRequest() -> Bool {
    defer { agentsListWantsKeyboard = false }
    return agentsListWantsKeyboard
  }

  /// Whether something in `view` waits on the user: a target with unread notifications or a
  /// terminal waiting for input, as its rows mark them; for Agents, a coding agent's request. The
  /// switcher shows it on `view`'s tab while another view is shown. Read from what the rows read,
  /// not from the rows.
  func sidebarViewNeedsAttention(_ view: SidebarView) -> Bool {
    switch view {
    case .open:
      return displayedWorkroomTargets().contains { _, target in needsAttention(target.id) }
    case .projects:
      return projectStore.projects.contains { $0.targetIDs.contains(where: needsAttention) }
    case .agents:
      return agentsLab.isOn && agentsDirectory.sessions.contains { !$0.rollup.blocked.isEmpty }
    }
  }

  private func needsAttention(_ id: TerminalTarget.ID) -> Bool {
    notifications.count(target: id) > 0 || terminals.blockedTerminalCount(forTargetID: id) > 0
  }
}
