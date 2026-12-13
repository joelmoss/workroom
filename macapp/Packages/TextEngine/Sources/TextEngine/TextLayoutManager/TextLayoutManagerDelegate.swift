//
//  TextLayoutManagerDelegate.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 4/10/25.
//

import AppKit

public protocol TextLayoutManagerDelegate: AnyObject {
  func layoutManagerHeightDidUpdate(newHeight: CGFloat)
  func layoutManagerMaxWidthDidChange(newWidth: CGFloat)
  func layoutManagerTypingAttributes() -> [NSAttributedString.Key: Any]
  func textViewportSize() -> CGSize
  func layoutManagerYAdjustment(_ yAdjustment: CGFloat)
  /// A layout pass or a step between frames has run: lines in view may have moved or changed
  /// height, without the view scrolling or changing size.
  func layoutManagerDidLayOutLines()
  /// The text storage processed an edit to its characters: one call for each edit group, however
  /// many ranges it replaced, from this view or another sharing the storage.
  func layoutManagerDidEditText()

  var visibleRect: NSRect { get }
}

extension TextLayoutManagerDelegate {
  public func layoutManagerDidEditText() {}
}
