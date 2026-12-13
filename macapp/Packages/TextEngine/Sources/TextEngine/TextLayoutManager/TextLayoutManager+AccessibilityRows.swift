import AppKit

/// Where each line's rows start, for accessibility, which counts lines as rows on screen, as
/// `NSTextView` does: with wrap on, a line that wraps is several (#894).
///
/// A line's rows are its fragments when it is laid out at the current width. A line out of view is
/// broken into rows to count them, without being laid out, and a long line's rows are broken as
/// far as asked, so no count comes from an estimate. The first ask at the end of a file costs about
/// 35 ms a megabyte of code (200 of mixed scripts), once: the count of rows before each line is
/// kept, and an edit forgets it only from the edited line on. A long line keeps its rows up to an
/// edit in it.
final class AccessibilityRows {
  /// What a line's rows depend on, besides its text: a change forgets every count.
  struct Key: Equatable {
    var width: CGFloat
    var strategy: LineBreakStrategy
    var lineHeightMultiplier: CGFloat
    var estimatedLineHeight: CGFloat
  }

  var key: Key?
  /// The key the text was last laid out at, to tell when its rows moved.
  var laidOutKey: Key?
  /// `rowsBefore[i]` is how many rows the lines before line `i` have. Known for the first
  /// `rowsBefore.count` lines.
  var rowsBefore: [Int] = [0]
  /// The rows of the line asked about last, by line, in offsets from its start.
  var lastLine: (line: TextLine, rows: [NSRange])?
  /// The rows of the long line asked about last, broken from its start as far as was asked, and
  /// kept through an edit up to a little before it: typing in a minified file breaks only the
  /// rows from the edit to the caret, not the whole line, each keystroke.
  var longLine: LongLine?

  struct LongLine {
    let line: TextLine
    /// Where the line starts in the text, and its length with its line break.
    var location: Int
    var length: Int
    var lengths: [Int]
    /// Whether `lengths` run to the line's end.
    var isComplete: Bool

    var broken: Int { lengths.reduce(0, +) }
  }

  /// Forgets the rows of line `index` and every line after it, and a long line's rows.
  func invalidate(fromLine index: Int) {
    if rowsBefore.count > index + 1 {
      rowsBefore.removeSubrange((index + 1)...)
    }
    lastLine = nil
    longLine = nil
  }

  /// After an edit that replaced `replaced` (in the text before it) with text `delta` longer, in
  /// line `index` (`line`, now at `lineRange`): forgets the rows from that line on,
  /// but a long line keeps its rows: all of them for an edit in a line before or after it, and
  /// those that end well before the edit for one in it. Any edit that joins it to another line or
  /// splits it forgets them.
  func edited(line: TextLine?, index: Int, lineRange: NSRange, replaced: NSRange, delta: Int) {
    let kept = longLine
    invalidate(fromLine: index)
    guard var long = kept else { return }
    let location = replaced.location
    if long.line === line {
      // Its own edit, within it: a merge with the line before keeps one of their lines but starts
      // elsewhere, and one that takes its line break joins the next line to it.
      guard lineRange.location == long.location, replaced.max < long.location + long.length
      else { return }
      // Return in it ends it sooner: the rest is a new line.
      long.length = lineRange.length
      // A row's break reads a little past its end, to shape the text there.
      let offset = location - lineRange.location
      var end = 0
      var count = 0
      for length in long.lengths {
        guard end + length + LongLineRows.shapingContext < offset else { break }
        end += length
        count += 1
      }
      long.lengths.removeSubrange(count...)
      long.isComplete = false
    } else if replaced.max < long.location {
      // In a line before it, short of the line break that ends that line.
      long.location += delta
    } else if location < long.location + long.length {
      // Over its start or into it from another line: a line joined to it or split from it.
      return
    }
    longLine = long
  }

  func removeAll() {
    rowsBefore = [0]
    lastLine = nil
    longLine = nil
    key = nil
  }
}

extension TextLayoutManager {
  /// The row (accessibility's line) holding `offset`: the next row's at a soft wrap, the last
  /// line's at the end of the text. Nil past the end.
  func accessibilityRow(forOffset offset: Int) -> Int? {
    guard offset >= 0, offset <= lineStorage.length,
      let position = lineStorage.getLine(atOffset: offset) ?? lineStorage.last
    else { return nil }
    let before = rowsBefore(line: position.index)
    let inLine = offset - position.range.location
    // Only as far as the offset: typing in a long line breaks only the rows from the edit on.
    let rows = rowRanges(of: position, through: inLine)
    let row = rows.lastIndex { $0.location <= inLine } ?? 0
    return before + row
  }

  /// The range of row `row` in the document, with the line break after it if it is a line's last.
  /// Nil past the last row.
  func accessibilityRange(ofRow row: Int) -> NSRange? {
    guard row >= 0, lineStorage.count > 0 else { return nil }
    validateAccessibilityKey()
    // Count rows until a line ends past `row`.
    while accessibilityRows.rowsBefore.count <= lineStorage.count,
      accessibilityRows.rowsBefore[accessibilityRows.rowsBefore.count - 1] <= row
    {
      guard extendRowsBefore() else { break }
    }
    // The loop stops at a line ending past `row`, or with every line counted and none does.
    let starts = accessibilityRows.rowsBefore
    guard let total = starts.last, row < total else { return nil }
    // The last line whose first row is at or before `row`.
    var low = 0
    var high = starts.count - 1
    while low < high {
      let mid = (low + high + 1) / 2
      if starts[mid] <= row { low = mid } else { high = mid - 1 }
    }
    guard low < lineStorage.count, let position = lineStorage.getLine(atIndex: low) else {
      return nil
    }
    let rows = rowRanges(of: position)
    let index = row - starts[low]
    guard index < rows.count else { return nil }
    return rows[index].translate(location: position.range.location)
  }

  /// How many rows the lines before line `index` have.
  private func rowsBefore(line index: Int) -> Int {
    validateAccessibilityKey()
    while accessibilityRows.rowsBefore.count <= index {
      guard extendRowsBefore() else { break }
    }
    return accessibilityRows.rowsBefore[min(index, accessibilityRows.rowsBefore.count - 1)]
  }

  /// Counts the rows of the first line not counted yet. False when every line is.
  private func extendRowsBefore() -> Bool {
    let next = accessibilityRows.rowsBefore.count - 1
    guard next < lineStorage.count, let position = lineStorage.getLine(atIndex: next) else {
      return false
    }
    let count = rowCount(of: position)
    accessibilityRows.rowsBefore.append(accessibilityRows.rowsBefore[next] + count)
    return true
  }

  private var accessibilityKey: AccessibilityRows.Key {
    AccessibilityRows.Key(
      width: maxLineLayoutWidth, strategy: lineBreakStrategy,
      lineHeightMultiplier: lineHeightMultiplier, estimatedLineHeight: estimateLineHeight())
  }

  /// Whether the text is laid out at a new width, break strategy or line height since this was
  /// last asked: its rows moved, though no edit moved them. Not the first time.
  func takeRowsChanged() -> Bool {
    let key = accessibilityKey
    defer { accessibilityRows.laidOutKey = key }
    return accessibilityRows.laidOutKey.map { $0 != key } ?? false
  }

  private func validateAccessibilityKey() {
    let key = accessibilityKey
    if accessibilityRows.key != key {
      accessibilityRows.removeAll()
      accessibilityRows.key = key
    }
  }

  private func rowCount(of position: TextLineStorage<TextLine>.TextLinePosition) -> Int {
    // With wrap off a line shorter than a long one is one row: nothing to typeset.
    if !wrapLines, position.range.length <= LongLineRows.threshold { return 1 }
    return rowRanges(of: position).count
  }

  /// The rows of a line, in offsets from its start: always at least one. With `through`, a long
  /// line's rows may stop after the one holding that offset: the rest aren't broken.
  func rowRanges(
    of position: TextLineStorage<TextLine>.TextLinePosition, through offset: Int? = nil
  ) -> [NSRange] {
    validateAccessibilityKey()
    let line = position.data
    if let last = accessibilityRows.lastLine, last.line === line { return last.rows }
    if let rows = longLineRows(of: position, through: offset) { return rows }
    let rows = measureRows(of: position)
    accessibilityRows.lastLine = (line, rows)
    return rows
  }

  /// A line laid out a row at a time: its rows, broken as it breaks them, from those kept since it
  /// was last asked about. Nil for any other line.
  private func longLineRows(
    of position: TextLineStorage<TextLine>.TextLinePosition, through offset: Int?
  ) -> [NSRange]? {
    guard let textStorage, position.range.length > 0 else { return nil }
    let line = position.data
    let displayData = TextLine.DisplayData(
      maxWidth: maxLineLayoutWidth, lineHeightMultiplier: lineHeightMultiplier,
      estimatedLineHeight: estimateLineHeight(), breakStrategy: lineBreakStrategy)
    let lineAttachments = attachments.getAttachmentsStartingIn(position.range)
    guard
      TextLine.laysOutRows(
        length: position.range.length, displayData: displayData, attachments: lineAttachments,
        hasRows: line.longRows != nil)
    else { return nil }
    let location = position.range.location
    let total = position.range.length
    let text: Typesetter.LineText = {
      textStorage.attributedSubstring(from: $0.translate(location: location))
    }
    var long = accessibilityRows.longLine
    if long.map({ $0.line !== line || $0.location != location || $0.length != total }) ?? true {
      long = AccessibilityRows.LongLine(
        line: line, location: location, length: total, lengths: [], isComplete: false)
    }
    guard var long else { return nil }
    let broken = long.broken
    if !long.isComplete, broken <= offset ?? total {
      let breakWidth =
        displayData.maxWidth < .greatestFiniteMagnitude
        ? displayData.maxWidth : TextLine.wideWrapWidth(of: text)
      long.lengths += LongLineRows(
        rows: TextLineStorage<LineFragment>(), length: total, displayData: displayData,
        breakWidth: breakWidth
      ).rowLengths(text: text, from: broken, through: offset)
      long.isComplete = long.broken >= total
    }
    accessibilityRows.longLine = long
    if long.isComplete { return Self.ranges(lengths: long.lengths, total: total) }
    var start = 0
    return long.lengths.map { length in
      defer { start += length }
      return NSRange(location: start, length: length)
    }
  }

  private func measureRows(of position: TextLineStorage<TextLine>.TextLinePosition) -> [NSRange] {
    let whole = [NSRange(location: 0, length: position.range.length)]
    guard let textStorage, position.range.length > 0 else { return whole }
    let line = position.data
    let displayData = TextLine.DisplayData(
      maxWidth: maxLineLayoutWidth, lineHeightMultiplier: lineHeightMultiplier,
      estimatedLineHeight: estimateLineHeight(), breakStrategy: lineBreakStrategy)
    let lineAttachments = attachments.getAttachmentsStartingIn(position.range)
    let location = position.range.location
    let text: Typesetter.LineText = {
      textStorage.attributedSubstring(from: $0.translate(location: location))
    }
    if !wrapLines { return whole }
    // A line laid out at this width has its rows already. Exactly this width: layout counts a line
    // laid out at no width (before the view had one) as laid out at any, until it is next in view.
    if line.longRows == nil, line.maxWidth == maxLineLayoutWidth,
      !line.needsLayout(maxWidth: maxLineLayoutWidth), line.lineFragments.count > 0
    {
      return Array(line.lineFragments.map(\.range))
    }
    // Only where the rows break, as the typesetter breaks them: making each row's line too, to
    // draw, took three times as long (1.6 s for the first ask at the end of 8 MB of Japanese).
    if lineAttachments.isEmpty {
      if Self.fitsOnOneRow(position.range, width: displayData.maxWidth, in: textStorage) {
        return whole
      }
      let lengths = RowBreaker(width: displayData.maxWidth, strategy: lineBreakStrategy).rows(
        in: text, length: position.range.length, from: 0, chunkLength: position.range.length)
      return Self.ranges(lengths: lengths, total: position.range.length)
    }
    let typesetter = Typesetter()
    typesetter.typeset(
      text, documentRange: position.range, displayData: displayData,
      attachments: lineAttachments)
    let rows = Array(typesetter.lineFragments.map(\.range))
    return rows.isEmpty ? whole : rows
  }

  /// Whether a line is sure to be one row without breaking it: printable ASCII with no tab, in one
  /// font, and narrower than the width even were every character the font's widest glyph. Most
  /// lines of code are, and breaking them was most of the first ask's time (#894).
  static func fitsOnOneRow(_ range: NSRange, width: CGFloat, in textStorage: NSTextStorage)
    -> Bool
  {
    guard range.length > 0, range.max <= textStorage.length else { return false }
    var effective = NSRange()
    let attributes = textStorage.attributes(at: range.location, effectiveRange: &effective)
    guard effective.location <= range.location, effective.max >= range.max,
      let font = attributes[.font] as? NSFont
    else { return false }
    let kern = max((attributes[.kern] as? NSNumber)?.doubleValue ?? 0, 0)
    let advance = font.maximumAdvancement.width + kern
    // A point to spare, for the typesetter's rounding.
    guard advance > 0, CGFloat(range.length) * advance < width - 1 else { return false }
    var characters = [unichar](repeating: 0, count: range.length)
    textStorage.text.getCharacters(&characters, range: range)
    return characters.allSatisfy { (0x20...0x7E).contains($0) || $0 == 0x0A || $0 == 0x0D }
  }

  /// The rows the typesetter breaks a line into, for a test to compare with ``rowRanges(of:)``.
  func typesetRowRanges(of position: TextLineStorage<TextLine>.TextLinePosition) -> [NSRange] {
    guard let textStorage else { return [] }
    let location = position.range.location
    let typesetter = Typesetter()
    typesetter.typeset(
      { textStorage.attributedSubstring(from: $0.translate(location: location)) },
      documentRange: position.range,
      displayData: TextLine.DisplayData(
        maxWidth: maxLineLayoutWidth, lineHeightMultiplier: lineHeightMultiplier,
        estimatedLineHeight: estimateLineHeight(), breakStrategy: lineBreakStrategy),
      attachments: [])
    return Array(typesetter.lineFragments.map(\.range))
  }

  /// Ranges from row lengths; the last row runs to the line's end, whatever the lengths sum to.
  private static func ranges(lengths: [Int], total: Int) -> [NSRange] {
    var ranges: [NSRange] = []
    var start = 0
    for length in lengths where start < total {
      ranges.append(NSRange(location: start, length: min(length, total - start)))
      start += length
    }
    if ranges.isEmpty { return [NSRange(location: 0, length: total)] }
    if start < total {
      ranges[ranges.count - 1].length = total - ranges[ranges.count - 1].location
    }
    return ranges
  }
}
