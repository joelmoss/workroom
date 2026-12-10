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

  var visibleRect: NSRect { get }
}
