import Foundation
import XCTest

@testable import SyntaxHighlighting

/// Markdown's embedded languages (`SyntaxLayers`): its paragraphs and headings parsed with the
/// inline grammar, and its fenced code with the language each fence names, coloured over the
/// block grammar's own captures.
final class SyntaxLayersTests: XCTestCase {
  private let markdown = """
    # Release `v2` notes

    Run `make app-test` and read [the guide](https://example.com/guide).

    ```swift
    let answer = 42
    ```

    ```klingon
    let answer = 42
    ```

    > Quoted `code` here
    > and `more` here

    - a **bold** item
    - an _italic_ item

    """

  private func spans(_ text: String) -> [HighlightSpan] {
    SyntaxHighlighter.shared.computeSpans(for: text, grammar: .markdown)
  }

  /// The capture at the first byte of the `occurrence`th `needle` (from 0).
  private func capture(of needle: String, occurrence: Int = 0, in text: String) -> String? {
    var search = text.startIndex..<text.endIndex
    var found: Range<String.Index>?
    for _ in 0...occurrence {
      guard let range = text.range(of: needle, range: search) else { return nil }
      found = range
      search = range.upperBound..<text.endIndex
    }
    guard let found else { return nil }
    let byte = text.utf8.distance(from: text.startIndex, to: found.lowerBound)
    return spans(text).first { $0.byteRange.contains(byte) }?.capture
  }

  func testAHeadingIsATitleAndItsInlineCodeIsCode() {
    XCTAssertEqual(capture(of: "Release", in: markdown), "text.title")
    XCTAssertEqual(capture(of: "v2", in: markdown), "text.literal", "the inline grammar's span")
    XCTAssertEqual(capture(of: "#", in: markdown), "punctuation.special")
  }

  func testAParagraphsCodeSpansAndLinksAreColoured() {
    XCTAssertEqual(capture(of: "make app-test", in: markdown), "text.literal")
    XCTAssertEqual(capture(of: "the guide", in: markdown), "text.reference")
    XCTAssertEqual(capture(of: "https://example.com", in: markdown), "text.uri")
    XCTAssertNil(capture(of: "Run", in: markdown), "plain prose stays plain")
  }

  /// A fence naming a bundled language is coloured as that language; one naming no bundled
  /// language stays plain inside, as Markdown's own query leaves it.
  func testAFencedBlockIsColouredInTheLanguageItNames() throws {
    let swiftLet = try XCTUnwrap(capture(of: "let", occurrence: 0, in: markdown))
    XCTAssertTrue(swiftLet.hasPrefix("keyword"), swiftLet)
    XCTAssertEqual(capture(of: "42", occurrence: 0, in: markdown), "number")
    let unknownLet = capture(of: "let", occurrence: 1, in: markdown)
    XCTAssertFalse(unknownLet?.hasPrefix("keyword") ?? false, "klingon isn't bundled")
    XCTAssertEqual(capture(of: "```swift", in: markdown), "punctuation.delimiter")
  }

  /// A block quote's `>` markers are the paragraph's own children: they stay the block
  /// grammar's, and the inline grammar reads the text between them, so a code span on the
  /// quote's second line is still one.
  func testAQuotesMarkersStayOutOfItsInlineText() {
    XCTAssertEqual(capture(of: "code", in: markdown), "text.literal")
    XCTAssertEqual(capture(of: "more", in: markdown), "text.literal")
    XCTAssertEqual(capture(of: "> and", in: markdown), "punctuation.special")
  }

  /// The inline query lists `(strong_emphasis) @text.strong` and `(emphasis) @text.emphasis`
  /// after its delimiters' pattern, and the later pattern wins: the whole of `**bold**` is strong
  /// and `_italic_` emphasis, markers included, so each is coloured as one run.
  func testBoldAndItalicAreEachOneSpanMarkersIncluded() {
    XCTAssertEqual(capture(of: "**bold", in: markdown), "text.strong")
    XCTAssertEqual(capture(of: "bold**", in: markdown), "text.strong")
    XCTAssertEqual(capture(of: "_italic", in: markdown), "text.emphasis")
    XCTAssertEqual(capture(of: "italic_", in: markdown), "text.emphasis")
    XCTAssertNil(capture(of: "item", in: markdown))
  }

  func testSpansAreAscendingAndNonOverlapping() {
    let all = spans(markdown)
    XCTAssertFalse(all.isEmpty)
    for (previous, next) in zip(all, all.dropFirst()) {
      XCTAssertLessThanOrEqual(previous.byteRange.upperBound, next.byteRange.lowerBound)
    }
  }

  /// A file tab asks for a range at a time: a range's captures must be the whole file's there,
  /// with the embedded languages' layers as much as the host's.
  func testARangeHasTheWholeFilesSpansThere() throws {
    let bytes = Array(markdown.utf8)
    let layers = try XCTUnwrap(
      SyntaxLayers(bytes: bytes, grammar: .markdown, highlighter: .shared))
    let whole = layers.spans()
    for start in stride(from: 0, to: bytes.count, by: 7) {
      let range = start..<min(start + 23, bytes.count)
      let expected = whole.compactMap { span -> HighlightSpan? in
        let lo = max(span.byteRange.lowerBound, range.lowerBound)
        let hi = min(span.byteRange.upperBound, range.upperBound)
        return lo < hi ? HighlightSpan(byteRange: lo..<hi, capture: span.capture) : nil
      }
      XCTAssertEqual(layers.spans(in: range), expected, "range \(range)")
    }
  }

  /// A file tab asks for the part in view: a paragraph's inline text is parsed only when a range
  /// reaches it, so a large Markdown file's cost follows the range rather than its thousands of
  /// paragraphs. A code fence is parsed up front, with the file, off the main thread: a range on
  /// the main thread never waits for a fence of thousands of lines.
  func testFencesAreParsedUpFrontAndInlineTextWhenARangeReachesIt() throws {
    let bytes = Array(markdown.utf8)
    let layers = try XCTUnwrap(
      SyntaxLayers(bytes: bytes, grammar: .markdown, highlighter: .shared))
    XCTAssertEqual(
      layers.injected.map(\.loaded.grammar), [.swift], "the swift fence; klingon isn't bundled")
    let heading = markdown.utf8.distance(
      from: markdown.startIndex, to: try XCTUnwrap(markdown.firstIndex(of: "\n")))
    _ = layers.spans(in: 0..<heading)
    XCTAssertEqual(
      layers.injected.map(\.loaded.grammar), [.markdownInline, .swift], "and the heading's text")
    _ = layers.spans()
    XCTAssertGreaterThan(layers.injected.count, 4, "every region, once the whole file is asked")
  }

  /// A capture the inline grammar makes across a quote's line break spans the `>` it skipped:
  /// that marker keeps the block grammar's colour.
  func testAWrappedCaptureInAQuoteLeavesTheMarkerItSkipped() {
    let quote = "> **first\n> second**\n"
    XCTAssertEqual(capture(of: "first", in: quote), "text.strong")
    XCTAssertEqual(capture(of: "> second", in: quote), "punctuation.special")
    XCTAssertEqual(capture(of: "second", in: quote), "text.strong")
  }

  /// Italic inside bold keeps its own colour: the innermost capture paints last, and its `_`
  /// markers go with it.
  func testItalicInsideBoldIsItalic() {
    let text = "**a _b_ c**\n"
    XCTAssertEqual(capture(of: "**a", in: text), "text.strong")
    XCTAssertEqual(capture(of: "_b_", in: text), "text.emphasis", "its opening marker")
    XCTAssertEqual(capture(of: "b_", in: text), "text.emphasis")
    XCTAssertEqual(capture(of: " c", in: text), "text.strong")
    // Negative control: a code span's backticks inside bold are still punctuation.
    XCTAssertEqual(capture(of: "`x", in: "**a `x` c**\n"), "punctuation.delimiter")
  }

  func testCutKeepsOnlyTheIncludedParts() {
    let spans = [HighlightSpan(byteRange: 0..<20, capture: "text.strong")]
    XCTAssertEqual(
      SyntaxLayers.cut(spans, to: [0..<8, 12..<20]),
      [
        HighlightSpan(byteRange: 0..<8, capture: "text.strong"),
        HighlightSpan(byteRange: 12..<20, capture: "text.strong"),
      ])
  }

  /// Negative control: a grammar that runs no injections parses one layer, so its spans are
  /// exactly what its own query gives.
  func testAGrammarWithoutInjectionsHasOneLayer() throws {
    let source = "<script>let x = 1</script>\n"
    let layers = try XCTUnwrap(
      SyntaxLayers(bytes: Array(source.utf8), grammar: .html, highlighter: .shared))
    XCTAssertTrue(layers.injected.isEmpty)
  }

  func testTheTopLayerWinsWhereItCapturesAndTheBaseShowsElsewhere() {
    let base = [HighlightSpan(byteRange: 0..<10, capture: "text.title")]
    let top = [HighlightSpan(byteRange: 3..<5, capture: "text.literal")]
    XCTAssertEqual(
      SyntaxLayers.overlay(top, on: base, in: 0..<10),
      [
        HighlightSpan(byteRange: 0..<3, capture: "text.title"),
        HighlightSpan(byteRange: 3..<5, capture: "text.literal"),
        HighlightSpan(byteRange: 5..<10, capture: "text.title"),
      ])
    XCTAssertEqual(SyntaxLayers.overlay([], on: base, in: 0..<10), base)
  }

  func testAFenceNamesItsGrammarByNameExtensionOrAlias() {
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "swift"), .swift)
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "JS"), .javascript)
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "py"), .python)
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "shell"), .bash)
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "ruby title=\"x\""), .ruby)
    XCTAssertEqual(SyntaxLanguage.grammar(forInjectionName: "markdown_inline"), .markdownInline)
    XCTAssertNil(SyntaxLanguage.grammar(forInjectionName: "klingon"))
    XCTAssertNil(SyntaxLanguage.grammar(forInjectionName: ""))
  }
}
