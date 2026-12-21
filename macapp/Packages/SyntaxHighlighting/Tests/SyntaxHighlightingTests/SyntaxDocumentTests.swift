import Foundation
import XCTest

@testable import SyntaxHighlighting

/// `SyntaxDocument`: a file parsed once, whose captures are asked for one UTF-16 range at a time
/// (the part of a file tab in view). A range's captures must be exactly what the whole file's
/// highlight has there, in the text view's UTF-16 offsets.
final class SyntaxDocumentTests: XCTestCase {
  /// Swift with multi-byte text: `é` is two UTF-8 bytes and one UTF-16 unit, `😀` four bytes and
  /// two units, so any byte offset taken for a UTF-16 one lands in the wrong place.
  private let source = """
    // café 😀 notes
    let greeting = "héllo 😀 world"
    func answer() -> Int { return 42 }
    struct Point { var x: Double }

    """

  /// The whole file's spans, from the diff path's highlighter, turned into UTF-16 ranges.
  private func wholeFileCaptures(_ text: String, grammar: GrammarID) -> [SyntaxCapture] {
    SyntaxHighlighter.shared.computeSpans(for: text, grammar: grammar).map { span in
      let utf8 = text.utf8
      let lower = utf8.index(utf8.startIndex, offsetBy: span.byteRange.lowerBound)
      let upper = utf8.index(utf8.startIndex, offsetBy: span.byteRange.upperBound)
      return SyntaxCapture(range: NSRange(lower..<upper, in: text), capture: span.capture)
    }
  }

  /// `captures` clipped to `range`, as a range query must return them.
  private func clipped(_ captures: [SyntaxCapture], to range: NSRange) -> [SyntaxCapture] {
    captures.compactMap { capture in
      let overlap = NSIntersectionRange(capture.range, range)
      guard overlap.length > 0 else { return nil }
      return SyntaxCapture(range: overlap, capture: capture.capture)
    }
  }

  func testTheWholeRangeHasTheWholeFilesCapturesInUTF16() throws {
    let document = try XCTUnwrap(SyntaxDocument(content: source, grammar: .swift))
    let whole = NSRange(location: 0, length: (source as NSString).length)
    let expected = wholeFileCaptures(source, grammar: .swift)
    XCTAssertFalse(expected.isEmpty)
    XCTAssertEqual(document.captures(in: whole), expected)
  }

  func testARangeHasTheWholeFilesCapturesThereClippedToIt() throws {
    let document = try XCTUnwrap(SyntaxDocument(content: source, grammar: .swift))
    let text = source as NSString
    let expected = wholeFileCaptures(source, grammar: .swift)
    // Every line, and ranges that start and end inside tokens and inside the surrogate pair.
    var ranges: [NSRange] = []
    text.enumerateSubstrings(
      in: NSRange(location: 0, length: text.length), options: .byLines
    ) { _, _, enclosing, _ in ranges.append(enclosing) }
    ranges += [NSRange(location: 3, length: 20), NSRange(location: 10, length: 1)]
    let emoji = text.range(of: "😀")
    ranges.append(NSRange(location: emoji.location + 1, length: 12))
    for range in ranges {
      XCTAssertEqual(
        document.captures(in: range), clipped(expected, to: range), "range \(range)")
    }
  }

  func testTheCapturesInARangeLandOnTheirText() throws {
    let document = try XCTUnwrap(SyntaxDocument(content: source, grammar: .swift))
    let text = source as NSString
    let line = text.lineRange(for: text.range(of: "let greeting"))
    let captures = document.captures(in: line)
    let keyword = try XCTUnwrap(captures.first { text.substring(with: $0.range) == "let" })
    XCTAssertTrue(keyword.capture.hasPrefix("keyword"), keyword.capture)
    let string = try XCTUnwrap(captures.first { $0.capture.hasPrefix("string") })
    XCTAssertTrue(text.substring(with: string.range).contains("héllo 😀 world"))
  }

  func testARangeOutsideTheTextHasNoCaptures() throws {
    let document = try XCTUnwrap(SyntaxDocument(content: source, grammar: .swift))
    let length = (source as NSString).length
    XCTAssertEqual(document.captures(in: NSRange(location: length, length: 10)), [])
    XCTAssertEqual(document.captures(in: NSRange(location: 2, length: 0)), [])
  }

  func testEmptyContentMakesNoDocument() {
    XCTAssertNil(SyntaxDocument(content: "", grammar: .swift))
  }

  func testEditBoundariesCountUTF8ColumnsAndLFRowsAcrossSharedScalarBytes() throws {
    // é and ê share their first byte, 😀 and 🌀 their last.
    let edit = try XCTUnwrap(
      SyntaxDocument.edit(
        from: Array("x\r\n😀é😀!".utf8), to: Array("x\r\n😀ê\r\n🌀!".utf8)))
    XCTAssertEqual(edit.start_byte, 7)
    XCTAssertEqual(edit.start_point.row, 1)
    XCTAssertEqual(edit.start_point.column, 4)
    XCTAssertEqual(edit.old_end_byte, 13)
    XCTAssertEqual(edit.old_end_point.row, 1)
    XCTAssertEqual(edit.old_end_point.column, 10)
    XCTAssertEqual(edit.new_end_byte, 15)
    XCTAssertEqual(edit.new_end_point.row, 2)
    XCTAssertEqual(edit.new_end_point.column, 4)
  }

  func testEditsMatchFreshParsesAndLeavePreviousSnapshotsQueryable() throws {
    var previous = try XCTUnwrap(SyntaxDocument(content: source, grammar: .swift))
    for text in [
      source, "/*" + source, "/*" + source + "*/", source + "let x = 1",
      source.replacingOccurrences(of: "é", with: "e\u{301}"),
      "let value = \"😀\"\r\n" + source + "/* unfinished", "let x = 2\n",
    ] {
      let whole = NSRange(location: 0, length: previous.utf16Length)
      let before = previous.captures(in: whole)
      let next = try XCTUnwrap(SyntaxDocument(content: text, grammar: .swift, previous: previous))
      XCTAssertEqual(previous.captures(in: whole), before)
      XCTAssertEqual(next.utf16Length, text.utf16.count)
      XCTAssertEqual(
        next.captures(in: NSRange(location: 0, length: text.utf16.count)),
        wholeFileCaptures(text, grammar: .swift))
      previous = next
    }
    XCTAssertNil(SyntaxDocument(content: "", grammar: .swift, previous: previous))
    let switched = try XCTUnwrap(
      SyntaxDocument(content: "let x = 2\n", grammar: .markdown, previous: previous))
    XCTAssertEqual(switched.captures(in: NSRange(location: 0, length: 10)), [])
  }

  /// #1011: an HTML file's embedded CSS and JavaScript follow each edit as a fresh parse would
  /// colour them: typing inside a style, moving it, retyping its tag or a script's `type`, and
  /// closing or unclosing the element.
  func testHTMLEmbeddedLanguagesFollowSuccessiveEdits() throws {
    let style = "<style>*, *::before { box-sizing: border-box; } html {font-size:16px;}</style>\n"
    let script = "<script>let x = 1</script>\n"
    var previous = try XCTUnwrap(SyntaxDocument(content: style + script, grammar: .html))
    for text in [
      style.replacingOccurrences(of: "16px", with: "18px") + script,
      style.replacingOccurrences(of: "box-sizing", with: "margin") + script,
      "<p>café 😀</p>\n" + style + script,
      "<p>café 😀</p>\n" + style.replacingOccurrences(of: "style>", with: "styles>") + script,
      "<p>café 😀</p>\n" + style + script,
      style + script.replacingOccurrences(of: "<script>", with: "<script type=\"text/x-tpl\">"),
      style + script.replacingOccurrences(of: "<script>", with: "<script type=\"importmap\">"),
      style.replacingOccurrences(of: "</style>", with: "") + script,
      style + style + script,
    ] {
      let next = try XCTUnwrap(SyntaxDocument(content: text, grammar: .html, previous: previous))
      let whole = NSRange(location: 0, length: text.utf16.count)
      XCTAssertEqual(next.captures(in: whole), wholeFileCaptures(text, grammar: .html), text)
      previous = next
    }
  }

  func testMarkdownUpdatesFenceLanguageBodyAndPositionsThroughSuccessiveEdits() throws {
    let first = "```swift\nlet value = 42\nprint(value)\n```\n\n"
    let second = "```swift\nlet other = true\n```\n"
    let inline = "> **one\n> two** and `three`\n\n"
    var previous = try XCTUnwrap(SyntaxDocument(content: first + second, grammar: .markdown))
    for text in [
      inline + first + second, inline + second,
      inline + first.replacingOccurrences(of: "swift", with: "python") + second,
      inline + first.replacingOccurrences(of: "42", with: "\"😀\"") + second,
      inline + first.replacingOccurrences(of: "```\n\n", with: "") + second,
      first + second, first + second.replacingOccurrences(of: "swift", with: "unknown"),
    ] {
      let next = try XCTUnwrap(
        SyntaxDocument(content: text, grammar: .markdown, previous: previous))
      let whole = NSRange(location: 0, length: text.utf16.count)
      XCTAssertEqual(next.captures(in: whole), wholeFileCaptures(text, grammar: .markdown), text)
      previous = next
    }
  }

  func testParallelEditsAndFirstInlineQueriesCanShareADisplayedDocument() throws {
    let text = String(repeating: "A **word**.\n\n```swift\nlet n = 42\nprint(n)\n```\n\n", count: 8)
    let previous = try XCTUnwrap(SyntaxDocument(content: text, grammar: .markdown))
    let inserted = "New paragraph.\n\n" + text
    let deleted = String(text.dropFirst("A **word**.\n\n".count))
    let variants = [
      text, inserted, deleted,
      text.replacingCharacters(in: try XCTUnwrap(text.range(of: "word")), with: "words"),
      text.replacingCharacters(in: try XCTUnwrap(text.range(of: "42")), with: "\"😀\""),
    ]
    let expected = variants.map { wholeFileCaptures($0, grammar: .markdown) }
    DispatchQueue.concurrentPerform(iterations: 24) { index in
      let i = index % variants.count
      let snapshot =
        i == 0
        ? previous
        : SyntaxDocument(content: variants[i], grammar: .markdown, previous: previous)
      let range = NSRange(location: 0, length: variants[i].utf16.count)
      XCTAssertEqual(snapshot?.captures(in: range), expected[i])
    }
  }

  func testMarkdownContentEditsAndStructuralChangesMatchFreshSnapshots() throws {
    let fence = "```swift\nlet value = 42\nprint(value)\n```\n"
    let quote = "> **first\n> second** with `code`\n"
    var text =
      "A **word** in a paragraph\nand another line.\n\n" + fence + "\n" + quote
      + "\n- a list\n- with `code`\n\n" + fence
    var previous = try XCTUnwrap(SyntaxDocument(content: text, grammar: .markdown))
    for (from, to) in [
      ("word", "wordy"), ("wordy", "café 🥐"), ("paragraph", "paragraph and *more*"),
      ("line.", "line. With a [link](url)"), ("another", "one"), ("and one", "> one"),
      ("42", "\"🐈\""), ("print(value)", "print(\"```\", value)"),
      ("swift", "python"), ("python", "unknown"), ("unknown", "js"), ("js", "swift"),
      ("swift", "swift extra"), ("extra", "`"), ("swift `\n", "swift\n"),
      ("- a list", "1. a list"), ("second", "last"), ("`code`", "~~code~~"),
      ("A **", "# **"), ("# **", "A **"), ("A **", "A | **"),
      ("paragraph", "paragraph\n---"), ("with `code`", "with **emphasis**"),
    ] {
      let range = try XCTUnwrap(text.range(of: from), from)
      text.replaceSubrange(range, with: to)
      let next = try XCTUnwrap(
        SyntaxDocument(content: text, grammar: .markdown, previous: previous))
      let whole = NSRange(location: 0, length: text.utf16.count)
      XCTAssertEqual(next.captures(in: whole), wholeFileCaptures(text, grammar: .markdown), text)
      previous = next
    }
  }

  /// Small edits near block boundaries can change a title's extent or reinterpret later lines.
  func testMarkdownBoundaryEditsMatchFreshParsesThroughTheFollowingFence() throws {
    let tail = "\n\n> **tail**\n\n```swift\nlet tail = 12\n```\n"
    for (before, after) in [
      ("# heading\nfoo", "# heading \nfoo"),
      ("hello\rworld", "hello\r# world"),
      ("```swift\nlet x = 1\rabc\n```", "```swift\nlet x = 1\r```\n```"),
      ("a|b\n---|---", "a b\n---|---"),
      ("[foo]:\nurl here", "[foo]:\nurl"),
      ("- one **word**", "- one **longer word**"),
      ("> a *quote*\r\n> over two lines", "> a `quote`\r\n> over two lines"),
      ("~~~swift\r\nlet x = 1\r\n~~~", "~~~swift\r\nlet x = \"é😀\"\r\n~~~"),
      ("> ```swift\n> let x = 1\n> ```", "> ```swift\n> let x = 1\n  ```"),
      ("```swift\nlet x = 1\n```", "```swift\nlet x = 1\n``"),
    ] {
      let previous = try XCTUnwrap(SyntaxDocument(content: before + tail, grammar: .markdown))
      let text = after + tail
      let next = try XCTUnwrap(
        SyntaxDocument(content: text, grammar: .markdown, previous: previous))
      let whole = NSRange(location: 0, length: text.utf16.count)
      XCTAssertEqual(next.captures(in: whole), wholeFileCaptures(text, grammar: .markdown), text)
    }
  }

  func testCancelledBuildDoesNotPoisonLazyInlineParsingOrDiffCache() async throws {
    let text = "Try `load()` here.\n\n```swift\nlet n = 12\n```\n"
    let previous = try XCTUnwrap(SyntaxDocument(content: text, grammar: .markdown))
    let range = NSRange(location: 0, length: text.utf16.count)
    let task = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      XCTAssertNil(SyntaxDocument(content: text + "x", grammar: .markdown, previous: previous))
      XCTAssertNil(SyntaxDocument(content: text, grammar: .markdown))
      _ = previous.captures(in: range)
      _ = SyntaxHighlighter.shared.spans(for: text, grammar: .markdown)
    }
    await task.value
    let expected = wholeFileCaptures(text, grammar: .markdown)
    XCTAssertEqual(previous.captures(in: range), expected)
    XCTAssertEqual(
      SyntaxHighlighter.shared.spans(for: text, grammar: .markdown),
      SyntaxHighlighter.shared.computeSpans(for: text, grammar: .markdown))
  }

  // Long, sparsely highlighted sections keep whole-file comparisons cheap. The oracle is
  // the diff highlighter, which always gives the block grammar the entire file at once.
  private func section(_ n: Int) -> String {
    "## Section \(n) `test`\r\n\r\n" + String(repeating: "Plain words in a paragraph. ", count: 680)
      + "\r\n\r\n> **hello**\r\n> world\r\n\r\n```swift\r\nlet n = \(n)\r\n```\r\n\r\n"
  }

  func testMarkdownStructuralEditsAcrossSectionsMatchWholeFileAndClippedRanges() throws {
    var text = (0..<6).map(section).joined()
    var previous: SyntaxDocument?
    for (from, to) in [
      ("Section 0", "Section 0"), ("Plain words", "### 新しい 😀\r\n\r\nPlain words"),
      ("## Section 2", "Paragraph 2"), ("## Section 3", "# Higher level"),
      ("## Section 4", "### Nested é"), ("## Section 1", "    ## Section 1"),
      ("Section 5", "*Last section*"), ("### 新しい 😀\r\n\r\n", ""),
    ] {
      text.replaceSubrange(try XCTUnwrap(text.range(of: from)), with: to)
      let next = try XCTUnwrap(
        SyntaxDocument(content: text, grammar: .markdown, previous: previous))
      let expected = wholeFileCaptures(text, grammar: .markdown)
      XCTAssertEqual(next.utf16Length, text.utf16.count)
      XCTAssertEqual(
        next.captures(in: NSRange(location: 0, length: text.utf16.count)), expected, to)
      let marker = (text as NSString).range(of: "Nested é").location
      if marker != NSNotFound {
        let screen = NSRange(location: marker - 55, length: 100)
        XCTAssertEqual(next.captures(in: screen), clipped(expected, to: screen))
      }
      previous = next
    }
  }

  func testApparentMarkdownHeadingsInsideOpenBlocksCannotRestartHighlighting() throws {
    let body = (0..<4).map(section).joined()
    let tail = section(4) + section(5)
    for (open, close) in [
      ("~~~text\n", "~~~\n\n"), ("<!--\n", "-->\n\n"), ("---\n", "---\n\n"),
      ("+++\n", "+++\n\n"), ("\u{FEFF}---\n", "---\n\n"), ("~~~text\n", ""),
    ] {
      let before = body + close + tail
      let previous = try XCTUnwrap(SyntaxDocument(content: before, grammar: .markdown))
      let text = open + before
      let changed = try XCTUnwrap(
        SyntaxDocument(content: text, grammar: .markdown, previous: previous))
      let whole = NSRange(location: 0, length: text.utf16.count)
      let expected = wholeFileCaptures(text, grammar: .markdown)
      XCTAssertEqual(changed.captures(in: whole), expected, open)
      let cold = try XCTUnwrap(SyntaxDocument(content: text, grammar: .markdown))
      XCTAssertEqual(cold.captures(in: whole), expected, open)
      let undo = try XCTUnwrap(
        SyntaxDocument(content: before, grammar: .markdown, previous: changed))
      XCTAssertEqual(undo.captures(in: whole), wholeFileCaptures(before, grammar: .markdown), open)
    }
  }

  /// A one-line file far longer than an offset checkpoint: an offset deep in it still converts
  /// exactly, with multi-byte text before it.
  func testOffsetsDeepInALongLineConvertExactly() throws {
    let unit = "let é = \"😀\"; "
    let line = String(repeating: unit, count: 2_000)
    let document = try XCTUnwrap(SyntaxDocument(content: line, grammar: .swift))
    let text = line as NSString
    let range = NSRange(location: text.length - 300, length: 200)
    XCTAssertEqual(
      document.captures(in: range), clipped(wholeFileCaptures(line, grammar: .swift), to: range))
  }
}

/// The UTF-16 ↔ UTF-8 offset index a document converts with.
final class TextOffsetIndexTests: XCTestCase {
  func testItConvertsBothWaysAcrossMultiByteText() {
    let text = String(repeating: "some ASCII before é😀\n", count: 1_000)
    let index = TextOffsetIndex(Array(text.utf8), checkpointEvery: 64)
    var utf8 = 0
    var utf16 = 0
    for scalar in text.unicodeScalars {
      XCTAssertEqual(index.utf8Offset(forUTF16: utf16), utf8)
      XCTAssertEqual(index.utf16Offset(forUTF8: utf8), utf16)
      utf8 += scalar.utf8.count
      utf16 += scalar.utf16.count
    }
    XCTAssertEqual(index.utf8Offset(forUTF16: utf16), utf8, "the end")
    XCTAssertEqual(index.utf16Offset(forUTF8: utf8), utf16, "the end")
  }

  /// The second half of a surrogate pair is no scalar's start: it maps to the scalar's start, so
  /// a range starting there still covers the character's bytes.
  func testInsideASurrogatePairMapsToTheScalarsStart() {
    let index = TextOffsetIndex(Array("a😀b".utf8))
    XCTAssertEqual(index.utf8Offset(forUTF16: 2), 1)
    XCTAssertEqual(index.utf8Offset(forUTF16: 3), 5)
  }

  func testOffsetsPastTheEndClampToIt() {
    let index = TextOffsetIndex(Array("abc".utf8))
    XCTAssertEqual(index.utf8Offset(forUTF16: 99), 3)
    XCTAssertEqual(index.utf16Offset(forUTF8: 99), 3)
  }
}
