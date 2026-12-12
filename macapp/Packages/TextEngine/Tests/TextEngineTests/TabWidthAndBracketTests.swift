import AppKit
import Testing

@testable import TextEngine

/// A tab is drawn `tabWidth` spaces wide, at any font size (#900).
@Suite("Tab width")
@MainActor
struct TabWidthTests {
  private func xOfCharacter(after tabs: String, tabWidth: Int, font: NSFont) -> CGFloat {
    let harness = EngineHarness(text: tabs + "x", font: font)
    harness.textView.indentation = TextIndentation(usesTabs: true, width: 4, tabWidth: tabWidth)
    harness.frame()
    let offset = (tabs as NSString).length
    let start = harness.layoutManager.rectForOffset(0)!.minX
    return harness.layoutManager.rectForOffset(offset)!.minX - start
  }

  @Test("A tab reaches the next stop of tab width spaces")
  func tabStops() {
    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    let space = (" " as NSString).size(withAttributes: [.font: font]).width
    #expect(abs(xOfCharacter(after: "\t", tabWidth: 2, font: font) - 2 * space) < 0.5)
    #expect(abs(xOfCharacter(after: "\t", tabWidth: 8, font: font) - 8 * space) < 0.5)
    #expect(abs(xOfCharacter(after: "\t\t", tabWidth: 3, font: font) - 6 * space) < 0.5)
  }

  @Test("The stops follow a new font")
  func followsFont() {
    let harness = EngineHarness(text: "\tx")
    harness.textView.indentation = .tabs(4)
    let big = NSFont.monospacedSystemFont(ofSize: 24, weight: .regular)
    harness.textView.setFont(big, textColor: .black)
    harness.frame()
    let space = (" " as NSString).size(withAttributes: [.font: big]).width
    let start = harness.layoutManager.rectForOffset(0)!.minX
    let x = harness.layoutManager.rectForOffset(1)!.minX - start
    #expect(abs(x - 4 * space) < 0.5)
  }
}

/// The bracket beside the caret and the one that matches it (#900).
@Suite("Bracket matching")
struct BracketMatchingTests {
  private func pair(
    _ text: String, _ caret: Int, skipping skipped: [NSRange] = [], limit: Int = 10_000
  )
    -> [Int]?
  {
    BracketMatching.pair(in: text as NSString, caret: caret, skipping: skipped, limit: limit)
      .map { [$0.0, $0.1] }
  }

  @Test("The bracket before the caret, else after it, and its partner")
  func beside() {
    #expect(pair("f(a[1])", 7) == [6, 1], "after a closer")
    #expect(pair("f(a[1])", 1) == [1, 6], "before an opener")
    #expect(pair("{x}", 1) == [0, 2], "after an opener")
    #expect(pair("ab", 1) == nil)
  }

  @Test("Nesting of the same kind counts; other kinds don't")
  func nesting() {
    #expect(pair("((a)(b))", 0) == [0, 7])
    #expect(pair("[(])", 0) == [0, 2])
  }

  @Test("A bracket in a string or comment is skipped, and gets no mark")
  func skipsStrings() {
    let text = "f(\")\")"
    #expect(pair(text, 2, skipping: [NSRange(location: 2, length: 3)]) == [1, 5])
    #expect(pair(text, 4, skipping: [NSRange(location: 2, length: 3)]) == nil)
  }

  @Test("No mark for an unmatched bracket, or past the search limit")
  func unmatched() {
    #expect(pair("(a", 1) == nil)
    #expect(pair("<a>", 1) == nil, "angle brackets are not matched")
    #expect(pair("(" + String(repeating: "x", count: 50) + ")", 1, limit: 20) == nil)
  }
}
