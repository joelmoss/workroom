import AppKit
import Testing

@testable import TextEngine

/// An edit across many lines builds the line tree again in one pass. It must leave the lines, and
/// their colour, exactly as removing and inserting them one at a time does.
@Suite("Large edits")
@MainActor
struct LargeEditTests {
  /// A document and an edit at a time, made the same way in two text views: one edits lines one at
  /// a time, the other builds them again.
  @MainActor
  struct Pair {
    let oneAtATime: EngineHarness
    let rebuilt: EngineHarness

    init(text: String) {
      oneAtATime = EngineHarness(text: text, size: NSSize(width: 400, height: 300))
      rebuilt = EngineHarness(text: text, size: NSSize(width: 400, height: 300))
      oneAtATime.layoutManager.lineEditing = .oneAtATime
      rebuilt.layoutManager.lineEditing = .rebuild
      for harness in [oneAtATime, rebuilt] { Self.colourEveryLine(harness) }
    }

    /// One span on every line, so a test can see which lines kept their colour.
    static func colourEveryLine(_ harness: EngineHarness) {
      let spans = Array(harness.layoutManager.lineStorage).filter { $0.range.length > 0 }.map {
        ColourSpan(range: NSRange(location: $0.range.location, length: 1), colour: .red)
      }
      harness.colourTable.setColours(
        spans, in: NSRange(location: 0, length: harness.textView.textStorage.length))
    }

    func replace(_ range: NSRange, with text: String) {
      for harness in [oneAtATime, rebuilt] {
        harness.textView.replaceCharacters(in: range, with: text)
      }
    }

    /// Each line's length, and whether it still has colour.
    func lines(_ harness: EngineHarness) -> [String] {
      harness.layoutManager.lineStorage.map { line in
        let coloured = !harness.colourTable.spans(
          of: line.data, overlapping: NSRange(location: 0, length: max(1, line.range.length))
        ).isEmpty
        return "\(line.range.length)\(coloured ? "c" : "")"
      }
    }
  }

  /// Line breaks of every kind: `getNextLine` also breaks at U+2028, U+2029 and NEL.
  static let pieces = [
    "a", "bc", "\n", "\n", "\r\n", "\r", "def\n", "", "\u{2028}", "\u{2029}", "\u{85}",
  ]

  @Test("Random edits leave the same lines and colour either way", arguments: 0..<40)
  func randomEdits(seed: UInt64) {
    var generator = TestGenerator(seed: seed + 1)
    func random(_ count: Int) -> String {
      (0..<count).map { _ in Self.pieces.randomElement(using: &generator)! }.joined()
    }
    let pair = Pair(text: random(Int.random(in: 0..<60, using: &generator)))
    for step in 0..<15 {
      let length = pair.oneAtATime.textView.textStorage.length
      let location = Int.random(in: 0...length, using: &generator)
      let removed = Int.random(in: 0...min(12, length - location), using: &generator)
      let inserted = random(Int.random(in: 0..<5, using: &generator))
      let before = pair.oneAtATime.textView.textStorage.string
      pair.replace(NSRange(location: location, length: removed), with: inserted)
      let edit = """
        seed \(seed) step \(step): in \(before.debugDescription) replaced \(location)+\(removed) \
        with \(inserted.debugDescription)
        """
      // The lines are the ones building from the whole text finds.
      let fresh = EngineHarness(text: pair.oneAtATime.textView.textStorage.string)
      let freshLengths = Array(fresh.layoutManager.lineStorage).map(\.range.length)
      for harness in [pair.oneAtATime, pair.rebuilt] {
        let lengths = Array(harness.layoutManager.lineStorage).map(\.range.length)
        #expect(lengths == freshLengths, "\(edit): \(lengths), built \(freshLengths)")
      }
      // And either way, the same lines keep their colour.
      #expect(
        pair.lines(pair.rebuilt) == pair.lines(pair.oneAtATime),
        "\(edit): rebuilt \(pair.lines(pair.rebuilt)), one at a time \(pair.lines(pair.oneAtATime))"
      )
      if step % 5 == 4 {
        for harness in [pair.oneAtATime, pair.rebuilt] { Pair.colourEveryLine(harness) }
      }
    }
  }

  @Test("Edits to many lines build the lines again, and edits to a few don't")
  func whichEditsRebuild() {
    let text = (0..<3_000).map { "line \($0)" }.joined(separator: "\n")
    let layoutManager = EngineHarness(text: text).layoutManager

    // Typing, a new line, deleting a screenful.
    #expect(!layoutManager.rebuildsLines(touched: 1, inserted: 1))
    #expect(!layoutManager.rebuildsLines(touched: 1, inserted: 2))
    #expect(!layoutManager.rebuildsLines(touched: 60, inserted: 1))
    // Deleting nearly everything, or pasting as much again.
    #expect(layoutManager.rebuildsLines(touched: 2_990, inserted: 1))
    #expect(layoutManager.rebuildsLines(touched: 1, inserted: 3_000))
  }

  /// Undo and redo replace text inside their own editing group, so the lines aren't updated until
  /// the group ends: a replace in the group mustn't lay them out to scroll to the caret.
  @Test("A replace inside an editing group doesn't lay out lines the edit hasn't updated yet")
  func replaceInsideEditingGroup() {
    let text = (0..<300).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, size: NSSize(width: 400, height: 300))
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    harness.frame()
    harness.textView.selectionManager.updateSelectionViews()
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height))
    harness.frame()
    #expect(
      !harness.textView.visibleRect.contains(
        harness.textView.selectionManager.textSelections[0].boundingRect))
    // The lines in view wait for layout, as after a change of width.
    harness.layoutManager.setNeedsLayout()

    // Delete the lines in view, as undoing a paste there does, with the caret out of view.
    let storage = harness.textView.textStorage!
    let cut = (text as NSString).range(of: "line 250")
    storage.beginEditing()
    harness.textView.replaceCharacters(
      in: NSRange(location: cut.location, length: storage.length - cut.location), with: "",
      skipUpdateSelection: true)
    storage.endEditing()
    harness.frame()

    #expect(harness.layoutManager.lineStorage.count == 251)
    #expect(harness.layoutManager.lineStorage.length == storage.length)
  }

  @Test("A replace outside an editing group still scrolls to the caret")
  func replaceScrollsToCaret() {
    let text = (0..<300).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, size: NSSize(width: 400, height: 300))
    harness.window.makeFirstResponder(harness.textView)
    harness.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    harness.frame()
    harness.textView.selectionManager.updateSelectionViews()
    harness.scroll(to: NSPoint(x: 0, y: harness.textView.frame.height))
    harness.frame()
    #expect(harness.textView.visibleRect.minY > 1_000)

    harness.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: "x")
    harness.frame()
    #expect(harness.textView.visibleRect.minY < 100)
  }

  @Test("Through the text view, a large paste and its undo leave the lines a build would")
  func largePasteAndUndo() {
    let text = (0..<3_000).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text)
    let storage = harness.layoutManager.lineStorage
    let lastLine = storage.getLine(atIndex: 2_999)!.data

    harness.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: text + "\n")
    #expect(storage.count == 6_000)
    #expect(storage.getLine(atIndex: 5_999)!.data === lastLine, "the untouched last line was kept")
    harness.textView.undo(nil)
    #expect(harness.textView.textStorage.string == text)
    #expect(storage.count == 3_000)
    #expect(storage.getLine(atIndex: 2_999)!.data === lastLine)
    #expect(storage.length == harness.textView.textStorage.length)
  }
}

/// A fixed sequence, so a failing seed fails again.
struct TestGenerator: RandomNumberGenerator {
  private var state: UInt64
  init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state ^ (state >> 29)
  }
}
