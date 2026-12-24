import Defaults
import Foundation
import Observation

/// Whether the title bar has one tab per workroom (grouped tabs) or shows every tab in one row (flat
/// tabs, #1005): Settings ▸ Appearance's Show grouped tabs in title bar, which is on for flat tabs,
/// whose groups are in the one row. One choice for every window. Kept in
/// `Defaults[.groupTabsByWorkroom]`, read once: an observed object, so a change re-renders each
/// window at once, which a `@Default` read does not reliably do (`OpenTabsGroupingSetting`).
@MainActor @Observable
final class TabGroupingSetting {
  static let shared = TabGroupingSetting()

  var groupsByWorkroom: Bool {
    didSet {
      if groupsByWorkroom != oldValue { Defaults[.groupTabsByWorkroom] = groupsByWorkroom }
    }
  }

  /// Collapse workrooms and groups you're not in: with flat tabs, a target's fold as its panes leave
  /// the screen.
  var collapsesIdleGroups: Bool {
    didSet {
      if collapsesIdleGroups != oldValue {
        Defaults[.collapseIdleTerminalGroups] = collapsesIdleGroups
      }
    }
  }

  /// Whether groups off screen fold now: that setting, with flat tabs to fold.
  var foldsIdleGroups: Bool { collapsesIdleGroups && !groupsByWorkroom }

  /// Undecided reads as grouped: only a test process gets this far without `decideAtLaunch`.
  init(
    groupsByWorkroom: Bool = Defaults[.groupTabsByWorkroom] ?? true,
    collapsesIdleGroups: Bool = Defaults[.collapseIdleTerminalGroups]
  ) {
    self.groupsByWorkroom = groupsByWorkroom
    self.collapsesIdleGroups = collapsesIdleGroups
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
