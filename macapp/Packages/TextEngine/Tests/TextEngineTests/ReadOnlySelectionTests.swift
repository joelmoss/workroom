import AppKit
import Testing

@testable import TextEngine

/// A read-only view selects as a read-only `NSTextView` does: a click places the selection, and
/// Shift-click and Shift-arrows extend it, so part of a file can be copied (#895). Nothing edits
/// it, and no caret blinks in it.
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
    let rect = textView.layoutManager.rectForOffset(offset)!
    let point = textView.convert(NSPoint(x: rect.minX + 1, y: rect.midY), to: nil)
    let event = NSEvent.mouseEvent(
      with: .leftMouseDown, location: point, modifierFlags: flags, timestamp: 0,
      windowNumber: textView.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
      pressure: 1)!
    textView.mouseDown(with: event)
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

  @Test("Typing changes nothing, and no caret is drawn")
  func noEditsNoCaret() {
    let harness = readOnly()
    let textView = harness.textView
    click(textView, at: 6)
    press(textView, keyCode: 0, characters: "a")
    press(textView, keyCode: 51, characters: "\u{7F}")  // Delete
    #expect(textView.string == "alpha beta gamma\ndelta epsilon\n")
    #expect(textView.selectionManager.textSelections.allSatisfy { $0.view == nil })
  }
}
