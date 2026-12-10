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

  /// A long line's rows, broken and typeset only near where they are looked at (#893), when lines
  /// wrap. Read a line's rows through ``fragment(atOffset:in:)`` and its kin, which break and
  /// shape them as they are asked for.
  private(set) var longRows: LongLineRows?
  /// Where the line's text is read from as its rows are asked for: set when it is laid out.
  private weak var storage: NSTextStorage?
  private(set) var markedRanges: MarkedRanges?

  /// The line fragments contained by this text line. A long line's are rows and estimates of rows
  /// not broken yet, and only the rows near where it was looked at are typeset.
  public var lineFragments: TextLineStorage<LineFragment> {
    longRows?.rows ?? typesetter.lineFragments
  }

  /// Whether a long line's rows are to be broken again when it is next laid out. Until then they
  /// still say where the view was in the line, to keep it there.
  private var rowsAreStale = false
  /// Whether only an edit to a long line asked for its layout: the rows it kept are typeset as
  /// they were, and needn't be typeset again.
  private var keepsShapes = false

  /// Marks this line as needing layout and clears all typesetting data.
  public func setNeedsLayout() {
    needsLayout = true
    rowsAreStale = longRows != nil
    typesetter = Typesetter()
  }

  /// Marks this line as needing layout after `oldRange` of it (in offsets from its start) became
  /// `newLength` units. A long line keeps its rows outside the edit.
  func setNeedsLayout(replacing oldRange: NSRange, with newLength: Int) {
    guard let longRows else { return setNeedsLayout() }
    needsLayout = true
    keepsShapes = true
    longRows.edited(replacing: oldRange, with: newLength)
  }

  /// Has a new line, made by a line break typed in a long line, start with `rows`: the rows the
  /// long line had after the break, as they were (#893).
  /// Its rows may be asked for before it is laid out: they read their text from `storage`.
  func takeRows(_ rows: LongLineRows, storage: NSTextStorage) {
    longRows = rows
    self.storage = storage
    markedRanges = nil
    needsLayout = true
    keepsShapes = true
    rowsAreStale = false
  }

  /// The rows for the line a line break typed at `offset` of this one makes, starting at
  /// `newStart` in the document, with `prefix` units before the text that was after the break:
  /// this line's rows past it. Nil unless it is laid out a row at a time.
  func rowsAfterBreak(at offset: Int, prefix: Int, newStart: Int) -> LongLineRows? {
    longRows?.splitOff(from: offset, prefix: prefix, text: lineText(at: newStart))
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
    storage = stringRef
    self.markedRanges = markedRanges
    defer {
      self.maxWidth = displayData.maxWidth
      needsLayout = false
    }
    let text = lineText(at: range.location)
    let staleRows = rowsAreStale
    let keptShapes = keepsShapes
    rowsAreStale = false
    keepsShapes = false
    if Self.laysOutRows(
      length: range.length, displayData: displayData, attachments: attachments,
      hasRows: longRows != nil)
    {
      // With wrap off a long line wraps all the same, at a width of 512 characters: as
      // one row it would be typeset whole, and millions of points wide (owner, 2026-12-09).
      let breakWidth =
        displayData.maxWidth < .greatestFiniteMagnitude
        ? displayData.maxWidth : Self.wideWrapWidth(of: text)
      if let longRows, !staleRows,
        longRows.fits(length: range.length, displayData: displayData, breakWidth: breakWidth),
        !longRows.directionChanged(text: text)
      {
        if !keptShapes { longRows.reshape() }
      } else {
        typesetter = Typesetter()
        longRows = LongLineRows(
          rows: TextLineStorage<LineFragment>(), length: range.length, displayData: displayData,
          breakWidth: breakWidth)
      }
      return
    }
    longRows = nil
    typesetter.typeset(
      text, documentRange: range, displayData: displayData, attachments: attachments)
    // A fragment finds its colour through its line, by its offsets in the line. Those stay right
    // until the line is edited and laid out again, unlike `documentRange`, which goes stale while
    // an edit on an earlier line doesn't move this one's fragments on screen.
    for position in lineFragments {
      position.data.textLine = self
      position.data.lineRange = position.range
    }
  }

  /// Whether a line is laid out a row at a time, near where it is looked at: a line longer than
  /// ``LongLineRows/threshold``, with no attachments.
  static func laysOutRows(
    length: Int, displayData: DisplayData, attachments: [AnyTextAttachment], hasRows: Bool = false
  ) -> Bool {
    // With wrap on, a line laid out a row at a time stays so down to a quarter of the threshold:
    // Return in it then keeps the rows after it, rather than typesetting both halves anew and
    // drawing every row in view again. Its rows break as they would whole, so it looks the same.
    // With wrap off a row at a time wraps wide, where whole it is one row: it goes by length.
    let wraps = displayData.maxWidth < .greatestFiniteMagnitude
    let threshold = hasRows && wraps ? LongLineRows.threshold / 4 : LongLineRows.threshold
    return length > threshold && attachments.isEmpty
  }

  /// The width a long line wraps at with wrap off: ``wideWrapColumns`` zeros of the font
  /// the line starts in.
  /// How many zeros wide a long line wraps with wrap off: two or three screens. Wider made
  /// Japanese and mixed text several times slower to type in (owner, 2026-12-09).
  static let wideWrapColumns = 512

  static func wideWrapWidth(of text: Typesetter.LineText) -> CGFloat {
    let first = text(NSRange(location: 0, length: 1))
    let font =
      first.length > 0
      ? first.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
    let zero = NSAttributedString(
      string: "0",
      attributes: [.font: font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])
    let advance = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(zero), nil, nil, nil)
    return CGFloat(advance) * CGFloat(wideWrapColumns)
  }

  /// The line's text by range, in offsets from its start, with its marked text marked: each run
  /// is copied from the storage as it is asked for, never the whole line.
  private func lineText(at location: Int) -> Typesetter.LineText {
    let storage = storage
    let markedRanges = markedRanges
    return { run in
      guard let storage else { return NSAttributedString() }
      let text = storage.attributedSubstring(from: run.translate(location: location))
      guard let markedRanges,
        markedRanges.ranges.contains(where: { NSIntersectionRange($0, run).length > 0 })
      else { return text }
      let marked = NSMutableAttributedString(attributedString: text)
      for markedRange in markedRanges.ranges {
        let overlap = NSIntersectionRange(markedRange, run)
        guard overlap.length > 0 else { continue }
        marked.addAttributes(
          markedRanges.attributes, range: overlap.translate(location: -run.location))
      }
      return marked
    }
  }

  // MARK: - Rows on demand

  /// The fragment holding `offset`, in offsets from the line's start. A long line's row is broken
  /// and typeset if it isn't yet.
  /// - Parameter range: The line's range in the document.
  public func fragment(atOffset offset: Int, in range: NSRange)
    -> TextLineStorage<LineFragment>.TextLinePosition?
  {
    guard let longRows else { return typesetter.lineFragments.getLine(atOffset: offset) }
    return longRows.row(atOffset: offset, text: lineText(at: range.location), line: self)
  }

  /// The fragment at `y`, from the line's top. A long line's row is broken and typeset if it isn't
  /// yet.
  public func fragment(atY y: CGFloat, in range: NSRange)
    -> TextLineStorage<LineFragment>.TextLinePosition?
  {
    guard let longRows else { return typesetter.lineFragments.getLine(atPosition: y) }
    return longRows.row(atY: y, text: lineText(at: range.location), line: self)
  }

  /// The fragments from `minY` to `maxY`, from the line's top, broken and typeset. For a long line
  /// also how far the text at the view's top moved down as estimates above it were broken: the
  /// fragments are those around where it is now.
  /// - Parameters:
  ///   - near: From the line's top, where a long line's rows already broken and typeset are
  ///     returned too, without breaking or typesetting more: those near the view, laid out between
  ///     frames.
  ///   - viewTop: The view's top, from the line's top; `minY` if not given.
  ///   - kept: The offset in the line to keep at `viewTop`, if known from rows broken before.
  @discardableResult
  public func fragments(
    from minY: CGFloat, to maxY: CGFloat, near: ClosedRange<CGFloat>? = nil,
    viewTop: CGFloat? = nil, keeping kept: Int? = nil, in range: NSRange
  ) -> (fragments: [TextLineStorage<LineFragment>.TextLinePosition], shift: CGFloat) {
    guard let longRows else {
      return (Array(typesetter.lineFragments.linesStartingAt(minY, until: maxY)), 0)
    }
    // Nothing to break where no part of the line is asked for: past its end, it would break its
    // last row from its last character.
    let shift =
      maxY > minY && minY < longRows.rows.height
      ? longRows.ensureRows(
        from: minY, to: maxY, viewTop: viewTop, keeping: kept, text: lineText(at: range.location),
        line: self) : 0
    let lower = min(minY, near?.lowerBound ?? minY)
    let upper = max(maxY, near?.upperBound ?? maxY)
    let shown = longRows.rows.linesStartingAt(max(lower + shift, 0), until: upper + shift)
    return (shown.filter { longRows.isLaidOut($0.data) }, shift)
  }

  /// Where a long line's rows are read when a range of it is measured or drawn, from the line's
  /// top: those in view, broken and typeset if they aren't yet, and those near it already laid out.
  /// The layout pass breaks only the rows in view, and work between frames those near it, keeping
  /// the view on its text: breaking them here would move the rows below away from their views.
  public struct RowsNearView {
    public let inView: ClosedRange<CGFloat>
    public let near: ClosedRange<CGFloat>
  }

  /// The fragments that hold any of `relativeRange`, in offsets from the line's start, broken and
  /// typeset. A long line's are limited to those in and near the view.
  public func fragments(
    overlapping relativeRange: NSRange, in range: NSRange, near view: RowsNearView
  ) -> [TextLineStorage<LineFragment>.TextLinePosition] {
    guard let longRows else {
      return Array(typesetter.lineFragments.linesInRange(relativeRange))
    }
    // A caret's row alone, not every row near the view: after a jump, those are laid out between
    // frames.
    if relativeRange.length == 0, relativeRange.location < longRows.length {
      let y = longRows.y(ofOffset: relativeRange.location)
      guard view.near.contains(y) else { return [] }
      let row =
        view.inView.contains(y)
        ? fragment(atOffset: relativeRange.location, in: range)
        : longRows.rows.getLine(atOffset: relativeRange.location).flatMap {
          longRows.isLaidOut($0.data) ? $0 : nil
        }
      guard let row, view.near.contains(row.yPos) else { return [] }
      return [row]
    }
    return fragments(
      from: view.inView.lowerBound, to: view.inView.upperBound, near: view.near, in: range
    ).fragments.filter {
      NSIntersectionRange($0.range, relativeRange).length > 0
        || (relativeRange.length == 0 && NSLocationInRange(relativeRange.location, $0.range))
    }
  }

  /// Breaks a long line's rows from its start until `done` says so or they are all broken.
  func settle(in range: NSRange, until done: () -> Bool) {
    longRows?.advanceFrontier(text: lineText(at: range.location), until: done)
  }

  /// Whether `position` is the line's last fragment.
  public func isLastFragment(_ position: TextLineStorage<LineFragment>.TextLinePosition) -> Bool {
    position.range.max >= lineFragments.length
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
