//
//  TextLine.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 6/21/23.
//

import AppKit
import Foundation

/// Represents a displayable line of text.
public final class TextLine: Identifiable, Equatable {
  public let id: UUID = UUID()
  private var needsLayout: Bool = true
  var maxWidth: CGFloat?
  /// The width the layout manager's ``LineWidths`` counts this line at, once it is laid out.
  var countedWidth: CGFloat?
  private(set) var typesetter: Typesetter = Typesetter()
  /// This line's syntax colour, kept by the ``ColourTable``. An edit to the line clears it.
  var colour = LineColour()

  /// The line fragments contained by this text line.
  public var lineFragments: TextLineStorage<LineFragment> {
    typesetter.lineFragments
  }

  /// Marks this line as needing layout and clears all typesetting data.
  public func setNeedsLayout() {
    needsLayout = true
    typesetter = Typesetter()
  }

  /// Determines if the line needs to be laid out again.
  /// - Parameter maxWidth: The new max width to check.
  /// - Returns: True, if this line has been marked as needing layout using ``TextLine/setNeedsLayout()`` or if the
  ///            line needs to find new line breaks due to a new constraining width.
  func needsLayout(maxWidth: CGFloat) -> Bool {
    needsLayout  // Force layout
      || (
        // Both max widths we're comparing are finite
        maxWidth.isFinite
        && (self.maxWidth ?? 0.0).isFinite
        && maxWidth != (self.maxWidth ?? 0.0))
  }

  /// Prepares the line for display, generating all potential line breaks and calculating the real height of the line.
  /// - Parameters:
  ///   - displayData: Information required to display a text line.
  ///   - range: The range this text range represents in the entire document.
  ///   - stringRef: A reference to the string storage for the document.
  ///   - markedRanges: Any marked ranges in the line.
  ///   - attachments: Any attachments overlapping the line range.
  public func prepareForDisplay(
    displayData: DisplayData,
    range: NSRange,
    stringRef: NSTextStorage,
    markedRanges: MarkedRanges?,
    attachments: [AnyTextAttachment]
  ) {
    let string = stringRef.attributedSubstring(from: range)
    let maxWidth = typesetter.typeset(
      string,
      documentRange: range,
      displayData: displayData,
      markedRanges: markedRanges,
      attachments: attachments
    )
    self.maxWidth = displayData.maxWidth
    needsLayout = false
    // A fragment finds its colour through its line, by its offsets in the line. Those stay right
    // until the line is edited and laid out again, unlike `documentRange`, which goes stale while
    // an edit on an earlier line doesn't move this one's fragments on screen.
    for position in lineFragments {
      position.data.textLine = self
      position.data.lineRange = position.range
    }
  }

  public static func == (lhs: TextLine, rhs: TextLine) -> Bool {
    lhs.id == rhs.id
  }

  /// Contains all required data to perform a typeset and layout operation on a text line.
  public struct DisplayData {
    public let maxWidth: CGFloat
    public let lineHeightMultiplier: CGFloat
    public let estimatedLineHeight: CGFloat
    public let breakStrategy: LineBreakStrategy

    public init(
      maxWidth: CGFloat,
      lineHeightMultiplier: CGFloat,
      estimatedLineHeight: CGFloat,
      breakStrategy: LineBreakStrategy = .character
    ) {
      self.maxWidth = maxWidth
      self.lineHeightMultiplier = lineHeightMultiplier
      self.estimatedLineHeight = estimatedLineHeight
      self.breakStrategy = breakStrategy
    }
  }
}
