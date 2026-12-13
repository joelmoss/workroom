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
  func boundingRect() -> CGRect {
    guard !self.isEmpty else { return .zero }
    // Each edge from the rect furthest out that way. Upstream took the right edge from the lowest
    // rect, so a range whose first row reached further right was cut to its last row's (#894).
    let minX = self.map(\.minX).min() ?? 0
    let minY = self.map(\.minY).min() ?? 0
    let maxX = self.map(\.maxX).max() ?? 0
    let maxY = self.map(\.maxY).max() ?? 0
    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
  }
}
