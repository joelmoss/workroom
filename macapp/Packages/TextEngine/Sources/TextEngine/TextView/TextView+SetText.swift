//
//  TextView+SetText.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 1/12/25.
//

import AppKit

extension TextView {
  /// Sets the text view's text to a new value. Its line endings are kept as they are, and Return
  /// types the one most of its lines end with (``lineEnding``).
  /// - Parameters:
  ///   - text: The new contents of the text view.
  ///   - clearingUndo: Whether to clear the undo manager's history. A view sharing a buffer's
  ///     history (``shareUndoManager(_:)``) keeps it when given that buffer's own text again.
  public func setText(_ text: String, clearingUndo: Bool = true) {
    let newStorage = LazyTextStorage(text: text)
    self.setTextStorage(newStorage, clearingUndo: clearingUndo)
  }

  /// The line ending Return types: the one most of the text's first lines end with when it was
  /// set, a line feed when none does (#896). Setting it changes only what is typed from now on.
  public var lineEnding: LineEnding {
    get { layoutManager.detectedLineEnding }
    set { layoutManager.detectedLineEnding = newValue }
  }

  /// Draws the whole text in `font` and `textColor`, as typed text will be (#895: a file tab's
  /// zoom). Setting ``font`` alone changes only what is typed, and leaves the lines out of view at
  /// the old font's height. Every line is laid out again at the new font and loses its colour, for
  /// a highlighter to colour again (``ColourTable/uncolouredRanges(in:)``). The text at the top of
  /// the view stays there.
  public func setFont(_ font: NSFont, textColor: NSColor) {
    let top = layoutManager.textOffsetAtPoint(visibleRect.origin)
    typingAttributes[.font] = font
    typingAttributes[.foregroundColor] = textColor
    updateTabStops()
    textStorage.setAttributes(typingAttributes, range: documentRange)
    relayOut(keepingAtTop: top)
  }

  /// Lays every line out again at a new font or line height, as ``setFont(_:textColor:)`` and
  /// ``lineHeight`` do: a line not laid out keeps its estimated height until it is. The text at
  /// `top` stays at the top of the view.
  func relayOut(keepingAtTop top: Int?) {
    layoutManager.resetForNewFont()
    // Its line broken into rows at the new font: partway through a wrapped line, the row it is
    // on, not the line's top.
    if let top, top > 0 { layoutManager.prepareLine(containingOffset: top) }
    selectionManager.setSelectedRanges(selectionManager.textSelections.map(\.range))
    updateFrameIfNeeded()
    if let top, top > 0, let rect = layoutManager.rectForOffset(top), let scrollView {
      scrollView.contentView.scroll(
        to: NSPoint(x: scrollView.contentView.bounds.minX, y: rect.minY))
      scrollView.reflectScrolledClipView(scrollView.contentView)
    }
    needsLayout = true
    needsDisplay = true
  }

  /// Set a new text storage object for the view.
  /// - Parameters:
  ///   - textStorage: The new text storage to use.
  ///   - clearingUndo: Whether to clear the undo manager's history, as ``setText(_:clearingUndo:)``.
  public func setTextStorage(_ textStorage: NSTextStorage, clearingUndo: Bool = true) {
    self.textStorage = textStorage

    if let storageDelegate = textStorage.delegate as? MultiStorageDelegate {
      self.storageDelegate = storageDelegate
    }

    for view in subviews {
      view.removeFromSuperview()
    }

    textStorage.addAttributes(typingAttributes, range: documentRange)
    layoutManager.textStorage = textStorage
    layoutManager.reset()
    storageDelegate.addDelegate(layoutManager)

    selectionManager.textStorage = textStorage
    selectionManager.setSelectedRanges(selectionManager.textSelections.map { $0.range })
    // None of the old selection fits the new text: the caret goes to its top, as NSTextView's
    // does, for the arrows to move. Upstream left no selection, so they did nothing.
    if selectionManager.textSelections.isEmpty {
      selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    }
    NotificationCenter.default.post(
      Notification(
        name: TextSelectionManager.selectionChangedNotification,
        object: selectionManager
      )
    )

    if clearingUndo {
      _undoManager?.clearStack()
    }

    textStorage.delegate = storageDelegate
    needsDisplay = true
    needsLayout = true
    // A new text is a new value, though no edit made it (#894).
    TextSelectionManager.postAccessibility(self, .valueChanged)
  }
}
