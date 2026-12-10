import AppKit
import Testing

@testable import TextEngine

@Suite()
struct EmphasisManagerTests {
  @Test()
  @MainActor
  func testFlashEmphasisLayersNotLeaked() {
    // Ensure layers are not leaked when switching from flash emphasis to any other emphasis type.
    let textView = TextView(string: "Lorem Ipsum")
    textView.frame = NSRect(x: 0, y: 0, width: 1000, height: 100)
    textView.layoutManager.layoutLines(
      in: CGRect(origin: .zero, size: CGSize(width: 1000, height: 100)))
    textView.emphasisManager?.addEmphasis(
      Emphasis(range: NSRange(location: 0, length: 5), style: .standard, flash: true),
      for: "e"
    )

    // Text layer and emphasis layer
    #expect(textView.layer?.sublayers?.count == 2)
    #expect(textView.emphasisManager?.getEmphases(for: "e").count == 1)

    textView.emphasisManager?.addEmphases(
      [
        Emphasis(
          range: NSRange(location: 0, length: 5), style: .underline(color: .red), flash: true)
      ],
      for: "e"
    )

    #expect(textView.layer?.sublayers?.count == 4)
    #expect(textView.emphasisManager?.getEmphases(for: "e").count == 2)

    textView.emphasisManager?.removeAllEmphases()

    // No emphasis layers remain
    #expect(textView.layer?.sublayers?.count == nil)
    #expect(textView.emphasisManager?.getEmphases(for: "e").count == 0)
  }

  /// An inactive match (find's others) is a box under its text, which keeps its own colours: a
  /// copy of the text drawn over it in black or white doubled it, bold in a light theme and
  /// unreadable in a dark one the system appearance didn't know of (#895).
  @Test("An inactive emphasis draws under the text, with no copy of it")
  @MainActor
  func inactiveEmphasisIsUnderTheText() throws {
    let harness = EngineHarness(text: "let test = user_test\n")
    let textView = harness.textView
    harness.display()
    let manager = try #require(textView.emphasisManager)
    manager.addEmphasis(
      Emphasis(range: NSRange(location: 4, length: 4), inactive: true), for: "find")
    let layers = textView.layer?.sublayers ?? []
    #expect(!layers.contains { $0 is CATextLayer }, "no copy of the text")
    let box = try #require(layers.firstIndex { $0 is CAShapeLayer })
    // The layer that holds the rows: the text view's child the fragment views are in.
    let fragment = try #require(harness.fragmentViews.first)
    var holder: NSView = fragment
    while let parent = holder.superview, parent !== textView { holder = parent }
    let text = try #require(layers.firstIndex { $0 === holder.layer })
    #expect(box < text, "the box is under the text")
  }
}
