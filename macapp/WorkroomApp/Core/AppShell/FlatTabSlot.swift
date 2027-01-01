import WorkroomDomain

/// One place in a window's row of flat tabs (#1005).
enum FlatTabSlot: Hashable {
  case tab(TerminalTab.ID)
  /// A workroom being created, which has no terminal yet.
  case creating(TargetID)
  /// A tab of a target that hasn't been restored yet, by its key in the saved layout. It holds a
  /// place in the order and is never shown.
  case saved(TargetID, key: String)
}

extension TargetID {
  /// Whether this target's flat tabs have its name above their titles: every target's but a
  /// standalone terminal's, whose title says it all, and a workroom's with no name yet (#1005).
  var namesFlatTabs: Bool {
    switch self {
    case .root, .workroom, .terminalGroup: true
    case .standalone, .creation: false
    }
  }
}
