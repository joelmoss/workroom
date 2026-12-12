//
//  TextSelectionManager.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 7/17/23.
//

import AppKit

public protocol TextSelectionManagerDelegate: AnyObject {
  var visibleTextRange: NSRange? { get }

  func setNeedsDisplay()
  func estimatedLineHeight() -> CGFloat
}

/// Manages an array of text selections representing cursors (0-length ranges) and selections (>0-length ranges).
///
/// Draws selections using a draw method similar to the `TextLayoutManager` class, and adds cursor views when
/// appropriate.
public class TextSelectionManager: NSObject {
  // MARK: - Properties

  // swiftlint:disable:next line_length
  public static let selectionChangedNotification: Notification.Name = Notification.Name(
    "com.CodeEdit.TextSelectionManager.TextSelectionChangedNotification")

  public var insertionPointColor: NSColor = NSColor.labelColor {
    didSet {
      for cursorView in textSelections.compactMap({ $0.view as? CursorView }) {
        cursorView.color = insertionPointColor
      }
    }
  }
  /// The caret's shape. The system caret (`useSystemCursor`) is always a bar.
  public var caretShape: CaretShape = .bar {
    didSet { if caretShape != oldValue { updateSelectionViews(force: true) } }
  }
  /// The colour a block caret draws the character it covers in: the text's background, so the
  /// character reads as it does in a terminal.
  public var caretTextColor: NSColor = .textBackgroundColor {
    didSet { if caretTextColor != oldValue { updateSelectionViews(force: true) } }
  }
  /// Whether the caret blinks; when not, it stays shown.
  public var caretBlinks: Bool {
    get { cursorTimer.blinks }
    set {
      guard newValue != cursorTimer.blinks else { return }
      cursorTimer.blinks = newValue
      if textView?.isFirstResponder ?? false { cursorTimer.resetTimer() }
    }
  }
  public var highlightSelectedLine: Bool = true
  public var selectedLineBackgroundColor: NSColor = NSColor.selectedTextBackgroundColor
    .withSystemEffect(.disabled)
  public var selectionBackgroundColor: NSColor = NSColor.selectedTextBackgroundColor
  public var useSystemCursor: Bool = false {
    didSet {
      updateSelectionViews()
    }
  }

  /// Determines how far inset to draw selection content.
  public var edgeInsets: HorizontalEdgeInsets = .zero {
    didSet {
      delegate?.setNeedsDisplay()
    }
  }

  internal(set) public var textSelections: [TextSelection] = []
  weak var layoutManager: TextLayoutManager?
  weak var textStorage: NSTextStorage?
  weak var textView: TextView?
  weak var delegate: TextSelectionManagerDelegate?
  var cursorTimer: CursorTimer

  public init(
    layoutManager: TextLayoutManager,
    textStorage: NSTextStorage,
    textView: TextView?,
    delegate: TextSelectionManagerDelegate?,
    useSystemCursor: Bool = false
  ) {
    self.layoutManager = layoutManager
    self.textStorage = textStorage
    self.textView = textView
    self.delegate = delegate
    self.cursorTimer = CursorTimer()
    super.init()
    textSelections = []
    updateSelectionViews()
  }

  // MARK: - Selected Ranges

  /// Set the selected ranges to a single range. Overrides any existing selections.
  /// - Parameter range: The range to set.
  public func setSelectedRange(_ range: NSRange) {
    for textSelection in textSelections {
      textSelection.view?.removeFromSuperview()
    }
    let selection = TextSelection(range: range)
    selection.suggestedXPos = layoutManager?.rectForOffset(range.location)?.minX
    textSelections = [selection]
    updateSelectionViews()
    postSelectionChanged()
    // As `setSelectedRanges` does: a view without focus moves no caret view, so nothing else
    // draws its current line where the caret now is.
    delegate?.setNeedsDisplay()
  }

  /// Tells accessibility clients of a change to an element; a test records it instead.
  nonisolated(unsafe) static var postAccessibility: (Any, NSAccessibility.Notification) -> Void = {
    NSAccessibility.post(element: $0, notification: $1)
  }

  /// The selection changed: tells the text view's observers, and a screen reader, as NSTextView
  /// does (upstream told only the observers, so VoiceOver didn't hear the caret move).
  func postSelectionChanged() {
    NotificationCenter.default.post(
      Notification(name: Self.selectionChangedNotification, object: self))
    if let delegate {
      Self.postAccessibility(delegate, .selectedTextChanged)
    }
  }

  /// Set the selected ranges to new ranges. Overrides any existing selections.
  /// - Parameter range: The selected ranges to set.
  public func setSelectedRanges(_ ranges: [NSRange]) {
    let oldRanges = textSelections.map(\.range)

    for textSelection in textSelections {
      textSelection.view?.removeFromSuperview()
    }
    // Remove duplicates, invalid ranges, update suggested X position.
    textSelections = Set(ranges)
      .filter {
        (0...(textStorage?.length ?? 0)).contains($0.location)
          && (0...(textStorage?.length ?? 0)).contains($0.max)
      }
      .sorted(by: { $0.location < $1.location })
      .map {
        let selection = TextSelection(range: $0)
        selection.suggestedXPos = layoutManager?.rectForOffset($0.location)?.minX
        return selection
      }
    updateSelectionViews()
    delegate?.setNeedsDisplay()

    if oldRanges != textSelections.map(\.range) {
      postSelectionChanged()
    }
  }

  /// Append a new selected range to the existing ones.
  /// - Parameter range: The new range to add.
  public func addSelectedRange(_ range: NSRange) {
    let newTextSelection = TextSelection(range: range)
    var didHandle = false
    for textSelection in textSelections {
      if textSelection.range == newTextSelection.range {
        // Duplicate range, ignore
        return
      } else if (range.length > 0 && textSelection.range.intersection(range) != nil)
        || textSelection.range.max == range.location
      {
        // Range intersects existing range, modify this range to be the union of both and don't add the new
        // selection
        textSelection.range = textSelection.range.union(range)
        didHandle = true
      }
    }
    if !didHandle {
      textSelections.append(newTextSelection)
      textSelections.sort(by: { $0.range.location < $1.range.location })
    }

    updateSelectionViews()
    postSelectionChanged()
    delegate?.setNeedsDisplay()
  }

  // MARK: - Selection Views

  /// Update all selection cursors. Placing them in the correct position for each text selection and
  /// optionally reseting the blink timer.
  func updateSelectionViews(force: Bool = false, skipTimerReset: Bool = false) {
    guard textView?.isFirstResponder ?? false else { return }
    var didUpdate: Bool = false

    // Read-only text draws its caret too: it shows where the selection is, and a caret moved is
    // what draws the view again, its current line with it.
    for textSelection in textSelections {
      if textSelection.range.isEmpty {
        didUpdate = didUpdate || repositionCursorSelection(textSelection: textSelection)
      } else if !textSelection.range.isEmpty && textSelection.view != nil {
        textSelection.view?.removeFromSuperview()
        textSelection.view = nil
        didUpdate = true
      }
    }

    if didUpdate || force {
      delegate?.setNeedsDisplay()
      if !skipTimerReset {
        cursorTimer.resetTimer()
        resetSystemCursorTimers()
      }
    }
  }

  private func repositionCursorSelection(textSelection: TextSelection) -> Bool {
    let offset = textSelection.range.location
    guard let cursorRect = layoutManager?.rectForOffset(offset) else {
      return false
    }

    if useSystemCursor, #available(macOS 14.0, *) {
      // macOS changes the system cursor's origin and height by about 0.5, so an approximate
      // equals avoids extra updates.
      let doesViewNeedReposition =
        !textSelection.boundingRect.origin.approxEqual(cursorRect.origin)
        || !textSelection.boundingRect.height.approxEqual(layoutManager?.estimateLineHeight() ?? 0)
      guard textSelection.view == nil || doesViewNeedReposition else { return false }
      let cursorView: NSView
      if let existingCursorView = textSelection.view {
        cursorView = existingCursorView
      } else {
        let systemCursorView = NSTextInsertionIndicator(frame: .zero)
        systemCursorView.displayMode = .automatic
        cursorView = systemCursorView
        textView?.addSubview(cursorView, positioned: .above, relativeTo: nil)
      }
      cursorView.frame.origin = cursorRect.origin
      cursorView.frame.size.height = cursorRect.height
      textSelection.view = cursorView
      textSelection.boundingRect = cursorView.frame
      return true
    }

    let caret = caretGeometry(at: offset, row: cursorRect)
    let cursorView: CursorView
    var placed = false
    if let existing = textSelection.view as? CursorView {
      cursorView = existing
    } else {
      textSelection.view?.removeFromSuperview()
      cursorView = CursorView(color: insertionPointColor)
      cursorTimer.register(cursorView)
      textView?.addSubview(cursorView, positioned: .above, relativeTo: nil)
      textSelection.view = cursorView
      placed = true
    }
    cursorView.shape = caretShape
    cursorView.glyph = caret.glyph
    cursorView.glyphOrigin = caret.glyphOrigin
    if cursorView.frame != caret.frame {
      cursorView.frame = caret.frame
      placed = true
    }
    // Its whole row, not only the caret: scrolling to the caret shows the row's spacing too.
    textSelection.boundingRect = CGRect(
      x: caret.frame.minX, y: cursorRect.minY, width: caret.frame.width,
      height: cursorRect.height)
    return placed
  }

  /// Where a caret at `offset` goes in its row `row`: as tall as the text, centred in the row as
  /// the text is, and a bar's width or, for the other shapes, the character's (a "0"'s where there
  /// is none), on whole points so its edges are sharp. For a block, the character it covers too,
  /// and where its row draws it.
  private func caretGeometry(at offset: Int, row: CGRect) -> (
    frame: CGRect, glyphOrigin: CGPoint, glyph: NSAttributedString?
  ) {
    let font = textView?.font ?? .systemFont(ofSize: NSFont.systemFontSize)
    let fragment = layoutManager?.textLineForOffset(offset).flatMap { line in
      line.data.fragment(atOffset: offset - line.range.location, in: line.range)?.data
    }
    let multiplier = max(layoutManager?.lineHeightMultiplier ?? 1, 0.01)
    let height = fragment?.height ?? row.height / multiplier
    let descent = fragment?.descent ?? -font.descender
    let width: CGFloat
    if caretShape == .bar {
      width = CaretMetrics.lineWidth
    } else if row.width > 0 {
      width = row.width
    } else {
      width = CaretMetrics(font: font).characterWidth
    }
    // On the screen's pixels, as a row's view is (`LineFragmentView.onPixels`).
    let scale = textView?.window?.backingScaleFactor ?? 2
    func onPixels(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
    let inset = (row.height - height) / 2
    // A row shorter than its text (a line height under 1) clips the caret to the row, as a
    // terminal does its cell's: it never covers the lines above and below.
    let top = onPixels(row.minY + max(inset, 0))
    let bottom = onPixels(row.minY + min(inset + height, row.height))
    let left = onPixels(row.minX)
    let frame = CGRect(
      x: left, y: top, width: onPixels(row.minX + width) - left, height: bottom - top)
    // A row draws its text's baseline a whole number of points down from its view's top
    // (`LineFragmentRenderer`), and each character at its own x.
    let baseline = onPixels(row.minY) + (height - descent + inset).rounded()
    let origin = CGPoint(x: row.minX - frame.minX, y: baseline - frame.minY)
    return (frame, origin, caretShape == .block ? coveredGlyph(at: offset) : nil)
  }

  /// The character at `offset`, in its font and `caretTextColor`; nil at a line's end.
  private func coveredGlyph(at offset: Int) -> NSAttributedString? {
    guard let textStorage, offset < textStorage.length else { return nil }
    let string = textStorage.text
    let range = string.rangeOfComposedCharacterSequence(at: offset)
    let character = string.substring(with: range)
    guard character.rangeOfCharacter(from: .newlines) == nil else { return nil }
    let font = textStorage.attribute(.font, at: offset, effectiveRange: nil) as? NSFont
    return NSAttributedString(
      string: character,
      attributes: [
        .font: font ?? textView?.font ?? .systemFont(ofSize: NSFont.systemFontSize),
        .foregroundColor: caretTextColor,
      ])
  }

  private func resetSystemCursorTimers() {
    guard #available(macOS 14, *) else { return }
    for cursorView in textSelections.compactMap({ $0.view as? NSTextInsertionIndicator }) {
      let frame = cursorView.frame
      cursorView.frame = .zero
      cursorView.frame = frame
    }
  }

  /// Get the height for a cursor placed at the beginning of the given range.
  /// - Parameter range: The range the cursor is at.
  /// - Returns: The height the cursor should be to match the text at that location.
  fileprivate func heightForCursorAt(_ range: NSRange) -> CGFloat? {
    guard let selectedLine = layoutManager?.textLineForOffset(range.location) else {
      return layoutManager?.estimateLineHeight()
    }
    return selectedLine
      .data
      .fragment(atOffset: range.location - selectedLine.range.location, in: selectedLine.range)?
      .height
      ?? layoutManager?.estimateLineHeight()
  }

  /// Removes all cursor views and stops the cursor blink timer.
  func removeCursors() {
    cursorTimer.stopTimer()
    for textSelection in textSelections {
      textSelection.view?.removeFromSuperview()
      // Gone, so the view's next focus adds a new one: kept, its frame unchanged, it was never
      // added back, and the caret stayed hidden until the selection moved.
      textSelection.view = nil
    }
  }
}
