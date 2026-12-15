//
//  TextLayoutManager.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 6/21/23.
//

import AppKit
import Foundation

/// The text layout manager manages laying out lines in a code document.
public class TextLayoutManager: NSObject {
  // MARK: - Public Properties

  public weak var delegate: TextLayoutManagerDelegate?
  public var lineHeightMultiplier: CGFloat {
    didSet {
      setNeedsLayout()
    }
  }
  public var wrapLines: Bool {
    didSet {
      setNeedsLayout()
    }
  }
  public var detectedLineEnding: LineEnding = .lineFeed
  /// The edge insets to inset all text layout with.
  public var edgeInsets: HorizontalEdgeInsets = .zero {
    didSet {
      delegate?.layoutManagerMaxWidthDidChange(newWidth: maxLineWidth + edgeInsets.horizontal)
      setNeedsLayout()
    }
  }

  /// The number of lines in the document
  public var lineCount: Int {
    lineStorage.count
  }

  /// The strategy to use when breaking lines. Defaults to ``LineBreakStrategy/word``.
  public var lineBreakStrategy: LineBreakStrategy = .word {
    didSet {
      setNeedsLayout()
    }
  }

  /// The amount of extra vertical padding used to lay out lines in before they come into view.
  ///
  /// This solves a small problem with layout performance, if you're seeing layout lagging behind while scrolling,
  /// adjusting this value higher may help fix that.
  /// Defaults to `350`.
  public var verticalLayoutPadding: CGFloat = 350 {
    didSet {
      setNeedsLayout()
    }
  }

  public weak var renderDelegate: TextLayoutManagerRenderDelegate? {
    didSet {
      // Rebuild using potentially overridden behavior.
      _estimateLineHeight = nil
      // Fragment views made for the old delegate would otherwise be reused under the new one.
      removeFragmentViews()
      lineStorage.removeAll()
      lineWidths.removeAll()
      prepareTextLines()
    }
  }

  public let attachments: TextAttachmentManager = TextAttachmentManager()

  /// Syntax colour, looked up while lines draw; it never enters the text storage (ADR 0087).
  public private(set) lazy var colourTable = ColourTable(layoutManager: self)

  public weak var invisibleCharacterDelegate: InvisibleCharactersDelegate? {
    didSet {
      lineFragmentRenderer.invisibleCharacterDelegate = invisibleCharacterDelegate
      layoutView?.needsDisplay = true
    }
  }

  // MARK: - Internal

  weak var textStorage: NSTextStorage?
  public var lineStorage: TextLineStorage<TextLine> = TextLineStorage()
  var markedTextManager: MarkedTextManager = MarkedTextManager()
  /// The rows accessibility counts lines in (#894).
  let accessibilityRows = AccessibilityRows()
  let viewReuseQueue: ViewReuseQueue<LineFragmentView, LineFragment.ID> = ViewReuseQueue()
  let lineFragmentRenderer: LineFragmentRenderer

  package var visibleLineIds: Set<TextLine.ID> = []
  /// Used to force a complete re-layout using `setNeedsLayout`
  package var needsLayout: Bool = false
  /// Whether a step of the work between frames is waiting for the run loop.
  var isStepScheduled = false
  /// Whether long lines in view settle, and rows draw ahead, between frames on their own. The
  /// performance bench turns it off to time that work apart from the frames, and tests that
  /// count what a frame draws.
  var worksBetweenFrames = true
  /// Whether layout gave rows of a long line views since the text view last drew: a selection's
  /// fill, which the text view draws, wasn't drawn where they are (``TextView/layout()``).
  var showedNewLongRows = false

  package var transactionCounter: Int = 0
  public var isInTransaction: Bool {
    transactionCounter > 0
  }

  /// Guard variable for an assertion check in debug builds.
  /// Ensures that layout calls are not overlapping, potentially causing layout issues.
  var layoutLock: NSLock = NSLock()

  weak var layoutView: NSView?

  /// The widths of the lines laid out, and of the lines they replaced, minus the lines deleted.
  var lineWidths = LineWidths()

  /// How an edit brings the lines up to date. A test picks one to hold the other to it.
  enum LineEditing {
    /// One at a time for an edit to a few lines, by building the tree again for many.
    case cheapest
    case oneAtATime
    case rebuild
  }

  var lineEditing = LineEditing.cheapest

  /// The calculated maximum width of all laid out lines: ``lineWidths``' widest, set by each layout
  /// pass.
  /// - Note: This does not indicate *the* maximum width of the text view if all lines have not been laid out.
  ///         This will be updated if it comes across a wider line.
  var maxLineWidth: CGFloat = 0 {
    didSet {
      delegate?.layoutManagerMaxWidthDidChange(newWidth: maxLineWidth + edgeInsets.horizontal)
    }
  }

  /// The maximum width available to lay out lines in, used to determine how much space is available for laying out
  /// lines. Evals to `.greatestFiniteMagnitude` when ``wrapLines`` is `false`.
  public var maxLineLayoutWidth: CGFloat {
    wrapLines ? wrapLinesWidth : .greatestFiniteMagnitude
  }

  /// The width of the space available to draw text fragments when wrapping lines.
  public var wrapLinesWidth: CGFloat {
    (delegate?.textViewportSize().width ?? .greatestFiniteMagnitude) - edgeInsets.horizontal
  }

  // MARK: - Init

  /// Initialize a text layout manager and prepare it for use.
  /// - Parameters:
  ///   - textStorage: The text storage object to use as a data source.
  ///   - lineHeightMultiplier: The multiplier to use for line heights.
  ///   - wrapLines: Set to true to wrap lines to the visible editor width.
  ///   - textView: The view to layout text fragments in.
  ///   - delegate: A delegate for the layout manager.
  public init(
    textStorage: NSTextStorage,
    lineHeightMultiplier: CGFloat,
    wrapLines: Bool,
    textView: NSView,
    delegate: TextLayoutManagerDelegate?,
    renderDelegate: TextLayoutManagerRenderDelegate? = nil,
    invisibleCharacterDelegate: InvisibleCharactersDelegate? = nil
  ) {
    self.textStorage = textStorage
    self.lineHeightMultiplier = lineHeightMultiplier
    self.wrapLines = wrapLines
    self.layoutView = textView
    self.delegate = delegate
    self.renderDelegate = renderDelegate
    self.lineFragmentRenderer = LineFragmentRenderer(
      textStorage: textStorage,
      invisibleCharacterDelegate: invisibleCharacterDelegate
    )
    self.invisibleCharacterDelegate = invisibleCharacterDelegate
    super.init()
    lineFragmentRenderer.colourTable = colourTable
    prepareTextLines()
    attachments.layoutManager = self
  }

  /// Prepares the layout manager for use.
  /// Parses the text storage object into lines and builds the `lineStorage` object from those lines.
  func prepareTextLines() {
    guard lineStorage.count == 0, let textStorage else { return }
    #if DEBUG
      // Grab some performance information if debugging.
      var info = mach_timebase_info()
      guard mach_timebase_info(&info) == KERN_SUCCESS else { return }
      let start = mach_absolute_time()
    #endif

    lineStorage.buildFromTextStorage(textStorage, estimatedLineHeight: estimateLineHeight())
    refreshLineEnding()

    #if DEBUG
      let end = mach_absolute_time()
      let elapsed = end - start
      let nanos = elapsed * UInt64(info.numer) / UInt64(info.denom)
      let sec = TimeInterval(nanos) / TimeInterval(NSEC_PER_SEC)
      // This used to be logged every time. However we're now confident enough in the performance of this method
      // that it's not useful to log it anymore unless it's an odd number. Taking ~500ms for a >500k loc file
      // is normal. More than 1s for any document is not normal.
      if sec >= 1 {
        logger.warning("TextLayoutManager built in: \(sec, privacy: .public)s")
      }
    #endif
  }

  /// A disk reload can change the convention without replacing the storage or rebuilding
  /// the whole index. Sample the updated lines just as we would when opening the file.
  public func refreshLineEnding() {
    guard let textStorage else { return }
    detectedLineEnding = LineEnding.detectLineEnding(
      lineStorage: lineStorage, textStorage: textStorage)
  }

  /// The typing attributes' font changed: estimate a line's height again, and build every line
  /// again at it, since a line not laid out keeps its estimate.
  func resetForNewFont() {
    forgetLineHeightEstimate()
    reset()
  }

  /// Breaks the line holding `offset` into rows at the current font and width, without laying out
  /// its views, and makes it as tall as they are: ``rectForOffset(_:)`` then finds the row the
  /// offset is on, not only the line's top (#895: a zoom keeps the row at the view's top there).
  func prepareLine(containingOffset offset: Int) {
    guard let textStorage, let position = lineStorage.getLine(atOffset: offset) else { return }
    let displayData = TextLine.DisplayData(
      maxWidth: maxLineLayoutWidth, lineHeightMultiplier: lineHeightMultiplier,
      estimatedLineHeight: estimateLineHeight(), breakStrategy: lineBreakStrategy)
    let markedRanges = markedTextManager.markedRanges(in: position.range)
    let lineAttachments = attachments.getAttachmentsStartingIn(position.range)
    if let renderDelegate {
      renderDelegate.prepareForDisplay(
        textLine: position.data, displayData: displayData, range: position.range,
        stringRef: textStorage, markedRanges: markedRanges, attachments: lineAttachments)
    } else {
      position.data.prepareForDisplay(
        displayData: displayData, range: position.range, stringRef: textStorage,
        markedRanges: markedRanges, attachments: lineAttachments)
    }
    // A line laid out a row at a time breaks its rows near the offset.
    _ = position.data.fragment(atOffset: offset - position.range.location, in: position.range)
    let height = position.data.lineFragments.height
    if height > 0, height != position.height {
      lineStorage.update(
        atOffset: position.range.location, delta: 0, deltaHeight: height - position.height)
    }
  }

  /// The typing attributes' font changed: the next line built is estimated at its height.
  func forgetLineHeightEstimate() {
    _estimateLineHeight = nil
  }

  /// Every fragment view, queued or in use, out of the text view and the queue.
  private func removeFragmentViews() {
    for view in viewReuseQueue.queuedViews + Array(viewReuseQueue.usedViews.values) {
      view.removeFromSuperview()
    }
    viewReuseQueue.queuedViews.removeAll()
    viewReuseQueue.usedViews.removeAll()
  }

  /// Resets the layout manager to an initial state.
  func reset() {
    lineStorage.removeAll()
    visibleLineIds.removeAll()
    // Off screen too: a view dropped from the queue but left in the text view stays drawn, under
    // the rows laid out next (upstream only emptied the queue).
    removeFragmentViews()
    lineWidths.removeAll()
    maxLineWidth = 0
    markedTextManager.removeAll()
    accessibilityRows.removeAll()
    colourTable.lastRun = nil
    lineFragmentRenderer.textStorage = textStorage
    prepareTextLines()
    setNeedsLayout()
  }

  /// Estimates the line height for the current typing attributes.
  /// Takes into account ``TextLayoutManager/lineHeightMultiplier``.
  /// - Returns: The estimated line height.
  public func estimateLineHeight() -> CGFloat {
    if let _estimateLineHeight {
      return _estimateLineHeight
    } else if let estimate = renderDelegate?.estimatedLineHeight() {
      _estimateLineHeight = estimate
      return estimate
    } else {
      let string = NSAttributedString(
        string: "0", attributes: delegate?.layoutManagerTypingAttributes() ?? [:])
      let typesetter = CTTypesetterCreateWithAttributedString(string)
      let ctLine = CTTypesetterCreateLine(typesetter, CFRangeMake(0, 1))
      var ascent: CGFloat = 0
      var descent: CGFloat = 0
      var leading: CGFloat = 0
      CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
      let height = (ascent + descent + leading) * lineHeightMultiplier
      _estimateLineHeight = height
      return height
    }
  }

  /// The last known line height estimate. If  set to `nil`, will be recalculated the next time
  /// ``TextLayoutManager/estimateLineHeight()`` is called.
  private var _estimateLineHeight: CGFloat?

  deinit {
    lineStorage.removeAll()
    layoutView = nil
    delegate = nil
  }
}
