//
//  TextView+Accessibility.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 10/14/23.
//

import AppKit

/// The text view is one accessibility element, a text area, as `NSTextView` is: a screen reader
/// reads it through the text attributes below rather than through elements for lines or rows,
/// which would need hit testing.
///
/// Every answer is `NSTextView`'s for the same text (#894), measured from another process with the
/// accessibility API: ranges and counts in UTF-16 units, lines as the rows on screen, and frames
/// in screen coordinates. Upstream counted graphemes, gave lines as the text's own lines and frames
/// in view coordinates, and lacked the attributed string, style range and marked range.
///
/// It has no label of its own: the app names it (a file tab, by its file). Upstream called every
/// one "Text Editor".
extension TextView {
  override open func isAccessibilityElement() -> Bool {
    true
  }

  override open func isAccessibilityEnabled() -> Bool {
    true
  }

  override open func isAccessibilityFocused() -> Bool {
    isFirstResponder
  }

  override open func setAccessibilityFocused(_ accessibilityFocused: Bool) {
    guard !isFirstResponder else { return }
    window?.makeFirstResponder(self)
  }

  override open func accessibilityRole() -> NSAccessibility.Role? {
    .textArea
  }

  override open func accessibilityValue() -> Any? {
    string
  }

  /// Replaces the whole text, as an edit typed would: undoable, and refused when the text is
  /// read-only, where the value isn't settable at all (``isAccessibilitySelectorAllowed(_:)``).
  override open func setAccessibilityValue(_ accessibilityValue: Any?) {
    guard isEditable, let string = accessibilityValue as? String else {
      return
    }
    replaceCharacters(in: documentRange, with: string)
  }

  override open func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    if selector == #selector(setAccessibilityValue(_:)) { return isEditable }
    return super.isAccessibilitySelectorAllowed(selector)
  }

  override open func accessibilityString(for range: NSRange) -> String? {
    guard documentRange.intersection(range) == range else {
      return nil
    }

    return textStorage.substring(
      from: textStorage.mutableString.rangeOfComposedCharacterSequences(for: range)
    )
  }

  /// The text of `range` with the font and colour it draws in, as `NSTextView` gives it: syntax
  /// colour from the ``ColourTable``, the text's own colour where it has none yet, and the
  /// underline of text an input method is composing.
  ///
  /// In accessibility's own keys and values (a font as a dictionary, colours as `CGColor`), as
  /// `NSTextView`'s are: AppKit can't send AppKit's to another process, and answers it an error.
  override open func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
    guard let part = documentRange.intersection(range), part == range else { return nil }
    let result = NSMutableAttributedString(
      string: textStorage.mutableString.substring(with: part),
      attributes: [
        .accessibilityFont: Self.accessibilityFont(font),
        .accessibilityForegroundColor: textColor.cgColor,
      ])
    for run in layoutManager.colourTable.runs(in: part) {
      guard let colour = run.colour else { continue }
      result.addAttribute(
        .accessibilityForegroundColor, value: colour.cgColor,
        range: run.range.translate(location: -part.location))
    }
    for clause in layoutManager.markedTextManager.clauses(in: part) {
      let range = clause.range.translate(location: -part.location)
      if let style = clause.attributes[.underlineStyle] as? Int {
        result.addAttribute(.accessibilityUnderline, value: style, range: range)
      }
      if let colour = clause.attributes[.underlineColor] as? NSColor {
        result.addAttribute(.accessibilityUnderlineColor, value: colour.cgColor, range: range)
      }
    }
    return result
  }

  /// A font as accessibility describes it, as `NSTextView` gives it.
  static func accessibilityFont(_ font: NSFont) -> [NSAccessibility.FontAttributeKey: Any] {
    [
      .fontName: font.fontName,
      .fontFamily: font.familyName ?? font.fontName,
      .visibleName: font.displayName ?? font.fontName,
      .fontSize: font.pointSize,
    ]
  }

  /// The range of text around `index` drawn in the same style: the run of its colour, over every
  /// line it runs across, as `NSTextView` finds the run of its attributes.
  override open func accessibilityStyleRange(for index: Int) -> NSRange {
    layoutManager.colourTable.run(at: index)?.range ?? .notFound
  }

  // MARK: Selections

  override open func accessibilitySelectedText() -> String? {
    let selectedRange = accessibilitySelectedTextRange()
    guard selectedRange != .notFound else {
      return nil
    }
    if selectedRange.isEmpty {
      return ""
    }
    let range = (textStorage.string as NSString).rangeOfComposedCharacterSequences(
      for: selectedRange)
    return textStorage.substring(from: range)
  }

  override open func accessibilitySelectedTextRange() -> NSRange {
    guard
      let selection = selectionManager
        .textSelections
        .sorted(by: { $0.range.lowerBound < $1.range.lowerBound })
        .first
    else {
      return .notFound
    }
    if selection.range.isEmpty {
      return selection.range
    }
    return textStorage.mutableString.rangeOfComposedCharacterSequences(for: selection.range)
  }

  override open func accessibilitySelectedTextRanges() -> [NSValue]? {
    selectionManager.textSelections.map { selection in
      textStorage.mutableString.rangeOfComposedCharacterSequences(for: selection.range) as NSValue
    }
  }

  /// The row the caret is on, as a line: with wrap on, a wrapped line's rows count apart. A
  /// selection has no insertion point, and no line, as `NSTextView` answers.
  override open func accessibilityInsertionPointLineNumber() -> Int {
    let selectedRange = accessibilitySelectedTextRange()
    guard selectedRange != .notFound else { return -1 }
    guard selectedRange.isEmpty else { return NSNotFound }
    return layoutManager.accessibilityRow(forOffset: selectedRange.location) ?? -1
  }

  override open func setAccessibilitySelectedTextRange(_ accessibilitySelectedTextRange: NSRange) {
    selectionManager.setSelectedRange(accessibilitySelectedTextRange)
  }

  override open func setAccessibilitySelectedTextRanges(
    _ accessibilitySelectedTextRanges: [NSValue]?
  ) {
    let ranges = accessibilitySelectedTextRanges?.compactMap { $0 as? NSRange } ?? []
    selectionManager.setSelectedRanges(ranges)
  }

  // MARK: Text Ranges

  /// In UTF-16 units, as every range is: upstream counted graphemes, one short for each emoji.
  override open func accessibilityNumberOfCharacters() -> Int {
    textStorage.length
  }

  /// Row `line`'s range, with the line break after it when it ends a line. Past the last row,
  /// no range: `NSTextView` answers with an error there.
  override open func accessibilityRange(forLine line: Int) -> NSRange {
    layoutManager.accessibilityRange(ofRow: line) ?? .notFound
  }

  /// The character whose glyph is under a point on the screen, as `NSTextView` finds it: either
  /// half of the glyph. None past a row's last character or a line's end, where `NSTextView`
  /// answers with an empty range.
  override open func accessibilityRange(for point: NSPoint) -> NSRange {
    guard let window else { return .notFound }
    let local = convert(window.convertPoint(fromScreen: point), from: nil)
    // The caret's hit test gives the boundary nearest the point: the character under it is the
    // one after that boundary or the one before.
    guard let boundary = layoutManager.textOffsetAtPoint(local) else { return .notFound }
    let text = textStorage.mutableString
    var candidates: [NSRange] = []
    if boundary < text.length {
      candidates.append(text.rangeOfComposedCharacterSequence(at: boundary))
    }
    if boundary > 0 { candidates.append(text.rangeOfComposedCharacterSequence(at: boundary - 1)) }
    for character in candidates {
      // A line break draws nothing: a point past a line's end is on no character.
      if text.character(at: character.location) == 0x0A
        || text.character(at: character.location) == 0x0D
      {
        continue
      }
      for rect in layoutManager.rectsFor(range: character)
      where rect.minX <= local.x && local.x < rect.maxX && rect.minY <= local.y
        && local.y < rect.maxY
      {
        return character
      }
    }
    return .notFound
  }

  override open func accessibilityRange(for index: Int) -> NSRange {
    guard index < documentRange.length else { return .notFound }
    return textStorage.mutableString.rangeOfComposedCharacterSequence(at: index)
  }

  override open func accessibilityVisibleCharacterRange() -> NSRange {
    visibleTextRange ?? .notFound
  }

  /// The row holding the character at `index`, counted as lines on screen.
  override open func accessibilityLine(for index: Int) -> Int {
    layoutManager.accessibilityRow(forOffset: index) ?? -1
  }

  /// Where `range` is drawn, on the screen: for an empty range, the caret there, no wider than a
  /// line, as `NSTextView` gives it.
  override open func accessibilityFrame(for range: NSRange) -> NSRect {
    guard let part = documentRange.intersection(range), part == range else { return .zero }
    let local: CGRect
    if range.isEmpty {
      // Aligned as a character's bounds are, so the caret sits on its row.
      guard let rect = layoutManager.rectForOffset(range.location)?.pixelAligned else {
        return .zero
      }
      local = CGRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height)
    } else {
      local = layoutManager.boundsFor(range: range)
    }
    guard let window else { return .zero }
    return window.convertToScreen(convert(local, to: nil))
  }

  // MARK: Marked text

  /// `AXTextInputMarkedRange`: the text an input method is composing, which VoiceOver reads as
  /// it is composed. It has no `NSAccessibility` method, so it is answered as an attribute.
  override open func accessibilityAttributeNames() -> [NSAccessibility.Attribute] {
    var names = super.accessibilityAttributeNames()
    if !names.contains(Self.markedRangeAttribute) { names.append(Self.markedRangeAttribute) }
    return names
  }

  override open func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
    guard attribute == Self.markedRangeAttribute else {
      return super.accessibilityAttributeValue(attribute)
    }
    return NSValue(range: accessibilityMarkedRange)
  }

  static let markedRangeAttribute = NSAccessibility.Attribute(rawValue: "AXTextInputMarkedRange")

  /// The marked text's range; with none, an empty range at the end of the text, as `NSTextView`
  /// answers.
  var accessibilityMarkedRange: NSRange {
    layoutManager.markedTextManager.markedRanges.first
      ?? NSRange(location: documentRange.length, length: 0)
  }

  // MARK: Notifications

  /// The rows moved without an edit: the text wraps at a new width, or draws at a new font or line
  /// height. A screen reader then asks again where things are.
  func postAccessibilityLayoutChanged() {
    TextSelectionManager.postAccessibility(self, .layoutChanged)
  }
}
