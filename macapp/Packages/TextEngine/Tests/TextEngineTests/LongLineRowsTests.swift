import AppKit
import Testing

@testable import TextEngine

/// A long line's rows, broken only near where they are looked at (#893). Whatever order they are
/// broken in, the rows they settle into are the whole line's breaks.
@Suite("Long line rows")
struct LongLineRowsTests {
  static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
  static let width: CGFloat = 333

  static func text(_ string: String) -> NSAttributedString {
    NSAttributedString(string: string, attributes: [.font: font])
  }

  static let words = text(
    String(repeating: "var a = function(b) { return b + 1 }; 日本語 🚀 émigré ", count: 600))
  static let unbroken = text(String(repeating: "QUJDREVGR0hJSktMTU5PUFFSU1RVVldY", count: 900))

  /// The texts the tests run on, by name: test arguments must be `Sendable`.
  enum Sample: String, CaseIterable, Sendable {
    case words, unbroken
    var text: NSAttributedString {
      self == .words ? LongLineRowsTests.words : LongLineRowsTests.unbroken
    }
  }

  static func whole(_ text: NSAttributedString) -> [Int] {
    RowBreaker(width: width, strategy: .word).rows(in: text, from: 0, chunkLength: text.length)
  }

  static func make(_ text: NSAttributedString, reach: Int = 24_576) -> LongLineRows {
    let rows = LongLineRows(
      rows: TextLineStorage<LineFragment>(), length: text.length,
      displayData: TextLine.DisplayData(
        maxWidth: width, lineHeightMultiplier: 1, estimatedLineHeight: 15, breakStrategy: .word),
      breakWidth: width)
    rows.exactReach = reach
    return rows
  }

  static func lineText(_ text: NSAttributedString) -> Typesetter.LineText {
    { text.attributedSubstring(from: $0) }
  }

  /// The rows' lengths, and whether any is still an estimate.
  static func lengths(_ rows: LongLineRows) -> ([Int], Bool) {
    let positions = Array(rows.rows)
    return (positions.map(\.range.length), positions.contains { $0.data.isEstimate })
  }

  static func settle(_ rows: LongLineRows, _ text: NSAttributedString) {
    rows.advanceFrontier(text: lineText(text)) { false }
  }

  @Test(arguments: Sample.allCases)
  func rowsInViewAreTheWholeLinesRows(sample: Sample) {
    let text = sample.text
    let rows = Self.make(text)
    let line = TextLine()
    rows.ensureRows(from: 0, to: 600, text: Self.lineText(text), line: line)
    let whole = Self.whole(text)
    let shown = Array(rows.rows.linesStartingAt(0, until: 600))
    #expect(shown.allSatisfy { !$0.data.isEstimate && $0.data.isShaped })
    #expect(shown.map(\.range.length) == Array(whole.prefix(shown.count)))
    #expect(rows.rows.length == text.length)
    // Only about a screenful was broken, not the whole line.
    #expect(rows.frontier < text.length / 4)
  }

  @Test(arguments: Sample.allCases)
  func aJumpPastTheFrontierSettlesIntoTheWholeLinesRows(sample: Sample) {
    let text = sample.text
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    let target = text.length * 2 / 3
    let row = rows.row(atOffset: target, text: Self.lineText(text), line: line)
    #expect(row.map { NSLocationInRange(target, $0.range) } == true)
    #expect(row?.data.isShaped == true)
    #expect(rows.frontier < target)
    #expect(rows.rows.length == text.length)

    Self.settle(rows, text)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(text))
  }

  @Test(
    "After a jump, the rows broken above where it landed stop at its rows, which stay",
    arguments: Sample.allCases)
  func rowsAboveAJumpStopAtItsRows(sample: Sample) throws {
    let text = sample.text
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    let target = text.length * 2 / 3
    let y = rows.y(ofOffset: target)
    // A screenful from where the jump landed.
    rows.ensureRows(from: y, to: y + 400, text: Self.lineText(text), line: line)
    let landed = try #require(rows.rows.getLine(atOffset: rows.offset(atY: y + 200)))
    let landedY = landed.yPos
    rows.ensureRows(
      from: landedY - 600, to: landedY + 200, viewTop: landedY - 400, text: Self.lineText(text),
      line: line)
    #expect(rows.rows.getLine(atOffset: landed.range.location)?.data === landed.data)
    let shown = Array(
      rows.rows.linesStartingAt(rows.y(ofOffset: landed.range.location) - 580, until: landedY + 180)
    )
    #expect(shown.allSatisfy { !$0.data.isEstimate })
    // About as many characters broken as are shown: each once.
    let brokenLength = Array(rows.rows).filter { !$0.data.isEstimate }.reduce(0) {
      $0 + $1.range.length
    }
    let shownLength = shown.reduce(0) { $0 + $1.range.length }
    #expect(brokenLength < shownLength * 2)

    Self.settle(rows, text)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(text))
  }

  @Test(
    "After a jump to a caret at the view's bottom, no row stands in for one next to it",
    arguments: Sample.allCases)
  func noStandInNextToTheCaretAfterAJump(sample: Sample) throws {
    let text = sample.text
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    let target = text.length * 2 / 3
    _ = try #require(rows.row(atOffset: target, text: Self.lineText(text), line: line))
    let y = rows.y(ofOffset: target)
    let viewTop = rows.offset(atY: y - 600)
    rows.ensureRows(
      from: y - 600, to: y + 15, viewTop: y - 600, text: Self.lineText(text), line: line)
    // The view stays on the text at its top.
    let top = rows.y(ofOffset: viewTop)
    let shown = Array(rows.rows.linesStartingAt(top, until: top + 600))
    #expect(shown.allSatisfy { !$0.data.isEstimate })
    #expect(!shown.contains { $0.data.isBridge })
  }

  @Test(arguments: Sample.allCases)
  func scrollingDownAnEstimateSettlesIntoTheWholeLinesRows(sample: Sample) {
    let text = sample.text
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    var y: CGFloat = 0
    while y < rows.rows.height {
      rows.ensureRows(from: y, to: y + 400, text: Self.lineText(text), line: line)
      y += 1_700
    }
    #expect(rows.rows.length == text.length)
    Self.settle(rows, text)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(text))
  }

  @Test(
    arguments: [
      (NSRange(location: 5_000, length: 0), "inserted words "),
      (NSRange(location: 5_000, length: 300), ""),
      (NSRange(location: 0, length: 0), "x"),
      (NSRange(location: -1, length: 0), " tail"),
      (NSRange(location: 12_000, length: 40), "QQQ\u{301}"),
    ])
  func anEditSettlesIntoTheEditedLinesRows(edit: (NSRange, String)) {
    for original in [Self.words, Self.unbroken] {
      let rows = Self.make(original)
      let line = TextLine()
      Self.settle(rows, original)
      // Shape a few rows after the edit, to check they're kept.
      let range =
        edit.0.location < 0 ? NSRange(location: original.length, length: 0) : edit.0
      rows.ensureRows(
        from: rows.y(ofOffset: range.max) + 200, to: rows.y(ofOffset: range.max) + 400,
        text: Self.lineText(original), line: line)

      let edited = NSMutableAttributedString(attributedString: original)
      edited.replaceCharacters(in: range, with: Self.text(edit.1))
      rows.edited(replacing: range, with: (edit.1 as NSString).length)
      #expect(rows.rows.length == edited.length)
      #expect(rows.frontier <= range.location)

      rows.ensureRows(from: 0, to: rows.rows.height, text: Self.lineText(edited), line: line)
      Self.settle(rows, edited)
      let (lengths, estimates) = Self.lengths(rows)
      #expect(!estimates)
      #expect(lengths == Self.whole(edited), "edit \(edit)")
    }
  }

  @Test(
    "A row puts its characters where the whole line's typesetting does, right to left too",
    arguments: [
      "مرحبا بالعالم שלום עולם hello world, again and again ",
      "hello world مرحبا بالعالم שלום עולם and more words ",
    ])
  func rowsPlaceCharactersAsTheWholeLineDoes(unit: String) throws {
    let text = Self.text(String(repeating: unit, count: 120))
    let typesetter = Typesetter()
    let displayData = TextLine.DisplayData(
      maxWidth: Self.width, lineHeightMultiplier: 1, estimatedLineHeight: 15, breakStrategy: .word)
    typesetter.typeset(
      text, documentRange: NSRange(location: 0, length: text.length), displayData: displayData,
      markedRanges: nil)
    let rows = Self.make(text)
    let line = TextLine()
    rows.ensureRows(from: 0, to: rows.rows.height, text: Self.lineText(text), line: line)
    Self.settle(rows, text)
    for whole in typesetter.lineFragments {
      let row = try #require(
        rows.row(atOffset: whole.range.location, text: Self.lineText(text), line: line))
      #expect(row.range == whole.range)
      for offset in stride(from: 0, to: whole.range.length, by: 3) {
        #expect(
          abs(row.data._xPos(for: offset) - whole.data._xPos(for: offset)) < 0.5,
          "row at \(whole.range.location), offset \(offset)")
      }
    }
  }

  @Test(
    "After an edit only a few rows past it are broken; kept rows stand, with no gap, till settled")
  func anEditLeavesKeptRowsInView() {
    let text = Self.unbroken
    let rows = Self.make(text)
    let line = TextLine()
    Self.settle(rows, text)
    let edited = NSMutableAttributedString(attributedString: text)
    edited.replaceCharacters(in: NSRange(location: 2_000, length: 0), with: Self.text("x"))
    rows.edited(replacing: NSRange(location: 2_000, length: 0), with: 1)
    let top = rows.y(ofOffset: 1_900)
    rows.ensureRows(from: top, to: top + 600, text: Self.lineText(edited), line: line)
    let shown = Array(rows.rows.linesStartingAt(top, until: top + 600))
    #expect(shown.allSatisfy { !$0.data.isEstimate && $0.data.isShaped })
    // Every row after the edit moved by one character: only the first few were broken again.
    let brokenAfterEdit = Array(
      rows.rows.linesInRange(NSRange(location: 2_000, length: rows.frontier - 2_000))
    ).count
    #expect(brokenAfterEdit <= LongLineRows.rowsAfterEdit + 3)
    // A settling step stops a few rows on; the next layout breaks only a few more, not the view.
    let stepEnd = rows.frontier + 400
    rows.advanceFrontier(text: Self.lineText(edited)) { rows.frontier >= stepEnd }
    let settledTo = rows.frontier
    rows.ensureRows(from: top, to: top + 1_200, text: Self.lineText(edited), line: line)
    let brokenByLayout = Array(
      rows.rows.linesInRange(NSRange(location: settledTo, length: rows.frontier - settledTo))
    ).count
    #expect(brokenByLayout <= LongLineRows.rowsAfterEdit + 3)
    #expect(
      Array(rows.rows.linesStartingAt(top, until: top + 600)).allSatisfy { !$0.data.isEstimate })

    Self.settle(rows, edited)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(edited))
  }

  @Test(
    "Typing a character where no row breaks again on a kept row moves nothing below it",
    arguments: ["QUJDREVGR0hJSktMTU5PUFFSU1RVVldY", "吾輩は猫である名前はまだ無い"])
  func typingKeepsTheRowsBelowWhereTheyAre(unit: String) {
    let text = Self.text(String(repeating: unit, count: 28_800 / unit.utf16.count))
    let rows = Self.make(text)
    let line = TextLine()
    Self.settle(rows, text)
    let count = rows.rows.count
    let edited = NSMutableAttributedString(attributedString: text)
    edited.replaceCharacters(in: NSRange(location: 2_000, length: 0), with: Self.text("x"))
    rows.edited(replacing: NSRange(location: 2_000, length: 0), with: 1)
    let top = rows.y(ofOffset: 1_900)
    rows.ensureRows(from: top, to: top + 600, text: Self.lineText(edited), line: line)
    #expect(rows.rows.count == count)
    let shown = Array(rows.rows.linesStartingAt(top, until: top + 600))
    #expect(!shown.contains { $0.range.length < 4 && $0.range.max < edited.length })
  }

  @Test(
    "An edit that takes many rows away keeps the rows before and after it, and settles",
    arguments: [(0.5, 1.0), (0.2, 0.9), (0.6, 0.65), (0.0, 0.9)])
  func anEditOverManyRowsKeepsTheRest(from: Double, to: Double) {
    let text = Self.words
    let rows = Self.make(text)
    Self.settle(rows, text)
    let before = Array(rows.rows)
    let start = Int(Double(text.length) * from)
    let end = Int(Double(text.length) * to)
    // Return keeps only what is before it, as Return does; else text in the middle goes.
    let edited = NSMutableAttributedString(attributedString: text)
    edited.deleteCharacters(in: NSRange(location: start, length: end - start))
    rows.edited(replacing: NSRange(location: start, length: end - start), with: 0)
    #expect(rows.rows.length == edited.length)
    // Rows well before the edit, and well after it, are the same rows where they were.
    let kept = Array(rows.rows)
    for row in before where row.range.max < start - 200 {
      #expect(kept.contains { $0.data === row.data && $0.range == row.range })
    }
    for row in before where row.range.location > end + 200 {
      let moved = NSRange(location: row.range.location - (end - start), length: row.range.length)
      #expect(kept.contains { $0.data === row.data && $0.range == moved })
    }
    Self.settle(rows, edited)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(edited))
  }

  // Any edits, with rows looked at and settled a little between them.
  @Test("Random edits settle into the whole line's rows", arguments: [1, 2, 3, 4, 5, 6, 7, 8])
  func randomEditsSettleIntoTheWholeLinesRows(seed: UInt64) {
    var random = TestGenerator(seed: seed)
    let text = NSMutableAttributedString(
      attributedString: seed % 2 == 0 ? Self.words : Self.unbroken)
    let rows = Self.make(text, reach: 4_000)
    let line = TextLine()
    let insertions = ["x", " ", "日本", "🚀", "a b c ", "\u{301}", "QUJDREVG", "مرحبا "]
    for _ in 0..<40 {
      // An edit somewhere, as the rows are just then.
      let location = Int.random(in: 0...text.length, using: &random)
      let deleted = min(Int.random(in: 0...3, using: &random), text.length - location)
      let inserted = Self.text(insertions.randomElement(using: &random)!)
      let range = (text.string as NSString).rangeOfComposedCharacterSequences(
        for: NSRange(location: location, length: deleted))
      text.replaceCharacters(in: range, with: inserted)
      rows.edited(replacing: range, with: inserted.length)
      rows.defersRowsAfterEdits = Bool.random(using: &random)
      // Rows looked at near the edit, or somewhere else.
      let y =
        Bool.random(using: &random)
        ? rows.y(ofOffset: min(range.location, text.length - 1))
        : CGFloat.random(in: 0...max(rows.rows.height - 1, 0), using: &random)
      let top = max(y - 100, 0)
      let anchor = rows.offset(atY: top)
      rows.ensureRows(from: top, to: y + 300, text: Self.lineText(text), line: line)
      // What was asked for has no gap: no estimate, however the rows above it moved.
      let shownTop = rows.y(ofOffset: anchor)
      let shown = rows.rows.linesStartingAt(shownTop, until: shownTop + (y + 300 - top) - 20)
      #expect(shown.allSatisfy { !$0.data.isEstimate })
      // A little settling.
      var chunks = Int.random(in: 0...2, using: &random)
      rows.advanceFrontier(text: Self.lineText(text)) {
        chunks -= 1
        return chunks < 0
      }
      #expect(rows.rows.length == text.length)
    }
    Self.settle(rows, text)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(text))
  }

  @Test("Breaking again after an edit skips the rows the edit kept, and they are the whole line's")
  func anEditsKeptRowsAreSkipped() {
    let text = Self.words
    let rows = Self.make(text)
    let line = TextLine()
    Self.settle(rows, text)
    let edited = NSMutableAttributedString(attributedString: text)
    edited.replaceCharacters(in: NSRange(location: 2_000, length: 0), with: Self.text("abc "))
    rows.edited(replacing: NSRange(location: 2_000, length: 0), with: 4)
    rows.ensureRows(
      from: rows.y(ofOffset: 1_900), to: rows.y(ofOffset: 2_400), text: Self.lineText(edited),
      line: line)
    #expect(rows.frontier == edited.length)
    let (lengths, estimates) = Self.lengths(rows)
    #expect(!estimates)
    #expect(lengths == Self.whole(edited))
  }

  @Test("Correcting estimates above a row keeps that row where it was")
  func correctingAboveKeepsTheRowInPlace() {
    let text = Self.words
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    let y: CGFloat = 3_000
    let anchor = rows.offset(atY: y)
    let shift = rows.ensureRows(from: y, to: y + 400, text: Self.lineText(text), line: line)
    #expect(abs(rows.y(ofOffset: anchor) - (y + shift)) < 15)
  }

  /// Settling stopped a row short of a jump's island, the view on it: the frame broke every
  /// island row in view again from the frontier, 20,000 characters in one frame (#893).
  @Test("Breaking from the frontier stops at an island's rows, which settling breaks again later")
  func breakingFromTheFrontierStopsAtAnIsland() throws {
    // No spaces: an island's rows, broken from a place that isn't a row's start, never meet the
    // whole line's.
    let text = Self.unbroken
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    rows.ensureRows(from: 3_000, to: 3_400, text: Self.lineText(text), line: line)
    let island = try #require(
      Array(rows.rows.linesStartingAt(2_000, until: 3_400)).first { !$0.data.isEstimate })
    let islandRows = Array(rows.rows.linesStartingAt(island.yPos, until: island.yPos + 300))
    #expect(islandRows.count > 10)

    rows.exactReach = 1_000_000
    rows.ensureRows(from: 0, to: island.yPos + 1_000, text: Self.lineText(text), line: line)
    // Broken exactly up to the island, and a chunk of a few rows into it: the rest stands.
    #expect(rows.frontier >= island.range.location)
    let kept = islandRows.filter { row in
      rows.rows.getLine(atOffset: row.range.location).map { $0.data === row.data } == true
    }
    #expect(kept.count >= islandRows.count - LongLineRows.rowsAfterEdit - 2)

    Self.settle(rows, text)
    #expect(Self.lengths(rows).0 == Self.whole(text))
  }

  /// A jump's view, scrolled to a whole point, stopped 0.1 pt above the island it followed: each
  /// frame broke the estimate's last few characters into a row of their own, a chunk typeset for
  /// them, and moved down onto the next (#893).
  @Test("A view a fraction of a point above an island's rows breaks nothing above them")
  func aViewAFractionAboveRowsBreaksNoSliver() throws {
    let text = Self.words
    let rows = Self.make(text, reach: 1_000)
    let line = TextLine()
    rows.ensureRows(from: 3_000, to: 3_400, text: Self.lineText(text), line: line)
    let first = try #require(
      Array(rows.rows.linesStartingAt(2_000, until: 3_400)).first { !$0.data.isEstimate })
    let above = try #require(rows.rows.getLine(atOffset: first.range.location - 1))
    #expect(above.data.isEstimate)

    for _ in 0..<3 {
      let island = try #require(rows.rows.getLine(atOffset: first.range.location))
      let top = island.yPos - 0.1
      rows.ensureRows(from: top, to: top + 400, text: Self.lineText(text), line: line)
    }
    let after = try #require(rows.rows.getLine(atOffset: first.range.location - 1))
    #expect(after.data.isEstimate)
    #expect(after.range == above.range)
  }
}
