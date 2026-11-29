import Foundation

/// Identifies a selectable row in the project → (root | workroom) sidebar tree. Workroom
/// names can repeat across projects, and the root is per project, so both carry their
/// project path. The selected *terminal target* is one of these.
public enum SidebarID: Hashable, Sendable {
  case project(String)
  case root(project: String)
  case workroom(project: String, name: String)
  /// A create's provisional pane, shown from the click until the workroom has a name (#483).
  case creation(project: String, id: UUID)
  /// A standalone terminal's row in the Terminals section, above the projects (ADR 0077).
  case standalone(UUID)
  /// A terminal group's row in the Terminals section (ADR 0077).
  case terminalGroup(UUID)
  /// The Agents tab (#754), a window destination that opens no terminal, selected from the
  /// sidebar's Agents view's Overview row. Exists only while Agents is on in Settings ▸ Labs.
  case agents

  /// Whether this id is scoped to the given project path — its row, its root, or one of its
  /// workrooms. Used to clear selection when a whole project is deleted.
  public func belongsToProject(_ path: String) -> Bool {
    switch self {
    case .project(let p), .root(project: let p), .workroom(project: let p, name: _),
      .creation(project: let p, id: _):
      return p == path
    case .standalone, .terminalGroup, .agents:
      return false
    }
  }

  /// Whether this row is in the Terminals section above the projects: a terminal with no project,
  /// so it has no project path and no version-control status of its own (ADR 0077); its inspector
  /// follows its terminal's folder instead (ADR 0081).
  public var isInTerminalsSection: Bool {
    switch self {
    case .standalone, .terminalGroup: return true
    case .project, .root, .workroom, .creation, .agents: return false
    }
  }

  /// Whether this is a standalone terminal's row (ADR 0077).
  public var isStandaloneTerminal: Bool {
    if case .standalone = self { return true }
    return false
  }

  /// Whether this is a terminal group's row (ADR 0077).
  public var isTerminalGroup: Bool {
    if case .terminalGroup = self { return true }
    return false
  }
}
