import AppKit
import Testing

@testable import TextEngine

/// Text an input method is composing is drawn as `NSTextView` draws it (#894): each clause with
/// the underline the input method gave it, the selection where it asks, and a single underline in
/// the text's colour when it gives none.
@Suite("Marked text clauses")
@MainActor
struct MarkedClauseTests {
  static let notFound = NSRange(location: NSNotFound, length: 0)

  /// Japanese conversion of "かなかん": the first clause converted, the second being converted.
  static func composition() -> NSAttributedString {
    let marked = NSMutableAttributedString(string: "かなかん")
    marked.addAttribute(
      .underlineStyle, value: NSUnderlineStyle.single.rawValue,
      range: NSRange(location: 0, length: 2))
    marked.addAttribute(
      .underlineStyle, value: NSUnderlineStyle.thick.rawValue,
      range: NSRange(location: 2, length: 2))
    marked.addAttribute(
      .underlineColor, value: NSColor.systemBlue, range: NSRange(location: 2, length: 2))
    // Attributes the engine doesn't draw marked text with are left out.
    marked.addAttribute(.markedClauseSegment, value: 1, range: NSRange(location: 2, length: 2))
    return marked
  }

  func runs(_ view: TextView, line: Int = 0) -> [MarkedRanges.Run] {
    let range = view.layoutManager.lineStorage.getLine(atIndex: line)!.range
    return view.layoutManager.markedTextManager.markedRanges(in: range)?.runs ?? []
  }

  func style(_ run: MarkedRanges.Run) -> Int? { run.attributes[.underlineStyle] as? Int }

  @Test("Each clause keeps its own underline, and nothing else of the input method's")
  func clauses() {
    let view = TextView(string: "ab")
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    view.setMarkedText(
      Self.composition(), selectedRange: NSRange(location: 2, length: 2),
      replacementRange: Self.notFound)
    #expect(view.string == "aかなかんb")
    let runs = runs(view)
    #expect(
      runs.map(\.range) == [NSRange(location: 1, length: 2), NSRange(location: 3, length: 2)])
    #expect(runs.map(style) == [NSUnderlineStyle.single.rawValue, NSUnderlineStyle.thick.rawValue])
    #expect(runs[1].attributes[.underlineColor] as? NSColor == .systemBlue)
    #expect(runs[1].attributes[.markedClauseSegment] == nil)
  }

  @Test("The selection is where the input method asks, in the marked text")
  func selection() {
    let view = TextView(string: "ab")
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    view.setMarkedText(
      Self.composition(), selectedRange: NSRange(location: 2, length: 2),
      replacementRange: Self.notFound)
    #expect(view.selectionManager.textSelections.map(\.range) == [NSRange(location: 3, length: 2)])
    // Composition goes on: the next marked text replaces this one, not the selection in it.
    view.setMarkedText(
      "かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: Self.notFound)
    #expect(view.string == "aかなb")
    #expect(view.selectionManager.textSelections.map(\.range) == [NSRange(location: 3, length: 0)])
  }

  @Test("A plain string, or one with no underline, is underlined once in the text's colour")
  func defaultUnderline() {
    for marked in [NSAttributedString(string: "´"), "´" as Any] {
      let view = TextView(string: "e")
      view.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
      view.setMarkedText(marked, selectedRange: Self.notFound, replacementRange: Self.notFound)
      let runs = runs(view)
      #expect(runs.map(\.range) == [NSRange(location: 0, length: 1)])
      #expect(runs.map(style) == [NSUnderlineStyle.single.rawValue])
      #expect(runs.first?.attributes[.underlineColor] == nil, "the text's own colour")
    }
  }

  @Test("Every caret composes the same clauses")
  func multipleCarets() {
    let view = TextView(string: "ab")
    view.selectionManager.setSelectedRanges([
      NSRange(location: 0, length: 0), NSRange(location: 2, length: 0),
    ])
    view.setMarkedText(
      Self.composition(), selectedRange: NSRange(location: 4, length: 0),
      replacementRange: Self.notFound)
    #expect(view.string == "かなかんabかなかん")
    #expect(
      runs(view).map(\.range) == [
        NSRange(location: 0, length: 2), NSRange(location: 2, length: 2),
        NSRange(location: 6, length: 2), NSRange(location: 8, length: 2),
      ])
    #expect(
      view.selectionManager.textSelections.map(\.range).sorted { $0.location < $1.location } == [
        NSRange(location: 4, length: 0), NSRange(location: 10, length: 0),
      ])
  }

  @Test("Deleting every composed character ends the composition")
  func emptyComposition() {
    let view = TextView(string: "ab")
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    view.setMarkedText(
      "か", selectedRange: NSRange(location: 1, length: 0), replacementRange: Self.notFound)
    #expect(view.hasMarkedText())
    view.setMarkedText(
      "", selectedRange: NSRange(location: 0, length: 0), replacementRange: Self.notFound)
    #expect(view.string == "ab")
    #expect(!view.hasMarkedText())
    #expect(view.markedRange().location == NSNotFound)
    #expect(view.selectionManager.textSelections.map(\.range) == [NSRange(location: 1, length: 0)])
  }

  @Test("The clause being converted is drawn with a thick underline, the others thin")
  func drawsClauses() {
    // Large enough that a thick underline is wider than a single one in whole pixels at 1x, as a
    // CI runner's screen draws: at 12 points both are one pixel there.
    let font = NSFont.monospacedSystemFont(ofSize: 40, weight: .regular)
    func underlineInk(_ marked: NSAttributedString) -> Int {
      let harness = EngineHarness(text: "x\n", wrap: false)
      harness.textView.setFont(font, textColor: harness.textView.textColor)
      harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
      harness.textView.setMarkedText(
        marked, selectedRange: Self.notFound, replacementRange: Self.notFound)
      harness.frame()
      let rect = harness.layoutManager.rectsFor(range: NSRange(location: 2, length: 2)).first!
      // The second clause's row: its glyphs are the same in each, its underline not.
      return harness.render().inkPixels(in: rect.insetBy(dx: 0, dy: -2))
    }
    let thin = NSMutableAttributedString(string: "かなかん")
    thin.addAttribute(
      .underlineStyle, value: NSUnderlineStyle.single.rawValue,
      range: NSRange(location: 0, length: 4))
    // The same text typed, not composed: no underline at all.
    let typed = EngineHarness(text: "x\nかなかん", wrap: false)
    typed.textView.setFont(font, textColor: typed.textView.textColor)
    typed.frame()
    let typedRect = typed.layoutManager.rectsFor(range: NSRange(location: 2, length: 2)).first!
    let plain = typed.render().inkPixels(in: typedRect.insetBy(dx: 0, dy: -2))
    let single = underlineInk(thin)
    let thick = underlineInk(Self.composition())
    #expect(single > plain)
    #expect(thick > single)
  }

  @Test("The clause being converted is selected but drawn without a selection fill")
  func noFillInComposition() {
    let fill = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    let harness = EngineHarness(text: "x\nyy", wrap: false)
    let view = harness.textView
    harness.window.makeFirstResponder(view)
    view.selectionManager.selectionBackgroundColor = fill
    view.selectionManager.setSelectedRange(NSRange(location: 2, length: 0))
    view.setMarkedText(
      Self.composition(), selectedRange: NSRange(location: 2, length: 2),
      replacementRange: Self.notFound)
    harness.frame()
    #expect(view.selectionManager.textSelections.map(\.range) == [NSRange(location: 4, length: 2)])
    let clause = harness.layoutManager.rectsFor(range: NSRange(location: 4, length: 2)).first!
    // AppKit draws the selection in the view's `draw(_:)`: a snapshot draws it.
    #expect(harness.snapshot().pixels(in: clause, like: fill) == 0)
    // The control: the same text typed, not composed, and the same characters selected.
    let typed = EngineHarness(text: view.string, wrap: false)
    typed.window.makeFirstResponder(typed.textView)
    typed.textView.selectionManager.selectionBackgroundColor = fill
    typed.textView.selectionManager.setSelectedRange(NSRange(location: 4, length: 2))
    typed.frame()
    #expect(typed.snapshot().pixels(in: clause, like: fill) > 0)
  }

  @Test("An accessibility client reads each clause's underline in the attributed string")
  func accessibilityClauses() throws {
    let harness = EngineHarness(text: "ab", wrap: false)
    let view = harness.textView
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    view.setMarkedText(
      Self.composition(), selectedRange: NSRange(location: 2, length: 2),
      replacementRange: Self.notFound)
    let string = try #require(
      view.accessibilityAttributedString(for: NSRange(location: 0, length: 6)))
    func underline(at index: Int) -> Int? {
      string.attribute(.accessibilityUnderline, at: index, effectiveRange: nil) as? Int
    }
    #expect(underline(at: 0) == nil)
    #expect(underline(at: 1) == NSUnderlineStyle.single.rawValue)
    #expect(underline(at: 3) == NSUnderlineStyle.thick.rawValue)
    let colour = string.attribute(.accessibilityUnderlineColor, at: 3, effectiveRange: nil)
    #expect(colour.map { $0 as! CGColor } == NSColor.systemBlue.cgColor)
  }
}
