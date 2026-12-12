//
//  EmphasisStyle.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 3/31/25.
//

import AppKit

/// Defines the style of emphasis to apply to text ranges
public enum EmphasisStyle: Equatable {
  /// Standard emphasis with background color
  case standard
  /// Underline emphasis with a line color
  case underline(color: NSColor)
  /// Outline emphasis with a border color
  case outline(color: NSColor, fill: Bool = false)
  /// A plain box of `color` under the text, which keeps its own colours: no shadow, no copy of
  /// the text, nothing that moves. A file tab's matching brackets (#900).
  case tint(color: NSColor)

  public static func == (lhs: EmphasisStyle, rhs: EmphasisStyle) -> Bool {
    switch (lhs, rhs) {
    case (.standard, .standard):
      return true
    case (.underline(let lhsColor), .underline(let rhsColor)):
      return lhsColor == rhsColor
    case (.outline(let lhsColor, let lhsFill), .outline(let rhsColor, let rhsFill)):
      return lhsColor == rhsColor && lhsFill == rhsFill
    case (.tint(let lhsColor), .tint(let rhsColor)):
      return lhsColor == rhsColor
    default:
      return false
    }
  }

  var shapeRadius: CGFloat {
    switch self {
    case .standard:
      4
    case .underline:
      0
    case .outline:
      2.5
    case .tint:
      2
    }
  }
}
