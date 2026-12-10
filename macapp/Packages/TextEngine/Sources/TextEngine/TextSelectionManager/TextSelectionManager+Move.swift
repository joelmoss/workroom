//
//  TextSelectionManager+Move.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 9/20/23.
//

import AppKit

extension TextSelectionManager {
  /// Moves all selections, determined by the direction and destination provided.
  ///
  /// Also handles updating the selection views and marks the view as needing display.
  ///
  /// - Parameters:
  ///   - direction: The direction to modify all selections.
  ///   - destination: The destination to move the selections by.
  ///   - modifySelection: Set to `true` to modify the selections instead of replacing it.
  public func moveSelections(
    direction: TextSelectionManager.Direction,
    destination: TextSelectionManager.Destination,
    modifySelection: Bool = false
  ) {
    for selection in textSelections {
      moveSelection(
        selection: selection,
        direction: direction,
        destination: destination,
        modifySelection: modifySelection
      )
    }
    updateSelectionViews()
    delegate?.setNeedsDisplay()
    postSelectionChanged()
  }

  /// Moves a single selection determined by the direction and destination provided.
  /// - Parameters:
  ///   - selection: The selection to modify.
  ///   - direction: The direction to move in.
  ///   - destination: The destination of the move.
  ///   - modifySelection: Set to `true` to modify the selection instead of replacing it.
  private func moveSelection(
    selection: TextSelectionManager.TextSelection,
    direction: TextSelectionManager.Direction,
    destination: TextSelectionManager.Destination,
    modifySelection: Bool = false
  ) {
    if !selection.range.isEmpty
      && !modifySelection
      && (direction == .backward || direction == .forward)
      && destination == .character
    {
      if direction == .forward {
        selection.range.location = selection.range.max
      }
      selection.range.length = 0
      // The caret left has no anchor, and its own column, as in NSTextView: upstream kept the
      // selection's, so Shift-Left after Right gave a negative length.
      selection.pivot = nil
      selection.suggestedXPos = layoutManager?.rectForOffset(selection.range.location)?.minX
      return
    }

    // Up and Down from a selection go from its start's column, as in NSTextView: upstream used
    // the column of the end the keys last moved.
    if !modifySelection && !selection.range.isEmpty && destination == .character
      && (direction == .up || direction == .down)
    {
      selection.suggestedXPos = layoutManager?.rectForOffset(selection.range.location)?.minX
    }

    // Update pivot if necessary
    if modifySelection {
      updateSelectionPivot(selection, direction: direction)
    }

    // Find where to modify the selection from.
    let startLocation = findSelectionStartLocation(
      selection,
      direction: direction,
      destination: destination,
      modifySelection: modifySelection
    )

    let range = rangeOfSelection(
      from: startLocation,
      direction: direction,
      destination: destination,
      suggestedXPos: selection.suggestedXPos
    )

    // Update the suggested x position
    updateSelectionXPos(selection, newRange: range, direction: direction, destination: destination)

    // Update the selection range
    updateSelectionRange(
      selection,
      newRange: range,
      modifySelection: modifySelection,
      direction: direction,
      destination: destination
    )
  }

  private func findSelectionStartLocation(
    _ selection: TextSelectionManager.TextSelection,
    direction: TextSelectionManager.Direction,
    destination: TextSelectionManager.Destination,
    modifySelection: Bool
  ) -> Int {
    if modifySelection {
      guard let pivot = selection.pivot else {
        assertionFailure("Pivot should always exist when modifying a selection.")
        return 0
      }
      switch direction {
      case .up, .forward:
        if pivot > selection.range.location {
          return selection.range.location
        } else {
          return selection.range.max
        }
      case .down, .backward:
        if pivot < selection.range.max {
          return selection.range.max
        } else {
          return selection.range.location
        }
      }
    } else {
      // Down goes below the last selected character, as in NSTextView: upstream went from the
      // selection's end, a line too far after a line selected with its line break.
      if direction == .down && destination == .character && !selection.range.isEmpty {
        return selection.range.max - 1
      }
      if direction == .forward || (direction == .down && !selection.range.isEmpty) {
        return selection.range.max
      } else {
        return selection.range.location
      }
    }
  }

  private func updateSelectionPivot(
    _ selection: TextSelectionManager.TextSelection,
    direction: TextSelectionManager.Direction
  ) {
    guard selection.pivot == nil else { return }
    switch direction {
    case .up:
      selection.pivot = selection.range.max
    case .down:
      selection.pivot = selection.range.location
    case .forward:
      selection.pivot = selection.range.location
    case .backward:
      selection.pivot = selection.range.max
    }
    // The end that moves keeps its own column, as in NSTextView: upstream kept the start's, so
    // Shift-Down on a double-clicked word moved its end down in its start's column.
    if !selection.range.isEmpty {
      let moving =
        selection.pivot == selection.range.location ? selection.range.max : selection.range.location
      selection.suggestedXPos = layoutManager?.rectForOffset(moving)?.minX
    }
  }

  private func updateSelectionXPos(
    _ selection: TextSelectionManager.TextSelection,
    newRange range: NSRange,
    direction: TextSelectionManager.Direction,
    destination: TextSelectionManager.Destination
  ) {
    // Only a move by line or page keeps the column it went down or up from, as in NSTextView:
    // upstream kept it across a move to the start or end of the text too.
    let keepsColumn = destination == .character || destination == .page
    switch direction {
    case .up:
      if keepsColumn {
        selection.suggestedXPos =
          selection.suggestedXPos ?? layoutManager?.rectForOffset(range.location)?.minX
      } else {
        selection.suggestedXPos = layoutManager?.rectForOffset(range.location)?.minX
      }
    case .down:
      if keepsColumn {
        selection.suggestedXPos =
          selection.suggestedXPos ?? layoutManager?.rectForOffset(range.max)?.minX
      } else {
        selection.suggestedXPos = layoutManager?.rectForOffset(range.max)?.minX
      }
    case .forward:
      selection.suggestedXPos = layoutManager?.rectForOffset(range.max)?.minX
    case .backward:
      selection.suggestedXPos = layoutManager?.rectForOffset(range.location)?.minX
    }
  }

  private func updateSelectionRange(
    _ selection: TextSelectionManager.TextSelection,
    newRange range: NSRange,
    modifySelection: Bool,
    direction: TextSelectionManager.Direction,
    destination: TextSelectionManager.Destination
  ) {
    if modifySelection {
      guard let pivot = selection.pivot else {
        assertionFailure("Pivot should always exist when modifying a selection.")
        return
      }
      switch direction {
      case .down, .forward:
        if range.contains(pivot) {
          selection.range.location = pivot
          selection.range.length = range.length - (pivot - range.location)
        } else if pivot > selection.range.location {
          selection.range.location += range.length
          selection.range.length -= range.length
        } else {
          selection.range.formUnion(range)
        }
      case .up, .backward:
        if range.contains(pivot) {
          selection.range.location = range.location
          selection.range.length = pivot - range.location
        } else if pivot < selection.range.max {
          selection.range.length -= range.length
        } else {
          selection.range.formUnion(range)
        }
      }
    } else {
      switch direction {
      case .up, .backward:
        selection.range = NSRange(location: range.location, length: 0)
        selection.pivot = range.location
      case .down, .forward:
        selection.range = NSRange(location: range.max, length: 0)
        selection.pivot = range.max
      }
    }
  }
}
