import AppKit
import CoreText

/// The rows of a long line, laid out only where they are looked at (ADR 0087, #893), as Zed and
/// VS Code lay out long lines: no line is cut, and what a frame typesets is a screenful however
/// long the line is.
///
/// The rows live in the line's fragment tree, as an ordinary line's do, so everything that reads
/// fragments by offset or by y finds them. Three kinds share the tree:
/// - Rows before the `frontier` are exact: broken from the line's start, a chunk at a time
///   (``RowBreaker``).
/// - Rows after it were broken from somewhere else: a row an edit didn't touch, broken before the
///   edit, or an island broken from where a jump landed, far past the frontier. Each run of them is
///   right from its first row on, so when breaking from the frontier lands on a row's start, every
///   row from there to the next estimate is exact too.
/// - Estimates stand for rows not broken yet, at an average row length.
///
/// A row is typeset (shaped) only when it is drawn or asked for.
final class LongLineRows {
  /// Lines longer than this, in UTF-16 units, are laid out this way; shorter ones whole.
  static let threshold = 4_096
  /// How far past the frontier rows are broken exactly before a jump lands in an island instead.
  var exactReach = 24_576

  let rows: TextLineStorage<LineFragment>
  private(set) var displayData: TextLine.DisplayData
  private(set) var length: Int
  /// Rows before this offset in the line are exact.
  private(set) var frontier = 0
  private var exactRows = 0
  private var breaker: RowBreaker
  /// The width rows break at: the view's with wrap on, a wide one with wrap off.
  var breakWidth: CGFloat { breaker.width }

  init(
    rows: TextLineStorage<LineFragment>, length: Int, displayData: TextLine.DisplayData,
    breakWidth: CGFloat
  ) {
    self.rows = rows
    self.length = length
    self.displayData = displayData
    breaker = RowBreaker(width: breakWidth, strategy: displayData.breakStrategy)
    rows.removeAll()
    if length > 0 { insertEstimate(length: length, at: 0) }
  }

  /// A row's height until it is typeset: the line height estimate, already scaled.
  var rowHeight: CGFloat { displayData.estimatedLineHeight }

  /// Rows typeset before this generation are typeset again when next looked at.
  private var generation = 0

  /// Whether these rows still fit the line: broken the same way, for a line of `length`.
  func fits(length: Int, displayData: TextLine.DisplayData, breakWidth: CGFloat) -> Bool {
    length == self.length && breakWidth == self.breakWidth
      && displayData.breakStrategy == self.displayData.breakStrategy
      && displayData.lineHeightMultiplier == self.displayData.lineHeightMultiplier
      && displayData.estimatedLineHeight == self.displayData.estimatedLineHeight
  }

  /// Has every row typeset again when next looked at, as its attributes may have changed.
  func reshape() {
    generation += 1
    typesetters.removeAll()
  }

  /// Whether `row` is broken and typeset as it is now, ready to show.
  func isLaidOut(_ row: LineFragment) -> Bool {
    !row.isEstimate && row.isShaped && row.shapeGeneration == generation
  }

  /// The average row length so far, to size estimates.
  var averageRowLength: Double {
    exactRows > 0
      ? max(Double(frontier) / Double(exactRows), 1)
      : averageHint ?? max(Double(breaker.width) / max(rowHeight * 0.5, 1), 1)
  }

  // MARK: - Rows near a place

  /// Breaks and shapes the rows from `minY` to `maxY` (from the line's top), keeping the view on
  /// the text at its top. Returns how far that text moved down, for the view to follow it.
  /// - Parameters:
  ///   - viewTop: The view's top, from the line's top: the text there stays put. `minY` if not
  ///     given.
  ///   - kept: The text to keep at `viewTop`, when that is known from rows broken before (the
  ///     view's width changed). The text at `viewTop` now if not.
  @discardableResult
  func ensureRows(
    from minY: CGFloat, to maxY: CGFloat, viewTop: CGFloat? = nil, keeping kept: Int? = nil,
    text: Typesetter.LineText, line: TextLine
  ) -> CGFloat {
    guard length > 0 else { return 0 }
    let minY = max(minY, 0)
    let viewTop = max(viewTop ?? minY, minY)
    let anchor = min(max(kept ?? offset(atY: viewTop, rowAfterSliver: true), 0), length - 1)
    // Where the anchor is in the view now: the part to fill is kept around it as it moves.
    let anchorY = kept == nil ? y(ofOffset: anchor) : viewTop
    let above = anchorY - minY
    let span = max(maxY - minY, 1)
    var top: CGFloat { max(y(ofOffset: anchor) - above, 0) }
    // The anchor's own estimate first, broken from the anchor: it lands at a row's start, and the
    // rows broken above it later move it by whole rows.
    if let position = rows.getLine(atOffset: anchor), position.data.isEstimate {
      breakEstimate(position, at: anchor, until: { top + span }, text: text)
    }
    var steps = 0
    while steps < 256, let estimate = firstEstimate(from: top, to: top + span) {
      steps += 1
      let from = max(top, estimate.yPos)
      let target =
        estimate.range.location
        + Int((from - estimate.yPos) / max(estimate.height, 1) * Double(estimate.range.length))
      breakEstimate(estimate, at: target, until: { top + span }, text: text)
    }
    shapeRows(from: top, to: top + span, text: text, line: line)
    return y(ofOffset: anchor) - anchorY
  }

  /// Breaks rows of `estimate` from `target` down to `bottom`: exactly from the frontier when
  /// that is near, as an island otherwise.
  private func breakEstimate(
    _ estimate: TextLineStorage<LineFragment>.TextLinePosition, at target: Int,
    until bottom: () -> CGFloat, text: Typesetter.LineText
  ) {
    if estimate.range.location == frontier, target - frontier <= exactReach {
      // An estimate with rows an edit kept after it, left by the edit or by a settling step: break
      // it, and a few rows past, and leave the rest of the kept rows standing until settling,
      // between frames, breaks them again. Each row broken here is drawn again in this frame.
      // So do rows broken from somewhere else after it, an island: broken through here they would
      // be broken again all at once, in a frame, every row in view; settling breaks them a few
      // rows a step.
      let keptFrom = estimate.range.max
      let beforeRows =
        defersRowsAfterEdits && keptFrom < length
        && rows.getLine(atOffset: keptFrom).map { !$0.data.isEstimate } == true
      advanceFrontier(text: text, rowsAtATime: beforeRows ? Self.rowsAfterEdit : nil) {
        guard let next = self.rows.getLine(atOffset: self.frontier) else { return true }
        if next.yPos >= bottom() && self.frontier > target { return true }
        return beforeRows && self.frontier > target && self.frontier >= keptFrom
          && self.bridge(at: self.frontier)
      }
    } else {
      let from = y(ofOffset: target)
      island(at: target, covering: max(bottom() - from, rowHeight), in: estimate, text: text)
    }
  }

  /// The row holding `offset`, broken and shaped.
  func row(atOffset offset: Int, text: Typesetter.LineText, line: TextLine)
    -> TextLineStorage<LineFragment>.TextLinePosition?
  {
    guard length > 0 else { return rows.first }
    let clamped = min(max(offset, 0), length - 1)
    if let position = rows.getLine(atOffset: clamped), position.data.isEstimate {
      if position.range.location == frontier, clamped - frontier <= exactReach {
        // After an edit, a few rows at a time: the caret is near the edit.
        advanceFrontier(
          text: text, rowsAtATime: nearEdit(clamped) ? Self.rowsAfterEdit : nil
        ) { self.frontier > clamped || self.frontier >= self.length }
      } else {
        island(at: clamped, covering: rowHeight, in: position, text: text)
      }
    }
    guard let position = rows.getLine(atOffset: clamped) else { return nil }
    shape(position, text: text, line: line)
    return rows.getLine(atOffset: clamped)
  }

  /// The row at `y` from the line's top, broken and shaped.
  func row(atY y: CGFloat, text: Typesetter.LineText, line: TextLine)
    -> TextLineStorage<LineFragment>.TextLinePosition?
  {
    ensureRows(from: y, to: y + 1, text: text, line: line)
    return rows.getLine(atPosition: min(max(y, 0), max(rows.height - 0.5, 0)))
  }

  // MARK: - Breaking

  /// Breaks rows from the frontier, a chunk at a time, until `done` says so or the line ends.
  /// - Parameter rowsAtATime: How many rows a chunk is about, if not the usual.
  func advanceFrontier(
    text: Typesetter.LineText, rowsAtATime: Int? = nil, until done: () -> Bool
  ) {
    while frontier < length, !done() {
      applyExact(breakRows(from: frontier, rowsAtATime: rowsAtATime, text: text))
      // Well past the last edit: its rows are all broken again.
      if let lastEditEnd, frontier > lastEditEnd, !nearEdit(frontier) { self.lastEditEnd = nil }
    }
    // Stopped among an edit's kept rows: what is left of the one broken into stands in for it,
    // rather than be broken with every row in view after it.
    if defersRowsAfterEdits, frontier < length, keptChain != nil { _ = bridge(at: frontier) }
  }

  /// About how many rows past an edit are broken in its keystroke: the rest wait for settling.
  static let rowsAfterEdit = 4

  /// Where the last edit's estimate ends, and the rows it kept start.
  private var lastEditEnd: Int?

  /// Whether `offset` is within a few rows of the last edit, still to be broken again: the caret
  /// and the rows around it.
  private func nearEdit(_ offset: Int) -> Bool {
    guard let lastEditEnd else { return false }
    return abs(offset - lastEditEnd) <= Int(averageRowLength * Double(Self.rowsAfterEdit * 2))
  }

  /// Whether rows an edit kept wait for settling to be broken again (tests turn it off).
  var defersRowsAfterEdits = true

  /// Puts exact rows of `lengths` at the frontier, in place of what was there, and moves the
  /// frontier past them, or further where they meet rows already right.
  private func applyExact(_ lengths: [Int]) {
    var start = frontier
    for rowLength in lengths {
      if let existing = rows.getLine(atOffset: start), existing.range.location == start,
        existing.data.isBroken
      {
        // Broken from here before, on the same text: so is every row up to the next estimate.
        resync(from: existing)
        return
      }
      replace(NSRange(location: start, length: rowLength), withRowOf: rowLength)
      start += rowLength
      exactRows += 1
      frontier = start
    }
  }

  /// Whether the rows from `offset`, the frontier, are rows an edit kept, with no estimate before
  /// them to leave a gap. A short estimate there, the end of a kept row that breaking ran into,
  /// becomes a row, a bridge, until it is broken again.
  private func bridge(at offset: Int) -> Bool {
    guard let position = rows.getLine(atOffset: offset), position.range.location == offset
    else { return false }
    guard position.data.isEstimate else { return true }
    guard Double(position.range.length) <= averageRowLength * 2,
      position.range.max < length, let next = rows.getLine(atOffset: position.range.max),
      !next.data.isEstimate
    else { return false }
    // A short leftover goes with the kept row after it, which then runs a little past the width
    // for a frame or two: as a row of its own it would move every row below down one.
    let range =
      Double(position.range.length) < averageRowLength / 2
      ? NSRange(location: offset, length: next.range.max - offset) : position.range
    replace(range, withRowOf: range.length)
    rows.getLine(atOffset: offset)?.data.isBridge = true
    // An edit's kept rows past the bridge are still right from their first on.
    if let chain = keptChain, chain.contains(offset) {
      keptChain = range.max < chain.upperBound ? range.max..<chain.upperBound : nil
    }
    return true
  }

  /// The lengths of rows from `start`, a row's start, broken a few rows' worth at a time. The
  /// typesetter that broke them is kept for a while, so typesetting those rows to draw them
  /// needn't typeset their text again.
  private func breakRows(from start: Int, rowsAtATime: Int? = nil, text: Typesetter.LineText)
    -> [Int]
  {
    let level = embeddingLevel(text: text)
    let chunkLength =
      rowsAtATime.map { Int(averageRowLength * Double($0 + 1)) }
      ?? min(max(Self.minChunkLength, Int(averageRowLength * 8)), Self.maxChunkLength)
    let broken = breaker.broken(
      in: text, length: length, from: start,
      after: clusterStart(max(start - Self.shapingContext, 0), text: text),
      chunkLength: chunkLength,
      prepare: { Self.directed($0, rightToLeft: level == 1) })
    typesetters.append((broken.range, broken.typesetter))
    if typesetters.count > Self.keptTypesetters { typesetters.removeFirst() }
    return broken.lengths
  }

  /// The length of each row of the line from `start` (a row's start), broken as `breakRows` breaks
  /// them but keeping nothing: the rows already here and the typesetters stay as they are. Up to
  /// the row holding `through`, a chunk or so past it, or to the line's end with none.
  /// Accessibility counts a long line's rows with it, never from estimates (#894).
  func rowLengths(text: Typesetter.LineText, from start: Int = 0, through end: Int? = nil)
    -> [Int]
  {
    let level = embeddingLevel(text: text)
    var lengths: [Int] = []
    var start = start
    while start < length, start <= end ?? length {
      // To an offset, a chunk only a little past it: a caret a few rows past the rows kept since
      // an edit breaks those few rows, not eight of the longest.
      let chunk =
        end.map {
          min(max($0 - start + Self.minChunkLength, Self.minChunkLength), Self.maxChunkLength)
        }
        ?? Self.maxChunkLength
      let broken = breaker.broken(
        in: text, length: length, from: start,
        after: clusterStart(max(start - Self.shapingContext, 0), text: text),
        chunkLength: chunk,
        prepare: { Self.directed($0, rightToLeft: level == 1) })
      let advance = broken.lengths.reduce(0, +)
      guard advance > 0 else { break }
      lengths.append(contentsOf: broken.lengths)
      start += advance
    }
    return lengths
  }

  /// How many typesetters `breakRows` keeps: enough for the rows in view of a few long lines.
  static let keptTypesetters = 48
  /// The most text a chunk is sized to, before it doubles for a longer row. Chunks are about eight
  /// rows: breaking stops on time only between them.
  static let maxChunkLength = 65_536
  static let minChunkLength = 512
  /// Typesetters of the line's text, by the range they typeset, most recent last.
  private var typesetters: [(range: NSRange, typesetter: CTTypesetter)] = []

  /// A kept typesetter that typeset `range` with the text around it.
  private func keptTypesetter(for range: NSRange) -> (range: NSRange, typesetter: CTTypesetter)? {
    typesetters.last { kept in
      (kept.range.location <= range.location - Self.shapingContext || kept.range.location == 0)
        && kept.range.location <= range.location
        && (kept.range.max >= range.max + Self.shapingContext || kept.range.max == length)
        && kept.range.max >= range.max
    }
  }

  /// Makes every row from `position` up to the next estimate exact.
  private func resync(from position: TextLineStorage<LineFragment>.TextLinePosition) {
    // Breaking caught up with rows already right: the last edit's are all broken again.
    lastEditEnd = nil
    if let chain = keptChain, chain.contains(position.range.location) {
      // An edit's kept rows: no need to walk them, however many.
      keptChain = nil
      frontier = min(chain.upperBound, length)
      exactRows = countRows(before: frontier)
      if frontier < length, let next = rows.getLine(atOffset: frontier),
        next.range.location == frontier, next.data.isBroken
      {
        resync(from: next)
      }
      return
    }
    var current: TextLineStorage<LineFragment>.TextLinePosition? = position
    while let row = current, row.data.isBroken {
      exactRows += 1
      frontier = row.range.max
      current = rows.getLine(atOffset: row.range.max)
      if row.range.max >= length { break }
    }
  }

  /// Breaks rows from `offset`, inside `estimate`, until they are `height` tall: an island of
  /// rows, right from its first on, in the estimate's place there.
  private func island(
    at offset: Int, covering height: CGFloat,
    in estimate: TextLineStorage<LineFragment>.TextLinePosition, text: Typesetter.LineText
  ) {
    let anchor = clusterStart(
      max(estimate.range.location, min(offset, estimate.range.max - 1)), text: text)
    var lengths: [Int] = []
    var end = anchor
    let rowsNeeded = Int((height / max(rowHeight, 1)).rounded(.up)) + 2
    // The island ends where the estimate does. The rows after it, broken from somewhere else,
    // stay as they are, unless they are a few, as the caret's after a jump: it breaks on through
    // them, so the row that doesn't meet them isn't next to the caret, in view.
    var limit = estimate.range.max
    if let shortRunEnd = shortRunEnd(from: limit) { limit = shortRunEnd }
    while end < limit, lengths.count < rowsNeeded {
      let more = breakRows(from: end, text: text)
      lengths += more
      end += more.reduce(0, +)
    }
    var start = anchor
    for rowLength in lengths where start < limit {
      if start >= estimate.range.max, let existing = rows.getLine(atOffset: start),
        existing.range.location == start, existing.data.isBroken
      {
        return  // Landed on a row of the run: it and those after it are right.
      }
      // What is left of a row that runs into rows that stay stands in for it until settling
      // breaks it again.
      let meetsRows = limit < length && rows.getLine(atOffset: limit)?.data.isEstimate == false
      let cut = meetsRows ? min(rowLength, limit - start) : rowLength
      replace(NSRange(location: start, length: cut), withRowOf: cut)
      if cut < rowLength { rows.getLine(atOffset: start)?.data.isBridge = true }
      start += cut
    }
  }

  /// How far into a range an estimate must reach to be broken for it: less is rounding.
  static let sliver: CGFloat = 1

  /// How many rows broken from somewhere else an island breaks through, at most.
  static let shortRun = 16

  /// Where a run of a few rows from `offset` ends, when an estimate or the line's end follows
  /// it: nil if there are no rows there, or more than a few.
  private func shortRunEnd(from offset: Int) -> Int? {
    var next = offset
    var count = 0
    while next < length, let row = rows.getLine(atOffset: next), row.range.location == next,
      !row.data.isEstimate
    {
      count += 1
      if count > Self.shortRun { return nil }
      next = row.range.max
    }
    return count > 0 ? next : nil
  }

  /// The start of the character at `offset`, so a row never starts inside one.
  private func clusterStart(_ offset: Int, text: Typesetter.LineText) -> Int {
    let from = max(0, offset - RowBreaker.lookahead)
    let to = min(length, offset + RowBreaker.lookahead)
    let around = text(NSRange(location: from, length: to - from)).string as NSString
    guard offset - from < around.length else { return offset }
    return from + around.rangeOfComposedCharacterSequence(at: offset - from).location
  }

  // MARK: - Tree edits

  /// Puts one unshaped row over `range`, in place of every row and estimate it overlaps. What
  /// those covered outside `range` becomes estimates.
  private func replace(_ range: NSRange, withRowOf rowLength: Int) {
    let (start, removed) = removeRows(over: range)
    var at = start
    let before = range.location - start
    let after = start + removed - range.max
    if before > 0 {
      insertEstimate(length: before, at: at)
      at += before
    }
    rows.insert(line: makeRow(), atOffset: at, length: rowLength, height: rowHeight)
    at += rowLength
    if after > 0 {
      insertEstimate(length: after, at: at)
      mergeEstimates(around: at + after)
    }
    if before > 0 { mergeEstimates(around: start) }
  }

  /// Removes every row and estimate that overlaps `range`. Returns where the first one started and
  /// how much they covered, in offsets from before the removal.
  private func removeRows(over range: NSRange) -> (start: Int, removed: Int) {
    guard range.location < rows.length, let first = rows.getLine(atOffset: range.location) else {
      return (range.location, 0)
    }
    let start = first.range.location
    var removed = 0
    // Many rows go at once (Return in a settled line takes all after it): building the tree again
    // from the rows that stay costs much less than taking rows out one at a time.
    let lastOffset = min(max(range.max, range.location + 1), rows.length) - 1
    if let last = rows.getLine(atOffset: lastOffset) {
      let going = last.index - first.index + 1
      if going >= Self.rowsRemovedByRebuild, going * 4 > rows.count - going {
        var staying: [TextLineStorage<LineFragment>.BuildItem] = []
        staying.reserveCapacity(rows.count - going)
        for row in rows where row.index < first.index || row.index > last.index {
          staying.append(.init(data: row.data, length: row.range.length, height: row.height))
        }
        rows.build(from: staying, estimatedLineHeight: rowHeight)
        return (start, last.range.max - start)
      }
    }
    // A removed row's followers move back to its start.
    while start < rows.length, start + removed < max(range.max, range.location + 1),
      let position = rows.getLine(atOffset: start)
    {
      removed += position.range.length
      rows.delete(lineAt: start)
    }
    return (start, removed)
  }

  private func makeRow() -> LineFragment {
    let row = LineFragment(
      contents: [], width: 0, height: rowHeight / displayData.lineHeightMultiplier, descent: 0,
      lineHeightMultiplier: displayData.lineHeightMultiplier)
    row.isShaped = false
    return row
  }

  private func insertEstimate(length estimateLength: Int, at offset: Int) {
    let count = max(1, Int((Double(estimateLength) / averageRowLength).rounded(.up)))
    let estimate = LineFragment(
      contents: [], width: 0,
      height: CGFloat(count) * rowHeight / displayData.lineHeightMultiplier, descent: 0,
      lineHeightMultiplier: displayData.lineHeightMultiplier)
    estimate.isShaped = false
    estimate.estimatedRows = count
    rows.insert(
      line: estimate, atOffset: offset, length: estimateLength, height: CGFloat(count) * rowHeight)
  }

  /// Two estimates side by side become one.
  private func mergeEstimates(around offset: Int) {
    guard offset < rows.length, let next = rows.getLine(atOffset: offset), next.data.isEstimate,
      offset > 0, let previous = rows.getLine(atOffset: offset - 1), previous.data.isEstimate,
      previous.range.max == next.range.location
    else { return }
    let start = previous.range.location
    let total = previous.range.length + next.range.length
    rows.delete(lineAt: next.range.location)
    rows.delete(lineAt: start)
    insertEstimate(length: total, at: start)
  }

  // MARK: - Shaping

  private func shapeRows(
    from minY: CGFloat, to maxY: CGFloat, text: Typesetter.LineText, line: TextLine
  ) {
    var y = max(minY, 0)
    var count = 0
    while y < maxY, let position = rows.getLine(atPosition: y), count < 10_000 {
      count += 1
      shape(position, text: text, line: line)
      guard let shaped = rows.getLine(atOffset: position.range.location) else { break }
      y = shaped.yPos + max(shaped.height, 1)
      if shaped.range.max >= length { break }
    }
  }

  /// Typesets the row at `position`, if it isn't already, and keeps its height in the tree.
  func shape(
    _ position: TextLineStorage<LineFragment>.TextLinePosition, text: Typesetter.LineText,
    line: TextLine
  ) {
    let row = position.data
    row.textLine = line
    row.lineRange = position.range
    guard !row.isEstimate, !row.isShaped || row.shapeGeneration != generation else { return }
    // The line's direction, not the row's: a row of a left-to-right line that starts with Arabic
    // still lays its words out left to right.
    // With some of the text around it: the direction of a space or a comma at the row's edge
    // comes from the letters on either side of it, as when the whole line is typeset. The
    // typesetter that broke the row has that text, if it is still kept.
    let typesetter: CTTypesetter
    let start: Int
    if let kept = keptTypesetter(for: position.range) {
      typesetter = kept.typesetter
      start = kept.range.location
    } else {
      let level = embeddingLevel(text: text)
      start = clusterStart(max(position.range.location - Self.shapingContext, 0), text: text)
      let end = min(position.range.max + Self.shapingContext, length)
      let string = Self.directed(
        text(NSRange(location: start, length: end - start)), rightToLeft: level == 1)
      typesetter = CTTypesetterCreateWithAttributedString(string)
    }
    let ctLine = CTTypesetterCreateLine(
      typesetter,
      CFRange(location: position.range.location - start, length: position.range.length))
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
    row.contents = [.init(data: .text(line: ctLine), width: width)]
    row.width = width
    row.height = ascent + descent + leading
    row.descent = descent
    row.scaledHeight = row.height * displayData.lineHeightMultiplier
    row.isShaped = true
    row.shapeGeneration = generation
    if row.scaledHeight != position.height {
      rows.update(
        atOffset: position.range.location, delta: 0,
        deltaHeight: row.scaledHeight - position.height)
    }
  }

  /// The line's paragraph embedding level, 0 left to right or 1 right to left, once found.
  private var embeddingLevel: Int?
  /// Whether an edit touched the text the direction is found in (``directionScan``).
  private var directionMayChange = false

  /// Whether an edit changed the line's base direction: deleting a Latin label before Arabic text
  /// makes the line right to left. Its rows were broken and typeset the other way.
  func directionChanged(text: Typesetter.LineText) -> Bool {
    guard directionMayChange else { return false }
    directionMayChange = false
    guard let before = embeddingLevel else { return false }
    embeddingLevel = nil
    return embeddingLevel(text: text) != before
  }

  /// The line's base direction: 1 if right to left, from its first strong letter.
  private func embeddingLevel(text: Typesetter.LineText) -> Int {
    if let embeddingLevel { return embeddingLevel }
    let level = Self.paragraphLevel(
      of: text(NSRange(location: 0, length: min(length, Self.directionScan))).string)
    embeddingLevel = level
    return level
  }
  /// How much of the text on each side of a row it is typeset with.
  static let shapingContext = 32
  /// How far into the line its direction is looked for.
  static let directionScan = 4_096

  /// The paragraph embedding level of text whose first strongly directional character is in
  /// `string` (Unicode's bidi rules P2 and P3): 1 when that is a right-to-left letter. Letters of
  /// the right-to-left scripts are told by their blocks; any other letter is left to right.
  static func paragraphLevel(of string: String) -> Int {
    for scalar in string.unicodeScalars {
      let value = scalar.value
      let rightToLeft =
        (0x0590...0x08FF).contains(value) || (0xFB1D...0xFDFF).contains(value)
        || (0xFE70...0xFEFF).contains(value) || (0x1_0800...0x1_0FFF).contains(value)
        || (0x1_E800...0x1_EFFF).contains(value)
      if rightToLeft, scalar.properties.isAlphabetic { return 1 }
      if scalar.properties.isAlphabetic { return 0 }
    }
    return 0
  }

  /// `text` with its paragraph's base writing direction set, keeping its other paragraph style.
  static func directed(_ text: NSAttributedString, rightToLeft: Bool) -> NSAttributedString {
    let directed = NSMutableAttributedString(attributedString: text)
    let whole = NSRange(location: 0, length: directed.length)
    directed.enumerateAttribute(.paragraphStyle, in: whole) { value, range, _ in
      let style =
        (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
        ?? NSMutableParagraphStyle()
      style.baseWritingDirection = rightToLeft ? .rightToLeft : .leftToRight
      directed.addAttribute(.paragraphStyle, value: style, range: range)
    }
    return directed
  }

  // MARK: - Edits

  /// Takes an edit to the line: `oldRange`, in offsets from the line's start before it, became
  /// `newLength` units. The rows it touched, and the row before them (whose break can depend on
  /// what follows it), become an estimate to break again; the rows after it keep their shapes and
  /// are right from their first on.
  func edited(replacing oldRange: NSRange, with newLength: Int) {
    let delta = newLength - oldRange.length
    typesetters.removeAll()
    if oldRange.location < Self.directionScan { directionMayChange = true }
    // The row before the edited one: its break can depend on what follows it.
    var clearStart = oldRange.location
    if let row = rows.getLine(atOffset: min(oldRange.location, max(length - 1, 0))) {
      clearStart = row.range.location
      if clearStart > 0, let previous = rows.getLine(atOffset: clearStart - 1) {
        clearStart = previous.range.location
      }
    }
    var clearEnd = length
    if oldRange.max < length, let row = rows.getLine(atOffset: oldRange.max) {
      clearEnd = row.range.max
    }
    let (start, removed) = removeRows(
      over: NSRange(location: clearStart, length: max(clearEnd - clearStart, 0)))
    clearStart = start
    length += delta
    let cleared = removed + delta
    if cleared > 0 {
      insertEstimate(length: cleared, at: clearStart)
      mergeEstimates(around: clearStart + cleared)
      mergeEstimates(around: clearStart)
    }
    let keptStart = clearStart + max(cleared, 0)
    lastEditEnd = keptStart
    if let chain = keptChain {
      // Rows of an earlier edit's chain: those after this edit move with it; an edit inside the
      // chain ends it, and the rows after are found by walking.
      if start + removed <= chain.lowerBound {
        keptChain = (chain.lowerBound + delta)..<(chain.upperBound + delta)
      } else if start >= chain.upperBound {
        // After the chain: it doesn't move.
      } else if start > chain.lowerBound {
        keptChain = chain.lowerBound..<start
      } else {
        keptChain = nil
      }
    }
    if frontier > clearStart {
      // The rows from the edit's end to where the frontier was are one chain, broken from the
      // line's start: when breaking again lands on one of their starts, it can skip to the end.
      if frontier > start + removed { keptChain = keptStart..<(frontier + delta) }
      frontier = clearStart
      exactRows = countRows(before: clearStart)
    }
  }

  /// The rows for a new line of `prefix` units and then this line's text from `offset`, as a line
  /// break typed before `offset` makes (Return). The rows after the one `offset` is in go to it as
  /// they are, as an edit keeps the rows after it: the row objects themselves, so their views
  /// only move. Call it before this line takes the edit.
  /// - Parameter text: The new line's text.
  func splitOff(from offset: Int, prefix: Int, text: Typesetter.LineText) -> LongLineRows {
    let tail = LongLineRows(
      rows: TextLineStorage<LineFragment>(), length: prefix + length - offset,
      displayData: displayData, breakWidth: breakWidth)
    tail.generation = generation
    tail.averageHint = averageRowLength
    // Rows typeset for a line that runs the other way would stay so, once settling ran into them.
    guard offset < length, let cut = rows.getLine(atOffset: offset),
      tail.embeddingLevel(text: text) == embeddingLevel
    else { return tail }
    // Rows broken one after another, with no estimate between, are right from their first on.
    var kept: [TextLineStorage<LineFragment>.TextLinePosition] = []
    var next = cut.range.max
    var height: CGFloat = 0
    while next < length, height < Self.rowsKeptBySplit,
      let row = rows.getLine(atOffset: next), row.range.location == next, row.data.isBroken
    {
      kept.append(row)
      height += row.height
      next = row.range.max
    }
    guard let first = kept.first else { return tail }
    let keptStart = prefix + first.range.location - offset
    let keptEnd = prefix + next - offset
    tail.rows.removeAll()
    if keptStart > 0 { tail.insertEstimate(length: keptStart, at: 0) }
    var at = keptStart
    for row in kept {
      tail.rows.insert(line: row.data, atOffset: at, length: row.range.length, height: row.height)
      at += row.range.length
    }
    if keptEnd < tail.length { tail.insertEstimate(length: tail.length - keptEnd, at: keptEnd) }
    tail.keptChain = keptStart..<keptEnd
    tail.lastEditEnd = keptStart
    return tail
  }

  /// How tall the rows a split takes to the new line are, at most: a few screens.
  static let rowsKeptBySplit: CGFloat = 4_096

  /// An edit that takes this many rows out, and more than a fifth of the rows, builds the tree
  /// again from those that stay: one by one, a row costs about 3.5 µs.
  static let rowsRemovedByRebuild = 64

  /// The average row length of the line this one was split from, until it has rows of its own.
  private var averageHint: Double?

  /// Rows after an edit that were broken from the line's start before it, and are right again from
  /// the first of them breaking from the frontier lands on.
  private var keptChain: Range<Int>?

  private func countRows(before offset: Int) -> Int {
    guard offset > 0, let row = rows.getLine(atOffset: offset - 1) else { return 0 }
    return row.index + 1
  }

  // MARK: - Positions

  /// The offset at `y`, inside an estimate in proportion to its rows.
  /// - Parameter rowAfterSliver: Whether `y` a sliver above the end of an estimate is taken as the
  ///   row after it: the view's top, scrolled to a whole point, can stop a fraction of one above
  ///   rows it followed. The estimate's last few characters, broken there, would be a row.
  func offset(atY y: CGFloat, rowAfterSliver: Bool = false) -> Int {
    guard let position = rows.getLine(atPosition: min(max(y, 0), max(rows.height - 0.5, 0))) else {
      return 0
    }
    guard position.data.isEstimate else { return position.range.location }
    if rowAfterSliver, position.yPos + position.height - y < Self.sliver,
      position.range.max < length
    {
      return position.range.max
    }
    let fraction = (y - position.yPos) / max(position.height, 1)
    return position.range.location + Int(fraction * Double(position.range.length))
  }

  /// The y of `offset`'s row, inside an estimate in proportion to its rows.
  func y(ofOffset offset: Int) -> CGFloat {
    guard let position = rows.getLine(atOffset: min(max(offset, 0), max(length - 1, 0))) else {
      return 0
    }
    guard position.data.isEstimate else { return position.yPos }
    let fraction = Double(offset - position.range.location) / Double(max(position.range.length, 1))
    return position.yPos + fraction * position.height
  }

  private func firstEstimate(from minY: CGFloat, to maxY: CGFloat)
    -> TextLineStorage<LineFragment>.TextLinePosition?
  {
    for position in rows.linesStartingAt(max(minY, 0), until: maxY)
    where position.data.isEstimate {
      // One that ends a hair inside, from rounding, isn't in the range: broken there, it would be
      // an island of a few characters, typesetting a chunk for them, a row taller than they are,
      // moving the range down a row onto the next sliver.
      let inside = min(position.yPos + position.height, maxY) - max(position.yPos, minY)
      guard inside >= min(position.height, Self.sliver) else { continue }
      return position
    }
    return nil
  }
}
