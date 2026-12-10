//
//  TextLayoutManager+Invalidation.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 2/24/24.
//

import Foundation

extension TextLayoutManager {
  /// Invalidates layout for the given rect.
  /// - Parameter rect: The rect to invalidate.
  public func invalidateLayoutForRect(_ rect: NSRect) {
    for linePosition in lineStorage.linesStartingAt(rect.minY, until: rect.maxY) {
      linePosition.data.setNeedsLayout()
    }

    layoutView?.needsLayout = true
  }

  /// Invalidates layout for the given range of text.
  /// - Parameter range: The range of text to invalidate.
  public func invalidateLayoutForRange(_ range: NSRange) {
    invalidateLayoutForRange(range, keeping: nil)
  }

  /// Invalidates layout for the given range of text, but for `kept`, a line an edit has already
  /// marked as needing layout and that keeps its rows outside the edit.
  func invalidateLayoutForRange(_ range: NSRange, keeping kept: TextLine?) {
    for linePosition in lineStorage.linesInRange(range) where linePosition.data !== kept {
      linePosition.data.setNeedsLayout()
    }

    // Special case where we've deleted from the very end, `linesInRange` correctly does not return any lines
    // So we need to invalidate the last line specifically.
    if range.location == textStorage?.length, let last = lineStorage.last?.data, last !== kept {
      last.setNeedsLayout()
    }

    layoutView?.needsLayout = true
  }

  /// Lays out again the text of `ranges`, marked since its lines were laid out: an edit lays its
  /// lines out at once (to place the caret), and composing marks what it inserted only after.
  /// A long line types again only the rows that hold them.
  func invalidateLayout(forMarked ranges: [NSRange]) {
    for range in ranges {
      guard let position = lineStorage.getLine(atOffset: range.location) else { continue }
      let start = range.location - position.range.location
      let length = min(range.length, position.range.length - start)
      position.data.setNeedsLayout(
        replacing: NSRange(location: start, length: max(length, 0)), with: max(length, 0))
    }
    layoutView?.needsLayout = true
  }

  public func setNeedsLayout() {
    needsLayout = true
    visibleLineIds.removeAll(keepingCapacity: true)
    layoutView?.needsLayout = true
  }
}
