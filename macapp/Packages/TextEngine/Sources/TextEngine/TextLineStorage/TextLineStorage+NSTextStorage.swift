//
//  TextLineStorage+NSTextStorage.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 8/21/23.
//

import AppKit

extension TextLineStorage where Data == TextLine {
  /// Builds the line storage object from the given `NSTextStorage`.
  /// - Parameters:
  ///   - textStorage: The text storage object to use.
  ///   - estimatedLineHeight: The estimated height of each individual line.
  func buildFromTextStorage(_ textStorage: NSTextStorage, estimatedLineHeight: CGFloat) {
    var index = 0
    var lines: [BuildItem] = []
    while let range = textStorage.getNextLine(startingAt: index) {
      lines.append(
        BuildItem(data: TextLine(), length: range.max - index, height: estimatedLineHeight))
      index = NSMaxRange(range)
    }
    // Create the last line
    if textStorage.length - index > 0 {
      lines.append(
        BuildItem(data: TextLine(), length: textStorage.length - index, height: estimatedLineHeight)
      )
    }

    if textStorage.length == 0
      || LineEnding(rawValue: textStorage.mutableString.substring(from: textStorage.length - 1))
        != nil
    {
      lines.append(BuildItem(data: TextLine(), length: 0, height: estimatedLineHeight))
    }

    // Use an efficient tree building algorithm rather than adding lines sequentially
    self.build(from: lines, estimatedLineHeight: estimatedLineHeight)
  }

  /// How an edit changes the lines: the lines it touched, from the one it starts in up to the first
  /// line after the replaced text that nothing was joined onto, and the lengths of the lines that
  /// take their place, as ``buildFromTextStorage(_:estimatedLineHeight:)`` would find them. Every
  /// other line is as it was, and keeps its ``TextLine``, with its layout and colour.
  struct LineEdit {
    /// Where the lines replaced start, the same before the edit and after it.
    let start: Int
    /// The index of the first line replaced.
    let index: Int
    /// The lines the edit touched, in order: none when it only inserts whole lines at a line's
    /// start.
    let touched: [NodePosition]
    /// The first line after them, if any.
    let kept: NodePosition?
    /// The lengths of the lines in their place, in order.
    let lengths: [Int]
  }

  /// - Parameters:
  ///   - oldRange: The text replaced, in the text before the edit, which this storage still holds.
  ///   - newRange: The text that replaced it, in `text`, which has the edit.
  func lineEdit(replacing oldRange: NSRange, with newRange: NSRange, in text: NSString) -> LineEdit?
  {
    guard var position = search(for: oldRange.location) ?? search(forIndex: count - 1) else {
      return nil
    }
    // A "\n" put straight after a line's final "\r" joins it to that line's line break.
    if position.index > 0, position.textPos > 0, position.textPos < text.length,
      text.character(at: position.textPos - 1) == 0x0D,
      text.character(at: position.textPos) == 0x0A,
      let previous = search(forIndex: position.index - 1)
    {
      position = previous
    }
    let start = position.textPos
    let firstIndex = position.index
    let delta = newRange.length - oldRange.length
    var touched: [NodePosition] = []
    var kept: NodePosition?
    while true {
      if position.textPos >= oldRange.max, startsLine(at: position.textPos + delta, in: text) {
        kept = position
        break
      }
      touched.append(position)
      guard let next = self.position(after: position) else { break }
      position = next
    }

    let end = kept.map { $0.textPos + delta } ?? text.length
    var lengths: [Int] = []
    var index = start
    // A new line break can only be in the new text, or join a unit either side of it: look there
    // only, not along all of a long line (#893). After it, the lines start where touched lines
    // did, as the text before each is as it was.
    let scanStart = Swift.max(start, newRange.location - 1)
    var scanEnd = Swift.min(end, newRange.max + 2)
    if scanEnd < end, text.character(at: scanEnd - 1) == 0x0D { scanEnd += 1 }
    if scanStart < scanEnd {
      let window =
        text.substring(with: NSRange(location: scanStart, length: scanEnd - scanStart))
        as NSString
      var local = 0
      while local < window.length, let lineBreak = window.getNextLine(startingAt: local),
        scanStart + lineBreak.max <= end
      {
        lengths.append(scanStart + lineBreak.max - index)
        index = scanStart + lineBreak.max
        local = lineBreak.max
      }
    }
    for position in touched where position.textPos > oldRange.max {
      let lineStart = position.textPos + delta
      if lineStart > index, lineStart < end {
        lengths.append(lineStart - index)
        index = lineStart
      }
    }
    if index < end { lengths.append(end - index) }
    if kept == nil, end == 0 || LineEnding.isBreak(text.character(at: end - 1)) {
      // The empty line after a final line break.
      lengths.append(0)
    }
    return LineEdit(start: start, index: firstIndex, touched: touched, kept: kept, lengths: lengths)
  }

  /// Whether a line starts at `offset` of `text`: after a line break, but not between the "\r" and
  /// "\n" of one.
  private func startsLine(at offset: Int, in text: NSString) -> Bool {
    guard offset > 0 else { return true }
    let before = text.character(at: offset - 1)
    guard LineEnding.isBreak(before) else { return false }
    return !(before == 0x0D && offset < text.length && text.character(at: offset) == 0x0A)
  }

  /// What applying a ``LineEdit`` did to the lines.
  struct AppliedLineEdit {
    /// The lines that are gone.
    var gone: [TextLine] = []
    /// The line whose text changed in place, keeping its ``TextLine``.
    var edited: TextLine?
    /// Whether `edited` is the first part of a line the edit split, whose text after the edit went
    /// to new lines.
    var editedWasSplit = false
  }

  /// Replaces the touched lines with new ones, one at a time: O(k log n) for k lines. A new line
  /// starts at the height of the line it replaces, so the lines below needn't move until it is laid
  /// out. One line edited into one line (typing) keeps its ``TextLine``, and so does a long line
  /// laid out a row at a time that the edit splits (Return), for its first part: it keeps its rows
  /// before the edit (#893).
  /// - Parameter splitAt: Where the edit starts, to keep a long line split after its start.
  func apply(_ edit: LineEdit, estimatedLineHeight: CGFloat, splitAt: Int? = nil)
    -> AppliedLineEdit
  {
    if edit.touched.count == 1, edit.lengths.count == 1 {
      let line = edit.touched[0]
      let delta = edit.lengths[0] - line.node.length
      if delta != 0 { update(atOffset: line.textPos, delta: delta, deltaHeight: 0) }
      return AppliedLineEdit(edited: line.node.data)
    }
    if edit.touched.count == 1, edit.lengths.count > 1, let splitAt, splitAt > edit.start,
      edit.touched[0].node.data.longRows != nil
    {
      let line = edit.touched[0]
      let delta = edit.lengths[0] - line.node.length
      if delta != 0 { update(atOffset: line.textPos, delta: delta, deltaHeight: 0) }
      var offset = edit.start + edit.lengths[0]
      for length in edit.lengths.dropFirst() {
        insert(line: TextLine(), atOffset: offset, length: length, height: estimatedLineHeight)
        offset += length
      }
      return AppliedLineEdit(edited: line.node.data, editedWasSplit: true)
    }
    for position in edit.touched { delete(position) }
    var offset = edit.start
    for (index, length) in edit.lengths.enumerated() {
      let height =
        index < edit.touched.count ? edit.touched[index].node.height : estimatedLineHeight
      insert(line: TextLine(), atOffset: offset, length: length, height: height)
      offset += length
    }
    return AppliedLineEdit(gone: edit.touched.map(\.node.data))
  }

  /// Replaces the touched lines with new ones by building the whole tree again: O(n) for n lines,
  /// at about a quarter of a line's cost one at a time.
  func rebuild(_ edit: LineEdit, estimatedLineHeight: CGFloat) -> AppliedLineEdit {
    var items: [BuildItem] = []
    items.reserveCapacity(count - edit.touched.count + edit.lengths.count)
    func keep(from first: NodePosition?, while condition: (NodePosition) -> Bool) {
      var position = first
      while let line = position, condition(line) {
        items.append(
          BuildItem(data: line.node.data, length: line.node.length, height: line.node.height))
        position = self.position(after: line)
      }
    }
    keep(from: search(forIndex: 0)) { $0.index < edit.index }
    for (index, length) in edit.lengths.enumerated() {
      let height = index < edit.touched.count ? edit.touched[index].node.height : nil
      items.append(BuildItem(data: TextLine(), length: length, height: height))
    }
    keep(from: edit.kept) { _ in true }
    build(from: items, estimatedLineHeight: estimatedLineHeight)
    return AppliedLineEdit(gone: edit.touched.map(\.node.data))
  }
}
