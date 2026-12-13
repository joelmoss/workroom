//
//  MarkedRanges.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 4/17/25.
//

import AppKit

/// The marked text in one line, for its line fragments and typesetter, without a reference to the
/// marked text manager.
public struct MarkedRanges {
  /// A run of marked text, in offsets from the line's start, and the attributes it draws with:
  /// one clause of what an input method is composing (#894).
  struct Run {
    let range: NSRange
    let attributes: [NSAttributedString.Key: Any]
  }

  let runs: [Run]

  var ranges: [NSRange] { runs.map(\.range) }
}
