import AppKit
import Testing

@testable import TextEngine

/// A scroll view's top content inset is space the text scrolls through, as a file tab's is: what
/// is under it shows, so it is in view (#895). Counting it out left the row at the view's top
/// with no selection fill or current-line highlight once the text had scrolled.
@Suite("Visible rect under a content inset")
@MainActor
struct InsetVisibleRectTests {
  @Test("The row at the top of a scrolled view is in view, under the top inset")
  func topRowUnderTheInset() throws {
    let harness = EngineHarness(
      text: (1...200).map { "line \($0)" }.joined(separator: "\n") + "\n",
      size: NSSize(width: 600, height: 300))
    harness.scrollView.automaticallyAdjustsContentInsets = false
    harness.scrollView.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
    let textView = harness.textView
    harness.window.makeFirstResponder(textView)
    harness.frame()

    // Line 30 straddles the view's top: 3 points of it are scrolled out, the rest shows.
    let line30 = (0..<29).reduce(0) { offset, _ in
      offset
        + (textView.string as NSString).lineRange(for: NSRange(location: offset, length: 0))
        .length
    }
    let row = try #require(textView.layoutManager.rectForOffset(line30))
    harness.scroll(to: NSPoint(x: 0, y: row.minY + 3))
    let shown = harness.scrollView.documentVisibleRect

    #expect(abs(textView.visibleRect.minY - shown.minY) <= 0.5, "from the view's real top")
    let visible = try #require(textView.visibleTextRange)
    #expect(visible.contains(line30), "the top row is in view")

    // Lines 30 to 32 selected: line 30 is filled too.
    textView.selectionManager.setSelectedRange(NSRange(location: line30, length: 20))
    let selection = try #require(textView.selectionManager.textSelections.last)
    let fills = textView.selectionManager.getFillRects(in: textView.visibleRect, for: selection)
    #expect(fills.contains { abs($0.minY - row.minY) < 1 || $0.minY <= shown.minY })
  }
}
