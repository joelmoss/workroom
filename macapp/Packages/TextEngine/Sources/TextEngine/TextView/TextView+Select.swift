//
//  TextView+Select.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 10/20/23.
//

import AppKit

extension TextView {
  /// Selects the lines from index `anchor`'s to `active`'s, whole but for the last one's line
  /// break: a gutter's selection. Shift-arrows move the end at the `active` line, from its
  /// column: the line's end when it's at or below `anchor`, its start when above.
  public func selectLines(anchor: Int, active: Int) {
    guard let anchorRange = layoutManager.textLineForIndex(anchor)?.range,
      let activeRange = layoutManager.textLineForIndex(active)?.range
    else { return }
    let down = active >= anchor
    let start = (down ? anchorRange : activeRange).location
    let end = endOfContent(of: down ? activeRange : anchorRange)
    let range = NSRange(location: start, length: max(0, end - start))
    selectionManager.setSelectedRange(range)
    if let selection = selectionManager.textSelections.last {
      selection.pivot = down ? range.location : range.max
      selection.suggestedXPos =
        layoutManager.rectForOffset(down ? range.max : range.location)?.minX
    }
    unmarkTextIfNeeded()
    // No caret moves to ask for a redraw, and the last selection may have been lines too.
    selectionManager.delegate?.setNeedsDisplay()
  }

  /// Where `line`'s text ends: before its line break, if it has one.
  private func endOfContent(of line: NSRange) -> Int {
    guard let text = textStorage?.text else { return line.max }
    var end = line.max
    if end > line.location, text.character(at: end - 1) == 0x0A { end -= 1 }
    if end > line.location, text.character(at: end - 1) == 0x0D { end -= 1 }
    return end
  }

  override public func selectAll(_ sender: Any?) {
    selectionManager.setSelectedRange(documentRange)
    unmarkTextIfNeeded()
    needsDisplay = true
  }

  override public func selectLine(_ sender: Any?) {
    let newSelections = selectionManager.textSelections.compactMap { textSelection -> NSRange? in
      guard let linePosition = layoutManager.textLineForOffset(textSelection.range.location) else {
        return nil
      }
      return linePosition.range
    }
    selectionManager.setSelectedRanges(newSelections)
    unmarkTextIfNeeded()
    needsDisplay = true
  }

  override public func selectWord(_ sender: Any?) {
    let newSelections = selectionManager.textSelections.compactMap { (textSelection) -> NSRange? in
      guard textSelection.range.isEmpty else {
        return nil
      }
      return findWordBoundary(at: textSelection.range.location)
    }
    selectionManager.setSelectedRanges(newSelections)
    unmarkTextIfNeeded()
    needsDisplay = true
  }

  /// Given a position, find the range of the word that exists at that position.
  internal func findWordBoundary(at position: Int) -> NSRange {
    guard position >= 0 && position < textStorage.length,
      let char = textStorage.substring(
        from: NSRange(location: position, length: 1)
      )?.first
    else {
      return NSRange(location: position, length: 0)
    }

    let charSet = CharacterSet(charactersIn: String(char))
    let characterSet: CharacterSet

    if CharacterSet.codeIdentifierCharacters.isSuperset(of: charSet) {
      characterSet = .codeIdentifierCharacters
    } else if CharacterSet.whitespaces.isSuperset(of: charSet) {
      characterSet = .whitespaces
    } else if CharacterSet.newlines.isSuperset(of: charSet) {
      characterSet = .newlines
    } else if CharacterSet.punctuationCharacters.isSuperset(of: charSet) {
      characterSet = .punctuationCharacters
    } else {
      return NSRange(location: position, length: 0)
    }

    guard
      let start = textStorage.findPrecedingOccurrenceOfCharacter(
        in: characterSet.inverted, from: position)
    else {
      return NSRange(location: position, length: 0)
    }
    // No boundary after the word: it runs to the end of the text.
    let end =
      textStorage.findNextOccurrenceOfCharacter(in: characterSet.inverted, from: position)
      ?? textStorage.length
    return NSRange(start: start, end: end)
  }

  /// Given a position, find the range of the entire line that exists at that position.
  internal func findLineBoundary(at position: Int) -> NSRange {
    guard let linePosition = layoutManager.textLineForOffset(position) else {
      return NSRange(location: position, length: 0)
    }
    return linePosition.range
  }
}
