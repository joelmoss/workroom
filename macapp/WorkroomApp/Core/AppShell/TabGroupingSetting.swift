import Defaults
import Foundation
import Observation

/// Whether the title bar has one tab per workroom (grouped tabs) or shows every tab in one row (flat
/// tabs, #1005), Settings ▸ Appearance's Show every tab in one row, and how a flat tab looks. One
/// choice for every window. Kept in `Defaults`, read once: an observed object, so a change re-renders
/// each window at once, which a `@Default` read does not reliably do (`OpenTabsGroupingSetting`).
@MainActor @Observable
final class TabGroupingSetting {
  static let shared = TabGroupingSetting()

  var groupsByWorkroom: Bool {
    didSet {
      if groupsByWorkroom != oldValue { Defaults[.groupTabsByWorkroom] = groupsByWorkroom }
    }
  }

  /// Settings ▸ Appearance's Tab style.
  var flatTabStyle: FlatTabStyle {
    didSet { if flatTabStyle != oldValue { Defaults[.flatTabStyle] = flatTabStyle } }
  }

  /// Undecided reads as grouped: only a test process gets this far without `decideAtLaunch`.
  init(
    groupsByWorkroom: Bool = Defaults[.groupTabsByWorkroom] ?? true,
    flatTabStyle: FlatTabStyle = Defaults[.flatTabStyle]
  ) {
    self.groupsByWorkroom = groupsByWorkroom
    self.flatTabStyle = flatTabStyle
  }

  /// Chooses for an install that never has, once, before the first window: flat tabs for a new
  /// one, grouped for one that has run before, whose tabs must not move under it on an update. The
  /// choice is stored, so nothing later flips it.
  nonisolated static func decideAtLaunch(in defaults: UserDefaults = .app) {
    let key = Defaults.Keys.groupTabsByWorkroom.name
    guard defaults.object(forKey: key) == nil else { return }
    defaults.set(hasRunBefore(defaults), forKey: key)
  }

  /// What the welcome wizard saved when it ended. The wizard is gone, but installs that finished it
  /// still have this.
  private nonisolated static let finishedWizardKey = "onboarding.hasCompleted"

  /// Whether this app has run on this Mac before: it left a preference that every run that got as
  /// far as a window, or the end of the old welcome wizard, wrote.
  private nonisolated static func hasRunBefore(_ defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: finishedWizardKey)
      || defaults.string(forKey: Defaults.Keys.lastSeenVersion.name) != nil
      || defaults.string(forKey: Defaults.Keys.mainWindowFrame.name)?.isEmpty == false
  }
}
