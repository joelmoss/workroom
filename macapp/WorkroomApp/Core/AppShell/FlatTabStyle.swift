import Defaults

/// How a tab in the title bar's one row (flat tabs, #1005) shows its program's icon, beside its
/// workroom's name and its title: Settings ▸ Appearance's Tab style. What each draws is
/// `TwoLineTab`'s.
enum FlatTabStyle: String, CaseIterable, Defaults.Serializable, Defaults.PreferRawRepresentable {
  /// To the tab's top, bottom and leading edges.
  case fullIcon
  /// Smaller, with a margin round it.
  case insetIcon

  /// The label shown in the Settings picker.
  var label: String {
    switch self {
    case .fullIcon: "Full-height icon"
    case .insetIcon: "Inset icon"
    }
  }
}
