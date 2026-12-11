import AppKit
import Testing

@testable import TextEngine

/// The caret's shape and blinking, and the line height, as a file tab's settings set them (#895):
/// each takes effect at once, on a caret already shown and on every line, those out of view too.
@Suite("Caret appearance and line height")
@MainActor
struct CaretAppearanceTests {
  /// Line 1 is "abc", line 2 is empty, line 3 is "a\tb".
  private static let text = "abc\n\na\tb\n"

  @Test("A bar caret is a point wide and as tall as the text")
  func bar() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    let caret = try caretView(textView)
    #expect(caret.shape == .bar)
    #expect(caret.frame.width == 1)
    // On the screen's pixels: within one of the text's height.
    #expect(abs(caret.frame.height - rect(textView, 1).height) <= 1)
  }

  @Test("A block, underline or hollow block caret is as wide as the character it is on")
  func widths() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    let zero = NSAttributedString(string: "0", attributes: [.font: textView.font]).size().width
    for shape in [CaretShape.block, .underline, .hollowBlock] {
      textView.selectionManager.caretShape = shape
      for (offset, width) in [
        (1, rect(textView, 1).width),  // "b"
        (3, zero),  // the end of line 1: a character's width, though none is there
        (4, zero),  // the empty line
        (6, rect(textView, 6).width),  // a tab, as wide as it is drawn
      ] {
        textView.selectionManager.setSelectedRange(NSRange(location: offset, length: 0))
        let caret = try caretView(textView)
        #expect(caret.shape == shape)
        #expect(abs(caret.frame.width - width) <= 1, "\(shape) at \(offset)")
        #expect(abs(caret.frame.minX - rect(textView, offset).minX) <= 0.5, "\(shape) at \(offset)")
      }
    }
  }

  @Test("A block caret draws the character it covers, in the caret's text colour")
  func blockGlyph() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    textView.selectionManager.caretTextColor = .systemPink
    textView.selectionManager.caretShape = .block
    textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    let caret = try caretView(textView)
    #expect(caret.glyph?.string == "b")
    #expect(
      caret.glyph?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        == .systemPink)

    textView.selectionManager.caretTextColor = .systemTeal
    #expect(
      try caretView(textView).glyph?.attribute(.foregroundColor, at: 0, effectiveRange: nil)
        as? NSColor == .systemTeal, "a colour change reaches the caret shown")

    textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))
    #expect(try caretView(textView).glyph == nil, "none at a line's end")

    textView.selectionManager.caretShape = .bar
    textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    #expect(try caretView(textView).glyph == nil, "a bar covers no character")
  }

  @Test("A caret that doesn't blink stays shown")
  func steady() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    #expect(textView.selectionManager.cursorTimer.isBlinking)

    textView.selectionManager.caretBlinks = false
    #expect(!textView.selectionManager.cursorTimer.isBlinking)
    #expect(try !caretView(textView).isHidden)

    // A move, or the view taking focus again, resets the timer: it still doesn't blink.
    textView.selectionManager.setSelectedRange(NSRange(location: 2, length: 0))
    _ = textView.resignFirstResponder()
    _ = textView.becomeFirstResponder()
    textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    #expect(!textView.selectionManager.cursorTimer.isBlinking)
    #expect(try !caretView(textView).isHidden)

    textView.selectionManager.caretBlinks = true
    #expect(textView.selectionManager.cursorTimer.isBlinking)
  }

  @Test("A line height applies to every line at once, and the caret stays as tall as the text")
  func lineHeight() throws {
    let harness = EngineHarness(text: String(repeating: "abc\n", count: 200))
    let textView = harness.textView
    harness.window.makeFirstResponder(textView)
    harness.frame()
    textView.selectionManager.setSelectedRange(NSRange(location: 4, length: 0))
    let textHeight = rect(textView, 4).height

    textView.lineHeight = 2
    harness.frame()
    let row = rect(textView, 4)
    #expect(abs(row.height - textHeight * 2) < 0.01)
    // Line 200, never laid out, is where 199 lines of the new height put it.
    #expect(abs(rect(textView, 796).minY - 199 * row.height) < 0.5)
    #expect(textView.frame.height >= 200 * row.height)

    let caret = try caretView(textView)
    #expect(abs(caret.frame.height - textHeight) <= 1, "as tall as the text, not the row")
    #expect(abs(caret.frame.midY - row.midY) <= 1, "centred in its row, as the text is")
  }

  @Test("The caret is shown again when the view takes focus back, without a move")
  func focusReturns() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    _ = textView.resignFirstResponder()
    _ = textView.becomeFirstResponder()
    let caret = try caretView(textView)
    #expect(caret.superview === textView)
    #expect(!caret.isHidden)
  }

  @Test("A line height under 1 keeps the caret in its row")
  func shortRows() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    textView.selectionManager.caretShape = .block
    textView.lineHeight = 0.8
    harness.frame()
    let row = rect(textView, 1)
    let caret = try caretView(textView)
    #expect(caret.frame.minY >= row.minY - 0.5)
    #expect(caret.frame.maxY <= row.maxY + 0.5)
    // What a view that draws the caret alone (Settings ▸ Editor's preview) clips it to.
    let metrics = CaretMetrics(font: textView.font, lineHeight: 0.8)
    #expect(metrics.caretHeight < metrics.textHeight)
    #expect(abs(caret.frame.height - metrics.caretHeight) <= 0.5)
  }

  @Test("Scrolling to the caret brings its whole row into view, not only the text")
  func scrollsToTheRow() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    textView.lineHeight = 2
    harness.frame()
    textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    let row = rect(textView, 1)
    let bounds = try #require(textView.selectionManager.textSelections.first?.boundingRect)
    #expect(abs(bounds.minY - row.minY) <= 0.5)
    #expect(abs(bounds.height - row.height) <= 0.5)
  }

  @Test(
    "CaretMetrics measure the caret and rows the engine draws, for a view that draws them alone")
  func metrics() throws {
    let (textView, harness) = view()
    defer { _ = harness }
    let metrics = CaretMetrics(font: textView.font)
    #expect(abs(metrics.textHeight - rect(textView, 1).height) < 0.01, "a row at line height 1")

    textView.selectionManager.caretShape = .block
    textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))  // a line's end
    #expect(abs(try caretView(textView).frame.width - metrics.characterWidth) <= 1)

    textView.lineHeight = 2
    harness.frame()
    let tall = CaretMetrics(font: textView.font, lineHeight: 2)
    #expect(abs(tall.rowHeight - rect(textView, 1).height) < 0.01, "a row at line height 2")
    #expect(tall.textHeight == metrics.textHeight, "the caret keeps the text's height")
    #expect(tall.caretHeight == tall.textHeight)
  }

  // MARK: - Helpers

  private func view() -> (TextView, EngineHarness) {
    let harness = EngineHarness(text: Self.text)
    let textView = harness.textView
    textView.isEditable = false
    harness.window.makeFirstResponder(textView)
    harness.frame()
    textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    return (textView, harness)
  }

  private func rect(_ textView: TextView, _ offset: Int) -> CGRect {
    textView.layoutManager.rectForOffset(offset) ?? .zero
  }

  private func caretView(_ textView: TextView) throws -> CursorView {
    try #require(textView.selectionManager.textSelections.first?.view as? CursorView)
  }
}
