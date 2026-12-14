import AppKit
import DesignSystem
import SyntaxHighlighting
import TextEngine
import XCTest

@testable import Workroom

/// A file tab's syntax colour (#895): parsed once off the main thread, then coloured into the text
/// engine's colour table for the lines near the view only, as the view scrolls. The highlighter's
/// own rules (what a range's captures are) are `SyntaxDocument`'s, tested in its package; this
/// tests the wiring to a real text view.
@MainActor
final class FileTabHighlighterTests: XCTestCase {
  /// 3,000 lines of Swift: far more than a 400-point view shows, or colours near it.
  private let source = (0..<3_000).map { "let value\($0) = \($0)" }.joined(separator: "\n")

  private var window: NSWindow!
  private var scrollView: NSScrollView!
  private var textView: TextView!

  override func setUp() {
    super.setUp()
    let size = NSSize(width: 600, height: 400)
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
    scrollView.hasVerticalScroller = true
    textView = TextView(string: source, wrapLines: true, isEditable: false)
    scrollView.documentView = textView
    window.contentView = scrollView
    textView.updateFrameIfNeeded()
    textView.layout()
  }

  override func tearDown() {
    window.close()
    super.tearDown()
  }

  private var table: ColourTable { textView.layoutManager.colourTable }

  private func keywordColour(_ tokens: ThemeTokens) throws -> NSColor {
    try XCTUnwrap(ThemeTokens.category(for: "keyword").flatMap { tokens.syntaxByCategory[$0] })
  }

  private func offset(of text: String) -> Int {
    (source as NSString).range(of: text).location
  }

  /// Waits, running the main run loop, until `condition` holds.
  private func waitUntil(
    _ message: String, timeout: TimeInterval = 5, _ condition: () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline { return XCTFail("timed out: \(message)") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testItColoursTheLinesNearTheViewAndNotTheRest() async throws {
    let tokens = ThemeService.shared.tokens
    let keyword = try keywordColour(tokens)
    let highlighter = FileTabHighlighter(
      textView: textView, tokens: tokens, parsed: try parse())
    defer { highlighter.stop() }

    try await waitUntil("the first line's `let` coloured") { table.colour(at: 0) == keyword }
    XCTAssertNil(table.colour(at: offset(of: "let value2900 ")), "a line far below isn't coloured")

    // Scrolled there, it is coloured as it comes into view.
    let far = try XCTUnwrap(textView.layoutManager.rectForOffset(offset(of: "let value2900 ")))
    scrollView.contentView.scroll(to: NSPoint(x: 0, y: far.minY))
    scrollView.reflectScrolledClipView(scrollView.contentView)
    textView.layout()
    try await waitUntil("line 2,900's `let` coloured") {
      table.colour(at: offset(of: "let value2900 ")) == keyword
    }

    // Waiting for the parse leaves both screens coloured. Its arrival keeps just this one.
    highlighter.setParse(nil)
    XCTAssertEqual(table.colour(at: 0), keyword)
    highlighter.setParse(try parse())
    XCTAssertNil(table.colour(at: 0))
    XCTAssertEqual(table.colour(at: offset(of: "let value2900 ")), keyword)
    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
    textView.layout()
    try await waitUntil("the first screen coloured again") { table.colour(at: 0) == keyword }
  }

  /// A file parsed before (a tab switched back to) is coloured before its first frame draws: the
  /// lines in view at once, and those laid out later as they are laid out.
  func testAFileParsedBeforeIsColouredInItsFirstFrame() throws {
    let tokens = ThemeService.shared.tokens
    let keyword = try keywordColour(tokens)
    let document = try parse()

    let highlighter = FileTabHighlighter(textView: textView, tokens: tokens, parsed: document)
    XCTAssertEqual(table.colour(at: 0), keyword, "in view already")
    highlighter.stop()

    // Its text set again, as a new view sets it, and laid out after.
    textView.setText(source)
    let next = FileTabHighlighter(textView: textView, tokens: tokens, parsed: document)
    defer { next.stop() }
    textView.layout()
    XCTAssertEqual(table.colour(at: 0), keyword, "laid out after")
    XCTAssertNil(table.colour(at: offset(of: "let value2900 ")), "only near the view")
  }

  /// The buffer's parse arrives after the view shows (a first read, or a reparse after an edit,
  /// #896): the lines near the view are coloured as it arrives.
  func testAParseHandedInLaterColoursTheView() async throws {
    let tokens = ThemeService.shared.tokens
    let keyword = try keywordColour(tokens)
    let highlighter = FileTabHighlighter(textView: textView, tokens: tokens, parsed: nil)
    defer { highlighter.stop() }
    XCTAssertNil(table.colour(at: 0), "nothing to colour from yet")
    highlighter.setParse(try parse())
    try await waitUntil("the first line's `let` coloured") { table.colour(at: 0) == keyword }
  }

  private func parse() throws -> SyntaxDocument {
    try XCTUnwrap(SyntaxDocument(content: source, grammar: .swift))
  }

  /// Tokens for a dark theme whose ANSI colours are all `colour`, so its syntax colours come from
  /// it.
  private func tokens(_ colour: NSColor) -> ThemeTokens {
    ThemeTokens(
      preview: ThemePreview(
        name: "fixture", background: NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1),
        foreground: NSColor(srgbRed: 0.9, green: 0.9, blue: 0.9, alpha: 1),
        palette: Array(repeating: colour, count: 16)))
  }

  func testAThemeChangeColoursAgainInTheNewTheme() async throws {
    let first = tokens(NSColor(srgbRed: 0.9, green: 0.3, blue: 0.3, alpha: 1))
    let second = tokens(NSColor(srgbRed: 0.3, green: 0.5, blue: 0.95, alpha: 1))
    let firstKeyword = try keywordColour(first)
    let secondKeyword = try keywordColour(second)
    XCTAssertNotEqual(firstKeyword, secondKeyword)

    let highlighter = FileTabHighlighter(textView: textView, tokens: first, parsed: try parse())
    defer { highlighter.stop() }
    try await waitUntil("coloured") { table.colour(at: 0) == firstKeyword }
    highlighter.setTokens(second)
    try await waitUntil("`let` in the new theme's colour") { table.colour(at: 0) == secondKeyword }

    highlighter.setParse(nil)
    highlighter.setTokens(first)
    XCTAssertNil(table.colour(at: 0), "no old palette while waiting for the parse")
    highlighter.setParse(try parse())
    try await waitUntil("`let` back in the first theme") { table.colour(at: 0) == firstKeyword }
  }

  func testWithNoGrammarTheTextStaysPlain() async throws {
    let highlighter = FileTabHighlighter(
      textView: textView, tokens: ThemeService.shared.tokens, parsed: nil)
    defer { highlighter.stop() }
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(table.uncolouredRanges(in: NSRange(location: 0, length: 10)).count, 1)
  }
}
