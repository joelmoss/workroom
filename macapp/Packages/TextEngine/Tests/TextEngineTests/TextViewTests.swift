import AppKit
import Testing

@testable import TextEngine

@Suite
@MainActor
struct TextViewTests {
  class MockDelegate: TextViewDelegate {
    var shouldReplaceContents: ((_ textView: TextView, _ range: NSRange, _ string: String) -> Bool)?
    var resignations = 0

    func textView(_ textView: TextView, shouldReplaceContentsIn range: NSRange, with string: String)
      -> Bool
    {
      shouldReplaceContents?(textView, range, string) ?? true
    }

    func textViewDidResignFirstResponder(_ textView: TextView) { resignations += 1 }
  }

  let textView: TextView
  let delegate: MockDelegate

  init() {
    textView = TextView(string: "Lorem Ipsum")
    delegate = MockDelegate()
    textView.delegate = delegate
  }

  @Test
  func resigningFirstResponderTellsTheDelegateOnce() {
    _ = textView.becomeFirstResponder()
    _ = textView.resignFirstResponder()
    #expect(delegate.resignations == 1)
    _ = textView.resignFirstResponder()
    #expect(delegate.resignations == 1, "already resigned")
  }

  @Test
  func delegateChangesText() {
    var hasReplaced = false
    delegate.shouldReplaceContents = { textView, _, _ -> Bool in
      if !hasReplaced {
        hasReplaced.toggle()
        textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: " World ")
      }

      return true
    }

    textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: "Hello")

    #expect(textView.string == "Hello World Lorem Ipsum")
    // available in test module
    textView.layoutManager.lineStorage.validateInternalState()
  }

  @Test
  func sharedTextStorage() {
    let storage = NSTextStorage(string: "Hello world")

    let textView1 = TextView(string: "")
    textView1.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
    textView1.layoutSubtreeIfNeeded()
    textView1.setTextStorage(storage)

    let textView2 = TextView(string: "")
    textView2.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
    textView2.layoutSubtreeIfNeeded()
    textView2.setTextStorage(storage)

    // Expect both text views to receive edited events from the storage
    #expect(textView1.layoutManager.lineCount == 1)
    #expect(textView2.layoutManager.lineCount == 1)

    storage.replaceCharacters(in: NSRange(location: 11, length: 0), with: "\nMore Lines\n")

    #expect(textView1.layoutManager.lineCount == 3)
    #expect(textView2.layoutManager.lineCount == 3)
  }

  @Test("Custom UndoManager class receives events")
  func customUndoManagerReceivesEvents() {
    let textView = TextView(string: "")

    textView.replaceCharacters(in: .zero, with: "Hello World")
    textView.undo(nil)

    #expect(textView.string == "")

    textView.redo(nil)

    #expect(textView.string == "Hello World")
  }

  @Test("A layout pass tells views drawn beside the lines, such as a gutter, to redraw")
  func layoutPostsLinesDidLayOut() {
    let harness = EngineHarness(text: (0..<50).map { "line \($0)" }.joined(separator: "\n"))
    var posts = 0
    let observer = NotificationCenter.default.addObserver(
      forName: TextView.linesDidLayOutNotification, object: harness.textView, queue: nil
    ) { _ in posts += 1 }
    defer { NotificationCenter.default.removeObserver(observer) }
    harness.scroll(to: NSPoint(x: 0, y: 200))
    #expect(posts > 0)
  }

  @Test("A new font for the whole text sizes every line, out of view too, and keeps the top line")
  func setFontRescalesEveryLine() {
    let text = (0..<3_000).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text)
    let textView = harness.textView
    let small = textView.layoutManager.estimatedHeight()
    let line1000 = (text as NSString).range(of: "line 1000").location
    harness.scroll(to: NSPoint(x: 0, y: textView.layoutManager.rectForOffset(line1000)!.minY))

    textView.setFont(.monospacedSystemFont(ofSize: 24, weight: .regular), textColor: .blue)
    harness.frame()
    #expect(textView.font.pointSize == 24)
    #expect(textView.layoutManager.estimatedHeight() > small * 1.8)
    #expect(
      textView.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        == textView.font)
    #expect(
      textView.textStorage.attribute(.foregroundColor, at: line1000, effectiveRange: nil)
        as? NSColor == .blue)
    // The text at the top of the view is still there.
    let top = textView.layoutManager.textOffsetAtPoint(textView.visibleRect.origin) ?? 0
    #expect(abs(top - line1000) < 12)
  }

  @Test(
    "A new font keeps the row at the top of the view there, partway through a wrapped line",
    arguments: [600, 4_000])  // a line typeset whole, and one laid out a row at a time
  func setFontKeepsTheTopRowOfAWrappedLine(wordCount: Int) {
    // A paragraph, then one wrapped line scrolled to a row well into it.
    let words = (0..<wordCount).map { "w\($0)" }
    let harness = EngineHarness(
      text: "intro\n" + words.joined(separator: " "), size: NSSize(width: 800, height: 120))
    let textView = harness.textView
    let anchor = (textView.string as NSString).range(of: "w\(wordCount / 2) ").location
    harness.scroll(to: NSPoint(x: 0, y: textView.layoutManager.rectForOffset(anchor)!.minY))
    let before = textView.layoutManager.textOffsetAtPoint(textView.visibleRect.origin) ?? 0
    #expect(before > 1_000, "scrolled into the line")

    textView.setFont(.monospacedSystemFont(ofSize: 16, weight: .regular), textColor: .black)
    harness.frame()
    let after = textView.layoutManager.textOffsetAtPoint(textView.visibleRect.origin) ?? 0
    // Within a row of it (a row here is about 100 characters), not back at the line's start.
    #expect(abs(after - before) < 150)
  }

  @Test("A range on a wrapped line's later row has a rect there, where its text is drawn")
  func rectsForARangeOnALaterRow() throws {
    let text = (0..<60).map { "word\($0)" }.joined(separator: " ") + " needle"
    let harness = EngineHarness(text: text, size: NSSize(width: 300, height: 400))
    let layout = harness.layoutManager
    let needle = (text as NSString).range(of: "needle")
    let caret = try #require(layout.rectForOffset(needle.location))
    #expect(caret.minY > 0, "not on the first row")
    let rects = layout.rectsFor(range: needle)
    #expect(rects.count == 1)
    #expect(abs((rects.first?.minY ?? -100) - caret.minY) < 1)
    #expect(abs((rects.first?.minX ?? -100) - caret.minX) < 1)
  }

  @Test("A new font or text takes the old rows off screen: only the rows laid out stay drawn")
  func resetRemovesTheOldRows() {
    let text = (0..<200).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text)
    let textView = harness.textView
    func rowsOnScreen() -> Int {
      textView.subviews.filter { $0 is LineFragmentView }.count
    }
    let before = rowsOnScreen()
    #expect(before > 0)

    textView.setFont(.monospacedSystemFont(ofSize: 24, weight: .regular), textColor: .white)
    harness.frame()
    #expect(rowsOnScreen() == textView.layoutManager.viewReuseQueue.usedViews.count)
    #expect(rowsOnScreen() < before, "fewer, larger rows fit")

    textView.setText(text)
    harness.frame()
    #expect(rowsOnScreen() == textView.layoutManager.viewReuseQueue.usedViews.count)
  }

  @Test("A text set after a new font is estimated at that font's line height, out of view too")
  func setTextAfterFontEstimatesAtTheNewFont() {
    let text = (0..<3_000).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: "x")
    let textView = harness.textView
    let small = textView.layoutManager.estimateLineHeight()

    textView.font = .monospacedSystemFont(ofSize: 24, weight: .regular)
    textView.setText(text)
    harness.frame()
    #expect(textView.layoutManager.estimateLineHeight() > small * 1.8)
  }
}
