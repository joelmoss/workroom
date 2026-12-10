import AppKit
import DesignSystem
import SyntaxHighlighting
import TextEngine

/// Syntax colour for a file tab (#895), applied the way the text engine wants it (ADR 0087): into
/// its colour table, beside the text, and only for the text near the view.
///
/// The file is parsed once, off the main thread (`SyntaxDocument`). Then, as the view scrolls,
/// the lines in view and a screen above and below that have no colour yet are queried off the main
/// thread, and their colour set on the main thread. So opening a file shows it plain at once and
/// colours it a moment later, and the cost of colouring follows what is on screen, not the file's
/// size: every file a file tab opens, up to 8 MB, is highlighted.
///
/// A theme change colours what is near the view again in place, and clears the rest, to be
/// coloured in the new theme as it comes near.
@MainActor
final class FileTabHighlighter {
  private weak var textView: TextView?
  private var document: SyntaxDocument?
  private var tokens: ThemeTokens
  /// A capture's colour in `tokens`, nil when the theme gives it none.
  private var colours: [String: NSColor?] = [:]
  /// Bumped by a theme change and by `stop`: a query started before it is dropped.
  private var generation = 0
  private var isQuerying = false
  private var isScheduled = false
  /// A theme change is waiting to colour the text near the view again.
  private var recolourNearView = false
  private var parse: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []

  /// The lines in view are coloured when the view next lays its lines out: a file parsed before
  /// is coloured before its first frame draws.
  private var colourInViewOnLayout = false

  /// Starts parsing `content` with `grammar`, off the main thread, and hands the parse to
  /// `onParse`, to keep for the next view of the same text. With no grammar the text stays plain.
  ///
  /// Given a file's `parsed` document instead (a tab switched back to), it colours the lines in
  /// view straight away, on the main thread, so its first frame draws them coloured: a screen of
  /// lines is a quick query. The lines near them are coloured off the main thread, as usual.
  init(
    textView: TextView, content: String, grammar: GrammarID?, tokens: ThemeTokens,
    parsed: SyntaxDocument? = nil, onParse: ((SyntaxDocument) -> Void)? = nil
  ) {
    self.textView = textView
    self.tokens = tokens
    guard let grammar else { return }
    observe(textView)
    if let parsed {
      document = parsed
      colourInView()
      return
    }
    parse = Task { [weak self] in
      let document = await Task.detached(priority: .userInitiated) {
        SyntaxDocument(content: content, grammar: grammar)
      }.value
      guard let self, !Task.isCancelled, let document else { return }
      self.document = document
      onParse?(document)
      self.scheduleColouring()
    }
  }

  /// Colours the lines in view now, or, while the view shows none (its first layout to come), as
  /// soon as it lays them out; then the lines near them, as usual.
  private func colourInView() {
    guard let document, let textView, let inView = Self.rangeNearView(textView, screens: 0)
    else {
      colourInViewOnLayout = true
      return
    }
    let table = textView.layoutManager.colourTable
    // From the top of the view down, for as long as the frame can spare: a screen of code takes
    // about a millisecond, but a minified file packs ten times the tokens into one. What is left
    // is coloured off the main thread, a frame later.
    let deadline = DispatchTime.now().uptimeNanoseconds + Self.inViewBudget
    var location = inView.location
    while location < inView.max, DispatchTime.now().uptimeNanoseconds < deadline {
      let chunk = NSRange(location: location, length: min(Self.inViewChunk, inView.max - location))
      for range in table.uncolouredRanges(in: chunk) {
        table.setColours(document.captures(in: range).compactMap(span), in: range)
      }
      location = chunk.max
    }
    scheduleColouring()
  }

  /// The theme changed: colour the text near the view in `tokens`, and the rest as it comes near.
  func setTokens(_ tokens: ThemeTokens) {
    self.tokens = tokens
    colours = [:]
    generation &+= 1
    recolourNearView = true
    scheduleColouring()
  }

  /// Stops parsing and colouring, for good: the file tab is gone or shows another file.
  func stop() {
    parse?.cancel()
    generation &+= 1
    document = nil
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
  }

  // MARK: - Colouring near the view

  /// Colours again whenever the lines in view may have changed: a scroll, or a layout pass (a
  /// resize, a new font, wrap turned on or off).
  private func observe(_ textView: TextView) {
    let center = NotificationCenter.default
    observers.append(
      center.addObserver(
        forName: TextView.linesDidLayOutNotification, object: textView, queue: nil
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          // Posted as the lines are laid out, before they draw.
          if self.colourInViewOnLayout {
            self.colourInViewOnLayout = false
            self.colourInView()
          } else {
            self.scheduleColouring()
          }
        }
      })
    // A scroll: the text view is in its scroll view before it has text to colour.
    guard let clip = textView.enclosingScrollView?.contentView else { return }
    observers.append(
      center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) {
        [weak self] _ in MainActor.assumeIsolated { self?.scheduleColouring() }
      })
  }

  /// Colours near the view soon, once however many times it is asked before then, and in the run
  /// loop's common modes, so it runs while a scroller is dragged.
  private func scheduleColouring() {
    guard !isScheduled, document != nil else { return }
    isScheduled = true
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.isScheduled = false
        self.colourNearView()
      }
    }
  }

  private func colourNearView() {
    guard !isQuerying, let document, let textView, let near = Self.rangeNearView(textView)
    else { return }
    let table = textView.layoutManager.colourTable
    let ranges: [NSRange]
    if recolourNearView {
      recolourNearView = false
      let extent = table.extent(of: near)
      if extent.location > 0 { table.clearColours(in: NSRange(0..<extent.location)) }
      if extent.max < textView.documentRange.length {
        table.clearColours(in: NSRange(extent.max..<textView.documentRange.length))
      }
      ranges = [extent]
    } else {
      ranges = table.uncolouredRanges(in: near)
    }
    guard !ranges.isEmpty else { return }

    isQuerying = true
    let generation = generation
    Task { [weak self] in
      let found = await Task.detached(priority: .userInitiated) {
        ranges.map { document.captures(in: $0) }
      }.value
      guard let self else { return }
      self.isQuerying = false
      if generation == self.generation, let table = self.textView?.layoutManager.colourTable {
        for (range, captures) in zip(ranges, found) {
          table.setColours(captures.compactMap(self.span), in: range)
        }
      }
      // The view may have moved on, or the theme changed, while the query ran.
      self.scheduleColouring()
    }
  }

  private func span(_ capture: SyntaxCapture) -> ColourSpan? {
    let colour: NSColor?
    if let known = colours[capture.capture] {
      colour = known
    } else {
      colour = ThemeTokens.category(for: capture.capture).flatMap { tokens.syntaxByCategory[$0] }
      colours[capture.capture] = colour
    }
    return colour.map { ColourSpan(range: capture.range, colour: $0) }
  }

  /// The time a file parsed before may spend colouring the lines in view on the main thread, in
  /// nanoseconds: the engine's recolour budget (ADR 0087).
  static let inViewBudget: UInt64 = 4_000_000
  /// The text it colours at a time, in characters, checking the time between.
  static let inViewChunk = 2_048

  /// Most text counted as near the view: a line of megabytes, with wrap off, is in view whole.
  static let nearViewLimit = 1 << 18

  /// The text in view, and about `screens` screens of it above and below: what a scroll brings
  /// into view next. Only the rows in view are laid out (a long line's too, #893), so the screens
  /// either side are counted in characters, as many as the view shows. Nil while the view shows
  /// nothing (not in a window yet).
  static func rangeNearView(_ textView: TextView, screens: Double = 1) -> NSRange? {
    let visible = textView.visibleRect
    guard visible.height > 0, let layoutManager = textView.layoutManager else { return nil }
    let length = textView.documentRange.length
    // A row not laid out yet has no offsets: its line's start or end stands in.
    let lines = layoutManager.lineStorage
    let start = min(
      layoutManager.textOffsetAtPoint(CGPoint(x: 0, y: visible.minY))
        ?? lines.getLine(atPosition: visible.minY)?.range.location ?? 0, length)
    let end = min(
      layoutManager.textOffsetAtPoint(CGPoint(x: visible.maxX, y: visible.maxY))
        ?? lines.getLine(atPosition: visible.maxY)?.range.max ?? length, length)
    let screen = Int(Double(max(end - start, 1)) * screens)
    var lower = max(start - screen, 0)
    var upper = min(max(end, start) + screen, length)
    if upper - lower > nearViewLimit {
      lower = max(start - nearViewLimit / 4, 0)
      upper = min(lower + nearViewLimit, length)
    }
    // An empty range still names its line, which colouring grows to.
    return NSRange(location: lower, length: upper - lower)
  }
}
