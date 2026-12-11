//
//  TextView+UndoRedo.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 8/21/23.
//

import AppKit

extension TextView {
  public func setUndoManager(_ newManager: CEUndoManager) {
    self._undoManager = newManager
    self._undoManager?.setTextView(self)
  }

  /// Makes `manager` this view's undo history, without clearing it: the one history of a buffer
  /// that several views show (#896). Each view applies the others' edits with
  /// ``applyMirroredEdit(in:with:)``. Undo and redo replay through the view they are asked of,
  /// and an edit registers through the view that made it, so any view undoes the buffer's last
  /// edit, whichever view made it.
  ///
  /// Setting text clears the view's undo manager unless asked not to
  /// (``setText(_:clearingUndo:)``): a view joining a buffer sets its text first, then shares.
  public func shareUndoManager(_ manager: CEUndoManager) {
    setUndoManager(manager)
  }

  override public var undoManager: UndoManager? {
    _undoManager
  }

  // ⌘Z and ⇧⌘Z reach the text view as `undo:` and `redo:` up the responder chain from the Edit
  // menu. A shared manager replays through the view it is asked of.
  @objc func undo(_ sender: AnyObject?) {
    if allowsUndo {
      _undoManager?.setTextView(self)
      undoManager?.undo()
    }
  }

  @objc func redo(_ sender: AnyObject?) {
    if allowsUndo {
      _undoManager?.setTextView(self)
      undoManager?.redo()
    }
  }

}
