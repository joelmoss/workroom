import AppKit

/// A code editor's commands (#900): Return keeps the line's indentation, Tab and Shift-Tab indent
/// and outdent (or insert to the next indent stop), and Indent, Outdent and Toggle Comment act on
/// the selected lines. Each is one undo step, and leaves the selection on the same text. Brackets
/// and quotes are never closed for you.
extension TextView {
  // MARK: Return and Tab

  override public func insertNewline(_ sender: Any?) {
    let attachments: [AnyTextAttachment] = selectionManager.textSelections.compactMap {
      selection in
      let content = layoutManager.contentRun(at: selection.range.location)
      if case .attachment(let attachment) = content?.data, attachment.range == selection.range {
        return attachment
      }
      return nil
    }
    if !attachments.isEmpty {
      for attachment in attachments.sorted(by: { $0.range.location > $1.range.location }) {
        performAttachmentAction(attachment: attachment)
      }
      return
    }
    let text = textStorage.mutableString as NSString
    let lineEnding = layoutManager.detectedLineEnding.rawValue
    // The indentation before the caret on its line: none past a brace or colon, nothing smart.
    let strings = selectionManager.textSelections.map { selection -> String in
      let location = min(selection.range.location, text.length)
      let start = lineStart(at: location, in: text)
      let indent = LineEditing.leadingWhitespace(
        of: NSRange(location: start, length: location - start), in: text)
      return lineEnding + text.substring(with: indent)
    }
    insertEach(strings)
  }

  /// Where the line `location` is on starts, from the layout manager's index of lines: never a
  /// scan of the line, which can be megabytes long (ADR 0087's budgets).
  private func lineStart(at location: Int, in text: NSString) -> Int {
    if let line = layoutManager?.textLineForOffset(location), line.range.location <= location,
      location <= line.range.max
    {
      return line.range.location
    }
    return LineEditing.contentRange(at: location, in: text).location
  }

  override public func insertTab(_ sender: Any?) {
    let text = textStorage.mutableString as NSString
    let ranges = selectionManager.textSelections.map(\.range)
    if ranges.contains(where: { LineEditing.spansLines($0, in: text) }) {
      return indentLines(sender)
    }
    let indentation = indentation
    insertEach(
      ranges.map { range in
        guard !indentation.usesTabs else { return "\t" }
        let location = min(range.location, text.length)
        let column = LineEditing.column(
          of: location, lineStart: lineStart(at: location, in: text), in: text,
          tabWidth: indentation.tabWidth)
        return String(repeating: " ", count: indentation.width - column % indentation.width)
      })
  }

  override public func insertBacktab(_ sender: Any?) {
    outdentLines(sender)
  }

  /// Types `strings[i]` over selection `i`: as one typed string when they are all the same.
  private func insertEach(_ strings: [String]) {
    guard let first = strings.first else { return }
    if strings.allSatisfy({ $0 == first }) {
      insertText(first)
      return
    }
    guard isEditable else { return }
    let ranges = selectionManager.textSelections.map(\.range)
    let edits = zip(ranges, strings).map { LineEdit(range: $0, string: $1) }
    applyLineEdits(edits.sorted { $0.range.location < $1.range.location }, caretsAfter: true)
  }

  // MARK: Line commands

  /// Editor ▸ Indent: one indent level onto each selected line, the caret's line with none.
  @objc public func indentLines(_ sender: Any?) {
    guard !refusesEdit() else { return }
    applyLineEdits(LineEditing.indent(selectedLines(), indentation: indentation))
  }

  /// Editor ▸ Outdent, and Shift-Tab: one indent level off each selected line.
  @objc public func outdentLines(_ sender: Any?) {
    guard !refusesEdit() else { return }
    let text = textStorage.mutableString as NSString
    applyLineEdits(LineEditing.outdent(selectedLines(), in: text, indentation: indentation))
  }

  /// Editor ▸ Toggle Comment: comments the selected lines in ``commentStyle``, or uncomments them
  /// when every one is commented. Beeps where the language has no comments, or only block
  /// comments and the lines already hold one.
  @objc public func toggleComment(_ sender: Any?) {
    guard !refusesEdit() else { return }
    let text = textStorage.mutableString as NSString
    guard let commentStyle,
      let edits = LineEditing.toggleComment(selectedLines(), in: text, style: commentStyle)
    else {
      Self.beep()
      return
    }
    applyLineEdits(edits)
  }

  private func selectedLines() -> [NSRange] {
    LineEditing.lines(
      touchedBy: selectionManager.textSelections.map(\.range),
      in: textStorage.mutableString as NSString)
  }

  /// Makes `edits` as one replacement of the text they span, one undo step and one edit for the
  /// buffer's other views, then puts each selection back on its text; with `caretsAfter`, which
  /// is for edits made over the selections themselves, a caret after each one's new text.
  func applyLineEdits(_ edits: [LineEdit], caretsAfter: Bool = false) {
    guard let first = edits.first, let last = edits.last else { return }
    let text = textStorage.mutableString as NSString
    let span = NSRange(
      location: first.range.location, length: last.range.max - first.range.location)
    let replacement = LineEditing.apply(edits, to: text, in: span)
    let selections = selectionManager.textSelections.map { selection -> NSRange in
      let range = selection.range
      if caretsAfter {
        return NSRange(location: LineEditing.map(range.max, through: edits, after: true), length: 0)
      }
      let start = LineEditing.map(range.location, through: edits, after: range.isEmpty)
      let end = range.isEmpty ? start : LineEditing.map(range.max, through: edits, after: true)
      return NSRange(location: start, length: max(end - start, 0))
    }
    _undoManager?.beginUndoGrouping()
    replaceCharacters(in: span, with: replacement, skipUpdateSelection: true)
    _undoManager?.endUndoGrouping()
    selectionManager.setSelectedRanges(selections)
    selectionManager.notifyAfterEdit(force: true)
  }
}
