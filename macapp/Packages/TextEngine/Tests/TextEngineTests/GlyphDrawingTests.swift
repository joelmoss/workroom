import AppKit
import Testing

@testable import TextEngine

/// Drawing glyphs ourselves, colour from the table (ADR 0087, #892).
@Suite("Glyph drawing")
@MainActor
struct GlyphDrawingTests {
  static let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)

  /// A flipped bitmap context, as a line fragment view draws in, with the renderer's text matrix.
  func context(width: Int, height: Int) -> CGContext {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    return context
  }

  func line(_ text: String) -> CTLine {
    CTLineCreateWithAttributedString(
      NSAttributedString(
        string: text, attributes: [.font: Self.font, .foregroundColor: NSColor.black]))
  }

  /// Dark pixels between two x positions.
  func ink(_ context: CGContext, from minX: Int, to maxX: Int) -> Int {
    let image = context.makeImage()!
    let data = image.dataProvider!.data! as Data
    var count = 0
    for y in 0..<image.height {
      for x in max(0, minX)..<min(image.width, maxX) {
        let offset = y * image.bytesPerRow + x * 4
        if Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2]) < 600 { count += 1 }
      }
    }
    return count
  }

  /// The two contexts' ink, compared: pixels inked in one and blank in the other. A glyph drawn in
  /// the wrong place, in the wrong font or not at all shows up here.
  func differingPixels(_ lhs: CGContext, _ rhs: CGContext) -> (differing: Int, inked: Int) {
    let left = lhs.makeImage()!.dataProvider!.data! as Data
    let right = rhs.makeImage()!.dataProvider!.data! as Data
    func inked(_ data: Data, _ offset: Int) -> Bool {
      Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2]) < 600
    }
    var differing = 0
    var inkedCount = 0
    for offset in stride(from: 0, to: min(left.count, right.count), by: 4) {
      if inked(left, offset) != inked(right, offset) { differing += 1 }
      if inked(left, offset) { inkedCount += 1 }
    }
    return (differing, inkedCount)
  }

  @Test(
    "Non-ASCII text draws as Core Text draws it, fallback fonts and colour emoji included",
    arguments: [
      "let x = 42 // plain ASCII",
      "// 日本語のコメント 🚀 émigré Ελληνικά ✅",
      "e\u{301} n\u{303} 👩‍👩‍👧 ﷺ",
      "مرحبا بالعالم and back to LTR",
    ])
  func matchesCoreText(text: String) {
    let ctLine = line(text)
    let origin = CGPoint(x: 4, y: 24)
    let reference = context(width: 600, height: 40)
    reference.textPosition = origin
    CTLineDraw(ctLine, reference)

    let ours = context(width: 600, height: 40)
    GlyphDrawing(context: ours, origin: origin, clip: nil, spans: [], lineStart: 0).draw(ctLine)

    let (differing, inked) = differingPixels(reference, ours)
    #expect(inked > 50)
    #expect(differing <= inked / 200, "\(differing) of \(inked) inked pixels differ")
  }

  /// Core Text raises or lowers these marks off the baseline. The reference is `CTRunDraw`, Core
  /// Text drawing each run: `CTLineDraw` renders Arabic vowel marks a shade differently again, and
  /// its own `CTRunDraw` differs from it as much.
  @Test(
    "Marks Core Text moves off the baseline draw where it puts them",
    arguments: ["q\u{30C}\u{301}\u{327} e\u{323}\u{302}", "بِسْمِ ٱللَّٰهِ"])
  func marksKeepTheirOffsets(text: String) {
    let ctLine = line(text)
    let origin = CGPoint(x: 4, y: 24)
    let reference = context(width: 600, height: 40)
    reference.textPosition = origin
    for run in CTLineGetGlyphRuns(ctLine) as! [CTRun] { CTRunDraw(run, reference, CFRange()) }

    let ours = context(width: 600, height: 40)
    GlyphDrawing(context: ours, origin: origin, clip: nil, spans: [], lineStart: 0).draw(ctLine)

    let (differing, inked) = differingPixels(reference, ours)
    #expect(inked > 50)
    #expect(differing <= inked / 50, "\(differing) of \(inked) inked pixels differ")
  }

  @Test(
    "Glyphs outside the clip aren't drawn; those inside are",
    arguments: [
      "abcdefghij",
      // Right to left: Core Text lays the run's glyphs out leftwards from its end.
      "مرحبا بالع",
    ])
  func cullsToClip(unit: String) {
    let ctLine = line(String(repeating: unit, count: 30))  // over 2,000 points wide
    #expect(CTLineGetTypographicBounds(ctLine, nil, nil, nil) > 2000)
    let ours = context(width: 2600, height: 40)
    let clip = CGRect(x: 1000, y: 0, width: 300, height: 40)
    GlyphDrawing(context: ours, origin: CGPoint(x: 0, y: 24), clip: clip, spans: [], lineStart: 0)
      .draw(ctLine)

    #expect(ink(ours, from: 1000, to: 1300) > 200)
    let margin = Int(GlyphDrawing.overhang) + 20
    #expect(ink(ours, from: 0, to: 1000 - margin) == 0)
    #expect(ink(ours, from: 1300 + margin, to: 2600) == 0)
  }

  @Test(
    "A row's image on screen is what AppKit drawing the row into its layer gives",
    arguments: [(true, 1), (false, 1), (false, 12)])
  func imageMatchesDrawing(wrap: Bool, repeats: Int) {
    func screen(imageDrawn: Bool) -> Bitmap {
      LineFragmentView.drawsImages = imageDrawn
      defer { LineFragmentView.drawsImages = true }
      // Repeated, with wrap off the lines are drawn in tiles, and the view is scrolled to show
      // where they meet.
      let text = (0..<30).map {
        String(repeating: "line \($0) let value = \($0) // 日本語 🚀 émigré ", count: repeats)
      }.joined(separator: "\n")
      let harness = EngineHarness(text: text, wrap: wrap, size: NSSize(width: 400, height: 300))
      let line3 = harness.layoutManager.lineStorage.getLine(atIndex: 3)!.range
      harness.colourTable.setColours(
        [ColourSpan(range: NSRange(location: line3.location, length: 8), colour: .systemRed)],
        in: line3)
      // Rows a fraction of a pixel tall, moved by an edit above them.
      harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
      harness.textView.insertNewline(nil)
      if repeats > 1 {
        harness.scroll(to: NSPoint(x: LineFragmentView.tileWidth * 3 - 150, y: 0))
        let views = harness.fragmentViews.filter { $0.frame.width > 3 * 400 }
        #expect(views.count > 10, "the rows are drawn in tiles")
      }
      harness.frame()
      return harness.render()
    }
    let drawn = screen(imageDrawn: false)
    let screen = screen(imageDrawn: true)
    #expect(screen.rep.pixelsWide == drawn.rep.pixelsWide)
    #expect(screen.rep.pixelsHigh == drawn.rep.pixelsHigh)
    var differing = 0
    var inked = 0
    for y in 0..<min(screen.rep.pixelsHigh, drawn.rep.pixelsHigh) {
      for x in 0..<min(screen.rep.pixelsWide, drawn.rep.pixelsWide) {
        guard let a = screen.rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
          let b = drawn.rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
        else { continue }
        // Premultiplied, since the layers around the text are clear.
        let difference = max(
          abs(a.redComponent * a.alphaComponent - b.redComponent * b.alphaComponent),
          abs(a.greenComponent * a.alphaComponent - b.greenComponent * b.alphaComponent),
          abs(a.blueComponent * a.alphaComponent - b.blueComponent * b.alphaComponent),
          abs(a.alphaComponent - b.alphaComponent))
        if difference > 0.1 { differing += 1 }
        if b.alphaComponent > 0.1 { inked += 1 }
      }
    }
    #expect(inked > 1_000)
    #expect(differing < inked / 50, "\(differing) of \(inked) inked pixels differ")
  }

  @Test("Rows an edit only moves are not drawn again", arguments: [true, false])
  func movedRowsAreNotRedrawn(wrap: Bool) {
    let text = (0..<200).map { "line \($0) let value = \($0) // 日本語" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, wrap: wrap, size: NSSize(width: 400, height: 300))
    harness.display()
    let views = harness.fragmentViews
    #expect(views.count > 20)
    // Rows laid out out of view, ready for a scroll, are drawn once they come into view.
    let visible = harness.textView.visibleRect
    let outOfView = views.filter { !$0.frame.intersects(visible) }
    #expect(outOfView.count > 10)
    #expect(outOfView.allSatisfy { $0.imageDraws == 0 })
    let before = Dictionary(
      uniqueKeysWithValues: views.map { (ObjectIdentifier($0), $0.imageDraws) })
    let line5 = harness.layoutManager.lineStorage.getLine(atIndex: 5)!.range
    harness.textView.selectionManager.setSelectedRange(NSRange(location: line5.location, length: 0))
    harness.textView.insertNewline(nil)
    harness.display()
    let redrawn = harness.fragmentViews.filter {
      $0.imageDraws > (before[ObjectIdentifier($0)] ?? 0)
    }
    #expect(
      redrawn.count <= 4, "\(redrawn.count) of \(harness.fragmentViews.count) rows drawn again")
  }

  @Test(
    "Rows an edit above brings up into view, with no scroll, are drawn",
    arguments: [true, false])
  func rowsMovedUpIntoViewAreDrawn(wrap: Bool) {
    let text = (0..<200).map { "line \($0) let value = \($0) // 日本語" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, wrap: wrap, size: NSSize(width: 400, height: 300))
    harness.display()
    let line12 = harness.layoutManager.lineStorage.getLine(atIndex: 12)!.range
    harness.textView.selectionManager.setSelectedRange(
      NSRange(location: 0, length: line12.location))
    harness.textView.deleteBackward(nil)
    #expect(harness.textView.visibleRect.minY == 0)
    Self.expectInkInEveryRow(harness.render(), harness: harness)

    // And a short scroll, to rows laid out below the view and not yet drawn.
    harness.scroll(to: NSPoint(x: 0, y: 150))
    Self.expectInkInEveryRow(harness.render(), harness: harness)
  }

  @Test("With wrap off, a row drawn in tiles is drawn whole once the window is wide enough")
  func widerWindowDrawsTheWholeRow() {
    // Rows about 1,000 points wide: in tiles beside a 300-point view, whole beside 800 points.
    let text = (0..<30).map { _ in String(repeating: "word_", count: 28) }.joined(separator: "\n")
    let harness = EngineHarness(text: text, wrap: false, size: NSSize(width: 300, height: 300))
    harness.display()
    harness.window.setContentSize(NSSize(width: 800, height: 300))
    harness.scrollView.frame.size = NSSize(width: 800, height: 300)
    harness.frame()
    let bitmap = harness.render()
    let rowHeight = harness.layoutManager.estimateLineHeight()
    var y = rowHeight
    while y < 300 - rowHeight * 2 {
      #expect(
        bitmap.inkPixels(in: NSRect(x: 520, y: y, width: 260, height: rowHeight)) > 20,
        "no text at the right at y \(y)")
      y += rowHeight
    }
  }

  static func expectInkInEveryRow(_ bitmap: Bitmap, harness: EngineHarness) {
    let rowHeight = harness.layoutManager.estimateLineHeight()
    let visible = harness.textView.visibleRect
    var y = visible.minY + rowHeight
    while y < visible.maxY - rowHeight {
      let rect = NSRect(x: 0, y: y, width: 100, height: rowHeight)
      #expect(bitmap.inkPixels(in: rect) > 20, "no text at y \(y)")
      y += rowHeight
    }
  }

  @Test("With wrap off, text scrolled into view sideways is drawn, with no gaps")
  func scrolledInTextIsDrawn() {
    let long = (0..<40).map { "segment\($0)_" }.joined()
    let text = (0..<10).map { _ in long }.joined(separator: "\n")
    let harness = EngineHarness(text: text, wrap: false, size: NSSize(width: 400, height: 300))
    #expect(harness.textView.frame.width > 1200)

    harness.scroll(to: NSPoint(x: 600, y: 0))
    let bitmap = harness.render()
    // Every 40-point band of the visible part of the first lines has ink.
    let rows = NSRect(x: 600, y: 0, width: 400, height: 100)
    for band in stride(from: rows.minX, to: rows.maxX - 40, by: 40) {
      let ink = bitmap.inkPixels(in: NSRect(x: band, y: rows.minY, width: 40, height: rows.height))
      #expect(ink > 20, "no text drawn at x \(band)")
    }
  }

  /// A fragment view draws only `dirtyRect ∩ visibleRect` of its line, and its layer keeps what it
  /// drew. That relies on AppKit asking it to draw what a sideways scroll brings into view, which
  /// AppKit does (its layer contents track the part on screen): this holds the engine to it.
  @Test(
    "With wrap off, a sideways scroll draws the part of each long line that comes into view",
    arguments: [NSScroller.Style.overlay, .legacy])
  func sidewaysScrollDrawsWhatComesIntoView(scrollers: NSScroller.Style) {
    let long = (0..<40).map { "segment\($0)_" }.joined()
    let text = (0..<10).map { _ in long }.joined(separator: "\n")
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(
      text: text, wrap: false, size: NSSize(width: 400, height: 300), renderDelegate: counting)
    // What a frame draws, without what is drawn ahead between frames.
    harness.layoutManager.worksBetweenFrames = false
    harness.scrollView.scrollerStyle = scrollers
    harness.scrollView.tile()
    harness.display()
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    #expect(views.count >= 10)
    // Each long line's images hold the tiles in view, not the line.
    #expect(views.allSatisfy { !$0.drawn.isNull && $0.drawn.maxX <= 512 }, "drew past the view")
    #expect(views.allSatisfy { $0.frame.width > 2_000 })

    let drawsBefore = views.map(\.imageDraws)
    harness.scroll(to: NSPoint(x: 600, y: 0))
    harness.display()
    // Only the tiles that came into view are drawn: those 512 to 1,024 points in.
    let tileDraws = zip(views, drawsBefore).map { $0.imageDraws - $1 }
    #expect(tileDraws.allSatisfy { $0 <= 2 }, "tiles drawn per row: \(tileDraws)")
    // What is on screen now: narrower than the scroll view where classic scroll bars take room
    // from it (a Mac with no trackpad, as CI's).
    let visible = harness.textView.visibleRect
    #expect(visible.minX == 600 && visible.width > 300)
    for view in views {
      #expect(
        view.drawn.minX <= visible.minX && view.drawn.maxX >= visible.maxX,
        "line at y \(view.frame.minY) drew only x \(view.drawn.minX)–\(view.drawn.maxX)")
    }
  }

  /// Typing past the view's right edge scrolls it a little that way, and typing on into the next
  /// row scrolls it back to the row's start: with each row drawn only where it is in view, every
  /// row in view was drawn again on such a key (#893).
  @Test(
    "With wrap off, rows in view are drawn ahead between frames: a sideways scroll then draws none",
    arguments: [(9, true), (15, true), (40, false)])
  func rowsAreDrawnAheadBetweenFrames(segments: Int, whole: Bool) throws {
    let long = (0..<segments).map { "segment\($0)_" }.joined()
    // More lines than the view shows.
    let text = (0..<30).map { _ in long }.joined(separator: "\n")
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(
      text: text, wrap: false, size: NSSize(width: 300, height: 300), renderDelegate: counting)
    harness.layoutManager.worksBetweenFrames = false
    harness.display()
    let inView = harness.textView.visibleRect
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }.filter {
      $0.frame.minY < inView.maxY && $0.frame.maxY > inView.minY
    }
    let visible = harness.scrollView.documentVisibleRect.width
    let rowWidth = try #require(views.map(\.frame.width).max())
    // Drawn in tiles, from a little wider than the view; as wide as four screens at most, or wider.
    #expect(rowWidth > visible + LineFragmentView.tileWidth)
    #expect((rowWidth <= visible * 4) == whole)
    #expect(views.allSatisfy { $0.drawn.maxX <= visible + LineFragmentView.tileWidth })

    let layout = harness.layoutManager
    #expect(layout.hasWorkBetweenFrames)
    var steps = 0
    while layout.hasWorkBetweenFrames, steps < 100 {
      layout.stepBetweenFrames { false }
      steps += 1
    }
    #expect(!layout.hasWorkBetweenFrames)
    for view in views {
      // The row whole; or a screen either side of the part in view.
      let expected = whole ? view.bounds.width : min(view.bounds.width, visible * 2)
      #expect(view.drawn.minX == 0 && view.drawn.maxX >= expected, "drew \(view.drawn)")
      if !whole { #expect(view.drawn.maxX < visible * 3 + LineFragmentView.tileWidth) }
    }

    // A screen to the right, as typing past the edge scrolls.
    let draws = views.map(\.imageDraws)
    harness.scroll(to: NSPoint(x: visible, y: 0))
    harness.display()
    #expect(views.map(\.imageDraws) == draws, "rows drawn again a screen on")
    // To the row's end, which only a row drawn whole has, and back to its start, as Return goes.
    harness.scroll(to: NSPoint(x: rowWidth - visible, y: 0))
    harness.display()
    let atEnd = views.map(\.imageDraws)
    if whole { #expect(atEnd == draws, "rows drawn again at their end") }
    harness.scroll(to: NSPoint(x: 0, y: 0))
    harness.display()
    #expect(views.map(\.imageDraws) == atEnd, "rows drawn again at their start")
    Self.expectInkInEveryRow(harness.render(), harness: harness)
  }

  @Test("Text scrolled into view from below is drawn, with no gaps", arguments: [true, false])
  func scrolledInFromBelowIsDrawn(wrap: Bool) {
    let text = (0..<2_000).map { "line \($0) let value = \($0) // 日本語" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, wrap: wrap, size: NSSize(width: 400, height: 300))

    harness.scroll(to: NSPoint(x: 0, y: 15_000))
    let bitmap = harness.render()
    // Every line in view has ink.
    var checked = 0
    for line in harness.layoutManager.visibleLines() {
      let rect = NSRect(x: 0, y: line.yPos, width: 200, height: line.height)
      guard harness.textView.visibleRect.contains(rect) else { continue }
      #expect(bitmap.inkPixels(in: rect) > 20, "line at y \(line.yPos) is blank")
      checked += 1
    }
    #expect(checked > 10)
  }

  @Test("The text view's lines get Core Text's fallback fonts for scripts its font lacks")
  func fallbackFontsThroughTheView() {
    let harness = EngineHarness(text: "let a = 1 // 日本語 Ελληνικά 🚀\n")
    let fragment = harness.layoutManager.lineStorage.getLine(atIndex: 0)!.data.lineFragments
      .first!.data
    guard case .text(let ctLine) = fragment.contents.first!.data else {
      Issue.record("not a text fragment")
      return
    }
    let fonts = Set(
      (CTLineGetGlyphRuns(ctLine) as! [CTRun]).map { run -> String in
        let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
        return CTFontCopyPostScriptName(font) as String
      })
    // The code font, plus at least a Japanese and an emoji font.
    #expect(fonts.count >= 3, "\(fonts)")
  }

  @Test("Marked text draws its underline, as Core Text does")
  func underline() {
    let text = NSMutableAttributedString(
      string: "abc", attributes: [.font: Self.font, .foregroundColor: NSColor.black])
    text.addAttribute(
      .underlineStyle, value: NSUnderlineStyle.single.rawValue,
      range: NSRange(location: 0, length: 3)
    )
    let ctLine = CTLineCreateWithAttributedString(text)
    let ours = context(width: 100, height: 40)
    GlyphDrawing(context: ours, origin: CGPoint(x: 4, y: 24), clip: nil, spans: [], lineStart: 0)
      .draw(ctLine)
    let plain = context(width: 100, height: 40)
    GlyphDrawing(context: plain, origin: CGPoint(x: 4, y: 24), clip: nil, spans: [], lineStart: 0)
      .draw(line("abc"))
    #expect(ink(ours, from: 0, to: 100) > ink(plain, from: 0, to: 100) + 15)
  }
}
