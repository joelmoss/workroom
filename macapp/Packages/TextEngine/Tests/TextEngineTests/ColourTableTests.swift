import AppKit
import Testing

@testable import TextEngine

/// Syntax colour kept beside the text (ADR 0087, #892).
@Suite("Colour table")
@MainActor
struct ColourTableTests {
  static let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
  static let blue = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)

  /// The spans the table holds for line `index`, in document offsets.
  func spans(_ harness: EngineHarness, line index: Int) -> [NSRange] {
    guard let position = harness.layoutManager.lineStorage.getLine(atIndex: index) else {
      return []
    }
    let lineRange = NSRange(location: 0, length: position.range.length)
    return harness.colourTable.spans(of: position.data, overlapping: lineRange).map {
      NSRange(location: position.range.location + $0.start, length: $0.end - $0.start)
    }
  }

  /// Every attribute run in the storage, as (range, attributes) pairs, to compare before and after.
  func attributeRuns(_ storage: NSTextStorage) -> [String] {
    var runs: [String] = []
    storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) {
      attrs, range, _ in
      runs.append("\(range) \(attrs.keys.map(\.rawValue).sorted())")
      if let colour = attrs[.foregroundColor] as? NSColor { runs.append("colour \(colour)") }
    }
    return runs
  }

  @Test("Colour never enters the text storage, through colouring, edits and undo")
  func colourStaysOutOfStorage() {
    let harness = EngineHarness(text: "let a = 1\nlet b = 2\nlet c = 3\n")
    let storage = harness.textView.textStorage!
    let before = attributeRuns(storage)

    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red)],
      in: NSRange(location: 0, length: storage.length))
    #expect(attributeRuns(storage) == before)

    harness.textView.replaceCharacters(in: NSRange(location: 4, length: 1), with: "alpha")
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 4, length: 5), colour: Self.blue)],
      in: NSRange(location: 0, length: 10))
    harness.textView.undo(nil)
    harness.colourTable.clearColours(in: NSRange(location: 0, length: storage.length))
    #expect(attributeRuns(storage) == before)
    #expect(storage.string == "let a = 1\nlet b = 2\nlet c = 3\n")
  }

  /// An edit leaves the colour either side of it where its text went, so a line doesn't flash
  /// plain while the text is parsed again: only what the edit put has none.
  @Test("An edit keeps the colour around it, moved with its text, and later lines keep theirs")
  func editKeepsTheColourAroundIt() {
    let harness = EngineHarness(text: "aaa\nbbb\nccc\n")
    harness.colourTable.setColours(
      [
        ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red),
        ColourSpan(range: NSRange(location: 4, length: 3), colour: Self.red),
        ColourSpan(range: NSRange(location: 8, length: 3), colour: Self.blue),
      ], in: NSRange(location: 0, length: 12))

    // Typing inside the first line: its span is cut around what was typed, which has none.
    harness.textView.replaceCharacters(in: NSRange(location: 1, length: 0), with: "XY")
    #expect(
      spans(harness, line: 0) == [NSRange(location: 0, length: 1), NSRange(location: 3, length: 2)])
    #expect(spans(harness, line: 1) == [NSRange(location: 6, length: 3)])
    #expect(spans(harness, line: 2) == [NSRange(location: 10, length: 3)])

    // A newline splits line 1 ("bbb" at 6): each half keeps its part, line 3 (was 2) its own.
    harness.textView.replaceCharacters(in: NSRange(location: 7, length: 0), with: "\n")
    #expect(spans(harness, line: 1) == [NSRange(location: 6, length: 1)])
    #expect(spans(harness, line: 2) == [NSRange(location: 8, length: 2)])
    #expect(spans(harness, line: 3) == [NSRange(location: 11, length: 3)])

    // Deleting that newline joins the halves again, colour and all.
    harness.textView.replaceCharacters(in: NSRange(location: 7, length: 1), with: "")
    #expect(
      spans(harness, line: 1) == [NSRange(location: 6, length: 1), NSRange(location: 7, length: 2)])
  }

  /// As a file tab was seen doing: Return at the end of a line, then Backspace, each took the
  /// line's colour off until the next parse.
  @Test("Return at the end of a line, and Backspace after it, keep the line's colour")
  func returnAndBackspaceAtALinesEndKeepItsColour() {
    let harness = EngineHarness(text: "let a = 1\nlet b = 2\n")
    let colour = [
      ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red),
      ColourSpan(range: NSRange(location: 8, length: 1), colour: Self.blue),
      ColourSpan(range: NSRange(location: 10, length: 3), colour: Self.red),
    ]
    harness.colourTable.setColours(colour, in: NSRange(location: 0, length: 20))

    harness.textView.replaceCharacters(in: NSRange(location: 9, length: 0), with: "\n")
    #expect(
      spans(harness, line: 0) == [NSRange(location: 0, length: 3), NSRange(location: 8, length: 1)])
    #expect(spans(harness, line: 1).isEmpty, "the new, empty line")
    #expect(spans(harness, line: 2) == [NSRange(location: 11, length: 3)])

    harness.textView.replaceCharacters(in: NSRange(location: 9, length: 1), with: "")
    #expect(
      spans(harness, line: 0) == [NSRange(location: 0, length: 3), NSRange(location: 8, length: 1)])
    #expect(spans(harness, line: 1) == [NSRange(location: 10, length: 3)])
  }

  /// The lines an edit leaves as they were keep their colour, so a highlighter that recolours only
  /// what changed leaves nothing uncoloured.
  @Test(
    "Lines an edit leaves as they were keep their colour",
    arguments: [
      // Deleting a whole line: the line after it moves up, unchanged.
      (NSRange(location: 4, length: 4), "", 1, NSRange(location: 4, length: 3)),
      // Pasting whole lines above a line: it moves down, unchanged.
      (NSRange(location: 4, length: 0), "xxx\nyyy\n", 3, NSRange(location: 12, length: 3)),
      // Return at the start of a line: the same.
      (NSRange(location: 4, length: 0), "\n", 2, NSRange(location: 5, length: 3)),
    ])
  func untouchedLinesKeepColour(edit: NSRange, with text: String, line: Int, span: NSRange) {
    let harness = EngineHarness(text: "aaa\nbbb\nccc\n")
    harness.colourTable.setColours(
      [
        ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red),
        ColourSpan(range: NSRange(location: 4, length: 3), colour: Self.blue),
        ColourSpan(range: NSRange(location: 8, length: 3), colour: Self.red),
      ], in: NSRange(location: 0, length: 12))

    harness.textView.replaceCharacters(in: edit, with: text)
    #expect(spans(harness, line: line) == [span])
    // The line above is untouched too.
    #expect(spans(harness, line: 0) == [NSRange(location: 0, length: 3)])
  }

  /// What is typed has no colour until it is parsed; the line keeps the rest, and its neighbour
  /// is untouched.
  @Test("Typing at the start or end of a line leaves what was typed plain, not its neighbour")
  func typingAtLineEdges() {
    let harness = EngineHarness(text: "aaa\nbbb\nccc")
    func colourAll() {
      harness.colourTable.setColours(
        [
          ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red),
          ColourSpan(range: NSRange(location: 4, length: 3), colour: Self.blue),
          ColourSpan(range: NSRange(location: 8, length: 3), colour: Self.red),
        ], in: NSRange(location: 0, length: 11))
    }
    colourAll()
    harness.textView.replaceCharacters(in: NSRange(location: 4, length: 0), with: "x")
    #expect(spans(harness, line: 0) == [NSRange(location: 0, length: 3)])
    #expect(spans(harness, line: 1) == [NSRange(location: 5, length: 3)], "after the x")
    harness.textView.replaceCharacters(in: NSRange(location: 4, length: 1), with: "")

    colourAll()
    harness.textView.replaceCharacters(in: NSRange(location: 3, length: 0), with: "x")
    #expect(spans(harness, line: 0) == [NSRange(location: 0, length: 3)], "before the x")
    #expect(spans(harness, line: 1) == [NSRange(location: 5, length: 3)])
    harness.textView.replaceCharacters(in: NSRange(location: 3, length: 1), with: "")

    // At the end of the text, with no newline after it.
    colourAll()
    harness.textView.replaceCharacters(in: NSRange(location: 11, length: 0), with: "x")
    #expect(spans(harness, line: 1) == [NSRange(location: 4, length: 3)])
    #expect(spans(harness, line: 2) == [NSRange(location: 8, length: 3)], "before the x")
  }

  @Test("Setting colour replaces whole lines and clips spans to them")
  func setColoursReplacesWholeLines() {
    let harness = EngineHarness(text: "one two\nthree four\n")
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red)],
      in: NSRange(location: 0, length: 19))
    // A span across the line break is split, and the old span on line 0 is gone.
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 4, length: 9), colour: Self.blue)],
      in: NSRange(location: 2, length: 1))
    #expect(spans(harness, line: 0) == [NSRange(location: 4, length: 4)])
    // Line 1 was outside the range, so it is untouched.
    #expect(spans(harness, line: 1).isEmpty)
  }

  @Test("A long line is coloured in 4 KB chunks, each replaced on its own")
  func longLinesAreChunked() {
    let chunk = ColourTable.chunkLength
    let line = String(repeating: "x", count: chunk * 3 + 100)
    let harness = EngineHarness(text: line + "\nshort\n", wrap: true)

    // Colour only the second chunk: the range grows to that chunk's bounds.
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: chunk + 10, length: 20), colour: Self.red)],
      in: NSRange(location: chunk + 10, length: 20))
    #expect(spans(harness, line: 0) == [NSRange(location: chunk + 10, length: 20)])

    // Colouring the first chunk leaves the second as it was.
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 5, length: 5), colour: Self.blue)],
      in: NSRange(location: 0, length: 1))
    #expect(
      spans(harness, line: 0) == [
        NSRange(location: 5, length: 5), NSRange(location: chunk + 10, length: 20),
      ])

    // A span over a chunk boundary is split between the chunks.
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: chunk * 2 - 5, length: 10), colour: Self.red)],
      in: NSRange(location: chunk * 2 - 5, length: 10))
    #expect(
      spans(harness, line: 0) == [
        NSRange(location: 5, length: 5),
        NSRange(location: chunk * 2 - 5, length: 5),
        NSRange(location: chunk * 2, length: 5),
      ])

    // Clearing a chunk drops only its colour.
    harness.colourTable.clearColours(in: NSRange(location: 0, length: 1))
    #expect(spans(harness, line: 0).count == 2)
  }

  @Test(
    "A highlighter is told which lines and chunks have no colour yet, joined, as setColours grows them"
  )
  func uncolouredRanges() {
    let chunk = ColourTable.chunkLength
    let long = String(repeating: "x", count: chunk * 2 + 10)
    // Lines: "aaa\n" 0..<4, "bbb\n" 4..<8, the long line 8..<8+len+1, "ccc" after it.
    let text = "aaa\nbbb\n" + long + "\nccc"
    let harness = EngineHarness(text: text, wrap: true)
    let table = harness.colourTable
    let longStart = 8
    let cccStart = longStart + long.count + 1

    // Nothing coloured: the range grows to whole lines, and lines next to each other are joined.
    #expect(table.uncolouredRanges(in: NSRange(location: 1, length: 4)) == [NSRange(0..<8)])

    // Coloured with no spans is coloured: plain text a highlighter has looked at.
    table.setColours([], in: NSRange(location: 4, length: 1))
    #expect(table.uncolouredRanges(in: NSRange(location: 1, length: 4)) == [NSRange(0..<4)])

    // In a long line, only the chunks the range touches, and only those without colour.
    table.setColours([], in: NSRange(location: longStart + chunk, length: 1))
    #expect(
      table.uncolouredRanges(in: NSRange(location: longStart + 10, length: chunk * 2))
        == [
          NSRange(location: longStart, length: chunk),
          NSRange(location: longStart + chunk * 2, length: 11),
        ])
    #expect(
      table.uncolouredRanges(in: NSRange(location: cccStart - 1, length: 2))
        == [NSRange(location: longStart + chunk * 2, length: 14)])

    // Clearing colour makes it uncoloured again.
    table.clearColours(in: NSRange(location: 4, length: 1))
    #expect(table.uncolouredRanges(in: NSRange(location: 4, length: 1)) == [NSRange(4..<8)])
  }

  @Test("A reparse keeps the near rows drawn and expires the others, including cached styles")
  func reparseKeepsOnlyNearColour() throws {
    let harness = EngineHarness(text: "aaa\nbbb\nccc", renderDelegate: CountingRenderDelegate())
    let table = harness.colourTable
    let all = harness.textView.documentRange
    let middle = NSRange(4..<8)
    let red = ColourSpan(range: all, colour: Self.red)
    table.setColours([red], in: all)
    #expect(table.run(at: 0)?.range == all)
    let before = try #require(harness.views(ofLine: 0).first as? CountingFragmentView)
    let kept = try #require(harness.views(ofLine: 1).first as? CountingFragmentView)
    before.redrawRequests = 0
    kept.redrawRequests = 0

    #expect(table.invalidateColours(keeping: NSRange(5..<6)) == middle)
    #expect(table.run(at: 0) == ColourTable.Run(range: NSRange(0..<4), colour: nil))
    #expect(table.run(at: 5) == ColourTable.Run(range: middle, colour: Self.red))
    let end = NSRange(8..<11)
    #expect(table.runs(in: end) == [ColourTable.Run(range: end, colour: nil)])
    #expect(table.uncolouredRanges(in: all) == [NSRange(0..<4), NSRange(8..<11)])
    table.setColours([red], in: middle)
    #expect(kept.redrawRequests == 0)
    #expect(before.redrawRequests > 0)

    // The first line shows plain now. Even identical spans must draw again on re-entry.
    before.redrawRequests = 0
    table.setColours([red], in: NSRange(0..<4))
    #expect(before.redrawRequests > 0)
    #expect(table.run(at: 5)?.range == NSRange(0..<8))
    table.invalidateColours()
    #expect(table.run(at: 5) == ColourTable.Run(range: all, colour: nil))
  }

  @Test("An edit joining a kept line to an expired one carries only the kept colour")
  func joiningDoesNotRestoreOldColour() {
    let harness = EngineHarness(text: "aaa\nbbb")
    let table = harness.colourTable
    let all = harness.textView.documentRange
    table.setColours([ColourSpan(range: all, colour: Self.red)], in: all)
    table.invalidateColours(keeping: NSRange(4..<7))
    harness.textView.replaceCharacters(in: NSRange(3..<4), with: "")
    #expect(spans(harness, line: 0) == [NSRange(3..<6)])
  }

  @Test("Keeping part of a long line cannot revive a stale chunk, even on the next reparse")
  func reparseKeepsOnlyCurrentChunks() {
    let size = ColourTable.chunkLength
    let harness = EngineHarness(text: String(repeating: "x", count: size * 3))
    let table = harness.colourTable
    let all = harness.textView.documentRange
    let first = NSRange(0..<size)
    let middle = NSRange(size..<(2 * size))
    let last = NSRange((2 * size)..<(3 * size))
    table.setColours([ColourSpan(range: all, colour: Self.blue)], in: all)
    table.setColours([], in: last)
    #expect(table.invalidateColours(keeping: NSRange(location: size, length: 1)) == middle)
    #expect(table.uncolouredRanges(in: all) == [first, last])
    table.invalidateColours(keeping: all)
    #expect(table.uncolouredRanges(in: all) == [first, last])
    #expect(spans(harness, line: 0) == [middle])

    // Move the kept span across a chunk boundary. Neither expired neighbour comes with it.
    harness.textView.replaceCharacters(in: NSRange(1..<1), with: "x")
    #expect(table.colour(at: 2) == nil)
    #expect(table.colour(at: size) == nil)
    #expect(table.colour(at: size + 1) == Self.blue)
    #expect(table.colour(at: 2 * size) == Self.blue)
    #expect(table.colour(at: 2 * size + 1) == nil)
  }

  @Test("A range's extent is what setColours grows it to: whole lines, or a long line's chunks")
  func extentOfARange() {
    let chunk = ColourTable.chunkLength
    let long = String(repeating: "x", count: chunk * 3)
    let harness = EngineHarness(text: "aaa\nbbb\n" + long + "\nccc", wrap: true)
    let table = harness.colourTable
    #expect(table.extent(of: NSRange(location: 1, length: 4)) == NSRange(0..<8))
    #expect(
      table.extent(of: NSRange(location: 8 + chunk + 5, length: 10))
        == NSRange(location: 8 + chunk, length: chunk))
    // From a short line into a long one: the short line whole, the long one to the chunk reached.
    #expect(
      table.extent(of: NSRange(location: 5, length: 10)) == NSRange(location: 4, length: 4 + chunk))
  }

  @Test("The colour at an offset is the span's there, or none")
  func colourAtOffset() {
    let harness = EngineHarness(text: "let a = 1\nlet b = 2\n")
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 14, length: 1), colour: Self.red)],
      in: NSRange(location: 10, length: 10))
    #expect(harness.colourTable.colour(at: 14) == Self.red)
    #expect(harness.colourTable.colour(at: 13) == nil)
    #expect(harness.colourTable.colour(at: 15) == nil)
    #expect(harness.colourTable.colour(at: 4) == nil)
    #expect(harness.colourTable.colour(at: 999) == nil)
  }

  @Test("Recolouring one line redraws only that line's fragments, and doesn't lay out")
  func recolourRedrawsOneLine() {
    let text = (0..<30).map { "line \($0) let value = \($0)" }.joined(separator: "\n")
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(text: text, renderDelegate: counting)
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    #expect(views.count >= 30)
    for view in views { view.redrawRequests = 0 }
    counting.layouts = 0

    let line5 = harness.layoutManager.lineStorage.getLine(atIndex: 5)!.range
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: line5.location, length: 4), colour: Self.red)],
      in: line5)
    harness.frame()

    let redrawn = views.filter { $0.redrawRequests > 0 }
    #expect(redrawn.count == 1)
    #expect(redrawn.first.map { harness.views(ofLine: 5).contains($0) } == true)
    #expect(counting.layouts == 0)
  }

  @Test("Colouring lines as they already are redraws nothing")
  func sameColourRedrawsNothing() {
    let text = (0..<30).map { "line \($0) let value = \($0)" }.joined(separator: "\n")
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(text: text, renderDelegate: counting)
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    let lines = (0..<13).map { harness.layoutManager.lineStorage.getLine(atIndex: $0)!.range }
    let range = NSRange(location: 0, length: lines[9].max)
    // A highlighter colours what is in view again as it scrolls: mostly as it already was.
    let spans = lines.prefix(10).map {
      ColourSpan(range: NSRange(location: $0.location, length: 4), colour: Self.red)
    }
    harness.colourTable.setColours(spans, in: range)
    harness.colourTable.clearColours(in: lines[12])
    harness.frame()
    for view in views { view.redrawRequests = 0 }

    harness.colourTable.setColours(spans, in: range)
    harness.colourTable.setColours([], in: lines[11])
    harness.colourTable.clearColours(in: lines[12])
    harness.frame()
    #expect(views.allSatisfy { $0.redrawRequests == 0 })

    // A change still redraws its line.
    for view in views { view.redrawRequests = 0 }
    harness.colourTable.setColours(Array(spans.dropFirst()), in: range)
    harness.frame()
    #expect(views.filter { $0.redrawRequests > 0 }.count == 1)
  }

  /// A chunk of a long line's colour holds a few thousand characters: dozens of its rows. A
  /// highlighter that colours what is in view again, as it scrolls, changes the colour of a word
  /// the coloured range cut before: only that word's row is drawn again (#893).
  @Test("Changing one word's colour in a long line redraws only the rows it is in")
  func changedWordRedrawsItsRows() throws {
    let text = String(repeating: "let value = compute(index) ", count: 400)
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(text: text, renderDelegate: counting)
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    #expect(views.count > 10)
    let range = NSRange(location: 0, length: ColourTable.chunkLength)
    func spans(colouring word: Int, with colour: NSColor) -> [ColourSpan] {
      (0..<150).map {
        ColourSpan(
          range: NSRange(location: $0 * 27, length: 3), colour: $0 == word ? colour : Self.red)
      }
    }
    harness.colourTable.setColours(spans(colouring: 0, with: Self.red), in: range)
    harness.frame()
    for view in views { view.redrawRequests = 0 }

    harness.colourTable.setColours(spans(colouring: 60, with: .blue), in: range)
    harness.frame()
    let redrawn = views.filter { $0.redrawRequests > 0 }
    #expect(redrawn.count == 1)
    let row = try #require(redrawn.first?.lineFragment?.lineRange)
    #expect(NSLocationInRange(60 * 27, row))
  }

  /// A long line's rows outside an edit keep their images (#893): typing draws none of them again,
  /// and a highlighter that colours them as they were, moved with their text, changes nothing.
  @Test("Typing in a coloured long line draws again only the row it types in")
  func typingRedrawsOnlyItsRow() throws {
    let text = String(repeating: "let value = compute(index) ", count: 400)
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(text: text, renderDelegate: counting)
    let length = (text as NSString).length
    func colours(movedAfter offset: Int, by delta: Int) -> [ColourSpan] {
      (0..<400).map {
        let start = $0 * 27
        return ColourSpan(
          range: NSRange(location: start >= offset ? start + delta : start, length: 3),
          colour: Self.red)
      }
    }
    harness.colourTable.setColours(
      colours(movedAfter: length, by: 0), in: NSRange(location: 0, length: length))
    harness.frame()
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    for view in views { view.redrawRequests = 0 }

    let offset = 27 * 20 + 5
    harness.textView.replaceCharacters(in: NSRange(location: offset, length: 0), with: "x")
    harness.colourTable.setColours(
      colours(movedAfter: offset, by: 1), in: NSRange(location: 0, length: length + 1))
    harness.frame()
    let kept = views.filter { ($0.lineFragment?.documentRange.location ?? 0) > offset + 1 }
    #expect(kept.count > 5)
    #expect(kept.allSatisfy { $0.redrawRequests == 0 })
    // Their colour moved with their text.
    #expect(spans(harness, line: 0).contains(NSRange(location: 27 * 21 + 1, length: 3)))
  }

  @Test("Return in a coloured long line sends the colour after it to the new line")
  func returnSendsColourToTheNewLine() {
    let text = String(repeating: "let value = compute(index) ", count: 400)
    let harness = EngineHarness(text: text)
    let length = (text as NSString).length
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 6_000, length: 3), colour: Self.red)],
      in: NSRange(location: 0, length: length))
    harness.textView.replaceCharacters(in: NSRange(location: 100, length: 0), with: "\n")
    #expect(spans(harness, line: 0).isEmpty)
    #expect(spans(harness, line: 1) == [NSRange(location: 6_001, length: 3)])
  }

  @Test("A table kept after its text view has gone takes colour without crashing")
  func outlivesItsView() {
    var table: ColourTable?
    autoreleasepool {
      var textView: TextView? = TextView(string: "let a = 1\n")
      table = textView?.layoutManager.colourTable
      textView = nil
    }
    // A highlighter's parse finishing after the tab closed.
    table?.setColours(
      [ColourSpan(range: NSRange(location: 0, length: 3), colour: Self.red)],
      in: NSRange(location: 0, length: 10))
    table?.clearColours(in: NSRange(location: 0, length: 10))
  }

  @Test("A span draws its glyphs in its colour, and the rest in the text's colour")
  func spanColoursGlyphs() {
    let harness = EngineHarness(text: "RRRR plain text\nnext line\n")
    harness.colourTable.setColours(
      [ColourSpan(range: NSRange(location: 0, length: 4), colour: Self.red)],
      in: NSRange(location: 0, length: 16))
    let bitmap = harness.render()
    let view = harness.views(ofLine: 0).first!
    let charWidth = view.frame.width / 15
    let row = view.frame
    let coloured = NSRect(x: row.minX, y: row.minY, width: charWidth * 4, height: row.height)
    let plain = NSRect(
      x: row.minX + charWidth * 5, y: row.minY, width: charWidth * 10, height: row.height)
    #expect(bitmap.pixels(in: coloured, like: Self.red) > 10)
    #expect(bitmap.pixels(in: plain, like: Self.red) == 0)
    #expect(bitmap.inkPixels(in: plain) > 10)
  }
}
