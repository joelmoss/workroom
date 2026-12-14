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
/// highlighter can colour only the part of a long line that is on screen. A long line laid out a
/// row at a time keeps the colour around an edit, moved with its text, as its rows keep their
/// images (#893).
///
/// Setting or clearing colour redraws only the line fragments on screen that show it: it never
/// touches the text storage, the undo stack or layout.
public final class ColourTable {
  /// How much of a long line one chunk of colour covers, in UTF-16 units.
  public static let chunkLength = 4096

  /// Weak: a highlighter may keep the table, and finish a parse after its text view has gone. Then
  /// setting or clearing colour does nothing.
  private(set) weak var layoutManager: TextLayoutManager?

  /// Only chunks stamped with this generation have colour. A line owns at most one set of spans
  /// per chunk, regardless of how often a file is parsed while that line is off screen.
  private(set) var generation: UInt64 = 0

  /// The last run ``run(at:)`` found: a screen reader asks again for each character it reads, and
  /// in text with no colour the run is the whole text, every line of it walked. Any change of
  /// colour or text forgets it.
  var lastRun: Run?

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
    // A highlighter colours what is in view again as it scrolls, mostly as it was: only the part
    // of a chunk that draws differently now is drawn again.
    var changed: [(line: TextLine, lineRange: NSRange)] = []
    for chunk in self.chunks(in: range) {
      var lineSpans: [LineColour.Span] = []
      // Spans don't overlap, so their ends are sorted too.
      var index = sorted.partitioningIndex { $0.range.max > chunk.range.location }
      while index < sorted.count, sorted[index].range.location < chunk.range.max {
        let span = sorted[index]
        let lower = max(span.range.location, chunk.range.location) - chunk.lineStart
        let upper = min(span.range.max, chunk.range.max) - chunk.lineStart
        if upper > lower { lineSpans.append(.init(start: lower, end: upper, colour: span.colour)) }
        index += 1
      }
      if let part = chunk.line.colour.set(lineSpans, chunk: chunk.index, generation: generation) {
        changed.append((chunk.line, part))
      }
    }
    redraw(changed)
  }

  /// Drops the colour of every chunk `range` touches (grown as for ``setColours(_:in:)``), so that
  /// text draws in its own colour until it is coloured again.
  public func clearColours(in range: NSRange) {
    redraw(
      self.chunks(in: range).compactMap { chunk in
        chunk.line.colour.clear(chunk: chunk.index, generation: generation).map { (chunk.line, $0) }
      })
  }

  /// Invalidates all colour except the chunks touching `range`. Returns their extent to colour
  /// again in place, so they needn't flash plain while a highlighter queries a new parse. Pass
  /// nil to forget all colour, as when the theme changes.
  ///
  /// Visit just the chunks to keep and the attached views, never the rest of the file. A view in
  /// the layout padding can still have an image of a chunk that just lost its colour.
  @discardableResult
  public func invalidateColours(keeping range: NSRange? = nil) -> NSRange? {
    let kept = range.map { chunks(in: $0) } ?? []
    let previous = generation
    generation &+= 1
    lastRun = nil
    for chunk in kept {
      chunk.line.colour.keep(chunk: chunk.index, from: previous, to: generation)
    }
    if let layoutManager {
      for view in layoutManager.viewReuseQueue.usedViews.values {
        guard let fragment = view.lineFragment, let line = fragment.textLine,
          fragment.lineRange.location != NSNotFound
        else { continue }
        let shown = fragment.lineRange
        let lost = line.colour.spans(overlapping: shown, generation: previous)
        if lost.contains(where: { $0.start < shown.max && $0.end > shown.location }) {
          view.needsDisplay = true
        }
      }
    }
    return range.map { extent(of: kept, fallback: $0) }
  }

  /// The parts of `range`, grown as for ``setColours(_:in:)``, that have no colour: what a
  /// highlighter has yet to colour there, as it scrolls into view or after an edit cleared it.
  /// Chunks next to each other are joined. A chunk coloured with no spans (plain text a
  /// highlighter looked at) has colour.
  public func uncolouredRanges(in range: NSRange) -> [NSRange] {
    var ranges: [NSRange] = []
    for chunk in chunks(in: range)
    where chunk.range.length > 0
      && !chunk.line.colour.hasColour(chunk: chunk.index, generation: generation)
    {
      if let last = ranges.last, last.max == chunk.range.location {
        ranges[ranges.count - 1].length += chunk.range.length
      } else {
        ranges.append(chunk.range)
      }
    }
    return ranges
  }

  /// `range` grown as ``setColours(_:in:)`` grows it: to whole lines, or to whole chunks of a line
  /// longer than ``chunkLength``. What a highlighter must hand spans for to colour `range` again in
  /// place, as after a theme change, rather than clear it first.
  public func extent(of range: NSRange) -> NSRange {
    extent(of: chunks(in: range), fallback: range)
  }

  private func extent(of chunks: [Chunk], fallback range: NSRange) -> NSRange {
    guard let first = chunks.first, let last = chunks.last else { return range }
    return NSRange(location: first.range.location, length: last.range.max - first.range.location)
  }

  /// The colour the text at `offset` draws in from this table, or nil where it has none.
  public func colour(at offset: Int) -> NSColor? {
    guard let lineStorage = layoutManager?.lineStorage, offset >= 0, offset < lineStorage.length,
      let position = lineStorage.getLine(atOffset: offset)
    else { return nil }
    let inLine = offset - position.range.location
    return spans(of: position.data, overlapping: NSRange(location: inLine, length: 1))
      .first { $0.start <= inLine && inLine < $0.end }?.colour
  }

  /// The spans of `line` that overlap `lineRange`, in offsets from the line's start, sorted.
  func spans(of line: TextLine, overlapping lineRange: NSRange) -> [LineColour.Span] {
    line.colour.spans(overlapping: lineRange, generation: generation)
  }

  /// An edit replaced `old` of `line`'s text, in place, with `newLength` units: the colour before
  /// it stays where it was, the colour after it moves with its text, and only what the edit put
  /// has none, until a highlighter colours the line again. So typing doesn't flash the line plain
  /// while the text is parsed again (a long line's rows have always kept theirs, #893). Nothing is
  /// drawn again until a highlighter changes it.
  func edited(_ line: TextLine, replacing old: NSRange, with newLength: Int) {
    line.colour.edited(replacing: old, with: newLength, generation: generation)
  }

  /// The old lines an edit replaced, read before it is applied, and where in them it starts and
  /// ends: what their colour either side of it is taken from.
  struct ReplacedLines {
    /// The line the edit starts in, and the edit's start in it.
    let first: TextLine
    let startOffset: Int
    /// The line the replaced text ends in, and the edit's end in it.
    let last: TextLine
    let endOffset: Int
  }

  /// An edit replaced lines with new ones (Return, a line break deleted, a paste over lines): the
  /// new lines take the colour the old ones had either side of it, as ``edited(_:replacing:with:)``
  /// keeps a line's. `firstNew` takes `old.first`'s colour before the edit; the line `lastNew`
  /// takes `old.last`'s colour after it, from `offset` in it. They may be one line, and so may the
  /// old ones. Lines in between, and what the edit put, have none until a highlighter colours them.
  func replaced(_ old: ReplacedLines, into firstNew: TextLine, lastNew: TextLine, at offset: Int) {
    let head = old.first.colour.spans(before: old.startOffset, generation: generation)
    let tail = old.last.colour.spans(after: old.endOffset, generation: generation)
      .map { $0.moved(by: offset) }
    if firstNew === lastNew {
      firstNew.colour = LineColour(head + tail, at: 0, generation: generation)
    } else {
      firstNew.colour = LineColour(head, at: 0, generation: generation)
      lastNew.colour = LineColour(tail, at: 0, generation: generation)
    }
  }

  /// An edit split `line` after `old`, and sent the text after it to `next`, at `offset` there.
  /// A long line's rows there go with it (Return), and so does the colour they were drawn in.
  func split(_ line: TextLine, after old: NSRange, to next: TextLine, at offset: Int) {
    guard line.longRows != nil else { return split(line, at: old.location) }
    let tail = line.colour.split(after: old, generation: generation)
    next.colour = LineColour(tail, at: offset, generation: generation)
  }

  /// An edit split `line` at `offset`, and its text after went to lines that are typeset afresh.
  /// A long line keeps the colour of its rows before `offset`.
  func split(_ line: TextLine, at offset: Int) {
    if line.longRows == nil {
      line.colour = LineColour()
    } else {
      _ = line.colour.split(
        after: NSRange(location: offset, length: Int(Int32.max)), generation: generation)
    }
  }

  // MARK: - Chunks

  /// A chunk of one line's colour.
  private struct Chunk {
    let line: TextLine
    /// The line's start in the document.
    let lineStart: Int
    /// The chunk's index in the line.
    let index: Int
    /// The chunk's range in the document.
    let range: NSRange
  }

  /// Every chunk `range` touches, grown to whole lines or, in a long line, to whole chunks.
  private func chunks(in range: NSRange) -> [Chunk] {
    guard let lineStorage = layoutManager?.lineStorage else { return [] }
    let range = range.clamped(to: lineStorage.length)
    var positions = Array(lineStorage.linesInRange(range))
    if positions.isEmpty, let position = lineStorage.getLine(atOffset: range.location) {
      positions = [position]
    }
    var chunks: [Chunk] = []
    chunks.reserveCapacity(positions.count)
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
        chunks.append(
          Chunk(
            line: position.data, lineStart: lineRange.location, index: chunk,
            range: NSRange(location: start, length: end - start)))
      }
    }
    return chunks
  }

  // MARK: - Redraw

  /// Asks the fragment views on screen that show any of `parts`, in offsets from their lines'
  /// starts, to draw again: one pass over the parts and one over the views, however many lines
  /// were coloured.
  private func redraw(_ parts: [(line: TextLine, lineRange: NSRange)]) {
    guard !parts.isEmpty else { return }
    lastRun = nil
    guard let layoutManager else { return }
    var changed: [ObjectIdentifier: [NSRange]] = [:]
    for part in parts {
      changed[ObjectIdentifier(part.line), default: []].append(part.lineRange)
    }
    for view in layoutManager.viewReuseQueue.usedViews.values {
      guard let fragment = view.lineFragment, let line = fragment.textLine,
        let ranges = changed[ObjectIdentifier(line)]
      else { continue }
      let shown = fragment.lineRange
      if shown.length == 0
        || ranges.contains(where: {
          NSIntersectionRange(shown, $0).length > 0
            || ($0.length == 0 && shown.contains($0.location))
        })
      {
        view.needsDisplay = true
      }
    }
    // A row drawn again in view draws its tiles out of view again between frames.
    layoutManager.scheduleStepBetweenFrames()
  }
}

/// One line's colour, by chunk, with spans in offsets from the line's start.
struct LineColour {
  struct Span: Equatable {
    var start: Int
    var end: Int
    var colour: NSColor

    func moved(by offset: Int) -> Span {
      Span(start: start + offset, end: end + offset, colour: colour)
    }
  }

  /// Empty spans mean the highlighter visited this chunk and found plain text. A missing or
  /// expired chunk still needs a query.
  private struct Chunk {
    var generation: UInt64
    var spans: [Span]
  }

  private var chunks: [Chunk?] = []

  mutating func keep(chunk: Int, from previous: UInt64, to generation: UInt64) {
    guard hasColour(chunk: chunk, generation: previous) else { return }
    chunks[chunk]?.generation = generation
  }

  private func spans(in chunk: Int, generation: UInt64) -> [Span] {
    guard hasColour(chunk: chunk, generation: generation) else { return [] }
    return chunks[chunk]?.spans ?? []
  }

  /// The part of the chunk, in offsets from the line's start, that draws differently now: from
  /// the first span that changed to the last. Nil if none did: no colour and no spans draw the
  /// same.
  @discardableResult
  mutating func set(_ spans: [Span], chunk: Int, generation: UInt64) -> NSRange? {
    if chunks.count <= chunk {
      chunks.append(contentsOf: Array(repeating: nil, count: chunk + 1 - chunks.count))
    }
    let changed = Self.changedPart(from: self.spans(in: chunk, generation: generation), to: spans)
    chunks[chunk] = Chunk(generation: generation, spans: spans)
    return changed
  }

  /// The colour after an edit replaced `old` of the line with `newLength` units: spans before it
  /// stay where they are, those after move with their text, and what the edit put has none until
  /// it is coloured.
  mutating func edited(replacing old: NSRange, with newLength: Int, generation: UInt64) {
    let (before, after) = taken(from: old.location, skipping: old.length, generation: generation)
    put(before + after.map { $0.moved(by: old.location + newLength) }, generation: generation)
  }

  /// The colour of the text after `old`, which an edit that split the line there sent to another
  /// line, taken from this one; in offsets from that text's start.
  mutating func split(after old: NSRange, generation: UInt64) -> [Span] {
    let (before, after) = taken(from: old.location, skipping: old.length, generation: generation)
    put(before, generation: generation)
    return after
  }

  /// `spans` moved by `offset`, as the colour of a line that holds them there.
  init(_ spans: [Span], at offset: Int, generation: UInt64) {
    put(spans.map { $0.moved(by: offset) }, generation: generation)
  }

  /// The spans before `offset`, cut there, in offsets from the line's start.
  func spans(before offset: Int, generation: UInt64) -> [Span] {
    allSpans(generation: generation).compactMap { span in
      span.start < offset
        ? Span(start: span.start, end: min(span.end, offset), colour: span.colour) : nil
    }
  }

  /// The spans after `offset`, cut there, in offsets from it.
  func spans(after offset: Int, generation: UInt64) -> [Span] {
    allSpans(generation: generation).compactMap { span in
      span.end > offset
        ? Span(start: max(span.start, offset) - offset, end: span.end - offset, colour: span.colour)
        : nil
    }
  }

  /// Every span of every chunk, in order.
  private func allSpans(generation: UInt64) -> some Sequence<Span> {
    chunks.lazy.compactMap { $0?.generation == generation ? $0?.spans : nil }.joined()
  }

  func hasNoSpans(generation: UInt64) -> Bool {
    chunks.allSatisfy { $0?.generation != generation || $0?.spans.isEmpty == true }
  }

  init() {}

  /// Takes out every chunk from the one `offset` is in: the spans before `offset`, in offsets from
  /// the line's start, and those after the `skipped` units there, in offsets from their end. A
  /// span cut by them keeps its parts on either side.
  private mutating func taken(
    from offset: Int, skipping skipped: Int, generation: UInt64
  ) -> (before: [Span], after: [Span]) {
    let first = offset / ColourTable.chunkLength
    guard first < chunks.count else { return ([], []) }
    let end = offset + skipped
    var before: [Span] = []
    var after: [Span] = []
    for index in first..<chunks.count {
      for span in spans(in: index, generation: generation) {
        if span.start < offset {
          before.append(Span(start: span.start, end: min(span.end, offset), colour: span.colour))
        }
        if span.end > end {
          after.append(
            Span(start: max(span.start, end) - end, end: span.end - end, colour: span.colour))
        }
      }
    }
    chunks.removeSubrange(first...)
    return (before, after)
  }

  /// Adds `spans`, sorted and past every span the line has, to the chunks they are in: a span
  /// across chunks is cut at their edges.
  private mutating func put(_ spans: [Span], generation: UInt64) {
    let length = ColourTable.chunkLength
    for var span in spans {
      while span.start < span.end {
        let chunk = span.start / length
        let end = min(span.end, (chunk + 1) * length)
        if chunks.count <= chunk {
          chunks.append(contentsOf: Array(repeating: nil, count: chunk + 1 - chunks.count))
        }
        if chunks[chunk] == nil { chunks[chunk] = Chunk(generation: generation, spans: []) }
        chunks[chunk]!.spans.append(Span(start: span.start, end: end, colour: span.colour))
        span.start = end
      }
    }
  }

  /// Whether the chunk has been coloured since it was last cleared, with spans or without.
  func hasColour(chunk: Int, generation: UInt64) -> Bool {
    chunk < chunks.count && chunks[chunk]?.generation == generation
  }

  /// The part of the chunk that draws differently now, as ``set(_:chunk:generation:)`` gives it.
  @discardableResult
  mutating func clear(chunk: Int, generation: UInt64) -> NSRange? {
    guard chunk < chunks.count else { return nil }
    let changed = Self.changedPart(from: spans(in: chunk, generation: generation), to: [])
    chunks[chunk] = nil
    return changed
  }

  /// Where `old` and `new` differ: past the spans they start with alike, and before those they end
  /// with alike, each span left in either.
  private static func changedPart(from old: [Span], to new: [Span]) -> NSRange? {
    guard old != new else { return nil }
    var head = 0
    while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
    var tail = 0
    while tail < old.count - head, tail < new.count - head,
      old[old.count - 1 - tail] == new[new.count - 1 - tail]
    {
      tail += 1
    }
    let differing = old[head..<(old.count - tail)] + new[head..<(new.count - tail)]
    guard let start = differing.map(\.start).min(), let end = differing.map(\.end).max() else {
      return nil
    }
    return NSRange(location: start, length: end - start)
  }

  func spans(overlapping range: NSRange, generation: UInt64) -> [Span] {
    guard !chunks.isEmpty else { return [] }
    let chunkLength = ColourTable.chunkLength
    let first = range.location / chunkLength
    let last = max(first, (max(range.max, range.location + 1) - 1) / chunkLength)
    guard first < chunks.count else { return [] }
    if first == last || last >= chunks.count && first == chunks.count - 1 {
      return spans(in: first, generation: generation)
    }
    var out: [Span] = []
    for chunk in first...min(last, chunks.count - 1) {
      out += spans(in: chunk, generation: generation)
    }
    return out
  }
}
