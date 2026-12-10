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

  /// The current match's text is drawn over its box row by row, each row's text where the engine
  /// laid it out: one layer of the whole match, at the box's bounds, put a wrapped match's text
  /// on one line across both rows, over the text it should have shown.
  @Test("An active emphasis draws its text row by row when it wraps")
  @MainActor
  func activeEmphasisFollowsItsRows() throws {
    let text = (0..<40).map { "word\($0)" }.joined(separator: " ") + "\n"
    let harness = EngineHarness(text: text, size: NSSize(width: 200, height: 400))
    let textView = harness.textView
    harness.display()
    let nsText = text as NSString
    let start = nsText.range(of: "word5").location
    let range = NSRange(location: start, length: nsText.range(of: "word9").upperBound - start)
    let rows = harness.layoutManager.rectsFor(range: range)
    try #require(rows.count >= 2, "the match wraps")
    let manager = try #require(textView.emphasisManager)
    manager.addEmphasis(Emphasis(range: range), for: "find")

    let root = try #require(textView.layer)
    func textLayers(_ layer: CALayer) -> [CATextLayer] {
      let own = (layer as? CATextLayer).flatMap { text in
        ((text.string as? NSAttributedString)?.length ?? 0) > 0 ? [text] : nil
      }
      return (own ?? []) + (layer.sublayers ?? []).flatMap(textLayers)
    }
    let drawn = textLayers(root)
    #expect(drawn.count == rows.count, "a layer per row")
    let strings = drawn.compactMap { ($0.string as? NSAttributedString)?.string }
    #expect(strings.joined() == nsText.substring(with: range), "the match's text, once")
    for (layer, row) in zip(drawn, rows) {
      let frame = layer.convert(layer.bounds, to: root)
      #expect(abs(frame.minX - row.minX) < 1, "on its row's start")
      #expect(abs(frame.midY - row.midY) < 2, "on its row")
    }
  }
}
