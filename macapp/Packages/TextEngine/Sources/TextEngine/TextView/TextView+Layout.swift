//
//  TextView+Layout.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 6/15/24.
//

import Foundation

extension TextView {
  override public func layout() {
    super.layout()
    layoutManager.layoutLines()
    // Rows laid out at a new width, or a new font or line height, moved (#894).
    if layoutManager.takeRowsChanged() { postAccessibilityLayoutChanged() }
    selectionManager.updateSelectionViews(skipTimerReset: true)
    // A selection's fill covers a long line's rows only near the view when it is drawn, and AppKit
    // keeps what it drew past the view ahead of a scroll: rows shown since then need it drawn.
    if layoutManager.showedNewLongRows {
      layoutManager.showedNewLongRows = false
      if selectionManager.textSelections.contains(where: { !$0.range.isEmpty }) {
        setNeedsDisplay(visibleRect)
      }
    }
  }

  open override class var isCompatibleWithResponsiveScrolling: Bool {
    true
  }

  open override func prepareContent(in rect: NSRect) {
    needsLayout = true
    super.prepareContent(in: rect)
  }

  override public func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    if isSelectable {
      selectionManager.drawSelections(in: dirtyRect)
    }
    emphasisManager?.updateLayerBackgrounds()
  }

  override open var isFlipped: Bool {
    true
  }

  override public var visibleRect: NSRect {
    if let scrollView {
      // What the scroll view shows, its top inset included: the text scrolls through that space,
      // and nothing covers it. Upstream counted it out, as under a toolbar, which left the row at
      // the top with no selection fill or current-line highlight once the text had scrolled.
      return scrollView.documentVisibleRect.pixelAligned
    } else if window == nil {
      // Nothing shows yet. AppKit would give the whole bounds, and a view made before it is put in
      // its scroll view would lay out every line of the file.
      return .zero
    } else {
      return super.visibleRect
    }
  }

  public var visibleTextRange: NSRange? {
    let minY = max(visibleRect.minY, 0)
    let maxY = min(visibleRect.maxY, layoutManager.estimatedHeight())
    guard let minYLine = layoutManager.textLineForPosition(minY),
      let maxYLine = layoutManager.textLineForPosition(maxY)
    else {
      return nil
    }
    return NSRange(
      location: minYLine.range.location,
      length: (maxYLine.range.location - minYLine.range.location) + maxYLine.range.length
    )
  }

  public func updatedViewport(_ newRect: CGRect) {
    if !updateFrameIfNeeded() {
      layoutManager.layoutLines()
    }
    // A row is drawn once in view, and with wrap off only the part in view: a scroll may need more.
    for view in layoutManager.viewReuseQueue.usedViews.values { view.showPartInView() }
    inputContext?.invalidateCharacterCoordinates()
  }

  /// Updates the view's frame if needed depending on wrapping lines, a new maximum width, or changed available size.
  /// - Returns: Whether or not the view was updated.
  @discardableResult
  public func updateFrameIfNeeded() -> Bool {
    var availableSize = scrollView?.contentSize ?? .zero
    availableSize.height -=
      (scrollView?.contentInsets.top ?? 0) + (scrollView?.contentInsets.bottom ?? 0)

    let extraHeight = availableSize.height * overscrollAmount
    let newHeight = max(layoutManager.estimatedHeight() + extraHeight, availableSize.height, 0)
    let newWidth = layoutManager.estimatedWidth()

    var didUpdate = false

    if newHeight >= availableSize.height && frame.size.height != newHeight {
      frame.size.height = newHeight
      // No need to update layout after height adjustment
    }

    if wrapLines && frame.size.width != availableSize.width {
      frame.size.width = availableSize.width
      didUpdate = true
    } else if !wrapLines && frame.size.width != max(newWidth, availableSize.width) {
      // With wrap off a line's layout doesn't depend on the view's width, so a wider document
      // (every keystroke in the widest line) needs no new layout of the lines on screen.
      frame.size.width = max(newWidth, availableSize.width)
    }

    if didUpdate {
      needsLayout = true
      needsDisplay = true
      layoutManager.setNeedsLayout()
    }

    if isSelectable {
      selectionManager?.updateSelectionViews()
    }

    return didUpdate
  }
}
