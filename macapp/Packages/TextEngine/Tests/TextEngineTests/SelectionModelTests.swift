import AppKit
import Testing

@testable import TextEngine

/// The arrows and Shift-arrows move a selection as NSTextView's do, however it was made: by the
/// keys, a drag, a Shift-click, or a double or triple click (#895). Each expected range is what an
/// editable NSTextView gave for the same text, mouse events and keys (a read-only one doesn't move
/// its caret up and down; a file tab's does). The line numbers have no NSTextView counterpart:
/// their Shift-arrows move the active line's end, and those tests are with the gutter's.
@Suite("Selection model")
@MainActor
struct SelectionModelTests {
  /// Lines start at 0, 17 and 31, and line 1's break is at 16.
  private static let text = "alpha beta gamma\ndelta epsilon\nzeta eta theta iota\n"

  /// How a selection was made, before the keys.
  enum Source: String, Sendable {
    case drag6to10, drag10to6, drag20to8, shiftClick6to10, shiftClick10to6
    case doubleClick7, tripleClick7, tripleClick20
    case keys6to10, keys10to6, keys20to8, keys8to20, gutterDown, gutterUp
  }

  /// What NSTextView did after a selection made by `source`.
  struct Row: Sendable, CustomTestStringConvertible {
    let source: Source
    let selection: NSRange
    let shiftLeft: NSRange
    let shiftRight: NSRange
    let shiftDown: NSRange
    let shiftUp: NSRange
    /// Where Down leaves the caret.
    let down: Int
    let rightThenShiftLeft: NSRange

    var testDescription: String { source.rawValue }

    init(
      _ source: Source, _ selection: (Int, Int), left: (Int, Int), right: (Int, Int),
      down: (Int, Int), up: (Int, Int), caretDown: Int, rightLeft: (Int, Int)
    ) {
      func range(_ pair: (Int, Int)) -> NSRange { NSRange(location: pair.0, length: pair.1) }
      self.source = source
      self.selection = range(selection)
      shiftLeft = range(left)
      shiftRight = range(right)
      shiftDown = range(down)
      shiftUp = range(up)
      self.down = caretDown
      rightThenShiftLeft = range(rightLeft)
    }
  }

  /// A selection made with the mouse has no anchor yet: the first Shift-arrow moves the end it
  /// points to, from that end's column. One made with Shift-arrows keeps the end they started
  /// from. Down goes to the line below the last selected character, at the start's column, and a
  /// Left or Right leaves a caret with no anchor that Shift-arrows select from.
  @Test(
    "Arrows and Shift-arrows move a selection as NSTextView's do",
    arguments: [
      Row(
        .drag6to10, (6, 4), left: (5, 5), right: (6, 5), down: (6, 21), up: (0, 10), caretDown: 23,
        rightLeft: (9, 1)),
      Row(
        .drag10to6, (6, 4), left: (5, 5), right: (6, 5), down: (6, 21), up: (0, 10), caretDown: 23,
        rightLeft: (9, 1)),
      Row(
        .drag20to8, (8, 12), left: (7, 13), right: (8, 13), down: (8, 26), up: (0, 20),
        caretDown: 39, rightLeft: (19, 1)),
      Row(
        .shiftClick6to10, (6, 4), left: (5, 5), right: (6, 5), down: (6, 21), up: (0, 10),
        caretDown: 23, rightLeft: (9, 1)),
      Row(
        .shiftClick10to6, (6, 4), left: (5, 5), right: (6, 5), down: (6, 21), up: (0, 10),
        caretDown: 23, rightLeft: (9, 1)),
      Row(
        .doubleClick7, (6, 4), left: (5, 5), right: (6, 5), down: (6, 21), up: (0, 10),
        caretDown: 23, rightLeft: (9, 1)),
      Row(
        .tripleClick7, (0, 17), left: (0, 17), right: (0, 18), down: (0, 31), up: (0, 17),
        caretDown: 17, rightLeft: (16, 1)),
      Row(
        .tripleClick20, (17, 14), left: (16, 15), right: (17, 15), down: (17, 34), up: (0, 31),
        caretDown: 31, rightLeft: (30, 1)),
      Row(
        .keys6to10, (6, 4), left: (6, 3), right: (6, 5), down: (6, 21), up: (0, 6), caretDown: 23,
        rightLeft: (9, 1)),
      Row(
        .keys10to6, (6, 4), left: (5, 5), right: (7, 3), down: (10, 13), up: (0, 10),
        caretDown: 23, rightLeft: (9, 1)),
      Row(
        .keys20to8, (8, 12), left: (7, 13), right: (9, 11), down: (20, 5), up: (0, 20),
        caretDown: 39, rightLeft: (19, 1)),
      Row(
        .keys8to20, (8, 12), left: (8, 11), right: (8, 13), down: (8, 26), up: (3, 5),
        caretDown: 39, rightLeft: (19, 1)),
    ])
  func matchesNSTextView(row: Row) {
    func after(_ commands: [String]) -> NSRange {
      let textView = view(row.source)
      #expect(selected(textView) == row.selection, "the selection made")
      keys(textView, commands)
      return selected(textView)
    }
    #expect(after(["moveLeftAndModifySelection:"]) == row.shiftLeft, "Shift-Left")
    #expect(after(["moveRightAndModifySelection:"]) == row.shiftRight, "Shift-Right")
    #expect(after(["moveDownAndModifySelection:"]) == row.shiftDown, "Shift-Down")
    #expect(after(["moveUpAndModifySelection:"]) == row.shiftUp, "Shift-Up")
    #expect(after(["moveDown:"]) == NSRange(location: row.down, length: 0), "Down")
    #expect(
      after(["moveRight:", "moveLeftAndModifySelection:"]) == row.rightThenShiftLeft,
      "Right, then Shift-Left")
  }

  /// The line numbers' selection keeps the anchor it was given until a Left or Right ends it:
  /// the caret that leaves has none, so Shift-arrows select from it. Upstream kept the old one,
  /// and Shift-Right after Left on lines selected upwards gave a negative length.
  @Test(
    "A Left or Right ends the line numbers' selection", arguments: [Source.gutterDown, .gutterUp])
  func gutterCollapse(source: Source) {
    #expect(selected(view(source)) == NSRange(location: 0, length: 30), "lines 1 and 2")
    let right = view(source)
    keys(right, ["moveRight:", "moveLeftAndModifySelection:"])
    #expect(selected(right) == NSRange(location: 29, length: 1), "Right, then Shift-Left")
    let left = view(source)
    keys(left, ["moveLeft:", "moveRightAndModifySelection:"])
    #expect(selected(left) == NSRange(location: 0, length: 1), "Left, then Shift-Right")
    let down = view(source)
    keys(down, ["moveDown:"])
    #expect(selected(down) == NSRange(location: 31, length: 0), "Down: below line 2, column 0")
  }

  /// Up from a selection goes above its start, at its start's column, not the column of the end
  /// the keys last moved: Shift-Right from 20 to 35 ends at line 3's column 4.
  @Test("Up from a selection goes above its start, at its start's column")
  func upFromASelection() {
    let textView = view(.keys6to10)
    shiftArrows(textView, from: 20, to: 35)
    keys(textView, ["moveUp:"])
    #expect(selected(textView) == NSRange(location: 3, length: 0), "column 3, not 4")
  }

  /// After a Left or Right ends a selection, Up and Down keep the caret's column, not the
  /// column of the end the keys last moved.
  @Test("Up and Down keep the column of the caret a Left or Right leaves")
  func columnAfterACollapse() {
    let left = view(.keys6to10)
    keys(left, ["moveLeft:", "moveDown:"])
    #expect(selected(left) == NSRange(location: 23, length: 0), "column 6, not 10")

    let right = view(.keys6to10)
    right.selectionManager.setSelectedRange(NSRange(location: 14, length: 0))
    keys(right, ["moveDownAndModifySelection:", "moveRight:", "moveUp:"])
    #expect(selected(right) == NSRange(location: 13, length: 0), "column 13, not 14")
  }

  /// A move to the start or end of the text leaves the caret's column for Up and Down, not the
  /// one from before the move.
  @Test("Up and Down keep the column of the caret a move to either end of the text leaves")
  func columnAfterADocumentMove() {
    let top = view(.keys6to10)
    top.selectionManager.setSelectedRange(NSRange(location: 40, length: 0))
    keys(top, ["moveToBeginningOfDocument:", "moveDown:"])
    #expect(selected(top) == NSRange(location: 17, length: 0), "column 0, not 9")

    let end = view(.keys6to10)
    keys(end, ["moveToEndOfDocument:", "moveUpAndModifySelection:"])
    #expect(selected(end) == NSRange(location: 31, length: 20), "column 0, not 10")
  }

  // MARK: - Input

  private func view(_ source: Source) -> TextView {
    let harness = EngineHarness(text: Self.text)
    let textView = harness.textView
    textView.isEditable = false
    harness.window.makeFirstResponder(textView)
    harness.frame()
    harnesses.append(harness)
    switch source {
    case .drag6to10: drag(textView, from: 6, to: 10)
    case .drag10to6: drag(textView, from: 10, to: 6)
    case .drag20to8: drag(textView, from: 20, to: 8)
    case .shiftClick6to10:
      click(textView, at: 6)
      click(textView, at: 10, flags: .shift)
    case .shiftClick10to6:
      click(textView, at: 10)
      click(textView, at: 6, flags: .shift)
    case .doubleClick7: for clicks in 1...2 { click(textView, at: 7, clicks: clicks) }
    case .tripleClick7: for clicks in 1...3 { click(textView, at: 7, clicks: clicks) }
    case .tripleClick20: for clicks in 1...3 { click(textView, at: 20, clicks: clicks) }
    case .keys6to10: shiftArrows(textView, from: 6, to: 10)
    case .keys10to6: shiftArrows(textView, from: 10, to: 6)
    case .keys20to8: shiftArrows(textView, from: 20, to: 8)
    case .keys8to20: shiftArrows(textView, from: 8, to: 20)
    case .gutterDown: textView.selectLines(anchor: 0, active: 1)
    case .gutterUp: textView.selectLines(anchor: 1, active: 0)
    }
    return textView
  }

  /// Keeps each view's window alive while its test runs.
  private let harnesses = Harnesses()

  private func shiftArrows(_ textView: TextView, from start: Int, to end: Int) {
    textView.selectionManager.setSelectedRange(NSRange(location: start, length: 0))
    let command = end > start ? "moveRightAndModifySelection:" : "moveLeftAndModifySelection:"
    keys(textView, Array(repeating: command, count: abs(end - start)))
  }

  private func keys(_ textView: TextView, _ commands: [String]) {
    for command in commands { textView.doCommand(by: NSSelectorFromString(command)) }
  }

  private func selected(_ textView: TextView) -> NSRange {
    textView.selectionManager.textSelections.last?.range ?? NSRange(location: NSNotFound, length: 0)
  }

  private func click(
    _ textView: TextView, at offset: Int, flags: NSEvent.ModifierFlags = [], clicks: Int = 1
  ) {
    textView.mouseDown(with: mouse(.leftMouseDown, textView, at: offset, flags, clicks))
    textView.mouseUp(with: mouse(.leftMouseUp, textView, at: offset, flags, clicks))
  }

  private func drag(_ textView: TextView, from start: Int, to end: Int) {
    textView.mouseDown(with: mouse(.leftMouseDown, textView, at: start))
    textView.mouseDragged(with: mouse(.leftMouseDragged, textView, at: end))
    textView.mouseUp(with: mouse(.leftMouseUp, textView, at: end))
  }

  private func mouse(
    _ type: NSEvent.EventType, _ textView: TextView, at offset: Int,
    _ flags: NSEvent.ModifierFlags = [], _ clicks: Int = 1
  ) -> NSEvent {
    let rect = textView.layoutManager.rectForOffset(offset)!
    let point = textView.convert(NSPoint(x: rect.minX + 1, y: rect.midY), to: nil)
    return NSEvent.mouseEvent(
      with: type, location: point, modifierFlags: flags, timestamp: 0,
      windowNumber: textView.window!.windowNumber, context: nil, eventNumber: 0,
      clickCount: clicks, pressure: 1)!
  }
}

@MainActor
private final class Harnesses {
  private var all: [EngineHarness] = []
  func append(_ harness: EngineHarness) { all.append(harness) }
}
