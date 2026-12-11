//
//  TextView+KeyDown.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 6/15/24.
//

import AppKit
import Carbon.HIToolbox

extension TextView {
  override public func keyDown(with event: NSEvent) {
    guard isEditable else {
      // Read-only text still moves and extends its selection with the arrows, Home, End and the
      // page keys, and the Control-key moves the system binds (Control-N, P, F, B, A, E), as a
      // read-only NSTextView does. A key that would type or edit beeps (#896); one bound to any
      // other command goes on up the chain (`doCommand`), as does every key when the text
      // can't be selected either.
      if isSelectable {
        readOnlyKeyEvent = event
        interpretKeyEvents([event])
        readOnlyKeyEvent = nil
      } else {
        super.keyDown(with: event)
      }
      return
    }

    NSCursor.setHiddenUntilMouseMoves(true)

    if !(inputContext?.handleEvent(event) ?? false) {
      interpretKeyEvents([event])
    } else {
      // Not handled, ignore so we don't double trigger events.
      return
    }
  }

  /// A key read-only text interpreted runs only the command it is bound to that moves or scrolls:
  /// any other, one that would edit or one for the chain (Escape), goes on up with its key.
  override public func doCommand(by selector: Selector) {
    if !isEditable, let event = readOnlyKeyEvent, !Self.isMove(selector) {
      readOnlyKeyEvent = nil
      if Self.isEdit(selector) {
        Self.beep()
      } else {
        super.keyDown(with: event)
      }
      return
    }
    super.doCommand(by: selector)
  }

  /// Read-only text has no input method: a key goes straight to its key binding, so a letter
  /// typed with an input method (Japanese, say) beeps as any other, not starting a composition
  /// that read-only text drops.
  override public var inputContext: NSTextInputContext? {
    isEditable ? super.inputContext : nil
  }

  /// Plays the system alert: read-only text refuses an edit with it, as `NSTextView` does. A test
  /// counts it instead.
  static var beep: () -> Void = { NSSound.beep() }

  /// Refuses an edit the user asked of read-only text, with a beep, and says whether it did: what
  /// each editing action checks first.
  func refusesEdit() -> Bool {
    guard !isEditable else { return false }
    Self.beep()
    return true
  }

  /// Whether `selector` edits the text: `insertNewline:`, `deleteBackward:`, `yank:`,
  /// `transpose:` and the like. In read-only text `insertTab:` and `insertBacktab:` move focus to
  /// the next or previous control, as they do in a read-only `NSTextView`, so they aren't.
  static func isEdit(_ selector: Selector) -> Bool {
    let name = NSStringFromSelector(selector)
    guard name != "insertBacktab:", name != "insertTab:" else { return false }
    return ["insert", "delete", "yank", "transpose", "capitalize", "lowercase", "uppercase"]
      .contains { name.hasPrefix($0) }
  }

  /// Whether `selector` only moves the selection or scrolls: `moveDown:`, `pageUp:`,
  /// `scrollToEndOfDocument:` and the like.
  static func isMove(_ selector: Selector) -> Bool {
    let name = NSStringFromSelector(selector)
    return name.hasPrefix("move") || name.hasPrefix("scroll") || name.hasPrefix("page")
      || name == "centerSelectionInVisibleArea:"
  }

  override public func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard isEditable else {
      return super.performKeyEquivalent(with: event)
    }

    switch Int(event.keyCode) {
    case kVK_PageUp:
      if !event.modifierFlags.contains(.shift) {
        self.pageUp(event)
        return true
      }
    case kVK_PageDown:
      if !event.modifierFlags.contains(.shift) {
        self.pageDown(event)
        return true
      }
    default:
      return false
    }

    return false
  }

  override public func flagsChanged(with event: NSEvent) {
    super.flagsChanged(with: event)

    let modifierFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let modifierFlagsIsOption = modifierFlags == [.option]

    if modifierFlagsIsOption != isOptionPressed {
      isOptionPressed = modifierFlagsIsOption
      resetCursorRects()
    }
  }
}
