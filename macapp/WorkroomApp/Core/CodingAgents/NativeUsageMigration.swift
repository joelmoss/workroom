import Defaults
import Foundation

/// Tells everyone who upgrades to CodexBar usage, once per app preferences suite. Stable never
/// recorded that a meter was shown, so having run before is the only evidence there is.
enum NativeUsageMigration {
  /// A new install has nothing to be told. Runs before the first window, which writes what tells
  /// a new install from an old one.
  static func decideAtLaunch(in preferences: UserDefaults = .app) {
    guard !TabGroupingSetting.hasRunBefore(preferences) else { return }
    preferences.set(true, forKey: Defaults.Keys.nativeUsageMigrationChecked.name)
  }

  /// `claudeUsageDeclined` doesn't matter here: it turned down Claude's status line, not usage.
  static func takeNotice(preferences: UserDefaults) -> Bool {
    let checked = Defaults.Keys.nativeUsageMigrationChecked.name
    guard !preferences.bool(forKey: checked) else { return false }
    preferences.set(true, forKey: checked)
    guard !preferences.bool(forKey: Defaults.Keys.usageSetupDismissed.name) else { return false }
    // The window footer was on by default, and the terminal footer off.
    let window = preferences.object(forKey: Defaults.Keys.usageInWindowFooter.name) as? Bool
    return window != false || preferences.bool(forKey: Defaults.Keys.usageInPaneFooter.name)
  }
}
