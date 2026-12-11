import AppKit

extension TextView {
  /// Applies an edit made in another view of the same buffer (#896). Each view of a buffer keeps
  /// its own storage, so its own font and zoom; the app applies an edit made in one to the rest.
  ///
  /// The edit is the app's, not the user's: it registers no undo (the buffer's one history has
  /// it from the view that made it), doesn't call the delegate back, and applies to read-only
  /// text too. Observers hear ``textDidChangeNotification`` as for any edit. This view's
  /// selections stay on their text: one before the edit stays, one after it moves with its text
  /// and keeps its length, and one the edit overlaps becomes a caret after the new text, as in
  /// the view that made it. The text at the top of the view stays there when the edit is above
  /// it, and the view doesn't scroll to its caret.
  ///
  /// `registersUndo`: the edit is one no view made, the file's text reloaded from disk (#897), and
  /// this view's undo manager records it, so ⌘Z takes it back. Pass it to one view of a buffer,
  /// since its views share the manager.
  public func applyMirroredEdit(in range: NSRange, with string: String, registersUndo: Bool = false)
  {
    let length = (string as NSString).length
    guard range.location >= 0, range.max <= textStorage.length, !(range.isEmpty && length == 0)
    else { return }
    let top = topAnchor()

    if registersUndo, let manager = _undoManager, !manager.isUndoing, !manager.isRedoing {
      manager.setTextView(self)
      manager.registerMutation(
        TextMutation(string: string, range: range, limit: textStorage.length))
    }
    NotificationCenter.default.post(name: Self.textWillChangeNotification, object: self)
    textStorage.beginEditing()
    textStorage.replaceCharacters(
      in: range, with: NSAttributedString(string: string, attributes: typingAttributes))
    moveSelections(forEditIn: range, replacementLength: length)
    textStorage.endEditing()

    if let top, range.max <= top.offset {
      keepAtTop(offset: top.offset + length - range.length, wasAt: top.minY)
    }
    // Inside an outer editing group the lines aren't updated until it ends.
    if textStorage.editedMask.isEmpty {
      layoutManager.layoutLines()
    }
    selectionManager.notifyAfterEdit()
    NotificationCenter.default.post(name: Self.textDidChangeNotification, object: self)
  }

  /// Moves the selections for an edit made elsewhere. ``TextSelectionManager/didReplaceCharacters(in:replacementLength:)``
  /// is the editing view's: it collapses every selection, and moves those after the edit by the
  /// new text's length alone.
  private func moveSelections(forEditIn range: NSRange, replacementLength: Int) {
    let delta = replacementLength - range.length
    for selection in selectionManager.textSelections {
      let current = selection.range
      // A caret where text is inserted goes after it, as in the view typing; one at the start
      // of text replaced stays before it.
      let before =
        current.isEmpty
        ? current.location <= range.location && current.location < range.max
        : current.max <= range.location
      if before {
        continue
      } else if current.location >= range.max {
        selection.range.location = current.location + delta
      } else {
        selection.range = NSRange(location: range.location + replacementLength, length: 0)
      }
    }
    var seen: Set<NSRange> = []
    for (index, selection) in selectionManager.textSelections.enumerated().reversed() {
      if !seen.insert(selection.range).inserted {
        selectionManager.textSelections.remove(at: index)
      }
    }
  }

  /// The offset at the top of the view and where its row starts, when the view shows any text.
  private func topAnchor() -> (offset: Int, minY: CGFloat)? {
    guard scrollView != nil, !visibleRect.isEmpty,
      let offset = layoutManager.textOffsetAtPoint(visibleRect.origin),
      let rect = layoutManager.rectForOffset(offset)
    else { return nil }
    return (offset, rect.minY)
  }

  /// Scrolls by as much as the text at `offset` moved from `wasAt`, so it stays where it was.
  private func keepAtTop(offset: Int, wasAt minY: CGFloat) {
    updateFrameIfNeeded()
    guard let scrollView, let rect = layoutManager.rectForOffset(offset), rect.minY != minY
    else { return }
    let clip = scrollView.contentView
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + rect.minY - minY))
    scrollView.reflectScrolledClipView(clip)
  }
}
