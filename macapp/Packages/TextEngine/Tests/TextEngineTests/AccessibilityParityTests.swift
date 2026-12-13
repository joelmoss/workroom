import AppKit
import Testing

@testable import TextEngine

/// The engine answers a screen reader as `NSTextView` does for the same text (#894). Each test asks
/// both, in windows never put on screen, and compares the answers; where the two lay text out
/// differently (they break a wrapped line at different places), it compares what each answer
/// means: the row the caret is on, and the range that row covers.
@Suite("Accessibility parity with NSTextView")
@MainActor
struct AccessibilityParityTests {
  /// A rocket is two UTF-16 units, a flag four: graphemes would count them as one.
  static let text = "let a = 1 // 🚀 lift-off\nlet b = \"🇯🇵\"\n\n  return a + b\n"

  /// An NSTextView with the engine's font and no padding, in an off-screen window like the
  /// harness's.
  final class Reference {
    let window: NSWindow
    let textView: NSTextView

    init(text: String, width: CGFloat = 800, wrap: Bool = false) {
      window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      textView = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 600))
      textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      textView.textContainer?.lineFragmentPadding = 0
      textView.textContainerInset = .zero
      if !wrap {
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
          width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isHorizontallyResizable = true
      }
      textView.string = text
      window.contentView = textView
      textView.layoutManager?.ensureLayout(for: textView.textContainer!)
    }
  }

  // MARK: - Counts and lines

  @Test("Characters are counted in UTF-16 units")
  func characterCount() {
    let engine = EngineHarness(text: Self.text, wrap: false)
    let reference = Reference(text: Self.text)
    #expect(
      engine.textView.accessibilityNumberOfCharacters()
        == reference.textView.accessibilityNumberOfCharacters())
    #expect(engine.textView.accessibilityNumberOfCharacters() == (Self.text as NSString).length)
  }

  @Test("Every offset is on the same line, and every line has the same range, with wrap off")
  func linesWithoutWrap() {
    let engine = EngineHarness(text: Self.text, wrap: false)
    let reference = Reference(text: Self.text)
    let length = (Self.text as NSString).length
    for index in 0...length {
      #expect(
        engine.textView.accessibilityLine(for: index)
          == reference.textView.accessibilityLine(for: index), "line for \(index)")
    }
    for line in 0..<4 {
      #expect(
        engine.textView.accessibilityRange(forLine: line)
          == reference.textView.accessibilityRange(forLine: line), "range for line \(line)")
    }
    // Where the two differ on purpose. NSTextView puts the end of text after a final line break
    // on line 4 but gives line 4 no range ({0, 0}, the start of the text); the engine gives it
    // the empty range at the end. Past the last line NSTextView answers an error to another
    // process and {0, 0} in this one, and the engine no range at all.
    #expect(engine.textView.accessibilityLine(for: (Self.text as NSString).length) == 4)
    #expect(engine.textView.accessibilityRange(forLine: 4) == NSRange(location: 56, length: 0))
    #expect(engine.textView.accessibilityRange(forLine: 5).location == NSNotFound)
  }

  @Test("A wrapped line counts as its rows, and an offset at a soft wrap is on the next row")
  func linesWithWrap() {
    let text = String(repeating: "word ", count: 40) + "\nnext\n"
    let engine = EngineHarness(text: text, wrap: true, size: NSSize(width: 200, height: 600))
    let reference = Reference(text: text, width: 200, wrap: true)
    // Each breaks the long line into rows of its own lengths; both count each row as a line and
    // put a row's first offset on it.
    for view in [engine.textView as NSView, reference.textView] {
      let first = view.accessibilityRange(forLine: 0)
      let second = view.accessibilityRange(forLine: 1)
      #expect(first.location == 0 && first.length > 0)
      #expect(second.location == first.max, "the rows of one line follow each other")
      #expect(view.accessibilityLine(for: first.max) == 1, "a soft wrap's offset is the next row's")
      #expect(view.accessibilityLine(for: first.max - 1) == 0)
    }
    // The line after the long one starts a row of its own, after all the long line's rows.
    let nextOffset = (text as NSString).range(of: "next").location
    let engineRow = engine.textView.accessibilityLine(for: nextOffset)
    #expect(engine.textView.accessibilityRange(forLine: engineRow).location == nextOffset)
    #expect(engineRow > 1)
    // The engine's rows are the rows it draws.
    let drawn = engine.layoutManager.rowsFor(range: NSRange(location: 0, length: 200)).map(\.range)
    for (row, range) in drawn.enumerated() {
      let rowRange = engine.textView.accessibilityRange(forLine: row)
      #expect(rowRange.location == range.location, "row \(row) starts where it is drawn")
    }
  }

  @Test("Rows counted out of view are the rows the typesetter lays the lines out in")
  func rowsOutOfViewMatchTheTypesetter() {
    let lines = [
      "\tfunc wrapped(_ value: Int) -> String { return \"\\(value) is a long enough line to wrap\" }",
      "// 日本語のコメントはここで折り返すほど長くなければなりません。そうでしょう？ 🚀🚀🚀",
      "let veryLongIdentifierWithoutAnyBreakOpportunityAtAllForTheBreakerToUse = 1",
      "\t\t\tindented with tabs, then words, words, words, words, words, words, words",
      "Ελληνικά κείμενα που πρέπει επίσης να αναδιπλωθούν στο ίδιο πλάτος με τα άλλα",
      "",
      "}",
      "let a = 1",
      "    return value + other",
      "let twentySixCharacters = 1",
    ]
    let text = Array(repeating: lines, count: 60).flatMap { $0 }.joined(separator: "\n")
    let engine = EngineHarness(text: text, wrap: true, size: NSSize(width: 260, height: 120))
    let manager = engine.layoutManager
    var wrapped = 0
    var known = 0
    for index in 0..<manager.lineStorage.count {
      let position = manager.lineStorage.getLine(atIndex: index)!
      guard position.range.length > 0 else { continue }
      let rows = manager.rowRanges(of: position)
      #expect(rows == manager.typesetRowRanges(of: position), "line \(index)")
      if rows.count > 1 { wrapped += 1 }
      if TextLayoutManager.fitsOnOneRow(
        position.range, width: manager.maxLineLayoutWidth, in: engine.textView.textStorage)
      {
        known += 1
      }
    }
    #expect(wrapped > 100, "most lines wrap at this width")
    #expect(known >= 120, "short lines of code are known to be one row without breaking them")
  }

  @Test("Lines laid out before the view had a width are counted at its width")
  func rowsOfLinesLaidOutWithoutAWidth() throws {
    // A view laid out before it is in a scroll view lays its lines out at no width, and such a
    // line counts as laid out at any width until it is next in view.
    let line = "let value = someFunction(with: argument, and: anotherArgument) + more"
    let text = Array(repeating: line, count: 20).joined(separator: "\n")
    let textView = TextView(string: text, wrapLines: true)
    textView.frame = NSRect(x: 0, y: 0, width: 200, height: 300)
    textView.layoutManager.layoutLines()
    let laidOut = try #require(textView.layoutManager.lineStorage.getLine(atIndex: 0))
    try #require(laidOut.data.lineFragments.count == 1, "laid out as one row, at no width")
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 300), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
    scrollView.documentView = textView
    window.contentView = scrollView
    textView.updateFrameIfNeeded()
    let manager = try #require(textView.layoutManager)
    for index in 0..<manager.lineStorage.count {
      let position = manager.lineStorage.getLine(atIndex: index)!
      let rows = manager.rowRanges(of: position)
      #expect(rows.count > 1, "line \(index) wraps at this width")
      #expect(rows == manager.typesetRowRanges(of: position), "line \(index)")
    }
  }

  @Test(
    "A long line's rows kept through an edit are the rows counted afresh",
    arguments: [true, false])
  func longLineRowsThroughEdits(wrap: Bool) {
    let unit = "var a = function(b) { return b + 1 }; "
    let long = String(repeating: unit, count: 600)  // About 23,000 characters: a long line.
    let text = "short\n" + long + "\nafter\n"
    let engine = EngineHarness(text: text, wrap: wrap, size: NSSize(width: 300, height: 200))
    let view = engine.textView
    let manager = engine.layoutManager
    let start = 6
    func check(_ what: String, near caret: Int) {
      let length = view.textStorage.length
      let offsets = [0, 3, start, caret - 40, caret, caret + 40, length / 2, length - 3, length]
        .filter { $0 >= 0 && $0 <= length }
      // As kept: the caret first, as VoiceOver asks, then the rest.
      let kept = offsets.map { manager.accessibilityRow(forOffset: $0) }
      let keptRow = manager.accessibilityRange(ofRow: 40)
      manager.accessibilityRows.removeAll()
      let fresh = offsets.map { manager.accessibilityRow(forOffset: $0) }
      #expect(kept == fresh, "\(what): rows")
      #expect(keptRow == manager.accessibilityRange(ofRow: 40), "\(what): row 40")
    }
    func edit(_ what: String, _ range: NSRange, _ string: String) {
      // Ask at the caret first, so the long line's rows are kept up to it.
      _ = manager.accessibilityRow(forOffset: range.location)
      view.replaceCharacters(in: range, with: string)
      check(what, near: range.location + (string as NSString).length)
    }
    edit("typing far into it", NSRange(location: start + 15_000, length: 0), "x")
    edit("typing near its start", NSRange(location: start + 10, length: 0), "yy")
    edit("deleting in it", NSRange(location: start + 12_000, length: 5), "")
    edit("an edit in the line before", NSRange(location: 2, length: 1), "OO")
    edit("Return in it", NSRange(location: start + 1 + 18_000, length: 0), "\n")
    edit("joining it to the line before", NSRange(location: start + 1 - 1, length: 1), "")
    let joined = (view.string as NSString).range(of: "\nafter").location
    edit("an edit in the line after", NSRange(location: joined + 3, length: 0), "z")
    edit("joining the line after to it", NSRange(location: joined, length: 1), "")
  }

  @Test("The caret's line is its row; a selection has none, as NSTextView's has none")
  func insertionPointLine() {
    let engine = EngineHarness(text: Self.text, wrap: false)
    let reference = Reference(text: Self.text)
    for caret in [0, 5, 26, 40, 43] {
      engine.textView.selectionManager.setSelectedRange(NSRange(location: caret, length: 0))
      reference.textView.setSelectedRange(NSRange(location: caret, length: 0))
      #expect(
        engine.textView.accessibilityInsertionPointLineNumber()
          == reference.textView.accessibilityInsertionPointLineNumber(), "caret at \(caret)")
    }
    engine.textView.selectionManager.setSelectedRange(NSRange(location: 2, length: 30))
    reference.textView.setSelectedRange(NSRange(location: 2, length: 30))
    #expect(
      engine.textView.accessibilityInsertionPointLineNumber()
        == reference.textView.accessibilityInsertionPointLineNumber())
  }

  @Test("An edit forgets only the rows from the edited line on")
  func rowsAfterEdit() {
    let text = (0..<50).map { "line \($0)" }.joined(separator: "\n")
    let engine = EngineHarness(text: text, wrap: true, size: NSSize(width: 400, height: 200))
    let view = engine.textView
    #expect(view.accessibilityLine(for: (text as NSString).length) == 49)
    // A line break typed in line 10 makes it two rows apart: every row after moves down one.
    let line10 = (text as NSString).range(of: "line 10").location
    view.selectionManager.setSelectedRange(NSRange(location: line10 + 4, length: 0))
    view.insertNewline(nil)
    #expect(view.accessibilityLine(for: line10) == 10)
    #expect(view.accessibilityLine(for: line10 + 5) == 11)
    #expect(view.accessibilityLine(for: view.documentRange.length) == 50)
  }

  // MARK: - Frames

  @Test("A selection's bounding rect ends at its last row, which scrolling it into view follows")
  func selectionBoundsFollowItsLastRow() throws {
    // With wrap off, the middle rows of a selection over several lines fill to the edge of what
    // is drawn, which can be past the view; scrolling the selection into view after Shift-Down
    // must not jump sideways to that edge. Only accessibility's bounds take every row's edge.
    let text = "short\n" + String(repeating: "wide ", count: 60) + "\nend of it\n"
    let engine = EngineHarness(text: text, wrap: false, size: NSSize(width: 300, height: 200))
    engine.frame()
    let view = engine.textView
    let selected = NSRange(location: 2, length: (text as NSString).length - 6)
    view.selectionManager.setSelectedRange(selected)
    let drawn = NSRect(x: 0, y: 0, width: 2_000, height: view.frame.height)
    let rep = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 10, pixelsHigh: 10, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    view.selectionManager.drawSelections(in: drawn)
    NSGraphicsContext.restoreGraphicsState()
    let selection = try #require(view.selectionManager.textSelections.first)
    let lastRow = try #require(
      view.selectionManager.getFillRects(in: drawn, for: selection).max { $0.maxY < $1.maxY })
    #expect(selection.boundingRect.maxX == lastRow.maxX)
    #expect(selection.boundingRect.maxX < view.visibleRect.maxX)
    #expect(view.layoutManager.boundsFor(range: selected).maxX > view.visibleRect.maxX)
  }

  @Test("A range's bounds are on the screen, over every row it covers")
  func boundsOnScreen() throws {
    let text = "first line\nsecond line\n"
    let engine = EngineHarness(text: text, wrap: false)
    engine.window.setFrameOrigin(NSPoint(x: 300, y: 200))
    let view = engine.textView
    let local = engine.layoutManager.boundsFor(range: NSRange(location: 0, length: 5))
    let expected = engine.window.convertToScreen(view.convert(local, to: nil))
    #expect(view.accessibilityFrame(for: NSRange(location: 0, length: 5)) == expected)
    // Over two lines, "line", its line break and "secon": both rows.
    let both = view.accessibilityFrame(for: NSRange(location: 6, length: 10))
    let firstRow = view.accessibilityFrame(for: NSRange(location: 6, length: 5))
    let secondRow = view.accessibilityFrame(for: NSRange(location: 11, length: 5))
    #expect(both == firstRow.union(secondRow))
  }

  @Test("An empty range's bounds are the caret there: no wide, one line high")
  func caretBounds() throws {
    let engine = EngineHarness(text: "first line\nsecond line\n", wrap: false)
    let view = engine.textView
    let caret = view.accessibilityFrame(for: NSRange(location: 3, length: 0))
    let character = view.accessibilityFrame(for: NSRange(location: 3, length: 1))
    #expect(caret.width == 0)
    #expect(caret.height > 0)
    #expect(caret.minX == character.minX)
    #expect(caret.minY == character.minY)
  }

  @Test("A point on the screen finds the character under it")
  func rangeForScreenPoint() {
    let engine = EngineHarness(text: "first line\nsecond line\n", wrap: false)
    engine.window.setFrameOrigin(NSPoint(x: 300, y: 200))
    let view = engine.textView
    let character = view.accessibilityFrame(for: NSRange(location: 13, length: 1))
    let range = view.accessibilityRange(for: NSPoint(x: character.midX, y: character.midY))
    #expect(range == NSRange(location: 13, length: 1))
  }

  @Test("A point finds the character under it as NSTextView does: either half, and past a row")
  func rangeForPointsAroundCharacters() throws {
    // "aaaa bbbb cccc …" wraps at 100 points; with no padding both views put each character at
    // the same x.
    let text = String(repeating: "word ", count: 8) + "\nshort\n"
    let width: CGFloat = 100
    let engine = EngineHarness(text: text, wrap: true, size: NSSize(width: width, height: 200))
    let reference = Reference(text: text, width: width, wrap: true)
    let view = engine.textView
    let advance = ("w" as NSString).size(withAttributes: [.font: view.font]).width
    func answer(_ textView: NSView, row: Int, x: CGFloat) -> NSRange {
      let lineHeight =
        textView === view
        ? engine.layoutManager.estimateLineHeight()
        : reference.textView.layoutManager!.defaultLineHeight(for: reference.textView.font!)
      let local = NSPoint(x: x, y: (CGFloat(row) + 0.5) * lineHeight)
      let window = try! #require(textView.window)
      let screen = window.convertPoint(toScreen: textView.convert(local, to: nil))
      return textView.accessibilityRange(for: screen)
    }
    for (row, x, what) in [
      (0, advance * 1.25, "left quarter of the second character"),
      (0, advance * 1.75, "right quarter of the second character"),
      (1, advance * 0.9, "right edge of a wrapped row's first character"),
    ] {
      #expect(answer(view, row: row, x: x) == answer(reference.textView, row: row, x: x), "\(what)")
    }
    // On no character, NSTextView answers with an empty range ({0, 0} in its own process, an
    // error to another); the engine with none, as for a line that isn't there.
    for (row, x, what) in [
      (0, width - 2, "past the first row's last character"),
      (2, width - 2, "past a line's end"),
    ] {
      #expect(answer(reference.textView, row: row, x: x).length == 0, "\(what)")
      #expect(answer(view, row: row, x: x) == .notFound, "\(what)")
    }
  }

  // MARK: - Style

  @Test("The attributed string has the font, each run's colour, and the text's colour elsewhere")
  func attributedString() throws {
    let engine = EngineHarness(text: "let a = 1\n", wrap: false)
    let view = engine.textView
    engine.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 0, length: 3), colour: .systemPink)],
      in: NSRange(location: 0, length: 10))
    let string = try #require(
      view.accessibilityAttributedString(for: NSRange(location: 1, length: 5)))
    #expect(string.string == "et a ")
    func colour(at index: Int) -> CGColor? {
      string.attribute(.accessibilityForegroundColor, at: index, effectiveRange: nil)
        .map { $0 as! CGColor }
    }
    var effective = NSRange()
    let first = string.attributes(at: 0, effectiveRange: &effective)
    #expect(colour(at: 0) == NSColor.systemPink.cgColor)
    #expect(effective == NSRange(location: 0, length: 2))
    #expect(colour(at: 2) == view.textColor.cgColor)
    let font = try #require(first[.accessibilityFont] as? [NSAccessibility.FontAttributeKey: Any])
    #expect(font[.fontName] as? String == view.font.fontName)
    #expect(font[.fontSize] as? CGFloat == view.font.pointSize)
    // Keys NSTextView gives for the same text, and values of the same kinds, which AppKit can
    // send to another process.
    let reference = Reference(text: "let a = 1\n")
    let referenceString = try #require(
      reference.textView.accessibilityAttributedString(for: NSRange(location: 1, length: 5)))
    let referenceAttributes = referenceString.attributes(at: 0, effectiveRange: nil)
    #expect(Set(first.keys).isSubset(of: Set(referenceAttributes.keys)))
    let referenceFont = try #require(
      referenceAttributes[.accessibilityFont] as? [NSAccessibility.FontAttributeKey: Any])
    #expect(Set(font.keys) == Set(referenceFont.keys))
  }

  @Test("A style's range is its colour's run, across lines, and the whole text with none")
  func styleRange() {
    let text = "let a = 1\nlet b = 2\n"
    let engine = EngineHarness(text: text, wrap: false)
    let view = engine.textView
    let reference = Reference(text: text)
    #expect(
      view.accessibilityStyleRange(for: 4) == reference.textView.accessibilityStyleRange(for: 4))
    engine.colourTable.setColours(
      [
        ColourSpan(range: NSRange(location: 0, length: 3), colour: .systemPink),
        ColourSpan(range: NSRange(location: 10, length: 3), colour: .systemPink),
      ], in: NSRange(location: 0, length: 20))
    #expect(view.accessibilityStyleRange(for: 1) == NSRange(location: 0, length: 3))
    // From the end of "let a = 1" through the line break to "let" of the next line.
    #expect(view.accessibilityStyleRange(for: 5) == NSRange(location: 3, length: 7))
  }

  @Test("A style range across lines is the colour run there, whichever character is asked first")
  func styleRangeAcrossLines() {
    // Uncoloured lines between coloured ones, a run that starts mid-line and ends mid-line, and
    // a line all in one colour inside it.
    let text = "aaaa\nbbbb\ncccc\ndddd\neeee\nffff\ngggg\n"
    let engine = EngineHarness(text: text, wrap: false)
    let view = engine.textView
    engine.colourTable.setColours(
      [
        ColourSpan(range: NSRange(location: 1, length: 2), colour: .systemPink),
        ColourSpan(range: NSRange(location: 7, length: 9), colour: .systemBlue),
        ColourSpan(range: NSRange(location: 31, length: 2), colour: .systemPink),
      ], in: NSRange(location: 0, length: (text as NSString).length))
    let runs = engine.colourTable.runs(in: view.documentRange)
    func expected(_ offset: Int) -> NSRange? {
      runs.first { NSLocationInRange(offset, $0.range) }?.range
    }
    // Every character, forwards, backwards and from the middle out, so a kept run is reused
    // from each side.
    let length = (text as NSString).length
    let order = Array(0..<length) + Array((0..<length).reversed()) + [18, 5, 30, 2, 8, 24]
    for offset in order {
      #expect(view.accessibilityStyleRange(for: offset) == expected(offset), "offset \(offset)")
    }
    // The uncoloured run from "cccc" through "ffff" to the next colour.
    #expect(expected(20) == NSRange(location: 16, length: 15))
  }

  @Test("A style range kept between asks follows the text and colour changing")
  func styleRangeAfterChanges() {
    let engine = EngineHarness(text: "abc\ndef\nghi", wrap: false)
    let view = engine.textView
    #expect(view.accessibilityStyleRange(for: 1) == NSRange(location: 0, length: 11))
    view.selectionManager.setSelectedRange(NSRange(location: 11, length: 0))
    view.insertText("jkl")
    #expect(view.accessibilityStyleRange(for: 1) == NSRange(location: 0, length: 14))
    engine.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 5, length: 1), colour: .systemPink)],
      in: NSRange(location: 4, length: 4))
    #expect(view.accessibilityStyleRange(for: 1) == NSRange(location: 0, length: 5))
    engine.colourTable.clearColours(in: NSRange(location: 4, length: 4))
    #expect(view.accessibilityStyleRange(for: 1) == NSRange(location: 0, length: 14))
  }

  // MARK: - Settable value

  @Test("Read-only text's value isn't settable, and setting it changes nothing")
  func readOnlyValue() {
    let engine = EngineHarness(text: "abc", wrap: false)
    let view = engine.textView
    #expect(view.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilityValue(_:))))
    view.isEditable = false
    #expect(!view.isAccessibilitySelectorAllowed(#selector(NSView.setAccessibilityValue(_:))))
    view.setAccessibilityValue("changed")
    #expect(view.string == "abc")
  }

  @Test("Setting the value is an edit: undo puts the old text back")
  func setValueIsUndoable() {
    let engine = EngineHarness(text: "abc", wrap: false)
    let view = engine.textView
    view.setAccessibilityValue("xyz")
    #expect(view.string == "xyz")
    view.undoManager?.undo()
    #expect(view.string == "abc")
  }

  // MARK: - Label

  @Test("It has no label of its own, as NSTextView has none: the app names it")
  func noLabel() {
    let engine = EngineHarness(text: "abc", wrap: false)
    let reference = Reference(text: "abc")
    #expect(engine.textView.accessibilityLabel() == reference.textView.accessibilityLabel())
    engine.textView.setAccessibilityLabel("main.swift")
    #expect(engine.textView.accessibilityLabel() == "main.swift")
  }

  // MARK: - Marked text

  @Test("The marked range is the composition's, and an empty range at the end with none")
  func markedRange() {
    let engine = EngineHarness(text: "abc", wrap: false)
    let view = engine.textView
    let reference = Reference(text: "abc")
    let attribute = TextView.markedRangeAttribute
    #expect(
      view.accessibilityAttributeValue(attribute) as? NSRange
        == reference.textView.accessibilityAttributeValue(attribute) as? NSRange)
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    view.setMarkedText(
      "かな", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(
      view.accessibilityAttributeValue(attribute) as? NSRange == NSRange(location: 1, length: 2))
    #expect(view.accessibilityAttributeNames().contains(attribute))
  }

  // MARK: - Notifications

  @Test("Each edit, undo and new text tells a screen reader the value changed, once")
  func valueChangedNotifications() {
    let engine = EngineHarness(text: "abc", wrap: false)
    let view = engine.textView
    var posted: [NSAccessibility.Notification] = []
    let previous = TextSelectionManager.postAccessibility
    TextSelectionManager.postAccessibility = { element, notification in
      if (element as AnyObject) === view, notification != .selectedTextChanged {
        posted.append(notification)
      }
    }
    defer { TextSelectionManager.postAccessibility = previous }

    view.selectionManager.setSelectedRanges([
      NSRange(location: 0, length: 0), NSRange(location: 2, length: 0),
    ])
    view.insertText("x")
    #expect(posted == [.valueChanged], "two carets typing is one edit")
    posted = []
    view.undoManager?.undo()
    #expect(posted == [.valueChanged])
    posted = []
    view.setText("new")
    #expect(posted.contains(.valueChanged))
  }

  @Test("Text that wraps at a new width tells a screen reader its layout changed")
  func layoutChangedNotification() {
    let engine = EngineHarness(text: "abc", wrap: true, size: NSSize(width: 400, height: 200))
    let view = engine.textView
    var posted: [NSAccessibility.Notification] = []
    let previous = TextSelectionManager.postAccessibility
    TextSelectionManager.postAccessibility = { element, notification in
      if (element as AnyObject) === view { posted.append(notification) }
    }
    defer { TextSelectionManager.postAccessibility = previous }

    engine.frame()
    #expect(posted.isEmpty, "laid out again at the same width")
    engine.window.setContentSize(NSSize(width: 300, height: 200))
    engine.frame()
    #expect(posted == [.layoutChanged])
    posted = []
    view.wrapLines = false
    engine.frame()
    #expect(posted == [.layoutChanged])
    posted = []
    view.setFont(.monospacedSystemFont(ofSize: 20, weight: .regular), textColor: .black)
    engine.frame()
    #expect(posted == [.layoutChanged])
  }

  @Test("A screen reader hears of the text in another view of the same buffer changing")
  func sharedBufferValueChanged() throws {
    let engine = EngineHarness(text: "abc", wrap: false)
    let other = EngineHarness(text: "", wrap: false)
    other.textView.setTextStorage(engine.textView.textStorage, clearingUndo: false)
    var posted: [AnyObject] = []
    let previous = TextSelectionManager.postAccessibility
    TextSelectionManager.postAccessibility = { element, notification in
      if notification == .valueChanged { posted.append(element as AnyObject) }
    }
    defer { TextSelectionManager.postAccessibility = previous }

    engine.textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))
    engine.textView.insertText("d")
    #expect(posted.contains { $0 === engine.textView })
    #expect(posted.contains { $0 === other.textView })
  }
}
