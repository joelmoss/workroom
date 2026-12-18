import Foundation

enum TerminalPersistentSessionPolicy {
  /// The Quick Terminal's panes take sessions too, ended at quit rather than kept (ADR 0064).
  ///
  /// Availability gates new ids only. Keep a restored pane's id through a failed probe so it
  /// can reattach when the daemon recovers.
  ///
  /// `inProcessCommand`: the pane runs a command in its own process, as an Investigate tab runs its
  /// agent, so it has no session. A run tab's command is a run session's (#522), so it does.
  static func usesPersistentSession(
    isAvailable: Bool,
    inProcessCommand: Bool,
    hasExistingSession: Bool,
    isFixture: Bool = isPlainFixturePane
  ) -> Bool {
    (isAvailable || hasExistingSession) && !inProcessCommand && !isFixture
  }

  /// A fixture pane is a plain shell, unless the launch gave it a scratch daemon of its own. Never
  /// in Release.
  static var isPlainFixturePane: Bool {
    #if DEBUG
      AppEnvironment.current.isFixture && UITestFixture.liveDaemonDirectory == nil
    #else
      false
    #endif
  }
}
