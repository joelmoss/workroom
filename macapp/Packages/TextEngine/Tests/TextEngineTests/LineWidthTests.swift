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
}
