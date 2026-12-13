//
//  MarkedTextManager.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 11/7/23.
//

import AppKit

/// Manages marked ranges. Not a public API.
class MarkedTextManager {
  /// All marked ranges being tracked.
  private(set) var markedRanges: [NSRange] = []

  /// The attributes marked text draws with when its input method gives none: a single underline,
  /// in the colour of the text it marks.
  var markedTextAttributes: [NSAttributedString.Key: Any] = [
    .underlineStyle: NSUnderlineStyle.single.rawValue
  ]

  /// The clauses of the text being composed, in offsets from its start, with the underline each
  /// draws with: as the input method gave them, as `NSTextView` draws them (#894). Japanese input
  /// underlines the clause being converted thick and the others thin. Every marked range (one for
  /// each caret) has the same clauses. Empty: the whole of it draws with ``markedTextAttributes``.
  private(set) var clauses: [MarkedRanges.Run] = []

  /// The attributes of marked text kept from an input method's: those that draw its underline.
  static let clauseAttributes: [NSAttributedString.Key] = [.underlineStyle, .underlineColor]

  /// True if there is marked text being tracked.
  var hasMarkedText: Bool {
    !markedRanges.isEmpty
  }

  /// Removes all marked ranges.
  func removeAll() {
    markedRanges.removeAll()
    clauses.removeAll()
  }

  /// Keeps the clauses of `string`, the text an input method marked: each run's underline, and a
  /// single underline for a run with none, so every clause stays marked. A plain string has none.
  func setClauses(from string: Any) {
    guard let attributed = string as? NSAttributedString else {
      clauses = []
      return
    }
    var runs: [MarkedRanges.Run] = []
    var gaveUnderline = false
    attributed.enumerateAttributes(
      in: NSRange(location: 0, length: attributed.length), options: []
    ) { attributes, range, _ in
      var kept: [NSAttributedString.Key: Any] = [:]
      for key in Self.clauseAttributes {
        if let value = attributes[key] { kept[key] = value }
      }
      if (kept[.underlineStyle] as? Int ?? 0) == 0 {
        kept[.underlineStyle] = NSUnderlineStyle.single.rawValue
      } else {
        gaveUnderline = true
      }
      runs.append(MarkedRanges.Run(range: range, attributes: kept))
    }
    // An input method that underlines nothing gets the default, as a plain string does.
    clauses = gaveUnderline ? runs : []
  }

  /// The runs of marked text in `range` of the document, in document offsets, with the attributes
  /// each draws with.
  func clauses(in range: NSRange) -> [MarkedRanges.Run] {
    var runs: [MarkedRanges.Run] = []
    for marked in markedRanges {
      let parts =
        clauses.isEmpty
        ? [
          MarkedRanges.Run(
            range: NSRange(location: 0, length: marked.length),
            attributes: markedTextAttributes)
        ]
        : clauses
      for clause in parts {
        let inDocument = clause.range.translate(location: marked.location)
        let overlap = NSIntersectionRange(inDocument, range)
        guard overlap.length > 0 else { continue }
        runs.append(MarkedRanges.Run(range: overlap, attributes: clause.attributes))
      }
    }
    return runs
  }

  /// Updates the stored marked ranges.
  ///
  /// Two cases here:
  /// - No marked ranges yet:
  ///     - Create new marked ranges from the text selection, with the length of the text being inserted
  /// - Marked ranges exist:
  ///     - Update the existing marked ranges, using the original ranges as a reference. The marked ranges don't
  ///       change position, so we update each one with the new length and then move it to reflect each cursor's
  ///       added text.
  ///
  /// - Parameters:
  ///   - insertLength: The length of the string being inserted.
  ///   - textSelections: The current text selections.
  func updateMarkedRanges(insertLength: Int, textSelections: [NSRange]) {
    var cumulativeExistingDiff = 0
    var newRanges = [NSRange]()
    let ranges: [NSRange] =
      if markedRanges.isEmpty {
        textSelections.sorted(by: { $0.location < $1.location })
      } else {
        markedRanges.sorted(by: { $0.location < $1.location })
      }

    for range in ranges {
      newRanges.append(
        NSRange(location: range.location + cumulativeExistingDiff, length: insertLength))
      cumulativeExistingDiff += insertLength - range.length
    }
    markedRanges = newRanges
  }

  /// Finds any marked ranges for a line and returns them.
  /// - Parameter lineRange: The range of the line.
  /// - Returns: A `MarkedRange` struct with information about attributes and ranges. `nil` if there is no marked
  ///            text for this line.
  func markedRanges(in lineRange: NSRange) -> MarkedRanges? {
    let runs = clauses(in: lineRange).map {
      MarkedRanges.Run(
        range: $0.range.translate(location: -lineRange.location), attributes: $0.attributes)
    }
    return runs.isEmpty ? nil : MarkedRanges(runs: runs)
  }

  /// Updates marked text ranges for a new set of selections.
  /// - Parameter textSelections: The new text selections.
  /// - Returns: `True` if the marked text needs layout.
  func updateForNewSelections(textSelections: [TextSelectionManager.TextSelection]) -> Bool {
    // Ensure every marked range has a matching selection.
    // If any marked ranges do not have a matching selection, unmark.
    // Matching, in this context, means having a selection in the range location...max
    var markedRanges = markedRanges
    for textSelection in textSelections {
      if let markedRangeIdx = markedRanges.firstIndex(where: {
        ($0.location...$0.max).contains(textSelection.range.location)
          && ($0.location...$0.max).contains(textSelection.range.max)
      }) {
        markedRanges.remove(at: markedRangeIdx)
      } else {
        return true
      }
    }

    // If any remaining marked ranges, we need to unmark.
    if !markedRanges.isEmpty {
      return false
    } else {
      return true
    }
  }
}
