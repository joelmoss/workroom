import WorkroomDomain

/// One place in a window's row of flat tabs (#1005).
enum FlatTabSlot: Hashable {
  case tab(TerminalTab.ID)
  /// A workroom being created, which has no terminal yet.
  case creating(TargetID)
}

extension TargetID {
  /// Whether this target's flat tabs stand together after its name, which folds them away: every
  /// target's but a standalone terminal, which is one tab, and a workroom with no name yet (#1005).
  var groupsFlatTabs: Bool {
    switch self {
    case .root, .workroom, .terminalGroup: true
    case .standalone, .creation: false
    }
  }
}
