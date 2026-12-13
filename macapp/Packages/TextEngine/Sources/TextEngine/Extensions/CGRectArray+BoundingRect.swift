//
//  File.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 7/17/25.
//

import AppKit

extension Array where Element == CGRect {
  /// Returns a rect object that contains all of the rects in this array.
  /// Returns `.zero` if the array is empty.
  /// - Returns: The minimum rectangle that contains all rectangles in this array.
  ///
  /// Its right edge is the lowest rect's, as upstream has it: a selection's middle rows fill to the
  /// edge of what was drawn, and scrolling a selection into view must follow its last row, not
  /// that edge. ``unionRect()`` takes every edge.
  func boundingRect() -> CGRect {
    guard !self.isEmpty else { return .zero }
    let minX = self.min(by: { $0.origin.x < $1.origin.x })?.origin.x ?? 0
    let minY = self.min(by: { $0.origin.y < $1.origin.y })?.origin.y ?? 0
    let max = self.max(by: { $0.maxY < $1.maxY }) ?? .zero
    let origin = CGPoint(x: minX, y: minY)
    let size = CGSize(width: max.maxX - minX, height: max.maxY - minY)
    return CGRect(origin: origin, size: size)
  }

  /// The smallest rect holding every rect, each edge from the rect furthest out that way: the
  /// bounds of text over several rows, whose first row may reach further right than its last
  /// (#894). `.zero` when empty.
  func unionRect() -> CGRect {
    guard !self.isEmpty else { return .zero }
    let minX = self.map(\.minX).min() ?? 0
    let minY = self.map(\.minY).min() ?? 0
    let maxX = self.map(\.maxX).max() ?? 0
    let maxY = self.map(\.maxY).max() ?? 0
    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
  }
}
