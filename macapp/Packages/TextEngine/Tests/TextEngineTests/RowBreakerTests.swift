import AppKit
import Testing

@testable import TextEngine

/// A long line's rows are broken a chunk at a time, from a row's start (#893). Every chunk must
/// break exactly where breaking the whole line does, and where the typesetter does.
@Suite("Row breaking in chunks")
struct RowBreakerTests {
  static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

  static let samples: [(String, String)] = [
    ("words", String(repeating: "var a = function(b) { return b + 1 }; ", count: 60)),
    ("no break opportunities", String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldY", count: 80)),
    ("mixed scripts", String(repeating: "日本語のテキスト Ελληνικά 🚀 émigré ✅ ", count: 60)),
    ("Japanese without spaces", String(repeating: "吾輩は猫である名前はまだ無いどこで生れたか", count: 80)),
    ("right to left", String(repeating: "مرحبا بالعالم שלום עולם hello ", count: 70)),
    ("emoji sequences", String(repeating: "👨‍👩‍👧‍👦 🏳️‍🌈 👍🏽 ", count: 120)),
    ("combining marks", String(repeating: "e\u{301}a\u{308}o\u{302} n\u{303}", count: 200)),
    ("ending in CRLF", String(repeating: "lorem ipsum dolor ", count: 90) + "\r\n"),
    ("ending in LF", String(repeating: "lorem ipsum dolor ", count: 90) + "\n"),
  ]

  static func text(_ string: String) -> NSAttributedString {
    NSAttributedString(string: string, attributes: [.font: font])
  }

  /// Breaks `text` a chunk of `chunk` UTF-16 units at a time, as a long line is.
  static func chunked(_ text: NSAttributedString, chunk: Int, breaker: RowBreaker) -> [Int] {
    var rows: [Int] = []
    var start = 0
    while start < text.length {
      let lengths = breaker.rows(in: text, from: start, chunkLength: chunk)
      rows += lengths
      start += lengths.reduce(0, +)
    }
    return rows
  }

  @Test(arguments: samples.indices, [LineBreakStrategy.word, .character])
  func chunksBreakAsTheWholeLineDoes(sample: Int, strategy: LineBreakStrategy) {
    let (name, string) = Self.samples[sample]
    let text = Self.text(string)
    for width in [97.0, 333.0] {
      let breaker = RowBreaker(width: width, strategy: strategy)
      let whole = breaker.rows(in: text, from: 0, chunkLength: text.length)
      #expect(whole.reduce(0, +) == text.length, "\(name)")
      for chunk in [64, 257, 4_096] {
        #expect(
          Self.chunked(text, chunk: chunk, breaker: breaker) == whole,
          "\(name), width \(width), chunks of \(chunk)")
      }
    }
  }

  @Test(arguments: samples.indices, [LineBreakStrategy.word, .character])
  func rowsMatchTheTypesetter(sample: Int, strategy: LineBreakStrategy) {
    let (name, string) = Self.samples[sample]
    let text = Self.text(string)
    let typesetter = Typesetter()
    typesetter.typeset(
      text, documentRange: NSRange(location: 0, length: text.length),
      displayData: TextLine.DisplayData(
        maxWidth: 333, lineHeightMultiplier: 1, estimatedLineHeight: 15, breakStrategy: strategy),
      markedRanges: nil)
    let typeset = Array(typesetter.lineFragments.map(\.range.length))
    let rows = RowBreaker(width: 333, strategy: strategy).rows(
      in: text, from: 0, chunkLength: text.length)
    #expect(rows == typeset, "\(name)")
  }

  @Test("A row longer than the chunk still comes back whole")
  func rowLongerThanTheChunk() {
    let text = Self.text(String(repeating: "x", count: 5_000))
    let rows = RowBreaker(width: 100_000, strategy: .word).rows(
      in: text, from: 0, chunkLength: 256)
    #expect(rows == [5_000])
  }
}
