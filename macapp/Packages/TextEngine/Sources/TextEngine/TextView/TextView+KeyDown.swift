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
      // read-only NSTextView does. A bound command that isn't a move goes on up the chain
      // (`doCommand`), as does every other key.
      if isSelectable,
        Self.navigationKeyCodes.contains(Int(event.keyCode))
          || event.modifierFlags.contains(.control)
      {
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
      super.keyDown(with: event)
      return
    }
    super.doCommand(by: selector)
  }

  /// Whether `selector` only moves the selection or scrolls: `moveDown:`, `pageUp:`,
  /// `scrollToEndOfDocument:` and the like.
  static func isMove(_ selector: Selector) -> Bool {
    let name = NSStringFromSelector(selector)
    return name.hasPrefix("move") || name.hasPrefix("scroll") || name.hasPrefix("page")
      || name == "centerSelectionInVisibleArea:"
  }

  /// The keys that move or extend a selection: arrows, Home, End, Page Up and Page Down.
  static let navigationKeyCodes: Set<Int> = [
    kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp,
    kVK_PageDown,
  ]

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
