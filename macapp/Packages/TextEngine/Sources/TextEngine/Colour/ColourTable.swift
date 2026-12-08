import AppKit

/// A run of syntax colour over a range of the document, in UTF-16 offsets.
public struct ColourSpan: Equatable {
  public var range: NSRange
  public var colour: NSColor

  public init(range: NSRange, colour: NSColor) {
    self.range = range
    self.colour = colour
  }
}

/// Syntax colour, kept beside the text instead of in it (ADR 0087).
///
/// Colour never enters the text storage: a highlighter calls ``setColours(_:in:)`` and a line
/// fragment looks its colour up here while it draws. Each line keeps its own spans, relative to the
/// line's start, so an edit clears only the lines it touches and every other line keeps its colour
/// at the right place. A line longer than ``chunkLength`` is kept in chunks of that length, so a
/// highlighter can colour only the part of a long line that is on screen.
///
/// Setting or clearing colour redraws only the line fragments on screen that show it: it never
/// touches the text storage, the undo stack or layout.
public final class ColourTable {
  /// How much of a long line one chunk of colour covers, in UTF-16 units.
  public static let chunkLength = 4096

  /// Weak: a highlighter may keep the table, and finish a parse after its text view has gone. Then
  /// setting or clearing colour does nothing.
  private weak var layoutManager: TextLayoutManager?

  init(layoutManager: TextLayoutManager) {
    self.layoutManager = layoutManager
  }

  /// Replaces the colour of every chunk `range` touches with `spans`.
  ///
  /// `range` grows to whole lines, or to whole chunks of a line longer than ``chunkLength``, and
  /// `spans` must hold all of that grown range's colour: a chunk left without a span draws in the
  /// text's own colour. Spans may run across lines and chunks, and needn't be sorted, but mustn't
  /// overlap: a highlighter flattens nested captures (a doc tag in a comment) into one colour each.
  public func setColours(_ spans: [ColourSpan], in range: NSRange) {
    let sorted = spans.filter { $0.range.length > 0 }.sorted {
      $0.range.location < $1.range.location
    }
    var redrawn: [(TextLine, NSRange)] = []
    forEachChunk(in: range) { line, lineStart, chunk, chunkRange in
      let start = chunkRange.location - lineStart
      var lineSpans: [LineColour.Span] = []
      var index = firstSpan(in: sorted, endingAfter: chunkRange.location)
      while index < sorted.count, sorted[index].range.location < chunkRange.max {
        let span = sorted[index]
        let lower = max(span.range.location, chunkRange.location) - lineStart
        let upper = min(span.range.max, chunkRange.max) - lineStart
        if upper > lower { lineSpans.append(.init(start: lower, end: upper, colour: span.colour)) }
        index += 1
      }
      line.colour.set(lineSpans, chunk: chunk)
      redrawn.append((line, NSRange(location: start, length: chunkRange.length)))
    }
    redraw(redrawn)
  }

  /// Drops the colour of every chunk `range` touches (grown as for ``setColours(_:in:)``), so that
  /// text draws in its own colour until it is coloured again.
  public func clearColours(in range: NSRange) {
    var redrawn: [(TextLine, NSRange)] = []
    forEachChunk(in: range) { line, lineStart, chunk, chunkRange in
      line.colour.clear(chunk: chunk)
      redrawn.append(
        (line, NSRange(location: chunkRange.location - lineStart, length: chunkRange.length)))
    }
    redraw(redrawn)
  }

  /// The spans of `line` that overlap `lineRange`, in offsets from the line's start, sorted.
  func spans(of line: TextLine, overlapping lineRange: NSRange) -> [LineColour.Span] {
    line.colour.spans(overlapping: lineRange)
  }

  /// An edit changed `line`'s text: its colour is cleared until it is coloured again. The layout
  /// manager calls this for each line whose text an edit changes, and only those: a line deleted
  /// whole takes its colour with it, and the lines around it keep theirs.
  func edited(_ line: TextLine) {
    line.colour = LineColour()
  }

  /// An edit split `line` at its start, so its whole text, unchanged, moved to the new line `tail`
  /// (lines were inserted above it): the colour moves with the text.
  func moved(from line: TextLine, to tail: TextLine) {
    tail.colour = line.colour
    line.colour = LineColour()
  }

  // MARK: - Chunks

  /// Calls `body` with every chunk `range` touches: its line, the line's start, the chunk's index
  /// and the chunk's document range.
  private func forEachChunk(
    in range: NSRange, _ body: (TextLine, Int, Int, NSRange) -> Void
  ) {
    guard let lineStorage = layoutManager?.lineStorage else { return }
    let range = range.clamped(to: lineStorage.length)
    var positions = Array(lineStorage.linesInRange(range))
    if positions.isEmpty, let position = lineStorage.getLine(atOffset: range.location) {
      positions = [position]
    }
    for position in positions {
      let lineRange = position.range
      let chunkLength = Self.chunkLength
      let first: Int
      let last: Int
      if lineRange.length <= chunkLength {
        first = 0
        last = 0
      } else {
        let lower = max(range.location, lineRange.location) - lineRange.location
        let upper = min(max(range.max, range.location + 1), lineRange.max) - lineRange.location
        first = lower / chunkLength
        last = max(first, (upper - 1) / chunkLength)
      }
      for chunk in first...last {
        let start = lineRange.location + chunk * chunkLength
        let end =
          lineRange.length <= chunkLength ? lineRange.max : min(start + chunkLength, lineRange.max)
        body(
          position.data, lineRange.location, chunk, NSRange(location: start, length: end - start))
      }
    }
  }

  private func firstSpan(in spans: [ColourSpan], endingAfter offset: Int) -> Int {
    // Spans are sorted by start and don't overlap, so their ends are sorted too.
    var low = 0
    var high = spans.count
    while low < high {
      let mid = (low + high) / 2
      if spans[mid].range.max <= offset { low = mid + 1 } else { high = mid }
    }
    return low
  }

  // MARK: - Redraw

  /// Asks the fragment views on screen that show any of `lineRanges` to draw again.
  private func redraw(_ lineRanges: [(TextLine, NSRange)]) {
    guard !lineRanges.isEmpty, let layoutManager else { return }
    for view in layoutManager.viewReuseQueue.usedViews.values {
      guard let fragment = view.lineFragment, let line = fragment.textLine else { continue }
      for (redrawnLine, range) in lineRanges where redrawnLine === line {
        let shown = fragment.lineRange
        if NSIntersectionRange(shown, range).length > 0 || shown.length == 0
          || (range.length == 0 && shown.contains(range.location))
        {
          view.needsDisplay = true
          break
        }
      }
    }
  }
}

/// One line's colour, by chunk, with spans in offsets from the line's start.
struct LineColour {
  struct Span: Equatable {
    var start: Int
    var end: Int
    var colour: NSColor
  }

  /// Index `k` covers `k * chunkLength ..< (k + 1) * chunkLength` of the line; `nil` is no colour.
  private var chunks: [[Span]?] = []

  mutating func set(_ spans: [Span], chunk: Int) {
    if chunks.count <= chunk {
      chunks.append(contentsOf: Array(repeating: nil, count: chunk + 1 - chunks.count))
    }
    chunks[chunk] = spans
  }

  mutating func clear(chunk: Int) {
    guard chunk < chunks.count else { return }
    chunks[chunk] = nil
  }

  func spans(overlapping range: NSRange) -> [Span] {
    guard !chunks.isEmpty else { return [] }
    let chunkLength = ColourTable.chunkLength
    let first = range.location / chunkLength
    let last = max(first, (max(range.max, range.location + 1) - 1) / chunkLength)
    guard first < chunks.count else { return [] }
    if first == last || last >= chunks.count && first == chunks.count - 1 {
      return chunks[first] ?? []
    }
    var out: [Span] = []
    for chunk in first...min(last, chunks.count - 1) {
      if let spans = chunks[chunk] { out += spans }
    }
    return out
  }
}
