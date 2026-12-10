import AppKit
import Testing

@testable import TextEngine

/// A read-only view selects as a read-only `NSTextView` does: a click places the selection, and
/// Shift-click and Shift-arrows extend it, so part of a file can be copied (#895). Nothing edits
/// it, and its caret shows where the selection is.
@Suite("Read-only selection")
@MainActor
struct ReadOnlySelectionTests {
  private func readOnly() -> EngineHarness {
    let harness = EngineHarness(text: "alpha beta gamma\ndelta epsilon\n")
    harness.textView.isEditable = false
    harness.window.makeFirstResponder(harness.textView)
    return harness
  }

  private func click(_ textView: TextView, at offset: Int, flags: NSEvent.ModifierFlags = []) {
    textView.mouseDown(with: mouse(.leftMouseDown, textView, at: offset, flags: flags))
  }

  private func mouse(
    _ type: NSEvent.EventType, _ textView: TextView, at offset: Int,
    flags: NSEvent.ModifierFlags = []
  ) -> NSEvent {
    let rect = textView.layoutManager.rectForOffset(offset)!
    let point = textView.convert(NSPoint(x: rect.minX + 1, y: rect.midY), to: nil)
    return NSEvent.mouseEvent(
      with: type, location: point, modifierFlags: flags, timestamp: 0,
      windowNumber: textView.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
      pressure: 1)!
  }

  /// A drag selects from where the button went down, not from where the first drag event found
  /// the pointer: a quick drag sends one.
  @Test("A drag selects from where it started")
  func dragFromThePress() {
    let harness = readOnly()
    let textView = harness.textView
    textView.mouseDown(with: mouse(.leftMouseDown, textView, at: 0))
    textView.mouseDragged(with: mouse(.leftMouseDragged, textView, at: 5))
    textView.mouseUp(with: mouse(.leftMouseUp, textView, at: 5))
    #expect(selected(textView) == [NSRange(location: 0, length: 5)])
  }

  /// Text always has a caret for the arrows to move, as NSTextView's does: a new view's is at the
  /// top, and when new text is set that none of the old selection fits, the caret goes to the top.
  @Test("The arrows work before any click, and after shorter text is set")
  func alwaysACaret() {
    let harness = readOnly()
    let textView = harness.textView
    #expect(selected(textView) == [NSRange(location: 0, length: 0)], "a new view's caret")
    textView.moveDown(nil)
    #expect(selected(textView) == [NSRange(location: 17, length: 0)], "moves with no click")

    textView.selectionManager.setSelectedRange(NSRange(location: 20, length: 5))
    textView.setText("one\ntwo\n")
    harness.frame()
    #expect(selected(textView) == [NSRange(location: 0, length: 0)], "the top of the new text")
    textView.moveDown(nil)
    #expect(selected(textView) == [NSRange(location: 4, length: 0)], "and moves")
  }

  /// The Control-key moves macOS binds for every text view (Control-N, P, F, B, A and E) move the
  /// caret, read-only too, as in NSTextView; a Control key that would edit changes nothing.
  @Test("Control-key moves move the caret", arguments: [false, true])
  func controlKeyMoves(editable: Bool) {
    // "alpha beta gamma\ndelta epsilon\n": line 2 starts at 17 and ends at 30.
    let harness = readOnly()
    let textView = harness.textView
    textView.isEditable = editable
    harness.window.makeFirstResponder(textView)
    func control(_ letter: Character, keyCode: UInt16) {
      let code = letter.asciiValue! - Character("a").asciiValue! + 1
      let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
        windowNumber: textView.window!.windowNumber, context: nil,
        characters: String(UnicodeScalar(code)), charactersIgnoringModifiers: String(letter),
        isARepeat: false, keyCode: keyCode)!
      textView.keyDown(with: event)
    }
    func caret() -> Int? { selected(textView).first?.location }

    click(textView, at: 0)
    control("n", keyCode: 45)
    #expect(caret() == 17, "Control-N: down")
    control("e", keyCode: 14)
    #expect(caret() == 30, "Control-E: the line's end")
    control("a", keyCode: 0)
    #expect(caret() == 17, "Control-A: the line's start")
    control("p", keyCode: 35)
    #expect(caret() == 0, "Control-P: up")
    control("f", keyCode: 3)
    #expect(caret() == 1, "Control-F: forward")
    control("b", keyCode: 11)
    #expect(caret() == 0, "Control-B: back")
    if !editable {
      control("d", keyCode: 2)
      #expect(textView.string == "alpha beta gamma\ndelta epsilon\n", "Control-D edits nothing")
    }
  }

  /// After a drag, Shift-arrows move the end that was dragged to, as in NSTextView: the drag's
  /// start stays where it is.
  @Test("Shift-arrows after a drag move the dragged end")
  func shiftArrowAfterADrag() {
    let harness = readOnly()
    let textView = harness.textView
    let left = String(UnicodeScalar(UInt16(NSLeftArrowFunctionKey))!)
    let right = String(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!)
    func drag(from start: Int, to end: Int) {
      textView.mouseDown(with: mouse(.leftMouseDown, textView, at: start))
      textView.mouseDragged(with: mouse(.leftMouseDragged, textView, at: end))
      textView.mouseUp(with: mouse(.leftMouseUp, textView, at: end))
    }

    // Forward over "beta": Shift-Left trims its end.
    drag(from: 6, to: 10)
    press(textView, keyCode: 123, characters: left, flags: [.shift, .numericPad, .function])
    #expect(selected(textView) == [NSRange(location: 6, length: 3)])

    // Backward over "beta": Shift-Right trims its start.
    drag(from: 10, to: 6)
    press(textView, keyCode: 124, characters: right, flags: [.shift, .numericPad, .function])
    #expect(selected(textView) == [NSRange(location: 7, length: 3)])
  }

  private func press(
    _ textView: TextView, keyCode: UInt16, characters: String, flags: NSEvent.ModifierFlags = []
  ) {
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
      windowNumber: textView.window!.windowNumber, context: nil, characters: characters,
      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    textView.keyDown(with: event)
  }

  private func selected(_ textView: TextView) -> [NSRange] {
    textView.selectionManager.textSelections.map(\.range)
  }

  @Test("A click places the selection and Shift-click extends it")
  func clickAndShiftClick() {
    let harness = readOnly()
    let textView = harness.textView
    click(textView, at: 6)
    #expect(selected(textView) == [NSRange(location: 6, length: 0)])
    click(textView, at: 10, flags: .shift)
    #expect(selected(textView) == [NSRange(location: 6, length: 4)])
  }

  @Test(
    "After a Shift-click, Shift-Down moves the clicked end, in the clicked column",
    arguments: [false, true])
  func shiftDownAfterAShiftClick(editable: Bool) {
    // Five lines of ten columns: line n, column c is offset n * 11 + c.
    let harness = EngineHarness(text: String(repeating: "0123456789\n", count: 5))
    let textView = harness.textView
    textView.isEditable = editable
    harness.window.makeFirstResponder(textView)
    let down = String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)
    func shiftDown() {
      press(textView, keyCode: 125, characters: down, flags: [.shift, .numericPad, .function])
    }

    // Down the file: the clicked end, line 2 column 8, goes to line 3 column 8.
    click(textView, at: 13)
    click(textView, at: 30, flags: .shift)
    shiftDown()
    #expect(selected(textView) == [NSRange(location: 13, length: 41 - 13)])

    // Up the file: the clicked end, line 1 column 2, goes to line 2 column 2.
    click(textView, at: 41)
    click(textView, at: 13, flags: .shift)
    shiftDown()
    #expect(selected(textView) == [NSRange(location: 24, length: 41 - 24)])
  }

  /// The gutter's selection: whole lines, without the last one's line break, and Shift-arrows
  /// move the end at the active line, from its column.
  @Test("Lines select whole, and Shift-arrows move the active line's end")
  func selectLines() {
    // Five lines of ten columns: line n, column c is offset n * 11 + c.
    let harness = EngineHarness(text: String(repeating: "0123456789\n", count: 5))
    let textView = harness.textView
    textView.isEditable = false
    harness.window.makeFirstResponder(textView)
    let redraws = RedrawCounter(textView: textView)
    textView.selectionManager.delegate = redraws
    let down = String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)
    let up = String(UnicodeScalar(UInt16(NSUpArrowFunctionKey))!)
    let shift: NSEvent.ModifierFlags = [.shift, .numericPad, .function]

    // One line: its end is active.
    textView.selectLines(anchor: 1, active: 1)
    #expect(selected(textView) == [NSRange(location: 11, length: 10)])
    press(textView, keyCode: 125, characters: down, flags: shift)
    #expect(selected(textView) == [NSRange(location: 11, length: 32 - 11)], "to line 2's end")

    // Another selection of lines is drawn again too: no caret moves to ask for it.
    let before = redraws.count
    textView.selectLines(anchor: 3, active: 3)
    #expect(redraws.count > before)
    // Its end, line 3 column 10, goes up to line 2 column 10: before the line's start, its pivot.
    press(textView, keyCode: 126, characters: up, flags: shift)
    #expect(selected(textView) == [NSRange(location: 32, length: 1)], "up past its start")

    // Up the file: the active line is the first, and its start moves.
    textView.selectLines(anchor: 3, active: 1)
    #expect(selected(textView) == [NSRange(location: 11, length: 43 - 11)])
    press(textView, keyCode: 125, characters: down, flags: shift)
    #expect(selected(textView) == [NSRange(location: 22, length: 43 - 22)], "line 1's start down")
  }

  @Test("Shift-arrows extend the selection, and arrows move it")
  func shiftArrows() {
    let harness = readOnly()
    let textView = harness.textView
    click(textView, at: 6)
    let right = String(UnicodeScalar(UInt16(NSRightArrowFunctionKey))!)
    press(textView, keyCode: 124, characters: right, flags: [.shift, .numericPad, .function])
    press(textView, keyCode: 124, characters: right, flags: [.shift, .numericPad, .function])
    #expect(selected(textView) == [NSRange(location: 6, length: 2)])
    press(textView, keyCode: 124, characters: right, flags: [.numericPad, .function])
    #expect(selected(textView) == [NSRange(location: 8, length: 0)])
  }

  @Test("Page Down, Page Up, End and Home scroll the view and leave the selection")
  func pageKeysScroll() {
    let text = (1...400).map { "line \($0)" }.joined(separator: "\n")
    let harness = EngineHarness(text: text, size: NSSize(width: 400, height: 200))
    // A file tab's text sits below a top inset: Home shows it again.
    harness.scrollView.automaticallyAdjustsContentInsets = false
    harness.scrollView.contentInsets = NSEdgeInsets(top: 20, left: 0, bottom: 0, right: 0)
    harness.scroll(to: NSPoint(x: 0, y: -20))
    let textView = harness.textView
    textView.isEditable = false
    harness.window.makeFirstResponder(textView)
    click(textView, at: 2)
    let key = { (code: Int) in String(UnicodeScalar(UInt16(code))!) }
    func top() -> CGFloat {
      while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
      return harness.scrollView.contentView.bounds.minY
    }
    press(textView, keyCode: 121, characters: key(NSPageDownFunctionKey), flags: .function)
    let paged = top()
    #expect(paged > 100, "a page down")
    press(textView, keyCode: 116, characters: key(NSPageUpFunctionKey), flags: .function)
    #expect(top() < paged, "a page back up")
    press(textView, keyCode: 119, characters: key(NSEndFunctionKey), flags: .function)
    let end = top()
    #expect(end > textView.frame.height - 400, "at the end")
    press(textView, keyCode: 115, characters: key(NSHomeFunctionKey), flags: .function)
    #expect(top() == -20, "at the top, its inset in view")
    #expect(selected(textView) == [NSRange(location: 2, length: 0)])
  }

  @Test("Typing changes nothing, and the caret shows where the selection is")
  func noEditsWithACaret() {
    let harness = readOnly()
    let textView = harness.textView
    click(textView, at: 6)
    press(textView, keyCode: 0, characters: "a")
    press(textView, keyCode: 51, characters: "\u{7F}")  // Delete
    #expect(textView.string == "alpha beta gamma\ndelta epsilon\n")
    #expect(textView.selectionManager.textSelections.allSatisfy { $0.view != nil })
  }

  @Test("A click on another line draws the view again: its current line moves there")
  func aClickOnAnotherLineRedraws() {
    let harness = readOnly()
    let textView = harness.textView
    // A plain click asks for no redraw itself: the selection manager does, when the caret moves.
    // (An offscreen window doesn't report what's asked through `needsDisplay`.)
    let redraws = RedrawCounter(textView: textView)
    textView.selectionManager.delegate = redraws
    click(textView, at: 6)
    let before = redraws.count
    click(textView, at: 20)
    #expect(redraws.count > before)
  }
}

/// Counts the redraws the selection manager asks of its text view, and passes them on.
private final class RedrawCounter: TextSelectionManagerDelegate {
  let textView: TextView
  var count = 0

  init(textView: TextView) { self.textView = textView }

  var visibleTextRange: NSRange? { textView.visibleTextRange }

  func setNeedsDisplay() {
    count += 1
    textView.setNeedsDisplay()
  }

  func estimatedLineHeight() -> CGFloat { textView.estimatedLineHeight() }
}
