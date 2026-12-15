import AppKit
import DesignSystem
import SyntaxHighlighting
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

@MainActor
final class FileEditorSyntaxBenchmarkTests: XCTestCase {
  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
  }

  /// Timestamp publication itself, so the polling interval of waitForParse isn't in the sample.
  @MainActor
  private final class Listener: FileDocumentView {
    var publications: [ContinuousClock.Instant] = []
    var highlighter: FileTabHighlighter?

    func documentDidReplaceText(_ document: FileDocument) {}

    func documentDidChangeSyntax(_ document: FileDocument) {
      if document.syntax != nil { publications.append(.now) }
      highlighter?.setParse(document.syntax)
    }
  }

  func testEditToSyntax() async throws {
    for lines in [262, 32_502, 65_002] {
      let source = BenchmarkFixtures.swiftSource(lines: lines)
      try await measure(source, typing: "6")
      try await measure(source, typing: "65536")
    }
  }

  private func measure(_ source: String, typing digits: String) async throws {
    let document = FileDocument(
      key: .init(directory: "/nowhere", path: "bench.swift", location: nil), owner: nil)
    defer { document.close() }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    let view = TextView(string: source)
    scroll.documentView = view
    view.updateFrameIfNeeded()
    view.layout()
    let tokens = ThemeTokens(preview: nil)
    let number = try XCTUnwrap(tokens.syntaxByCategory[.number])
    let listener = Listener()
    listener.highlighter = FileTabHighlighter(textView: view, tokens: tokens, parsed: nil)
    defer { listener.highlighter?.stop() }
    let initial = ContinuousClock.now
    document.apply(FileContents(data: Data(source.utf8), access: .writable))
    document.attach(view, listener: listener)
    defer { document.detach(view) }
    try await document.waitForParse("initial Swift parse")
    let first = try XCTUnwrap(listener.publications.first)
    let grammar = try XCTUnwrap(document.grammar)

    var cursor = document.length / 2
    var latency: [Double] = []
    var colourLatency: [Double] = []
    var incremental: [Double] = []
    var publications = 0
    for _ in 0..<7 {
      // Replace a different default argument each time. Both inputs change the token's length.
      let match = document.text.range(
        of: "width: Int = 80", options: [],
        range: NSRange(location: cursor, length: document.length - cursor))
      guard match.location != NSNotFound else { return XCTFail("Missing Swift argument") }
      let start = NSMaxRange(match) - 2
      view.scrollToRange(match)
      view.layout()
      let table = view.layoutManager.colourTable
      let previous = try XCTUnwrap(document.syntax)
      listener.publications.removeAll()
      var lastEdit = ContinuousClock.now
      for (index, digit) in digits.enumerated() {
        if index > 0 { try await Task.sleep(for: .milliseconds(60)) }
        let range = NSRange(location: start + index, length: index == 0 ? 2 : 0)
        lastEdit = .now
        document.edit(in: range, with: String(digit))
      }
      // Edited characters start plain. Time until the actual highlighter colours the last
      // typed digit, not a draw call or a capture from the preceding revision.
      let last = start + digits.utf16.count - 1
      XCTAssertNil(table.colour(at: last))
      try await Task.sleep(for: document.reparseDelay)
      let deadline = lastEdit + .seconds(5)
      while table.colour(at: last) != number, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
      }
      colourLatency.append((ContinuousClock.now - lastEdit) / .milliseconds(1))
      guard table.colour(at: last) == number else { return XCTFail("Digit never coloured") }
      let published = try XCTUnwrap(listener.publications.last)
      latency.append((published - lastEdit) / .milliseconds(1))
      publications += listener.publications.count

      let syntax = try XCTUnwrap(document.syntax)
      let token = NSRange(location: start, length: digits.utf16.count)
      let line = document.text.lineRange(for: token)
      let captures = syntax.captures(in: line)
      XCTAssertEqual(document.text.substring(with: token), digits)
      XCTAssertEqual(syntax.utf16Length, document.length)
      XCTAssertTrue(captures.contains { $0.range == token && $0.capture.hasPrefix("number") })
      cursor = NSMaxRange(line)

      // Replay the same change from the preceding tree without debounce, scheduling or snapshot
      // capture. Subtracting the configured pause alone would include timer and main-actor jitter.
      let text = document.snapshot
      let (parsed, elapsed) = await Task.detached(priority: .userInitiated) {
        let began = ContinuousClock.now
        let result = SyntaxDocument(content: text, grammar: grammar, previous: previous)
        return (result, ContinuousClock.now - began)
      }.value
      XCTAssertEqual(try XCTUnwrap(parsed).captures(in: line), captures)
      incremental.append(elapsed / .milliseconds(1))
    }

    let kind = digits.count == 1 ? "single edit" : "\(digits.count)-edit burst at 60 ms"
    let delay = document.reparseDelay / .milliseconds(1)
    let median = latency.sorted()[latency.count / 2]
    let colour = colourLatency.sorted()[colourLatency.count / 2]
    let parse = incremental.sorted()[incremental.count / 2]
    print(
      "editor syntax Swift \(source.utf8.count) bytes, \(kind): n=\(latency.count), "
        + "initial apply to syntax \((first - initial) / .milliseconds(1)) ms, "
        + "publications=\(publications), last edit to syntax median \(median) ms, "
        + "to colour median \(colour) ms, configured pause \(delay) ms, "
        + "incremental parse alone median \(parse) ms")
  }
}
