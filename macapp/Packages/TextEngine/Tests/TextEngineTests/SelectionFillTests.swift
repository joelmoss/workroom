import AppKit
import Testing

@testable import TextEngine

/// What a selection fills, as NSTextView's does: a selected line break fills its line to the right
/// edge, the last line of a file included, and the empty line after a file's last line break is
/// never filled (#895: ⇧⌘↓ left a file's last line unselected).
@Suite("Selection fill")
@MainActor
struct SelectionFillTests {
  @Test("⇧⌘↓ and ⇧⌘↑ fill every selected line, the last one too")
  func documentSelectionsFillTheLastLine() throws {
    // Lines start at 0, 2 and 4; the file ends in a line break, after which is an empty line.
    let harness = EngineHarness(text: "a\nb\nend\n")
    let textView = harness.textView
    textView.isEditable = false
    harness.window.makeFirstResponder(textView)
    harness.frame()

    textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    textView.doCommand(by: #selector(NSResponder.moveToEndOfDocumentAndModifySelection(_:)))
    #expect(selected(textView) == NSRange(location: 0, length: 8))
    try expectFilled(textView, lines: [0, 2, 4])

    textView.selectionManager.setSelectedRange(NSRange(location: 8, length: 0))
    textView.doCommand(by: #selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:)))
    #expect(selected(textView) == NSRange(location: 0, length: 8))
    try expectFilled(textView, lines: [0, 2, 4])
  }

  @Test("A file with no last line break fills its last line only to the text's end")
  func lastLineWithNoLineBreak() throws {
    let harness = EngineHarness(text: "a\nend")
    let textView = harness.textView
    textView.isEditable = false
    harness.window.makeFirstResponder(textView)
    harness.frame()

    textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 5))
    let fills = fills(textView)
    let line = try #require(textView.layoutManager.rectForOffset(2))
    let last = try #require(fills.first { abs($0.minY - line.minY) < 1 })
    let end = try #require(textView.layoutManager.rectForOffset(5))
    #expect(abs(last.maxX - end.minX) < 1, "to the end of “end”, not the right edge")
  }

  // MARK: - Helpers

  /// The lines starting at `lines` are filled to the right edge, and nothing below them is.
  private func expectFilled(_ textView: TextView, lines: [Int]) throws {
    let fills = fills(textView)
    let right = fills.map(\.maxX).max() ?? 0
    for offset in lines {
      let line = try #require(textView.layoutManager.rectForOffset(offset))
      // Fills are pixel-aligned; the line's rect isn't.
      let fill = fills.first { abs($0.minY - line.minY) < 1 }
      #expect(fill != nil, "line at \(offset) is filled")
      #expect(
        fill.map { abs($0.maxX - right) < 0.5 } == true, "line at \(offset) to the right edge")
    }
    let lastLine = try #require(textView.layoutManager.rectForOffset(lines.last!))
    #expect(fills.allSatisfy { $0.minY < lastLine.minY + 1 }, "no fill below")
  }

  private func fills(_ textView: TextView) -> [CGRect] {
    guard let selection = textView.selectionManager.textSelections.last else { return [] }
    return textView.selectionManager.getFillRects(in: textView.bounds, for: selection)
      .filter { $0.width > 0 }
  }

  private func selected(_ textView: TextView) -> NSRange {
    textView.selectionManager.textSelections.last?.range ?? NSRange(location: NSNotFound, length: 0)
  }
}
