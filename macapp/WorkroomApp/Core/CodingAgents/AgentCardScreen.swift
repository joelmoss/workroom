import Foundation

/// What the agent card and the peek show of a coding agent's screen (#922 stories 24, 29, 36,
/// 43–46, 51–52; #925), from the presenter's `AgentsPanelPreview`: the card the last lines its
/// status wants (`AgentCard.screenTailLines`), the peek every line the preview keeps (a
/// screen-height, `AgentsPanelPreview.shownLines`). A stale host's screen is never shown as
/// current: its last capture, if the card read one before the link went down, is marked not live,
/// and without one the card leaves the screen out. Pure, so `AgentCardScreenTests` pins it.
enum AgentCardScreen: Equatable {
  /// No screen part: the card's status shows none, or there is nothing true to show.
  case none
  /// The first read is on its way.
  case reading
  /// The peek's screen can't be shown: its host can't say, or its link is down with no capture.
  case unavailable
  /// The lines to draw, oldest first; `notLive` for a stale host's last capture.
  case lines([String], notLive: Bool)

  /// The part for a card whose preview reads `screen`, and that last read `lastCapture` of its
  /// session (kept across the link going down, which the preview doesn't keep), with
  /// `tailLines` for its status, as a peek or not.
  static func part(
    screen: AgentsPanelPreview.Screen, lastCapture: String?, isStale: Bool, tailLines: Int,
    isPeek: Bool
  ) -> AgentCardScreen {
    guard isPeek || tailLines > 0 else { return .none }
    let shown = { (text: String, notLive: Bool) -> AgentCardScreen in
      let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
      return .lines(isPeek ? lines : Array(lines.suffix(tailLines)), notLive: notLive)
    }
    if isStale {
      if case .text(let text) = screen { return shown(text, true) }
      if let lastCapture { return shown(lastCapture, true) }
      return isPeek ? .unavailable : .none
    }
    switch screen {
    case .loading: return .reading
    case .text(let text): return shown(text, false)
    case .unavailable: return isPeek ? .unavailable : .none
    }
  }

  // MARK: Read Screen

  /// What the row's Read Screen action found.
  enum Reading: Equatable {
    /// A read of the screen: its text, or nil when its host couldn't say.
    case read(String?)
    /// Its host's link is down: it wasn't read.
    case stale
    /// Its terminal has ended: there is no screen.
    case ended
  }

  /// The most lines Read Screen speaks: as many as a Working card shows.
  static let spokenLines = 4

  /// What Read Screen says (#922 story 57): the screen's last `spokenLines` lines with text on
  /// them, each a sentence, or why there are none.
  static func spoken(_ reading: Reading, program: String) -> String {
    switch reading {
    case .ended: return "\(program)'s terminal has ended, so there's no screen to read"
    case .stale: return "\(program)'s host isn't connected, so its screen can't be read"
    case .read(nil): return "\(program)'s screen can't be read right now"
    case .read(let text?):
      let lines = text.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
      guard !lines.isEmpty else { return "\(program)'s screen is empty" }
      return "\(program)'s screen: " + lines.suffix(spokenLines).joined(separator: ". ")
    }
  }
}
