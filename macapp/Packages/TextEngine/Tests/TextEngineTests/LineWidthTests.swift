import AppKit
import Testing

@testable import TextEngine

/// With wrap off the view is as wide as the widest line laid out, so it can scroll to the end of it.
@Suite("Document width with wrap off")
@MainActor
struct LineWidthTests {
  let long = String(repeating: "x", count: 2_000)

  func harness() -> EngineHarness {
    EngineHarness(
      text: "short\n\(long)\nshort", wrap: false, size: NSSize(width: 400, height: 300))
  }

  @Test("Deleting the widest line narrows the view to the widest left")
  func deletingWidestLine() {
    let harness = harness()
    let wide = harness.textView.frame.width
    #expect(wide > 10_000)

    harness.textView.replaceCharacters(in: NSRange(location: 6, length: 2_001), with: "")
    harness.frame()
    #expect(harness.textView.frame.width < 1_000)
  }

  @Test("Shortening the widest line narrows the view with it")
  func shorteningWidestLine() {
    let harness = harness()
    let wide = harness.textView.frame.width

    harness.textView.replaceCharacters(in: NSRange(location: 1_006, length: 1_000), with: "")
    harness.frame()
    let narrower = harness.textView.frame.width
    #expect(narrower < wide * 0.6 && narrower > wide * 0.4)
  }

  @Test("Shortening the widest line out of view narrows the view too")
  func shorteningWidestLineOutOfView() {
    let text = "\(long)\n" + (0..<200).map { "short \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, wrap: false, size: NSSize(width: 400, height: 300))
    #expect(harness.textView.frame.width > 10_000)
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height))
    harness.frame()

    harness.textView.replaceCharacters(
      in: NSRange(location: 10, length: 1_990), with: "", skipUpdateSelection: true)
    harness.frame()
    #expect(harness.textView.frame.width < 1_000)
  }

  @Test("Deleting a shorter line leaves the width alone")
  func deletingShorterLine() {
    let harness = harness()
    let wide = harness.textView.frame.width

    harness.textView.replaceCharacters(in: NSRange(location: 0, length: 6), with: "")
    harness.frame()
    #expect(harness.textView.frame.width == wide)
  }

  @Test("Two lines as wide: deleting one keeps the width")
  func deletingOneOfTwoWidest() {
    let harness = EngineHarness(
      text: "\(long)\n\(long)\nshort", wrap: false, size: NSSize(width: 400, height: 300))
    let wide = harness.textView.frame.width

    harness.textView.replaceCharacters(in: NSRange(location: 0, length: 2_001), with: "")
    harness.frame()
    #expect(harness.textView.frame.width == wide)
  }

  @Test("A caret leaving the view sideways scrolls it a third of its width, either way")
  func sidewaysStep() throws {
    let harness = harness()
    harness.window.makeFirstResponder(harness.textView)
    let width = harness.textView.visibleRect.width
    // Typing at the right edge: one keystroke past it scrolls a large step, the next none.
    var offset = 6
    while try #require(harness.layoutManager.rectForOffset(offset)).minX
      < harness.textView.visibleRect.maxX
    {
      offset += 1
    }
    harness.textView.selectionManager.setSelectedRange(NSRange(location: offset - 1, length: 0))
    harness.textView.insertText("y", replacementRange: .notFound)
    let scrolled = harness.textView.visibleRect.minX
    #expect(scrolled >= width / 3 - 1)
    harness.textView.insertText("y", replacementRange: .notFound)
    #expect(harness.textView.visibleRect.minX == scrolled)

    // Back past the left edge: the same step back.
    harness.scroll(to: NSPoint(x: 5_000, y: 0))
    let left = harness.textView.visibleRect.minX
    let caret = try #require(harness.layoutManager.textOffsetAtPoint(NSPoint(x: left + 2, y: 20)))
    harness.textView.selectionManager.setSelectedRange(NSRange(location: caret, length: 0))
    harness.textView.moveLeft(nil)
    harness.textView.moveLeft(nil)
    #expect(abs(harness.textView.visibleRect.minX - (left - width / 3)) < 10)
  }

  @Test("With wrap on, the caret scrolls nothing sideways")
  func noSidewaysStepWrapped() {
    let harness = EngineHarness(text: "short\n\(long)", wrap: true)
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 1_000, length: 0))
    harness.textView.scrollSelectionToVisible()
    #expect(harness.textView.visibleRect.minX == 0)
  }
}
