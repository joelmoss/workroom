import Defaults
import Foundation

/// Check once per app preferences suite, before any new CodexBar choices can be mistaken for
/// native usage. Nightly can recognise a shared Claude status line but must never change it.
@MainActor
enum NativeUsageMigration {
  static func takeNotice(preferences: UserDefaults, bridge: ClaudeUsageBridge) -> Bool {
    let checked = Defaults.Keys.nativeUsageMigrationChecked.name
    guard !preferences.bool(forKey: checked) else { return false }
    preferences.set(true, forKey: checked)
    guard !preferences.bool(forKey: Defaults.Keys.claudeUsageDeclined.name),
      !preferences.bool(forKey: Defaults.Keys.usageSetupDismissed.name)
    else { return false }

    // Window meters were on by default, so that preference alone isn't evidence of use.
    if preferences.bool(forKey: Defaults.Keys.usageInPaneFooter.name) { return true }
    let window = preferences.object(forKey: Defaults.Keys.usageInWindowFooter.name) as? Bool
    guard window != false else { return false }
    return bridge.state != .disabled
      || preferences.bool(forKey: Defaults.Keys.nativeUsageDisplayed.name)
  }
}
