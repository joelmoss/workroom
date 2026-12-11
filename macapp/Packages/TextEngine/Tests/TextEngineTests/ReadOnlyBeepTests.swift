import AppKit
import Carbon.HIToolbox
import Testing

@testable import TextEngine

/// Typing into read-only text beeps once and changes nothing, as in a read-only `NSTextView`
/// (#896); moving, selecting and selecting all still work, and a key that doesn't edit (Escape)
/// still goes on up the responder chain.
@Suite("Read-only typing beeps")
@MainActor
struct ReadOnlyBeepTests {
  /// What the text view sends a key on to: none of the keys it beeps for.
  final class NextResponder: NSResponder {
    var keys: [UInt16] = []
    override func keyDown(with event: NSEvent) { keys.append(event.keyCode) }
  }

  private let text = "alpha beta\ngamma\n"

  /// Runs `body` on a read-only view with the beep counted, not played.
  private func withReadOnly(
    editable: Bool = false, _ body: (TextView, NextResponder, () -> Int) -> Void
  ) {
    let harness = EngineHarness(text: text)
    let textView = harness.textView
    textView.isEditable = editable
    harness.window.makeFirstResponder(textView)
    let next = NextResponder()
    textView.nextResponder = next
    var beeps = 0
    let saved = TextView.beep
    TextView.beep = { beeps += 1 }
    defer { TextView.beep = saved }
    body(textView, next) { beeps }
  }

  private func press(
    _ textView: TextView, keyCode: Int, characters: String, flags: NSEvent.ModifierFlags = []
  ) {
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
      windowNumber: textView.window!.windowNumber, context: nil, characters: characters,
      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(keyCode))!
    textView.keyDown(with: event)
  }

  @Test(
    "A key that would edit beeps once and changes nothing",
    arguments: [
      (kVK_ANSI_A, "a"), (kVK_Return, "\r"), (kVK_Delete, "\u{7F}"),
      (kVK_ForwardDelete, String(UnicodeScalar(NSDeleteFunctionKey)!)),
    ])
  func editingKeyBeeps(keyCode: Int, characters: String) {
    withReadOnly { textView, next, beeps in
      textView.selectionManager.setSelectedRange(NSRange(location: 3, length: 0))
      press(textView, keyCode: keyCode, characters: characters)
      #expect(beeps() == 1)
      #expect(textView.string == text)
      #expect(next.keys.isEmpty, "not sent on up the chain too, to beep again there")
    }
  }

  @Test("Paste, cut and delete beep once and change nothing")
  func editingActionsBeep() {
    withReadOnly { textView, _, beeps in
      textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 5))
      textView.paste(textView)
      textView.cut(textView)
      textView.delete(textView)
      textView.deleteBackward(nil)
      textView.insertNewline(nil)
      textView.insertTab(nil)
      #expect(beeps() == 6)
      #expect(textView.string == text)
      #expect(
        textView.selectionManager.textSelections.map(\.range) == [NSRange(location: 0, length: 5)])
    }
  }

  @Test("Moving, selecting and Escape don't beep")
  func movesDontBeep() {
    withReadOnly { textView, next, beeps in
      press(
        textView, keyCode: kVK_DownArrow, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!)
      )
      #expect(textView.selectionManager.textSelections.first?.range.location == 11)
      textView.selectAll(nil)
      #expect(
        textView.selectionManager.textSelections.map(\.range)
          == [NSRange(location: 0, length: (text as NSString).length)])
      press(textView, keyCode: kVK_Escape, characters: "\u{1B}")
      #expect(next.keys == [UInt16(kVK_Escape)], "Escape goes on up the chain")
      #expect(beeps() == 0)
    }
  }

  /// Tab and Shift-Tab move focus out of read-only text, as in a read-only `NSTextView`: they go
  /// up the chain to the window's key view loop, without a beep.
  @Test("Tab and Shift-Tab go up the chain without a beep")
  func tabMovesFocus() {
    withReadOnly { textView, next, beeps in
      press(textView, keyCode: kVK_Tab, characters: "\t")
      press(textView, keyCode: kVK_Tab, characters: "\u{19}", flags: .shift)
      #expect(beeps() == 0)
      #expect(next.keys == [UInt16(kVK_Tab), UInt16(kVK_Tab)])
      #expect(textView.string == text)
    }
  }

  /// A function key, or a Command key no menu took, isn't typing: it goes on up the chain, as
  /// before, for something there to answer.
  @Test("A function key or an unclaimed Command key goes up the chain without a beep")
  func otherKeysGoUp() {
    withReadOnly { textView, next, beeps in
      press(textView, keyCode: kVK_F5, characters: String(UnicodeScalar(NSF5FunctionKey)!))
      press(textView, keyCode: kVK_ANSI_J, characters: "j", flags: .command)
      #expect(beeps() == 0)
      #expect(next.keys == [UInt16(kVK_F5), UInt16(kVK_ANSI_J)])
      #expect(textView.string == text)
    }
  }

  @Test("Editable text types without a beep")
  func editableDoesntBeep() {
    withReadOnly(editable: true) { textView, _, beeps in
      textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
      press(textView, keyCode: kVK_ANSI_A, characters: "a")
      #expect(textView.string == "a" + text)
      #expect(beeps() == 0)
    }
  }
}
