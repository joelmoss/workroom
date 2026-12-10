//
//  TextView+Move.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/10/23.
//

import AppKit

extension TextView {
  fileprivate func updateAfterMove() {
    unmarkTextIfNeeded()
    scrollSelectionToVisible()
  }

  /// Moves the cursors up one character.
  override public func moveUp(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .character)
    updateAfterMove()
  }

  /// Moves the cursors up one character extending the current selection.
  override public func moveUpAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .character, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors down one character.
  override public func moveDown(_ sender: Any?) {
    selectionManager.moveSelections(direction: .down, destination: .character)
    updateAfterMove()
  }

  /// Moves the cursors down one character extending the current selection.
  override public func moveDownAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .down, destination: .character, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors forward or back one character: Control-F and Control-B, which upstream
  /// didn't answer, so they did nothing.
  override public func moveForward(_ sender: Any?) {
    selectionManager.moveSelections(direction: .forward, destination: .character)
    updateAfterMove()
  }
  override public func moveForwardAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .forward, destination: .character, modifySelection: true)
    updateAfterMove()
  }
  override public func moveBackward(_ sender: Any?) {
    selectionManager.moveSelections(direction: .backward, destination: .character)
    updateAfterMove()
  }
  override public func moveBackwardAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .backward, destination: .character, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors left one character.
  override public func moveLeft(_ sender: Any?) {
    selectionManager.moveSelections(direction: .backward, destination: .character)
    updateAfterMove()
  }

  /// Moves the cursors left one character extending the current selection.
  override public func moveLeftAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .backward, destination: .character, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors right one character.
  override public func moveRight(_ sender: Any?) {
    selectionManager.moveSelections(direction: .forward, destination: .character)
    updateAfterMove()
  }

  /// Moves the cursors right one character extending the current selection.
  override public func moveRightAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .forward, destination: .character, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors left one word.
  override public func moveWordLeft(_ sender: Any?) {
    selectionManager.moveSelections(direction: .backward, destination: .word)
    updateAfterMove()
  }

  /// Moves the cursors left one word extending the current selection.
  override public func moveWordLeftAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .backward, destination: .word, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors right one word.
  override public func moveWordRight(_ sender: Any?) {
    selectionManager.moveSelections(direction: .forward, destination: .word)
    updateAfterMove()
  }

  /// Moves the cursors right one word extending the current selection.
  override public func moveWordRightAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .forward, destination: .word, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors left to the end of the line.
  override public func moveToLeftEndOfLine(_ sender: Any?) {
    selectionManager.moveSelections(direction: .backward, destination: .visualLine)
    updateAfterMove()
  }

  /// Moves the cursors left to the end of the line extending the current selection.
  override public func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .backward, destination: .visualLine, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors right to the end of the line.
  override public func moveToRightEndOfLine(_ sender: Any?) {
    selectionManager.moveSelections(direction: .forward, destination: .visualLine)
    updateAfterMove()
  }

  /// Moves the cursors right to the end of the line extending the current selection.
  override public func moveToRightEndOfLineAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(
      direction: .forward, destination: .visualLine, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors to the beginning of the line, if pressed again selects the next line up.
  override public func moveToBeginningOfParagraph(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .line)
    updateAfterMove()
  }

  /// Moves the cursors to the beginning of the line, if pressed again selects the next line up extending the current
  /// selection.
  override public func moveToBeginningOfParagraphAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .line, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors to the end of the line, if pressed again selects the next line up.
  override public func moveToEndOfParagraph(_ sender: Any?) {
    selectionManager.moveSelections(direction: .down, destination: .line)
    updateAfterMove()
  }

  /// Moves the cursors to the end of the line, if pressed again selects the next line up extending the current
  /// selection.
  override public func moveToEndOfParagraphAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .down, destination: .line, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors to the beginning of the document.
  override public func moveToBeginningOfDocument(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .document)
    updateAfterMove()
  }

  /// Moves the cursors to the beginning of the document extending the current selection.
  override public func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .document, modifySelection: true)
    updateAfterMove()
  }

  /// Moves the cursors to the end of the document.
  override public func moveToEndOfDocument(_ sender: Any?) {
    selectionManager.moveSelections(direction: .down, destination: .document)
    updateAfterMove()
  }

  /// Moves the cursors to the end of the document extending the current selection.
  override public func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .down, destination: .document, modifySelection: true)
    updateAfterMove()
  }

  override public func pageUp(_ sender: Any?) {
    enclosingScrollView?.pageUp(sender)
  }

  override public func pageUpAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .up, destination: .page, modifySelection: true)
    updateAfterMove()
  }

  override public func pageDown(_ sender: Any?) {
    enclosingScrollView?.pageDown(sender)
  }

  // Page Up, Page Down, Home and End without Shift scroll and leave the selection, as in
  // `NSTextView`. Nothing else on the responder chain answers these, so without them the keys
  // did nothing where they reach the key bindings: a read-only view, and Home and End anywhere.

  override public func scrollPageUp(_ sender: Any?) {
    scrollVertically { $0 - pageHeight($1) }
  }

  override public func scrollPageDown(_ sender: Any?) {
    scrollVertically { $0 + pageHeight($1) }
  }

  override public func scrollToBeginningOfDocument(_ sender: Any?) {
    // Above the top by a view's height: no inset is taller, and the clamp stops at the top.
    scrollVertically { _, scrollView in -scrollView.contentView.bounds.height }
  }

  override public func scrollToEndOfDocument(_ sender: Any?) {
    scrollVertically { [frame] _, _ in frame.height }
  }

  /// A page, less the scroll view's overlap: the line at the bottom stays in view at the top.
  private func pageHeight(_ scrollView: NSScrollView) -> CGFloat {
    max(scrollView.contentView.bounds.height - scrollView.verticalPageScroll, 0)
  }

  /// Scrolls the clip view to the top `y` gives from its top now, within the bounds it allows:
  /// its own clamp keeps the content insets, so the top of the text is the top of its inset.
  private func scrollVertically(_ y: (CGFloat, NSScrollView) -> CGFloat) {
    guard let scrollView = enclosingScrollView else { return }
    let clipView = scrollView.contentView
    var bounds = clipView.bounds
    bounds.origin.y = y(bounds.minY, scrollView)
    clipView.scroll(to: clipView.constrainBoundsRect(bounds).origin)
    scrollView.reflectScrolledClipView(clipView)
  }

  override public func pageDownAndModifySelection(_ sender: Any?) {
    selectionManager.moveSelections(direction: .down, destination: .page, modifySelection: true)
    updateAfterMove()
  }
}
