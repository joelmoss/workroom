import Defaults
import Foundation

/// Reserved for the Stable cutover. Take this inline notice before restoring the bridge, in
/// place of the setup prompt. Never persist a reading or an account identifier for migration.
@MainActor
enum NativeUsageMigration {
  static func takeNotice(
    preferences: UserDefaults, bridge: ClaudeUsageBridge, hasRecordedReading: Bool
  ) -> String? {
    let shown = Defaults.Keys.nativeUsageMigrationNoticeShown.name
    guard !bridge.nightly, !preferences.bool(forKey: shown),
      !preferences.bool(forKey: Defaults.Keys.claudeUsageDeclined.name)
    else { return nil }
    bridge.refreshState()
    guard
      bridge.state != .disabled || hasRecordedReading
        || preferences.bool(forKey: Defaults.Keys.usageInPaneFooter.name)
    else { return nil }
    preferences.set(true, forKey: shown)
    return "Agent usage now requires the CodexBar app or CLI. If you use cswap, turn on "
      + "cswap account discovery in CodexBar’s Claude settings."
  }
}
