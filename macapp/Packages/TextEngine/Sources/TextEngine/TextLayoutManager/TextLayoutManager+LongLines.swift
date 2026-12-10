import AppKit

/// Settling long lines (#893). A long line's rows near the view are broken first, from wherever the
/// view is: those after a jump are right from where the jump landed, but break the text there
/// from a place that may not be a row's start. Between frames the rows are broken from the line's
/// start, a few milliseconds at a time, until the rows in view are the whole line's rows. The view
/// stays on the row at its top as they are.
extension TextLayoutManager {
  /// How long one settling step may run, between frames.
  static let settleStep: TimeInterval = 0.004
  /// How far down the view one settling step breaks rows again, at most: about eight rows.
  static let settleHeightInView: CGFloat = 120

  /// Has the work between frames done, a step at a time, if there is any: settling the long lines
  /// in view, then drawing ahead the rows in view.
  func scheduleStepBetweenFrames() {
    guard worksBetweenFrames, !isStepScheduled, hasWorkBetweenFrames else { return }
    isStepScheduled = true
    // Common modes: a scroller drag tracks events in its own mode, and the rows it brings near
    // need laying out then too.
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      guard let self else { return }
      isStepScheduled = false
      guard worksBetweenFrames else { return }
      let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(Self.settleStep * 1e9)
      stepBetweenFrames { DispatchTime.now().uptimeNanoseconds >= deadline }
      scheduleStepBetweenFrames()
    }
  }

  /// Whether laying out ahead, settling or drawing ahead is left to do between frames.
  public var hasWorkBetweenFrames: Bool {
    nextRowsToLayOutAhead() != nil || hasUnsettledLinesInView || hasRowsToDrawAhead
  }

  /// One step of the work between frames, until `done` says so: laying out the rows a scroll may
  /// bring near, then settling the long lines in view, then drawing ahead the rows in view.
  public func stepBetweenFrames(until done: () -> Bool) {
    if nextRowsToLayOutAhead() != nil {
      layOutAheadOneStep(until: done)
    } else if hasUnsettledLinesInView {
      settleOneStep(until: done)
    } else {
      drawAheadOneStep(until: done)
    }
    delegate?.layoutManagerDidLayOutLines()
  }

  // MARK: - Laying out ahead

  /// How far past the layout padding, above and below the view, a long line's rows are broken and
  /// typeset between frames: about a screen. Rows broken from far off (settling) aren't typeset,
  /// and a scroll frame typeset those it brought into the padding: with wrap off, twenty rows of
  /// 512 characters, 4 ms of it.
  public static let aheadHeight: CGFloat = 900

  /// The rows of a long line near the view to lay out next, from the line's top: those nearest
  /// the view below it, then above it, a few at a time. Nil when all are laid out.
  private func nextRowsToLayOutAhead()
    -> (position: TextLineStorage<TextLine>.TextLinePosition, minY: CGFloat, maxY: CGFloat)?
  {
    guard !isInTransaction, let visible = delegate?.visibleRect else { return nil }
    let reach = verticalLayoutPadding + Self.aheadHeight
    let below = (visible.maxY, visible.maxY + reach)
    let above = (max(visible.minY - reach, 0), visible.minY)
    for (from, to, down) in [(below.0, below.1, true), (above.0, above.1, false)] where to > from {
      let lines = Array(lineStorage.linesStartingAt(from, until: to))
      for position in down ? lines : lines.reversed() {
        guard let rows = position.data.longRows else { continue }
        let lineFrom = max(from - position.yPos, 0)
        let lineTo = min(to - position.yPos, rows.rows.height)
        guard lineTo > lineFrom else { continue }
        let inReach = Array(rows.rows.linesStartingAt(lineFrom, until: lineTo))
        let unready = { (row: TextLineStorage<LineFragment>.TextLinePosition) in
          !rows.isLaidOut(row.data)
        }
        if down, let row = inReach.first(where: unready) {
          let minY = max(row.yPos, lineFrom)
          return (position, minY, min(minY + Self.settleHeightInView, lineTo))
        }
        if !down, let row = inReach.last(where: unready) {
          let maxY = min(row.yPos + row.height, lineTo)
          return (position, max(maxY - Self.settleHeightInView, lineFrom), maxY)
        }
      }
    }
    return nil
  }

  /// Breaks and typesets the rows a scroll may bring near the view, a few at a time, until `done`
  /// says so.
  func layOutAheadOneStep(until done: () -> Bool) {
    var last: (Int, CGFloat, CGFloat, Int)?
    while !done(), let next = nextRowsToLayOutAhead(), let rows = next.position.data.longRows {
      // Rows that won't lay out (none should) would never finish.
      let this = (next.position.range.location, next.minY, next.maxY, rows.frontier)
      if let last, last == this { break }
      last = this
      keepingTheViewOnItsText(in: next.position) { _ in
        if rows.frontier < rows.length,
          let atFrontier = rows.rows.getLine(atOffset: rows.frontier), atFrontier.data.isEstimate,
          atFrontier.yPos < next.maxY, atFrontier.yPos + atFrontier.height > next.minY,
          rows.offset(atY: next.maxY) - rows.frontier <= rows.exactReach
        {
          // Broken from the frontier, as laying out the rows there would, but until `done`: that
          // can be thousands of rows' worth before them.
          next.position.data.settle(in: next.position.range) {
            done() || rows.y(ofOffset: rows.frontier) >= next.maxY
          }
        } else {
          _ = next.position.data.fragments(
            from: next.minY, to: next.maxY, in: next.position.range)
        }
      }
    }
    layoutView?.needsLayout = true
  }

  /// A long line's rows from `minY` to `maxY` in it, all broken (a column selection reads each),
  /// with the view kept on its text and the line as tall as its rows.
  func rowsBroken(
    in position: TextLineStorage<TextLine>.TextLinePosition, from minY: CGFloat, to maxY: CGFloat
  ) -> [TextLineStorage<LineFragment>.TextLinePosition] {
    var rows: [TextLineStorage<LineFragment>.TextLinePosition] = []
    keepingTheViewOnItsText(in: position) { _ in
      rows = position.data.fragments(from: minY, to: maxY, in: position.range).fragments
    }
    return rows
  }

  /// Does `work` on a long line's rows, given where the view's top is in the line, then keeps the
  /// text there where it was, and the line as tall as its rows.
  private func keepingTheViewOnItsText(
    in position: TextLineStorage<TextLine>.TextLinePosition, _ work: (_ top: CGFloat) -> Void
  ) {
    guard let rows = position.data.longRows, let visible = delegate?.visibleRect else { return }
    let top = visible.minY - position.yPos
    let height = rows.rows.height
    // With the view's top past the line's end, the text there moves by all the line's change.
    let isAbove = top >= height
    let anchor = top > 0 && !isAbove ? rows.offset(atY: top) : 0
    let anchorY = rows.y(ofOffset: anchor)
    work(top)
    if rows.rows.height != height {
      lineStorage.update(
        atOffset: position.range.location, delta: 0, deltaHeight: rows.rows.height - height)
      delegate?.layoutManagerHeightDidUpdate(newHeight: lineStorage.height)
    }
    let shift = isAbove ? rows.rows.height - height : rows.y(ofOffset: anchor) - anchorY
    if top > 0, shift != 0 { delegate?.layoutManagerYAdjustment(shift) }
  }

  /// Whether a row in view has tiles to draw for a sideways scroll to find (wrap off).
  var hasRowsToDrawAhead: Bool {
    !isInTransaction && viewReuseQueue.usedViews.values.contains { $0.hasTilesToDrawAhead }
  }

  /// Draws ahead the rows in view, a row at a time, until `done` says so.
  func drawAheadOneStep(until done: () -> Bool) {
    guard !isInTransaction else { return }
    for view in viewReuseQueue.usedViews.values where view.hasTilesToDrawAhead {
      guard !done() else { break }
      view.drawAhead()
    }
  }

  /// Breaks the rows of the long lines in view from their starts until `done` says so, or until
  /// they are all broken.
  public func settleLongLines(until done: () -> Bool = { false }) {
    var frontiers = unsettledLinesInView().map { $0.data.longRows?.frontier ?? 0 }
    while !done(), !frontiers.isEmpty {
      settleOneStep(until: done)
      let now = unsettledLinesInView().map { $0.data.longRows?.frontier ?? 0 }
      // A step that breaks nothing would never finish.
      guard now != frontiers else { break }
      frontiers = now
    }
  }

  /// One step of settling, as between two frames: a few rows in view at most, each drawn again in
  /// the frame after it.
  func settleOneStep(until done: () -> Bool) {
    guard !isInTransaction else { return }
    for position in unsettledLinesInView() {
      guard !done() else { break }
      settle(position, until: done)
    }
  }

  /// Whether a long line in view still has rows to break there.
  var hasUnsettledLinesInView: Bool { !unsettledLinesInView().isEmpty }

  private func unsettledLinesInView() -> [TextLineStorage<TextLine>.TextLinePosition] {
    guard let visible = delegate?.visibleRect else { return [] }
    return lineStorage.linesStartingAt(visible.minY, until: visible.maxY).filter {
      guard let rows = $0.data.longRows else { return false }
      return rows.frontier < settledEnd(of: $0, rows: rows, visible: visible)
    }
  }

  /// How far a long line's rows are broken from its start when it is settled: past the rows in
  /// view and the layout padding below it, which the layout pass shows as they are. Those below
  /// are broken from there as they come near.
  private func settledEnd(
    of position: TextLineStorage<TextLine>.TextLinePosition, rows: LongLineRows, visible: NSRect
  ) -> Int {
    let y = visible.maxY + verticalLayoutPadding - position.yPos
    guard let last = rows.rows.getLine(atPosition: y) else {
      return rows.length
    }
    return min(last.range.max, rows.length)
  }

  private func settle(
    _ position: TextLineStorage<TextLine>.TextLinePosition, until done: () -> Bool
  ) {
    guard let rows = position.data.longRows, let visible = delegate?.visibleRect else { return }
    let end = settledEnd(of: position, rows: rows, visible: visible)
    // The row at the view's top stays there.
    keepingTheViewOnItsText(in: position) { top in
      // Each row broken again in view is drawn again in this step's frame: a few at a time.
      var inViewFrom: CGFloat?
      position.data.settle(in: position.range) {
        if done() || rows.frontier >= end { return true }
        let y = rows.y(ofOffset: rows.frontier)
        guard y >= top else { return false }
        if inViewFrom == nil { inViewFrom = y }
        return y - (inViewFrom ?? y) >= Self.settleHeightInView
      }
    }
    layoutView?.needsLayout = true
  }
}
