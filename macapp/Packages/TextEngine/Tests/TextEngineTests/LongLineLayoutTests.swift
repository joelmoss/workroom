import AppKit
import Testing

@testable import TextEngine

/// Long lines in the text view, wrapped (#893): no line is cut, and only the rows near the view
/// are broken, typeset and given views.
@MainActor
@Suite("Long line layout")
struct LongLineLayoutTests {
  static let unit = "var a = function(b) { return b + 1 }; "

  static func line(_ length: Int) -> String {
    String(String(repeating: unit, count: length / unit.count + 1).prefix(length))
  }

  func rows(_ harness: EngineHarness, line index: Int = 0) -> LongLineRows? {
    harness.layoutManager.lineStorage.getLine(atIndex: index)?.data.longRows
  }

  /// Breaks the first line's rows from its start up to `offset`, as settling would.
  func settle(_ rows: LongLineRows, in harness: EngineHarness, past offset: Int) {
    let storage = harness.textView.textStorage!
    rows.advanceFrontier(
      text: { storage.attributedSubstring(from: $0) }, until: { rows.frontier > offset })
  }

  @Test("Opening a file of one 1,000,000-character line lays out only the rows in view")
  func openingLaysOutTheRowsInView() throws {
    let harness = EngineHarness(text: Self.line(1_000_000))
    let rows = try #require(rows(harness))
    #expect(rows.frontier < 20_000)
    #expect(harness.fragmentViews.count < 120)
    // As tall as the whole line's rows would be, near enough to scroll it.
    #expect(harness.textView.frame.height > 100_000)
    #expect(harness.fragmentViews.allSatisfy { !($0.lineFragment?.contents.isEmpty ?? true) })
  }

  @Test("A point in a row far down a long line finds the character drawn there, and back")
  func pointAndOffsetRoundTrip() throws {
    let harness = EngineHarness(text: Self.line(300_000))
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height / 2))
    let visible = harness.textView.visibleRect
    let offset = try #require(
      harness.layoutManager.textOffsetAtPoint(NSPoint(x: 120, y: visible.midY)))
    #expect(offset > 100_000 && offset < 200_000)
    let rect = try #require(harness.layoutManager.rectForOffset(offset))
    #expect(visible.intersects(rect))
    // Inside the character's left half: a point finds the caret place nearest it.
    #expect(
      harness.layoutManager.textOffsetAtPoint(NSPoint(x: rect.minX + 1, y: rect.midY)) == offset)
  }

  @Test(
    "After a jump down a long line, settling makes the rows in view the whole line's rows and keeps the view on the same text",
    arguments: [
      unit, "QUJDREVGR0hJSktMTU5PUFFSU1RVVldY", "吾輩は猫である名前はまだ無いどこで生れたか 🚀 émigré ",
    ])
  func settlingAfterAJump(unit: String) throws {
    let text = String(String(repeating: unit, count: 200_000 / unit.utf16.count).prefix(150_000))
    let harness = EngineHarness(text: text)
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height * 0.7))
    let visible = harness.textView.visibleRect
    let topLeft = NSPoint(x: 4, y: visible.minY + 30)
    let before = try #require(harness.layoutManager.textOffsetAtPoint(topLeft))
    let rows = try #require(rows(harness))

    harness.layoutManager.settleLongLines()
    harness.frame()
    #expect(rows.frontier >= before)
    let after = try #require(
      harness.layoutManager.textOffsetAtPoint(
        NSPoint(x: 4, y: harness.textView.visibleRect.minY + 30)))
    // The same text at the top, give or take a row.
    #expect(abs(after - before) < 200)

    let attributed = harness.textView.textStorage.attributedSubstring(
      from: NSRange(location: 0, length: harness.textView.textStorage.length))
    let whole = RowBreaker(
      width: harness.layoutManager.wrapLinesWidth, strategy: harness.layoutManager.lineBreakStrategy
    ).rows(in: attributed, from: 0, chunkLength: attributed.length)
    var starts = Set<Int>()
    var start = 0
    for length in whole {
      starts.insert(start)
      start += length
    }
    let shown = harness.fragmentViews.compactMap { $0.lineFragment?.lineRange.location }
    #expect(!shown.isEmpty)
    #expect(shown.allSatisfy { starts.contains($0) })
  }

  /// The layout pass breaks only the rows in view and places their views; those in the padding
  /// are laid out between frames, which keep the view on its text. Measuring a range broke the
  /// padding's rows too, which moved the rows below them away from their views.
  @Test(
    "Measuring a selection after a jump down a long line breaks no row outside the view",
    arguments: [true, false])
  func measuringASelectionBreaksOnlyTheRowsInView(wrap: Bool) throws {
    let harness = EngineHarness(text: Self.line(1_000_000), wrap: wrap)
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height / 2))
    let rows = try #require(rows(harness))
    func broken() -> [Int] {
      Array(rows.rows).filter { !$0.data.isEstimate }.map(\.range.location)
    }
    let before = broken()
    let shown = Dictionary(
      harness.fragmentViews.compactMap { view in
        view.lineFragment.map { (ObjectIdentifier($0), view.frame.minY) }
      }, uniquingKeysWith: { first, _ in first })
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(
      NSRange(location: 0, length: harness.textView.textStorage.length))
    _ = layout.rectsFor(range: NSRange(location: 0, length: harness.textView.textStorage.length))
    harness.textView.selectionManager.drawSelections(in: harness.textView.visibleRect)
    #expect(broken() == before)
    // Every row shown is still where its view is, which is on the screen's pixels: within half a
    // pixel of it.
    let line = try #require(layout.lineStorage.getLine(atIndex: 0))
    let halfPixel = 0.5 / harness.window.backingScaleFactor
    for row in rows.rows {
      guard let y = shown[ObjectIdentifier(row.data)] else { continue }
      #expect(abs(line.yPos + row.yPos - y) <= halfPixel)
    }
  }

  @Test("The accessibility frame of text far down a long line is where its rows are estimated")
  func accessibilityFrameFarDownALongLine() throws {
    let harness = EngineHarness(text: Self.line(1_000_000))
    harness.layoutManager.worksBetweenFrames = false
    let rows = try #require(rows(harness))
    let broken = Array(rows.rows).filter { !$0.data.isEstimate }.count
    // Accessibility frames are on the screen (#894): back in the view's coordinates to compare.
    func inView(_ range: NSRange) -> NSRect {
      let screen = harness.textView.accessibilityFrame(for: range)
      return harness.textView.convert(harness.window.convertFromScreen(screen), from: nil)
    }
    let frame = inView(NSRange(location: 800_000, length: 10))
    let y = rows.y(ofOffset: 800_000)
    #expect(frame.height > 0 && frame.width > 0)
    #expect(abs(frame.minY - y) <= rows.rowHeight)
    #expect(Array(rows.rows).filter { !$0.data.isEstimate }.count == broken)
    // Text in view is measured as it is drawn.
    let near = inView(NSRange(location: 100, length: 5))
    let drawn = try #require(harness.layoutManager.rectForOffset(100))
    #expect(abs(near.minX - drawn.minX) < 0.5 && abs(near.minY - drawn.minY) < 0.5)
  }

  @Test(
    "A jump to just below a long line breaks none of its rows, and laying it out ahead keeps the view on its text",
    arguments: [true, false])
  func jumpJustBelowALongLine(wrap: Bool) throws {
    let short = (0..<200).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: Self.line(200_000) + "\n" + short, wrap: wrap)
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    let rows = try #require(rows(harness))
    let lineHeight = layout.estimateLineHeight()
    let below = try #require(layout.lineStorage.getLine(atIndex: 4))
    // The long line's end is in the padding above the view.
    harness.scroll(to: NSPoint(x: 0, y: below.yPos))
    #expect(harness.textView.visibleRect.minY - rows.rows.height < layout.verticalLayoutPadding)
    func lineAtTop() -> Int? {
      layout.textLineForPosition(harness.textView.visibleRect.minY + lineHeight / 2)?.range.location
    }
    #expect(lineAtTop() == below.range.location)
    #expect((Array(rows.rows).last?.range.length ?? 0) > 1)
    // Laying out ahead breaks the rows above the view, and keeps it on the same text.
    while layout.hasWorkBetweenFrames { layout.stepBetweenFrames { false } }
    harness.frame()
    #expect(lineAtTop() == below.range.location)
  }

  /// A selection's fill is drawn by the text view, for the rows of a long line near the view when
  /// it draws: AppKit draws past the view ahead of a scroll and keeps that. Rows laid out later
  /// need it drawn again.
  @Test("Scrolling a selection's long line into rows not laid out draws the selection again")
  func selectionDrawnAgainForNewRows() throws {
    let harness = EngineHarness(text: Self.line(300_000))
    harness.layoutManager.worksBetweenFrames = false
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 300_000))
    harness.frame()
    // The window is never on screen: the view's layer says whether it is to draw again.
    let layer = try #require(harness.textView.layer)
    harness.display()
    #expect(!layer.needsDisplay())
    // On screen, AppKit draws past the view ahead of a scroll and keeps what it drew; offscreen a
    // scroll draws again what it shows. So: rows laid out, the view drawn as AppKit drew ahead,
    // then the text view's layout, which is to draw the selection on them.
    let clip = harness.scrollView.contentView
    clip.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height / 2))
    harness.scrollView.reflectScrolledClipView(clip)
    harness.layoutManager.layoutLines()
    layer.displayIfNeeded()
    #expect(!layer.needsDisplay())
    harness.textView.layout()
    #expect(layer.needsDisplay())
  }

  @Test("A column selection up a long line keeps the view on its text, and the line its height")
  func columnSelectionUpALongLine() throws {
    // Words of many lengths: rows break where an estimate can't tell.
    let words = (0..<40_000).map { String(repeating: "w", count: 1 + ($0 * 7) % 13) }
    let harness = EngineHarness(text: words.joined(separator: " "))
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    let rows = try #require(rows(harness))
    // A jump into the middle: the rows above the view are estimates.
    harness.scroll(to: NSPoint(x: 0, y: rows.rows.height / 2))
    let visible = harness.textView.visibleRect
    // The text at the view's top edge: what the view is kept on.
    let atTop = rows.offset(atY: visible.minY)
    let topY = rows.y(ofOffset: atTop) - visible.minY
    // Dragged up past them, as autoscroll would.
    harness.textView.selectColumns(
      betweenPointA: NSPoint(x: 4, y: visible.midY),
      pointB: NSPoint(x: 40, y: visible.minY - 4_000))
    // At once, before a layout pass could put either right: the line is as tall as its rows, and
    // that text is where it was in the view. The rows after it may break it differently now:
    // broken from above, not from the view, text can move a row up or down within them.
    let line = try #require(layout.lineStorage.getLine(atIndex: 0))
    #expect(line.height == rows.rows.height)
    let nowY = rows.y(ofOffset: atTop) - harness.textView.visibleRect.minY
    #expect(abs(nowY - topY) <= 1)
  }

  @Test("Narrowing the view keeps it on the same text of a long line")
  func widthChangeKeepsTheText() throws {
    let harness = EngineHarness(text: Self.line(300_000))
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height * 0.7))
    let probe = {
      harness.layoutManager.textOffsetAtPoint(
        NSPoint(x: 4, y: harness.textView.visibleRect.minY + 30))
    }
    let before = try #require(probe())
    let size = NSSize(width: 560, height: 600)
    harness.window.setContentSize(size)
    harness.scrollView.frame = NSRect(origin: .zero, size: size)
    harness.frame()
    harness.frame()
    let after = try #require(probe())
    // The same text at the top, give or take a row of the narrower view.
    #expect(abs(after - before) < 200, "before \(before), after \(after)")
  }

  @Test("A selection from the line before into a long line is drawn in the long line's rows")
  func selectionIntoALongLine() throws {
    let harness = EngineHarness(text: "short line\n" + Self.line(100_000))
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 400))
    harness.frame()
    let rects = harness.textView.selectionManager.getFillRects(
      in: harness.textView.frame,
      for: try #require(harness.textView.selectionManager.textSelections.first))
    let longLine = try #require(harness.layoutManager.lineStorage.getLine(atIndex: 1))
    // 400 characters of the long line's first rows, about a hundred to a row.
    #expect(rects.filter { $0.minY >= longLine.yPos }.count >= 3)
  }

  @Test("Colour far down a long line is drawn in the row that holds it")
  func colourFarDownALongLine() throws {
    let harness = EngineHarness(text: Self.line(200_000))
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height * 0.6))
    harness.layoutManager.settleLongLines()
    harness.frame()
    let visible = harness.textView.visibleRect
    let offset = try #require(
      harness.layoutManager.textOffsetAtPoint(NSPoint(x: 4, y: visible.midY)))
    let row = NSRange(location: offset, length: 30)
    let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    harness.colourTable.setColours(
      [ColourSpan(range: row, colour: red)],
      in: NSRange(
        location: offset / ColourTable.chunkLength * ColourTable.chunkLength,
        length: ColourTable.chunkLength))
    harness.frame()
    let bitmap = harness.render()
    let rect = try #require(harness.layoutManager.rectForOffset(offset + 2))
    let coloured = NSRect(x: rect.minX, y: rect.minY, width: 160, height: rect.height)
    #expect(bitmap.pixels(in: coloured, like: red) > 10)
    let top = NSRect(x: 0, y: visible.minY, width: visible.width, height: 60)
    #expect(bitmap.pixels(in: top, like: red) == 0)
  }

  /// The rows an edit keeps keep their images; the colour they were drawn with is cleared by the
  /// edit. A highlighter that colours them with nothing (the edit closed a string) changes no
  /// colour it is told of.
  @Test("An edit before coloured rows of a long line draws them again in what colour they have now")
  func editClearsTheColourOfKeptRows() throws {
    let harness = EngineHarness(text: Self.line(200_000))
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height * 0.6))
    layout.settleLongLines()
    harness.frame()
    let visible = harness.textView.visibleRect
    let offset = try #require(layout.textOffsetAtPoint(NSPoint(x: 4, y: visible.midY)))
    let chunk = NSRange(
      location: offset / ColourTable.chunkLength * ColourTable.chunkLength,
      length: ColourTable.chunkLength)
    let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: offset, length: 30), colour: red)], in: chunk)
    harness.frame()
    let rect = try #require(layout.rectForOffset(offset + 2))
    let coloured = NSRect(x: rect.minX, y: rect.minY, width: 160, height: rect.height)
    #expect(harness.render().pixels(in: coloured, like: red) > 10)

    // An edit far above the view, with the caret in view so it doesn't scroll, then the
    // highlighter's colour for the chunk: none.
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: offset, length: 0))
    harness.textView.replaceCharacters(in: [NSRange(location: 10, length: 1)], with: "")
    harness.colourTable.setColours([], in: chunk)
    harness.frame()
    #expect(harness.textView.visibleRect == visible)
    let moved = try #require(layout.rectForOffset(offset + 1))
    let now = NSRect(x: moved.minX, y: moved.minY, width: 160, height: moved.height)
    #expect(harness.render().pixels(in: now, like: red) == 0)
  }

  @Test("Deleting the Latin label before a long line of Arabic makes it right to left")
  func deletingTheFirstStrongLetterTurnsTheLine() throws {
    // With Latin words in it: which side of the Arabic they go is the paragraph's direction.
    let arabic = String(repeating: "مرحبا abc ", count: 800)
    let harness = EngineHarness(text: "label: " + arabic)
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    let width = harness.textView.visibleRect.width
    #expect(try #require(layout.rectForOffset(0)).minX < width / 2)
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    harness.textView.replaceCharacters(in: [NSRange(location: 0, length: 7)], with: "")
    harness.frame()
    // The line's start is at its right now.
    #expect(try #require(layout.rectForOffset(0)).minX > width / 2)
  }

  @Test("Typing in the middle of a long line keeps the rows before it and shows what is typed")
  func typingKeepsTheRowsBefore() throws {
    let harness = EngineHarness(text: Self.line(200_000))
    let rows = try #require(rows(harness))
    settle(rows, in: harness, past: 120_000)
    let before = rows.rows.getLine(atOffset: 99_000)
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 100_000, length: 0))
    harness.textView.insertText("TYPED", replacementRange: .notFound)
    harness.frame()
    #expect(try #require(self.rows(harness)) === rows)
    #expect(rows.rows.length == 200_005)
    #expect(rows.frontier >= before?.range.location ?? .max)
    #expect(rows.rows.getLine(atOffset: 99_000)?.data === before?.data)
    let caret = try #require(harness.layoutManager.rectForOffset(100_005))
    #expect(harness.textView.visibleRect.intersects(caret))
  }

  /// An edit lays out the edited lines at once, to place the caret; composing marks the text it
  /// inserted only after that.
  @Test(
    "Composed text is laid out marked, in a short line and in a long one", arguments: [10, 200_000])
  func composedTextIsLaidOutMarked(length: Int) throws {
    let harness = EngineHarness(text: Self.line(length))
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 5, length: 0))
    harness.textView.setMarkedText("´", selectedRange: .notFound, replacementRange: .notFound)
    harness.frame()
    let line = try #require(harness.layoutManager.lineStorage.getLine(atIndex: 0)?.data)
    #expect(line.markedRanges?.ranges.isEmpty == false)
    // Composing on replaces it, still marked.
    harness.textView.setMarkedText("é", selectedRange: .notFound, replacementRange: .notFound)
    harness.frame()
    #expect(line.markedRanges?.ranges.count == 1)
  }

  @Test("Composing a character in the middle of a long line keeps its rows and shows the caret")
  func markedTextInALongLine() throws {
    let harness = EngineHarness(text: Self.line(200_000))
    let rows = try #require(rows(harness))
    settle(rows, in: harness, past: 120_000)
    let before = rows.rows.getLine(atOffset: 99_000)
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 100_000, length: 0))
    harness.textView.setMarkedText("´", selectedRange: .notFound, replacementRange: .notFound)
    harness.frame()
    #expect(harness.textView.hasMarkedText())
    #expect(rows.rows.length == 200_001)
    harness.textView.insertText("é", replacementRange: .notFound)
    harness.frame()
    let text = harness.textView.textStorage.string as NSString
    #expect(text.substring(with: NSRange(location: 100_000, length: 1)) == "é")
    #expect(text.length == 200_001)
    #expect(try #require(self.rows(harness)) === rows)
    #expect(rows.rows.length == 200_001)
    #expect(rows.rows.getLine(atOffset: 99_000)?.data === before?.data)
    let caret = try #require(harness.layoutManager.rectForOffset(100_001))
    #expect(harness.textView.visibleRect.intersects(caret))
  }

  @Test(
    "A long line that ends in CRLF holds its line ending in its last row", arguments: [true, false])
  func crlfAfterALongLine(wrap: Bool) throws {
    let long = Self.line(100_000)
    let harness = EngineHarness(text: long + "\r\nnext\r\n", wrap: wrap)
    let lines = harness.layoutManager.lineStorage
    let first = try #require(lines.getLine(atIndex: 0))
    #expect(first.range.length == 100_002)
    let rows = try #require(rows(harness))
    #expect(rows.rows.length == 100_002)
    #expect(lines.getLine(atIndex: 1)?.range == NSRange(location: 100_002, length: 6))
    // The end of the long line, before its line ending, is in its last row; the next line starts
    // on a line of its own.
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 100_000, length: 0))
    harness.textView.scrollSelectionToVisible()
    harness.frame()
    let end = try #require(harness.layoutManager.rectForOffset(100_000))
    let next = try #require(harness.layoutManager.rectForOffset(100_002))
    #expect(next.minY >= end.maxY - 0.5)
    #expect(harness.textView.visibleRect.intersects(end))
    // Typing there keeps the line ending where it was.
    harness.textView.insertText("x", replacementRange: .notFound)
    harness.frame()
    #expect(lines.count == 3)
    #expect(lines.getLine(atIndex: 0)?.range.length == 100_003)
    #expect(rows.rows.length == 100_003)
    let text = harness.textView.textStorage.string as NSString
    #expect(text.substring(with: NSRange(location: 100_000, length: 3)) == "x\r\n")
  }

  @Test("Return inside a long line keeps the first part's rows")
  func returnKeepsTheFirstPartsRows() throws {
    let harness = EngineHarness(text: Self.line(200_000))
    let first = try #require(harness.layoutManager.lineStorage.getLine(atIndex: 0)?.data)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 150_000, length: 0))
    harness.textView.insertNewline(nil)
    harness.frame()
    let lines = harness.layoutManager.lineStorage
    #expect(lines.count == 2)
    #expect(lines.getLine(atIndex: 0)?.data === first)
    #expect(lines.getLine(atIndex: 0)?.range.length == 150_001)
    #expect(first.longRows?.rows.length == 150_001)
    #expect(lines.getLine(atIndex: 1)?.range.length == 50_000)
  }

  @Test(
    "Return inside a long line takes the rows after it to the new line, which shows them as they were until settled",
    arguments: [unit, "QUJDREVGR0hJSktMTU5PUFFSU1RVVldY"])
  func returnTakesTheRowsAfterIt(unit: String) throws {
    let text = String(String(repeating: unit, count: 200_000 / unit.count + 1).prefix(200_000))
    let delegate = CountingRenderDelegate()
    let harness = EngineHarness(text: text, renderDelegate: delegate)
    // Rows broken only as the test says: steps between frames are timed, so how far they get
    // depends on the machine.
    harness.layoutManager.worksBetweenFrames = false
    let rows = try #require(rows(harness))
    let lineText: Typesetter.LineText = {
      harness.textView.textStorage.attributedSubstring(from: $0)
    }
    rows.advanceFrontier(text: lineText) { rows.frontier > 160_000 }
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 150_000, length: 0))
    harness.scroll(to: NSPoint(x: 0, y: rows.y(ofOffset: 150_000) - 100))
    // The rows from a few after the caret, which the edit breaks again, to the view's bottom.
    let below = Array(
      rows.rows.linesStartingAt(
        rows.y(ofOffset: 150_000) + rows.rowHeight * CGFloat(LongLineRows.rowsAfterEdit + 3),
        until: harness.textView.visibleRect.maxY - 20))
    #expect(below.count > 10)

    harness.textView.insertNewline(nil)
    harness.frame()

    let tail = try #require(self.rows(harness, line: 1))
    for row in below {
      let moved = tail.rows.getLine(atOffset: row.range.location - 150_000)
      #expect(moved?.data === row.data)
      #expect(moved?.range.length == row.range.length)
    }
    let caret = try #require(harness.layoutManager.rectForOffset(150_001))
    #expect(harness.textView.visibleRect.intersects(caret))

    // Settled, the new line's rows are its own.
    let storage = harness.textView.textStorage!
    tail.advanceFrontier(
      text: { storage.attributedSubstring(from: $0.translate(location: 150_001)) },
      until: { false })
    let tailText = storage.attributedSubstring(from: NSRange(location: 150_001, length: 50_000))
    let whole = RowBreaker(width: tail.breakWidth, strategy: tail.displayData.breakStrategy).rows(
      in: tailText, from: 0, chunkLength: tailText.length)
    #expect(Array(tail.rows).map(\.range.length) == whole)
  }

  @Test("Return before text that runs the other way doesn't take the rows after it as they were")
  func returnBeforeTheOtherDirection() throws {
    let hebrew = String(String(repeating: "שלום עולם ", count: 16_000).prefix(150_000))
    let harness = EngineHarness(text: hebrew + Self.line(50_000))
    let rows = try #require(rows(harness))
    let storage = harness.textView.textStorage!
    rows.advanceFrontier(
      text: { storage.attributedSubstring(from: $0) }, until: { rows.frontier > 160_000 })
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 150_000, length: 0))
    harness.scroll(to: NSPoint(x: 0, y: rows.y(ofOffset: 150_000) - 100))
    let below = try #require(rows.rows.getLine(atOffset: 152_000))

    harness.textView.insertNewline(nil)
    harness.frame()

    let tail = try #require(self.rows(harness, line: 1))
    // Its rows were typeset right to left, as the line was: the new line runs left to right.
    #expect(tail.rows.getLine(atOffset: below.range.location - 150_000)?.data !== below.data)
  }

  /// A scroll frame broke and typeset the rows it brought into the layout padding: with wrap off,
  /// twenty rows of 512 characters, 4 ms of a frame (#893).
  @Test(
    "Between frames, a long line's rows past the layout padding are laid out: a scroll finds them",
    arguments: [true, false])
  func rowsPastThePaddingAreLaidOutBetweenFrames(wrap: Bool) throws {
    let harness = EngineHarness(text: Self.line(1_000_000), wrap: wrap)
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    // Well inside the line, with wrap off as with it on.
    harness.scroll(to: NSPoint(x: 0, y: 10_000))
    var steps = 0
    while layout.hasWorkBetweenFrames, steps < 200 {
      layout.stepBetweenFrames { false }
      harness.frame()
      steps += 1
    }
    #expect(!layout.hasWorkBetweenFrames, "\(steps) steps")
    let rows = try #require(rows(harness))
    let visible = harness.textView.visibleRect
    for (from, to) in [
      (visible.maxY, visible.maxY + layout.verticalLayoutPadding + TextLayoutManager.aheadHeight),
      (visible.minY - layout.verticalLayoutPadding - TextLayoutManager.aheadHeight, visible.minY),
    ] {
      let ahead = Array(rows.rows.linesStartingAt(from, until: to))
      #expect(ahead.count > 20)
      #expect(ahead.allSatisfy { !$0.data.isEstimate && $0.data.isShaped })
    }
  }

  /// The rows above a jump's island lay in the estimate at the frontier: laying them out broke
  /// from the frontier to them in one go, 29,000 characters, 15 ms of a 4 ms step (#893).
  @Test("Laying out ahead from the frontier stops when the step's time is up")
  func layingOutAheadFromTheFrontierStopsOnTime() throws {
    let harness = EngineHarness(text: Self.line(1_000_000), wrap: false)
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    let rows = try #require(rows(harness))
    // The jump lands in an island; then rows up to it are broken from the frontier.
    rows.exactReach = 0
    harness.scroll(to: NSPoint(x: 0, y: 3_000))
    rows.exactReach = 1_000_000
    // The rows below the view first, then those above it, from the frontier.
    let start = rows.frontier
    var before = start
    for _ in 0..<50 where rows.frontier == start {
      before = rows.frontier
      var checks = 0
      layout.stepBetweenFrames {
        checks += 1
        return checks > 3
      }
      harness.frame()
    }
    #expect(rows.frontier > start)
    #expect(rows.frontier - before < 20_000, "broke \(rows.frontier - before) in one step")
  }

  /// Laying out ahead and settling keep the view on its text: they never scroll a file just opened.
  @Test(
    "A file opened with a long line below its first lines stays at its top as work between frames runs",
    arguments: [true, false])
  func openingStaysAtTheTop(wrap: Bool) throws {
    let unit = "call(a, \"日本語 🚀 émigré\", 42) + "
    let long = String(repeating: unit, count: 200_000 / unit.count)
    let text = "class User\n  # short\n  DATA = \"\(long)\"\n\n  def name\n  end\nend\n"
    let harness = EngineHarness(text: text, wrap: wrap)
    let layout = harness.layoutManager
    layout.worksBetweenFrames = false
    #expect(harness.textView.visibleRect.minY == 0)
    var steps = 0
    while layout.hasWorkBetweenFrames, steps < 200 {
      layout.stepBetweenFrames { false }
      harness.frame()
      steps += 1
      #expect(harness.textView.visibleRect.minY == 0, "after \(steps) steps")
      if harness.textView.visibleRect.minY != 0 { break }
    }
  }

  @Test("A line that typing takes past the threshold is laid out a row at a time")
  func growingPastTheThreshold() throws {
    let length = LongLineRows.threshold - 2
    let harness = EngineHarness(text: Self.line(length))
    #expect(rows(harness) == nil)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: length, length: 0))
    harness.textView.insertText("abcd", replacementRange: .notFound)
    harness.frame()
    #expect(rows(harness)?.rows.length == length + 4)
  }

  @Test(
    "With wrap on, Return that leaves a long line's halves under the threshold keeps their rows",
    arguments: [true, false])
  func returnUnderTheThresholdKeepsRows(wrap: Bool) throws {
    let length = LongLineRows.threshold * 2 - 400
    let harness = EngineHarness(text: Self.line(length), wrap: wrap)
    _ = try #require(rows(harness))
    harness.textView.selectionManager.setSelectedRange(NSRange(location: length / 2, length: 0))
    harness.frame()
    harness.display()
    let drawsBefore = harness.fragmentViews.map { ($0, $0.imageDraws) }
    harness.textView.insertNewline(nil)
    harness.frame()
    harness.display()
    if wrap {
      // Its rows break as the whole line's would: a row at a time or whole, they look the same.
      #expect(rows(harness, line: 0) != nil)
      #expect(rows(harness, line: 1) != nil)
      let redrawn = drawsBefore.filter { $0.0.imageDraws > $0.1 }
      #expect(redrawn.count <= 4, "\(redrawn.count) rows drawn again")
    } else {
      // With wrap off a line under the threshold is one row, however it came to be.
      #expect(rows(harness, line: 0) == nil)
      #expect(rows(harness, line: 1) == nil)
    }
  }

  @Test("With wrap off a long line wraps at a wide width, and the view is as wide as that")
  func wrapOffWrapsWide() throws {
    let harness = EngineHarness(text: "short\n" + Self.line(1_000_000), wrap: false)
    let rows = try #require(rows(harness, line: 1))
    let zero = NSAttributedString(
      string: "0", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])
    let advance = zero.size().width
    #expect(abs(rows.breakWidth - advance * CGFloat(TextLine.wideWrapColumns)) < 1)
    #expect(harness.textView.frame.width >= rows.breakWidth)
    #expect(harness.textView.frame.width < rows.breakWidth + 200)
    // Only the rows in view: a few hundred thousand characters of a million at most.
    #expect(rows.frontier < 300_000)
  }

  @Test("With wrap off a line under the threshold stays one row")
  func wrapOffShortLineIsWhole() {
    let harness = EngineHarness(text: Self.line(LongLineRows.threshold), wrap: false)
    #expect(rows(harness) == nil)
  }
}
