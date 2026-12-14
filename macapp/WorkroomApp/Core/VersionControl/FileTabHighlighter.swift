import AppKit
import DesignSystem
import SyntaxHighlighting
import TextEngine

/// Syntax colour for a file tab (#895), applied the way the text engine wants it (ADR 0087): into
/// its colour table, beside the text, and only for the text near the view.
///
/// The file's document parses it off the main thread (`FileDocument.syntax`), once when it is
/// read and again when typing pauses (#896). Then, as the view scrolls,
/// the lines in view and a screen above and below that have no colour yet are queried off the main
/// thread, and their colour set on the main thread. So opening a file shows it plain at once and
/// colours it a moment later, and the cost of colouring follows what is on screen, not the file's
/// size: every file a file tab opens, up to 8 MB, is highlighted.
///
/// A theme change drops the old palette immediately and colours the lines in view first.
@MainActor
final class FileTabHighlighter {
  private weak var textView: TextView?
  private var document: SyntaxDocument?
  private var tokens: ThemeTokens
  /// A capture's colour in `tokens`, nil when the theme gives it none.
  private var colours: [String: NSColor?] = [:]
  /// Bumped by a parse or theme change and by `stop`: a query started before it is dropped.
  private var generation = 0
  private var isQuerying = false
  private var isScheduled = false
  /// The chunks still showing their previous colour while the new parse is queried. Query this
  /// exact range even if the view scrolls before the query starts, then catch up with the scroll.
  private var recolourRange: NSRange?
  private var observers: [NSObjectProtocol] = []

  /// The lines in view are coloured when the view next lays its lines out: a file parsed before
  /// is coloured before its first frame draws.
  private var colourInViewOnLayout = false

  /// Colours `textView` from `parsed`, the parse of the text it shows, which its file's document
  /// owns (`FileDocument.syntax`, #896): the lines in view straight away, on the main thread, so
  /// its first frame draws them coloured (a screen of lines is a quick query), and the lines near
  /// them off the main thread. With no parse yet it waits for `setParse`.
  init(textView: TextView, tokens: ThemeTokens, parsed: SyntaxDocument?) {
    self.textView = textView
    self.tokens = tokens
    observe(textView)
    guard let parsed else { return }
    document = parsed
    colourInView()
  }

  /// The text was parsed again after an edit, or was edited and waits to be (nil): colours from
  /// the new parse, the text near the view again in place, the rest as it comes near. While there
  /// is none, the colour already drawn stays (an edit moves its own lines' with their text, and
  /// leaves only what it put plain: `ColourTable`), and nothing new is coloured from a parse of
  /// other text.
  func setParse(_ parsed: SyntaxDocument?) {
    generation &+= 1
    document = parsed
    recolourRange = nil
    guard parsed != nil, let textView else { return }
    recolourRange = textView.layoutManager.colourTable.invalidateColours(
      keeping: Self.rangeNearView(textView))
    scheduleColouring()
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
    recolourRange = nil
    // There may be no parse to query until typing pauses. Never draw or report the old theme
    // against the new background in the meantime.
    textView?.layoutManager.colourTable.invalidateColours()
    if document != nil { colourInView() }
  }

  /// Stops colouring, for good: the file tab is gone or shows another file.
  func stop() {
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
    guard !isQuerying, let document, let textView else { return }
    let ranges: [NSRange]
    if let recolourRange {
      self.recolourRange = nil
      ranges = [recolourRange]
    } else {
      guard let near = Self.rangeNearView(textView) else { return }
      ranges = textView.layoutManager.colourTable.uncolouredRanges(in: near)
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
