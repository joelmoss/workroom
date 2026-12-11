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
  /// `tailLines` for its status, as a peek or not. `onScreen` is the text a held request shows on
  /// the screen (`AgentCard.Request.onScreen`): with it, the card's lines are the ones before the
  /// request's dialog (`linesBefore`), not the screen's last.
  static func part(
    screen: AgentsPanelPreview.Screen, lastCapture: String?, isStale: Bool, tailLines: Int,
    isPeek: Bool, onScreen: [String] = []
  ) -> AgentCardScreen {
    guard isPeek || tailLines > 0 else { return .none }
    let shown = { (text: String, notLive: Bool) -> AgentCardScreen in
      let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
      if isPeek { return .lines(lines, notLive: notLive) }
      if onScreen.isEmpty { return .lines(Array(lines.suffix(tailLines)), notLive: notLive) }
      return .lines(linesBefore(onScreen, in: lines, count: tailLines), notLive: notLive)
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

  // MARK: Needs you: the lines before the request (story 24)

  /// How far above the request's own line a dialog drawn with no box may start: Codex's asks its
  /// question, leaves a blank line, then shows the command.
  static let dialogReach = 4
  /// How much of a request's first line is looked for: the screen wraps a long one.
  static let needleLength = 40

  /// The `count` lines with text on them just above the request's dialog on `lines`: the context
  /// of its question, not the dialog's own footer. The dialog is found by the request's text
  /// (`onScreen`; the bottom-most line holding any of it, since the conversation above may have
  /// run the same command), and starts at the top of a box drawn round that line (Claude Code's),
  /// else at a question just above it (a line ending "?", Codex's), else at the line itself.
  /// When the request isn't on screen (scrolled off, or worded otherwise there), the dialog is a
  /// box at the screen's foot; with none, no dialog is found and the screen's last lines show.
  static func linesBefore(_ onScreen: [String], in lines: [String], count: Int) -> [String] {
    let top = dialogTop(onScreen, in: lines) ?? lines.endIndex
    return Array(lines[..<top].filter { !isBlank($0) }.suffix(count))
  }

  private static func dialogTop(_ onScreen: [String], in lines: [String]) -> Int? {
    let needles = onScreen.compactMap(needle)
    let found = lines.indices.reversed().first { index in
      let text = content(lines[index])
      return needles.contains { text.contains($0) }
    }
    if let found {
      if isFrame(lines[found]) { return boxTop(from: found, in: lines) }
      let reach = max(lines.startIndex, found - dialogReach)
      return (reach..<found).reversed().first { content(lines[$0]).hasSuffix("?") } ?? found
    }
    guard let last = lines.indices.last(where: { !isBlank(lines[$0]) }), isFrame(lines[last])
    else { return nil }
    return boxTop(from: last, in: lines)
  }

  /// The first line of the run of framed lines that `index` is in.
  private static func boxTop(from index: Int, in lines: [String]) -> Int {
    var top = index
    while top > lines.startIndex, isFrame(lines[top - 1]) { top -= 1 }
    return top
  }

  /// Box-drawing and block characters (`╭`, `│`, `▌`), which terminal programs draw dialogs with.
  private static let frameScalars = Unicode.Scalar(0x2500)!...Unicode.Scalar(0x259F)!
  private static let frame = CharacterSet.whitespaces.union(
    CharacterSet(charactersIn: frameScalars))

  /// A dialog's frame line: its first character with ink is a box-drawing or block character.
  private static func isFrame(_ line: String) -> Bool {
    guard let first = line.unicodeScalars.first(where: { !$0.properties.isWhitespace }) else {
      return false
    }
    return frameScalars.contains(first)
  }

  /// A line's text without its frame and the space round it.
  private static func content(_ line: String) -> String { line.trimmingCharacters(in: frame) }

  private static func isBlank(_ line: String) -> Bool { content(line).isEmpty }

  /// What is looked for of a request's text: its first line with text, its first `needleLength`
  /// characters.
  private static func needle(_ text: String) -> String? {
    text.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .first { !$0.isEmpty }
      .map { String($0.prefix(needleLength)) }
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
