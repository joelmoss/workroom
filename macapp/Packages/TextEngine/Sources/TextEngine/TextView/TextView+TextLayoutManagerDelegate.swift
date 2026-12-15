//
//  TextView+TextLayoutManagerDelegate.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/15/23.
//

import AppKit

extension TextView: TextLayoutManagerDelegate {
  public func layoutManagerHeightDidUpdate(newHeight: CGFloat) {
    updateFrameIfNeeded()
  }

  public func layoutManagerMaxWidthDidChange(newWidth: CGFloat) {
    updateFrameIfNeeded()
  }

  public func layoutManagerTypingAttributes() -> [NSAttributedString.Key: Any] {
    typingAttributes
  }

  public func textViewportSize() -> CGSize {
    if let scrollView = scrollView {
      var size = scrollView.contentSize
      size.height -= scrollView.contentInsets.top + scrollView.contentInsets.bottom
      return size
    } else {
      return CGSize(width: CGFloat.infinity, height: CGFloat.infinity)
    }
  }

  public func layoutManagerDidLayOutLines() {
    NotificationCenter.default.post(name: Self.linesDidLayOutNotification, object: self)
  }

  /// Tells a screen reader the text changed, as NSTextView does after each edit (#894): typing,
  /// a paste, an input method's composition, undo, or an edit in another view of the same buffer.
  public func layoutManagerDidEditText() {
    // Undoing or redoing a reload can change the line endings in every attached view.
    // The editing view's line index isn't current until its outer edit group ends.
    if let manager = _undoManager, manager.isUndoing || manager.isRedoing {
      layoutManager.refreshLineEnding()
    }
    TextSelectionManager.postAccessibility(self, .valueChanged)
  }

  public func layoutManagerYAdjustment(_ yAdjustment: CGFloat) {
    var point = scrollView?.documentVisibleRect.origin ?? .zero
    point.y += yAdjustment
    scrollView?.documentView?.scroll(point)
  }
}
