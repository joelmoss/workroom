import DaemonConnection
import Foundation
import Observation
import WorkroomDomain

/// Reads a session's visible screen for the Agents panel's preview (#764). A seam: the app's reads
/// it from the session's host with `terminal.capture`, the UI-test fixture's from its canned
/// screens, and a test's counts its calls.
@MainActor
protocol AgentScreenCapturing {
  /// `session`'s visible screen now, as text; nil when its host can't say (gone, unreachable, a
  /// daemon from before the terminal API).
  func capture(_ session: AgentSession) async -> String?
}

/// Reads nothing: a test process's, which must never reach the developer's daemon.
struct NoAgentScreenCapture: AgentScreenCapturing {
  func capture(_ session: AgentSession) async -> String? { nil }
}

/// The app's: `terminal.capture` on the session's host, on the service connection program status
/// and the tabs' labels use. Never connects: this Mac's daemon is up while it reports agents, and
/// a remote host's link is either up or the row is stale, which is never captured.
struct DaemonAgentScreenCapture: AgentScreenCapturing {
  func capture(_ session: AgentSession) async -> String? {
    do {
      let connection = try await HostConnectionManager.shared.programStatus(host: session.host)
      guard case .captured(let screen) = try await connection.captureScreen(session.id) else {
        return nil
      }
      return screen.text
    } catch {
      return nil
    }
  }
}

/// The Agents panel's live preview of the selected session's screen (#764): captured about once a
/// second, only for the one shown, and only while the panel is up. One capture is in flight at a
/// time, the next a second after the last one answered, so a slow host is asked no faster than it
/// answers. A reply that lands after the selection moved on is dropped, never shown under another
/// session's header.
@MainActor
@Observable
final class AgentsPanelPreview {
  /// What the preview shows of the session it follows.
  enum Screen: Equatable {
    /// Nothing read yet: the first capture is on its way.
    case loading
    /// The screen's text, its last lines kept (`AgentsPanelPreview.shownLines`).
    case text(String)
    /// The session's host can't say: its link is down, the session has gone, or its daemon has
    /// no screen capture.
    case unavailable
  }

  /// The session followed now; nil with none.
  private(set) var session: UUID?
  private(set) var screen: Screen = .loading

  /// How often the screen is read again, from the end of the last read.
  @ObservationIgnored let interval: Duration
  @ObservationIgnored var capturer: any AgentScreenCapturing
  /// Waits `interval`. A seam so tests step it.
  @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = {
    try await Task.sleep(for: $0)
  }
  @ObservationIgnored private var loop: Task<Void, Never>?
  /// The session followed was stale when it was last followed.
  @ObservationIgnored private var followsStale = false
  /// How many captures have been asked for, for tests.
  @ObservationIgnored private(set) var captures = 0

  /// The most lines kept of a screen: a pane taller than the preview needs no more.
  nonisolated static let shownLines = 60

  init(
    capturer: any AgentScreenCapturing = AgentsPanelPreview.appCapturer,
    interval: Duration = .seconds(1)
  ) {
    self.capturer = capturer
    self.interval = interval
  }

  /// The capturer the app uses: the daemon's, the UI-test fixture's, or none in a test process.
  static var appCapturer: any AgentScreenCapturing {
    #if DEBUG
      if UITestFixture.agents { return UITestFixture.AgentsScreens() }
      if UITestFixture.liveDaemonDirectory != nil { return DaemonAgentScreenCapture() }
    #endif
    return AppEnvironment.current.isTestProcess
      ? NoAgentScreenCapture() : DaemonAgentScreenCapture()
  }

  /// Follows `session` from now: its screen is read at once, then every `interval`. Another
  /// session, or none, stops the reads of the last one first. A session whose host link is down
  /// is never read: what it would show is out of date anyway. The same session's link going down
  /// stops its reads, and coming back reads it afresh from `.loading`, so a screen read before
  /// the drop never shows as current.
  func follow(_ session: AgentSession?) {
    let stale = session?.rollup.stale == true
    guard session?.id != self.session || loop == nil || stale != followsStale else { return }
    stop()
    self.session = session?.id
    followsStale = stale
    guard let session else { return }
    guard !stale else {
      screen = .unavailable
      return
    }
    screen = .loading
    let id = session.id
    loop = Task { [weak self] in
      var misses = 0
      while !Task.isCancelled {
        guard let self else { return }
        self.captures += 1
        let text = await self.capturer.capture(session)
        // The selection moved on, or the panel closed, while the read was out: drop it.
        guard !Task.isCancelled, self.session == id else { return }
        misses = text == nil ? misses + 1 : 0
        let shown = Self.shown(text, after: self.screen, misses: misses)
        if shown != self.screen { self.screen = shown }
        do { try await self.sleep(self.interval) } catch { return }
      }
    }
  }

  /// How many reads in a row may fail (a busy daemon, a slow link) before a screen already shown
  /// gives way to "can't be shown": one miss shouldn't flicker it.
  nonisolated static let missesKept = 3

  /// What a read shows: its text; or, for none, the screen already shown while fewer than
  /// `missesKept` reads in a row have failed, else unavailable.
  nonisolated static func shown(_ text: String?, after current: Screen, misses: Int) -> Screen {
    if let text { return .text(trimmed(text)) }
    if case .text = current, misses < missesKept { return current }
    return .unavailable
  }

  /// Stops reading: the panel closed.
  func stop() {
    loop?.cancel()
    loop = nil
    session = nil
    screen = .loading
  }

  /// `text`'s last `shownLines` lines, trailing blank lines dropped: the screen's bottom is where
  /// the program is.
  nonisolated static func trimmed(_ text: String) -> String {
    var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
    return lines.suffix(shownLines).joined(separator: "\n")
  }
}
