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
    harness.scrollView.scrollerStyle = scrollers
    harness.scrollView.tile()
    harness.display()
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    #expect(views.count >= 10)
    #expect(views.allSatisfy { $0.drawn.maxX <= 400 }, "drew more than was on screen")

    harness.scroll(to: NSPoint(x: 600, y: 0))
    harness.display()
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
