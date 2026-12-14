//
//  TextLayoutManager+Edits.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/3/23.
//

import AppKit

// MARK: - Edits

extension TextLayoutManager: NSTextStorageDelegate {
  /// Receives edit notifications from the text storage and updates internal data structures to stay in sync with
  /// text content.
  ///
  /// If the changes are only attribute changes, this method invalidates layout for the edited range and returns.
  ///
  /// Otherwise the lines the edit touched (``TextLineStorage/LineEdit``) are replaced with the lines
  /// the edited text has there, as building the storage from the whole text would find them. Every
  /// other line keeps its ``TextLine``, with its layout and colour. Upstream removed and split lines
  /// piece by piece instead, which joined a lone "\r" to the text after it and took the colour off
  /// the line after a replaced line break.
  ///
  /// - Note: This method *does not* cause a layout calculation. If a method is finding `NaN` values for line
  ///         fragments, ensure `layout` or `ensureLayoutUntil` are called on the subject ranges.
  public func textStorage(
    _ textStorage: NSTextStorage,
    didProcessEditing editedMask: NSTextStorageEditActions,
    range editedRange: NSRange,
    changeInLength delta: Int
  ) {
    guard editedMask.contains(.editedCharacters) else {
      if editedMask.contains(.editedAttributes) && delta == 0 {
        invalidateLayoutForRange(editedRange)
        accessibilityRows.invalidate(
          fromLine: lineStorage.getLine(atOffset: editedRange.location)?.index ?? 0)
      }
      return
    }
    // Every line before the edit keeps its rows; the text view tells a screen reader of the new
    // value, as NSTextView does (#894).
    defer {
      let edited = lineStorage.getLine(atOffset: editedRange.location)
      accessibilityRows.edited(
        line: edited?.data, index: edited?.index ?? 0,
        lineRange: edited?.range ?? NSRange(location: 0, length: 0),
        replaced: NSRange(location: editedRange.location, length: editedRange.length - delta),
        delta: delta)
      colourTable.lastRun = nil
      delegate?.layoutManagerDidEditText()
    }

    let insertedStringRange = NSRange(
      location: editedRange.location, length: editedRange.length - delta)
    var keptRows: TextLine?
    if let edit = lineStorage.lineEdit(
      replacing: insertedStringRange, with: editedRange, in: textStorage.text)
    {
      // Read before the edit is applied: the line's node changes in place, and deleting lines
      // can move another line's data into a node.
      let firstLength = edit.touched.first?.node.length ?? 0
      let carried = colourCarried(by: edit, replacing: insertedStringRange)
      let applied =
        rebuildsLines(touched: edit.touched.count, inserted: edit.lengths.count)
        ? lineStorage.rebuild(edit, estimatedLineHeight: estimateLineHeight())
        : lineStorage.apply(
          edit, estimatedLineHeight: estimateLineHeight(), splitAt: insertedStringRange.location)
      for line in applied.gone { lineWidths.remove(line) }
      if applied.edited == nil, let carried {
        carryColour(carried, of: edit, to: editedRange)
      }
      if let line = applied.edited {
        // A long line laid out a row at a time keeps its rows outside the edit (#893).
        let start = insertedStringRange.location - edit.start
        let replaced = NSRange(location: start, length: insertedStringRange.length)
        if applied.editedWasSplit {
          // The text after the edit went to the last new line, after what the edit put there: it
          // starts with the rows that text had, which only move (Return), and its colour.
          let after = start + insertedStringRange.length
          let lastLength = edit.lengths[edit.lengths.count - 1]
          let lastStart = edit.start + edit.lengths.dropLast().reduce(0, +)
          let prefix = lastLength - (firstLength - after)
          if prefix >= 0, firstLength > after, let last = lineStorage.getLine(atOffset: lastStart),
            last.range.location == lastStart, last.range.length == lastLength
          {
            colourTable.split(line, after: replaced, to: last.data, at: prefix)
            if let rows = line.rowsAfterBreak(at: after, prefix: prefix, newStart: lastStart) {
              last.data.takeRows(rows, storage: textStorage)
            }
          } else {
            colourTable.split(line, at: start)
          }
          // Everything from the edit on went to new lines, but what the edit put before them.
          line.setNeedsLayout(
            replacing: NSRange(location: start, length: firstLength - start),
            with: edit.lengths[0] - start)
        } else {
          colourTable.edited(line, replacing: replaced, with: editedRange.length)
          line.setNeedsLayout(replacing: replaced, with: editedRange.length)
        }
        if line.longRows != nil { keptRows = line }
        // Its width is counted again when it is laid out, which may be only when it is in view.
        lineWidths.remove(line)
      }
    }

    attachments.textUpdated(atOffset: editedRange.location, delta: delta)

    invalidateLayoutForRange(insertedStringRange, keeping: keptRows)
  }

  /// The old lines whose colour the new lines take, and where in them the edit starts and ends.
  struct CarriedColour {
    let first: TextLine
    let before: Int
    let last: TextLine
    let after: Int
  }

  /// What ``carryColour(_:of:to:)`` needs of the lines `edit` touches, read before it is applied.
  /// `old` is the text replaced, in the text before the edit. The text after the edit comes from
  /// the line the replaced text ends in; a line after it that the edit joined on (a "\n" after a
  /// "\r") is left without colour.
  private func colourCarried(
    by edit: TextLineStorage<TextLine>.LineEdit, replacing old: NSRange
  ) -> CarriedColour? {
    guard let first = edit.touched.first,
      let last = edit.touched.last(where: { $0.textPos <= old.max })
    else { return nil }
    return CarriedColour(
      first: first.node.data, before: old.location - first.textPos,
      last: last.node.data, after: old.max - last.textPos)
  }

  /// The new lines `edit` put in place of the lines it touched take those lines' colour either
  /// side of it (``ColourTable/replaced(first:before:last:after:into:lastNew:at:)``): Return at the
  /// end of a line, or Backspace joining two, leaves both coloured until the text is parsed again.
  /// `new` is the text that replaced the old.
  private func carryColour(
    _ carried: CarriedColour, of edit: TextLineStorage<TextLine>.LineEdit, to new: NSRange
  ) {
    let lastIndex = edit.index + edit.lengths.count - 1
    guard !edit.lengths.isEmpty,
      let firstNew = lineStorage.getLine(atIndex: edit.index),
      let lastLine = lineStorage.getLine(atIndex: lastIndex)
    else { return }
    // The new line the text after the edit starts in. At the very end of the text no line holds
    // the offset: the last line ends there. When the edit ends with a line break of its own, the
    // text after it is a line the edit left as it was, so no new line has any.
    let end =
      lineStorage.getLine(atOffset: new.max)
      ?? (new.max >= lineStorage.length ? lineStorage.getLine(atIndex: lineStorage.count - 1) : nil)
    if let end, end.index >= edit.index, end.index <= lastIndex {
      colourTable.replaced(
        first: carried.first, before: carried.before, last: carried.last, after: carried.after,
        into: firstNew.data, lastNew: end.data, at: new.max - end.range.location)
    } else {
      colourTable.replaced(
        first: carried.first, before: carried.before, last: carried.last, after: Int.max,
        into: firstNew.data, lastNew: lastLine.data, at: 0)
    }
  }

  /// Whether an edit that replaces `touched` lines with `inserted` is cheaper done by building the
  /// whole line tree again than one line at a time.
  ///
  /// One at a time, a line costs 1–2 µs: deleting all of an 8 MB file (178,000 lines) took 200 ms,
  /// and pasting it back 400 ms. A build costs about a quarter of that a line, of every line, so it
  /// wins when the lines the edit replaces and makes outnumber a fifth of those it keeps.
  func rebuildsLines(touched: Int, inserted: Int) -> Bool {
    switch lineEditing {
    case .oneAtATime: return false
    case .rebuild: return true
    case .cheapest:
      let replaced = touched + inserted
      return replaced >= 256 && replaced > (lineStorage.count - touched) / 5
    }
  }
}
