import AppKit
import DesignSystem
import SwiftUI
import SyntaxHighlighting
import TextEngine

/// A file tab's text (#895): the whole file, up to 8 MB, in the text engine (ADR 0087), with line
/// numbers beside it. It shows its file's `FileDocument` and edits it (#896): what is typed here
/// shows in every other view of the file too. Syntax colour comes from `FileTabHighlighter`, for
/// the lines near the view, so it costs the same for any size of file. Find's matches are drawn
/// near the view too, and the current one is scrolled to.
///
/// The font is Settings ▸ Editor's, zoomed by the tab's own ⌘+ and ⌘- (`TerminalTab.fileZoom`),
/// and the text wraps as View ▸ Soft Wrap says for the tab.
struct FileTextView: NSViewRepresentable {
  /// The file's buffer (#896), which every view of the file shows and edits.
  let document: FileDocument
  /// Whether typing changes it: a read-only file tab beeps instead.
  let isEditable: Bool
  /// Settings ▸ Editor: the font, line height, caret and wrapping.
  let typography: EditorTypography
  /// The tab's own ⌘+ and ⌘-, in points on top of the size (`TerminalTab.fileZoom`).
  var zoom: Double = 0
  /// The tab's own View ▸ Soft Wrap; nil follows `typography` (`TerminalTab.softWrapOverride`).
  var softWrapOverride: Bool? = nil
  let tokens: ThemeTokens
  /// The theme's apply count: a re-apply of the same theme still colours the text again.
  let themeGeneration: Int
  /// What VoiceOver calls the text: the file's name.
  let label: String
  @ObservedObject var find: FileFindModel
  /// Only the focused pane draws find's matches (the find model is shared by every pane), and
  /// only while they are in its text: `find.sourceKey` is this.
  let findKey: AnyHashable
  let isFocused: Bool
  /// Where the caret goes, once (#903): Go to File's `path:line`. `onRevealPlaced` hears when it
  /// is there, so the tab can stop asking.
  var reveal: FileReveal? = nil
  var onRevealPlaced: ((FileReveal) -> Void)? = nil
  /// Whether the text takes the keyboard (`TerminalTab.takesKeyboard`): a file just opened to work
  /// on. Taken only while the pane is focused; `onKeyboardTaken` hears it was, so the tab stops
  /// asking.
  var takesKeyboard = false
  var onKeyboardTaken: (() -> Void)? = nil
  /// How the file indents (#900): `.editorconfig`, Settings ▸ Editor, its own lines or its
  /// language, in that order (ADR 0091).
  var indentation: TextIndentation = .tabs(4)
  /// The language's comment markers, for Toggle Comment; nil beeps.
  var commentStyle: CommentStyle? = nil
  var tabID: UUID?

  func makeCoordinator() -> Coordinator { Coordinator() }

  /// What VoiceOver calls the text (#894): the file's name, and whether it can be edited, before
  /// its role ("text area"): "main.swift, read-only, text area".
  static func accessibilityLabel(_ name: String, isEditable: Bool) -> String {
    isEditable ? name : "\(name), read-only"
  }

  func makeNSView(context: Context) -> NSView {
    let coordinator = context.coordinator
    coordinator.tabID = tabID
    let cached = tabID.flatMap {
      TerminalTabs.shared.fileEditors.take(
        $0, for: document, theme: themeGeneration, owner: coordinator)
    }
    let container = cached ?? FileTextContainerView()
    // SwiftUI owns a fresh mount each time. Only its AppKit child can move between mounts.
    let mount = NSView(frame: container.frame)
    container.autoresizingMask = [.width, .height]
    mount.addSubview(container)
    let textView = container.textView
    coordinator.container = container
    coordinator.observe(container)
    if cached != nil {
      coordinator.document = document
      coordinator.themeGeneration = themeGeneration
      coordinator.resume(document, tokens: tokens)
      document.attach(textView, listener: coordinator)
    } else {
      textView.isSelectable = true
      textView.overscrollAmount = 0
      textView.edgeInsets = HorizontalEdgeInsets(left: Self.textInset, right: Self.textInset)
    }
    update(container, context: context)
    return mount
  }

  func updateNSView(_ mount: NSView, context: Context) {
    guard let container = context.coordinator.container else { return }
    update(container, context: context)
  }

  private func update(_ container: FileTextContainerView, context: Context) {
    let coordinator = context.coordinator
    let textView = container.textView
    let fill = ThemeFill.background.nsFill(tokens, glass: context.environment.glassAppearance)
    container.scrollView.paintBackground(fill)
    container.gutter.fill = fill
    container.gutter.numberColour = NSColor(tokens.fgMuted)
    container.gutter.ruleColour = NSColor(tokens.fgMuted).withAlphaComponent(0.15)
    textView.setAccessibilityLabel(Self.accessibilityLabel(label, isEditable: isEditable))

    let font = typography.font(zoom: zoom)
    let fontChanged = textView.font != font
    if fontChanged { container.gutter.font = Self.numberFont(for: font) }
    // Both setters rebuild the line index. On first mount configure the empty storage, before
    // showText builds the index for the file. Setting the font also updates the tab stops.
    if textView.indentation != indentation || !textView.drawsTabStops {
      textView.indentation = indentation
      coordinator.redrawFind()
    }
    let lineHeight = CGFloat(typography.effectiveLineHeight)
    if textView.lineHeight != lineHeight {
      textView.lineHeight = lineHeight
      coordinator.redrawFind()
    }
    if coordinator.document !== document {
      // Another file in this pane: the last one's view lets go of its document, which On Focus
      // Change saves as it leaves (#931).
      if let previous = coordinator.document {
        previous.autoSave(.focusChange)
        previous.detach(textView)
      }
      coordinator.document = document
      // The new text takes the typing attributes.
      textView.font = font
      textView.textColor = tokens.nsFg
      coordinator.showText(of: document, tokens: tokens)
      coordinator.themeGeneration = themeGeneration
      document.attach(textView, listener: coordinator)
    } else if fontChanged {
      // Zoom, or Settings ▸ Editor: every line at the new size, and coloured again.
      textView.setFont(font, textColor: tokens.nsFg)
      coordinator.redrawFind()
    } else if textView.textColor != tokens.nsFg {
      // The engine draws uncoloured text in its storage's colour (the view's is for typing).
      textView.textColor = tokens.nsFg
      textView.textStorage.setAttributes(textView.typingAttributes, range: textView.documentRange)
    }
    if coordinator.themeGeneration != themeGeneration {
      coordinator.themeGeneration = themeGeneration
      coordinator.highlighter?.setTokens(tokens)
    }
    if textView.commentStyle != commentStyle { textView.commentStyle = commentStyle }
    coordinator.bracketColour = NSColor(tokens.fgMuted).withAlphaComponent(0.25)
    // Read-only until the file is known to be writable (#896): a lock in the title bar says why.
    if textView.isEditable != isEditable { textView.isEditable = isEditable }
    // The caret in the text's colour: the engine's default resolves the system's label colour
    // once, white in a light theme while the Mac is in Dark Mode. A block draws the character it
    // covers in the background's, as a terminal does.
    let selection: TextSelectionManager = textView.selectionManager
    if selection.insertionPointColor != tokens.nsFg { selection.insertionPointColor = tokens.nsFg }
    if selection.caretTextColor != tokens.nsBg { selection.caretTextColor = tokens.nsBg }
    let caretShape = typography.caretShape.caretShape
    if selection.caretShape != caretShape { selection.caretShape = caretShape }
    if selection.caretBlinks != typography.caretBlinks {
      selection.caretBlinks = typography.caretBlinks
    }
    let wraps = softWrapOverride ?? typography.softWrap
    if textView.wrapLines != wraps {
      textView.wrapLines = wraps
      container.scrollView.hasHorizontalScroller = !wraps
      textView.updateFrameIfNeeded()
    }
    container.layoutGutter()

    // A file just opened to work on, or made in the Files tree (#902): its text takes the keyboard
    // as it shows, or now when it was on screen already. Only the focused pane's. Asked once: the
    // tab stops asking, so a later redraw leaves the keyboard where the user has moved it.
    if takesKeyboard, isFocused, !coordinator.tookKeyboard {
      coordinator.tookKeyboard = true
      container.focusTextWhenShown()
      let onKeyboardTaken = onKeyboardTaken
      // Told after this update, which must not change the state it is drawn from.
      DispatchQueue.main.async { onKeyboardTaken?() }
    } else if !takesKeyboard {
      coordinator.tookKeyboard = false
    }

    if let reveal, coordinator.placedReveal != reveal {
      coordinator.placedReveal = reveal
      Self.placeWhenShown(reveal, in: container)
      let onRevealPlaced = onRevealPlaced
      // Told after this update, which must not change the state it is drawn from.
      DispatchQueue.main.async { onRevealPlaced?(reveal) }
    }

    coordinator.applyFind(
      matches: isFocused && find.isOpen && find.sourceKey == findKey ? find.matches : [],
      current: find.current,
      generation: find.sourceGeneration, editGeneration: find.editGeneration)
  }

  /// Place `reveal` once the tab shows its text at its size: a tab Go to File has just opened
  /// is laid out after its first update, and centring the line in no height left it at the top
  /// edge, cut off. Gives up after about half a second.
  static func placeWhenShown(
    _ reveal: FileReveal, in container: FileTextContainerView, attempts: Int = 30
  ) {
    let shown =
      container.window != nil && container.scrollView.contentView.bounds.height > 1
      && (container.textView.layoutManager?.lineCount ?? 0) > 0
    guard shown || attempts == 0 else {
      let generation = container.generation
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak container] in
        guard let container, generation == container.generation else { return }
        placeWhenShown(reveal, in: container, attempts: attempts - 1)
      }
      return
    }
    place(reveal, in: container)
  }

  /// Put the caret at `reveal`'s line and column, selecting its `length`, and scroll it to the
  /// middle of the view. A line past the end goes to the last line, a column past the line's end to
  /// its end.
  static func place(_ reveal: FileReveal, in container: FileTextContainerView) {
    let textView = container.textView
    let layoutManager = textView.layoutManager
    guard let layoutManager else { return }
    let text = textView.textStorage.string as NSString
    let lines = layoutManager.lineCount
    if reveal.lineFeedsOnly {
      guard lines > 0 else { return }
      let range = lineFeedSelection(reveal, in: text)
      guard let line = layoutManager.textLineForOffset(range.location) else { return }
      textView.selectionManager.setSelectedRange(range)
      textView.scrollToRange(range, center: true)
      container.caretProbe?.report(
        line: line.index + 1, column: range.location - line.range.location + 1)
      return
    }
    guard
      let caret = clamped(
        reveal, lineCount: lines,
        lineLength: { index in
          guard let line = layoutManager.textLineForIndex(index) else { return 0 }
          return visibleLength(of: line.range, in: text)
        }),
      let line = layoutManager.textLineForIndex(caret.line - 1)
    else { return }
    let range = selection(
      reveal, caret: caret, lineStart: line.range.location,
      lineLength: visibleLength(of: line.range, in: text))
    textView.selectionManager.setSelectedRange(range)
    textView.scrollToRange(range, center: true)
    container.caretProbe?.report(line: caret.line, column: caret.column)
  }

  /// What placing `reveal` selects, given its clamped `caret` and its line's start and visible
  /// length: `reveal.length` units from the caret, kept on the line.
  nonisolated static func selection(
    _ reveal: FileReveal, caret: (line: Int, column: Int), lineStart: Int, lineLength: Int
  ) -> NSRange {
    let length = max(0, min(reveal.length ?? 0, lineLength - (caret.column - 1)))
    return NSRange(location: lineStart + caret.column - 1, length: length)
  }

  /// Where a caret asked for at `reveal` goes, 1-based, in a file of `lineCount` lines: a line past
  /// the end is the last line, and a column past a line's end is its end. Nil for an empty file.
  nonisolated static func clamped(
    _ reveal: FileReveal, lineCount: Int, lineLength: (Int) -> Int
  ) -> (line: Int, column: Int)? {
    guard lineCount > 0 else { return nil }
    let line = min(max(reveal.line, 1), lineCount)
    let column = min(max(reveal.column ?? 1, 1), lineLength(line - 1) + 1)
    return (line, column)
  }

  /// What placing `reveal` selects when it counts lines by line feeds alone, as git does (#904):
  /// a CR, U+2028, U+2029 or NEL ends an editor line but not a git one, so the editor's line
  /// numbers can't find it. One pass over `text` up to the end of the line asked for. A line past
  /// the end is the last line, and the column and length stay within the line, before its CRLF.
  nonisolated static func lineFeedSelection(_ reveal: FileReveal, in text: NSString) -> NSRange {
    let length = text.length
    let target = max(reveal.line, 1) - 1
    var feeds = 0
    var lineStart = 0
    var lineEnd: Int?
    let chunk = 4096
    withUnsafeTemporaryAllocation(of: unichar.self, capacity: chunk) { buffer in
      var at = 0
      scan: while at < length {
        let count = min(chunk, length - at)
        text.getCharacters(buffer.baseAddress!, range: NSRange(location: at, length: count))
        for index in 0..<count where buffer[index] == 0x0A {
          if feeds == target {
            lineEnd = at + index
            break scan
          }
          feeds += 1
          lineStart = at + index + 1
        }
        at += count
      }
    }
    var end = lineEnd ?? length
    if end > lineStart, text.character(at: end - 1) == 0x0D { end -= 1 }
    let location = lineStart + min(max((reveal.column ?? 1) - 1, 0), end - lineStart)
    return NSRange(location: location, length: max(0, min(reveal.length ?? 0, end - location)))
  }

  /// The length of the line at `range` in `text` without its line break.
  private static func visibleLength(of range: NSRange, in text: NSString) -> Int {
    var end = range.location + range.length
    while end > range.location,
      let scalar = UnicodeScalar(text.character(at: end - 1)),
      CharacterSet.newlines.contains(scalar)
    {
      end -= 1
    }
    return end - range.location
  }

  static func dismantleNSView(_ mount: NSView, coordinator: Coordinator) {
    guard let container = coordinator.container else { return }
    let textView = container.textView
    container.removeFromSuperview()
    container.cancelRequests()
    // On Focus Change (#931): a tab switch can take the view away without it resigning first.
    coordinator.document?.autoSave(.focusChange)
    coordinator.document?.detach(textView)
    coordinator.stop()
    textView.delegate = nil
    if let tab = coordinator.tabID {
      coordinator.resetFind()
      textView.setUndoManager(CEUndoManager())
      TerminalTabs.shared.fileEditors.park(tab, owner: coordinator)
    }
    coordinator.container = nil
    coordinator.document = nil
  }

  /// Space between the gutter and the text, and on the text's right.
  static let textInset: CGFloat = 8

  /// The line numbers' font: the text's size less two points, never under 9.
  static func numberFont(for font: NSFont) -> NSFont {
    .monospacedDigitSystemFont(ofSize: max(9, font.pointSize - 2), weight: .regular)
  }

  @MainActor final class Coordinator: @MainActor TextViewDelegate, FileDocumentView {
    weak var container: FileTextContainerView?
    var tabID: UUID?
    /// The buffer the text view shows (#896).
    var document: FileDocument?
    var themeGeneration = -1
    /// The caret request last placed, so each is placed once.
    var placedReveal: FileReveal?
    /// Whether the text took the keyboard for the tab's request still standing: the tab hears it
    /// a turn later, and updates before then must not take it again.
    var tookKeyboard = false
    var highlighter: FileTabHighlighter?
    private var tokens: ThemeTokens?
    private var observers: [NSObjectProtocol] = []

    /// Shows `document`'s text from its top, coloured from its parse, if it has one.
    func showText(of document: FileDocument, tokens: ThemeTokens) {
      guard let container else { return }
      let textView = container.textView
      bracketMatch = nil
      drawnBrackets = nil
      highlighter?.stop()
      container.cancelRequests()
      // Not clearing the history: until `attach` gives the view this document's, the one it holds
      // may be another document's, which that file's other tabs still undo through. A document
      // clears its own when a read replaces its text.
      textView.setText(document.snapshot, clearingUndo: false)
      // At its top, the top inset above it: the clip view starts at 0 until it is scrolled,
      // which put the text 8 points higher than after any later scroll or zoom.
      let clip = container.scrollView.contentView
      clip.scroll(to: NSPoint(x: 0, y: -container.scrollView.contentInsets.top))
      container.scrollView.reflectScrolledClipView(clip)
      resume(document, tokens: tokens)
      resetFind()
      container.layoutGutter()
    }

    func resume(_ document: FileDocument, tokens: ThemeTokens) {
      guard let textView = container?.textView else { return }
      self.tokens = tokens
      textView.delegate = self
      highlighter = FileTabHighlighter(textView: textView, tokens: tokens, parsed: document.syntax)
    }

    // MARK: FileDocumentView

    func documentDidReplaceText(_ document: FileDocument) {
      guard document === self.document, let tokens, let textView = container?.textView else {
        return
      }
      showText(of: document, tokens: tokens)
      // `setText` gave the view its own history back; the document's is the one it keeps.
      document.attach(textView, listener: self)
    }

    func documentDidChangeSyntax(_ document: FileDocument) {
      guard document === self.document else { return }
      bracketMatch = nil
      highlighter?.setParse(document.syntax)
      drawBrackets()
    }

    // MARK: TextViewDelegate

    /// An edit typed, pasted, undone or redone here: the document takes it and mirrors it into its
    /// other views.
    func textView(_ textView: TextView, didReplaceContentsIn range: NSRange, with string: String) {
      document?.didEdit(in: range, with: string, from: textView)
      container?.layoutGutter()
    }

    /// The text lost the keyboard: On Focus Change auto save saves it (#931).
    func textViewDidResignFirstResponder(_ textView: TextView) {
      document?.autoSave(.focusChange)
    }

    /// Find's matches, in document order, and which is current.
    private var matches: [FileFindMatch] = []
    private var current = 0
    private var findGeneration = -1
    /// `FileFindModel.editGeneration` as of the matches drawn.
    private var findEditGeneration = 0
    /// What find's drawn matches are of; nil when none are drawn.
    private struct Drawn: Equatable {
      /// The text whose matches are drawn: what was laid out around the view (`laidOutRange`).
      let range: NSRange
      /// The current match when they were drawn, and the same if it was among them.
      let current: Int
      let currentNear: Int?
      /// The width the text was laid out to: a narrower pane, or wrap turned on or off, moves
      /// the text, and each match's layer is a fixed shape where it was.
      let layoutWidth: CGFloat
    }
    private var drawn: Drawn?

    static let currentGroup = "file.find.current"
    static let othersGroup = "file.find.others"
    static let bracketGroup = "file.brackets"

    /// Takes away find's matches, and nothing else drawn over the text.
    private func removeFindEmphases() {
      guard let manager = container?.textView.emphasisManager else { return }
      manager.removeEmphases(for: Self.currentGroup)
      manager.removeEmphases(for: Self.othersGroup)
    }

    // MARK: Matching brackets (#900)

    /// The tint the matching brackets are drawn on: the theme's.
    var bracketColour: NSColor = .clear {
      didSet {
        guard bracketColour != oldValue else { return }
        drawnBrackets = nil
        drawBrackets()
      }
    }

    /// What the bracket marks were drawn for: they are drawn again only when it changes.
    private struct DrawnBrackets: Equatable {
      let first: Int?
      let second: Int?
      let layoutWidth: CGFloat
      let fontSize: CGFloat
      let lineHeight: CGFloat
      /// Whether each was laid out: a mark made off it has no place until a scroll lays it out.
      let laidOut: [Bool]
    }
    private var drawnBrackets: DrawnBrackets?
    // Layout can change where to paint a pair without changing which brackets match. A new
    // document or parse clears this; a text edit changes the revision even between parses.
    private var bracketMatch: (revision: Int, caret: Int, pair: (Int, Int)?)?

    /// Marks the bracket beside the caret and its partner, both on a tint from the theme, or takes
    /// the marks away when there is no such pair. Brackets in strings and comments don't count,
    /// known from the last parse, shifted past the edits since while the next is waited for.
    func drawBrackets() {
      guard let textView = container?.textView, let manager = textView.emphasisManager else {
        return
      }
      let pair = bracketPair(in: textView)
      let near = pair == nil ? nil : Self.laidOutRange(textView)
      let drawn = DrawnBrackets(
        first: pair?.0, second: pair?.1, layoutWidth: textView.layoutManager.maxLineLayoutWidth,
        fontSize: textView.font.pointSize, lineHeight: textView.lineHeight,
        laidOut: pair.map { pair in
          [pair.0, pair.1].map { offset in near.map { NSLocationInRange(offset, $0) } ?? false }
        } ?? [])
      guard drawn != drawnBrackets else { return }
      drawnBrackets = drawn
      let style = EmphasisStyle.tint(color: bracketColour)
      manager.replaceEmphases(
        pair.map { pair in
          [pair.0, pair.1].map { Emphasis(range: NSRange(location: $0, length: 1), style: style) }
        } ?? [], for: Self.bracketGroup)
    }

    private func bracketPair(in textView: TextView) -> (Int, Int)? {
      let selections = textView.selectionManager.textSelections
      guard selections.count == 1, let caret = selections.first?.range, caret.length == 0 else {
        return nil
      }
      guard let document else { return nil }
      if let bracketMatch, bracketMatch.revision == document.revision,
        bracketMatch.caret == caret.location
      {
        return bracketMatch.pair
      }
      // NSTextStorage's mutableString proxy can bridge the whole string for a single
      // character. The document already holds the same UTF-16 text directly.
      let text = document.text
      guard BracketMatching.isBesideBracket(caret.location, in: text) else {
        return nil
      }
      var skipped: [NSRange] = []
      if document.grammar != nil {
        let reach = Self.bracketReach + 1
        let window = NSRange(
          location: max(caret.location - reach, 0),
          length: min(caret.location + reach, text.length) - max(caret.location - reach, 0))
        // While an edit waits to be parsed again, the last parse's, so the marks stay put.
        guard let found = document.stringsAndComments(in: window) else { return nil }
        skipped = found
      }
      let pair = BracketMatching.pair(
        in: text, caret: caret.location, skipping: skipped, limit: Self.bracketReach)
      bracketMatch = (document.revision, caret.location, pair)
      return pair
    }

    /// How far either way a matching bracket is looked for.
    static let bracketReach = 10_000

    func observe(_ container: FileTextContainerView) {
      let center = NotificationCenter.default
      // A mirrored edit can lay out with the same caret before the document bumps its revision.
      observers.append(
        center.addObserver(
          forName: TextView.textWillChangeNotification, object: container.textView, queue: nil
        ) { [weak self] _ in
          MainActor.assumeIsolated { self?.bracketMatch = nil }
        })
      observers.append(
        center.addObserver(
          forName: TextView.linesDidLayOutNotification, object: container.textView, queue: nil
        ) { [weak self] _ in
          MainActor.assumeIsolated {
            self?.container?.gutter.needsDisplay = true
            self?.drawMatchesNearView()
            self?.drawBrackets()
          }
        })
      observers.append(
        center.addObserver(
          forName: TextSelectionManager.selectionChangedNotification,
          object: container.textView.selectionManager, queue: nil
        ) { [weak self] _ in
          MainActor.assumeIsolated { self?.drawBrackets() }
        })
      observers.append(
        center.addObserver(
          forName: NSView.boundsDidChangeNotification, object: container.scrollView.contentView,
          queue: nil
        ) { [weak self] _ in
          // Matches wait for the layout pass a scroll brings: one on a row not laid out has no
          // shape to draw.
          MainActor.assumeIsolated { self?.container?.gutter.needsDisplay = true }
        })
    }

    func stop() {
      highlighter?.stop()
      highlighter = nil
      for observer in observers { NotificationCenter.default.removeObserver(observer) }
      observers = []
    }

    /// The text was set again: what find drew went with it.
    func resetFind() {
      container?.textView.emphasisManager?.removeAllEmphases()
      drawnBrackets = nil
      drawn = nil
      findGeneration = -1
      matches = []
    }

    /// The text was laid out anew (a new font): draws find's matches again where they now are.
    func redrawFind() {
      guard let textView = container?.textView else { return }
      textView.emphasisManager?.removeAllEmphases()
      drawn = nil
      drawnBrackets = nil
      // The new font's rows first: a match drawn before they are laid out has no shape, and with
      // wrap off nothing after the layout would tell find to draw it again.
      textView.layoutSubtreeIfNeeded()
      drawMatchesNearView()
      drawBrackets()
    }

    /// Draws find's matches near the view, the current one marked, and scrolls to the current one
    /// when it changes. Matches that changed because the text was edited (`editGeneration`) are
    /// drawn where they now are, without a scroll: the view stays with the caret (#896).
    func applyFind(
      matches: [FileFindMatch], current: Int, generation: Int, editGeneration: Int = 0
    ) {
      guard let textView = container?.textView else { return }
      let changed = matches != self.matches || generation != findGeneration
      let edited = editGeneration != findEditGeneration && generation == findGeneration
      let moved = (changed && !edited) || current != self.current
      self.matches = matches
      self.current = current
      findGeneration = generation
      if changed { findEditGeneration = editGeneration }
      if changed {
        removeFindEmphases()
        drawn = nil
      }
      guard moved else {
        if changed { drawMatchesNearView() }
        return
      }
      if let range = currentRange, range.max <= textView.documentRange.length {
        textView.scrollToRange(range)
        // Lays out the rows scrolled to, for their matches to be drawn on.
        textView.needsLayout = true
        textView.layoutSubtreeIfNeeded()
        // Then scrolls again, to where the match is now that its row is laid out: before, a line
        // not laid out gave only its start, and unwrapped the match can be far to the right.
        textView.scrollToRange(range)
        textView.layoutSubtreeIfNeeded()
      }
      drawMatchesNearView()
    }

    private var currentRange: NSRange? {
      matches.indices.contains(current) ? matches[current].textRange : nil
    }

    /// Only the matches near the view are drawn: a file can have thousands, and each is a layer.
    func drawMatchesNearView() {
      guard let textView = container?.textView, let manager = textView.emphasisManager else {
        return
      }
      guard !matches.isEmpty, let visible = FileTabHighlighter.rangeNearView(textView, screens: 0)
      else { return }
      let layoutWidth = textView.layoutManager.maxLineLayoutWidth
      if let drawn, drawn.layoutWidth != layoutWidth {
        // The text reflowed: every match is drawn again where its text now is.
        removeFindEmphases()
        self.drawn = nil
      }
      // Drawn again only once the view leaves what was drawn: a scroll isn't a redraw per tick.
      if let drawn, drawn.current == current, drawn.range.location <= visible.location,
        visible.max <= drawn.range.max
      {
        return
      }
      guard let near = Self.laidOutRange(textView) else { return }
      let length = textView.documentRange.length
      let lower = firstMatch(atOrAfter: near.location)
      let upper = firstMatch(atOrAfter: near.max + 1)
      let nearMatches = lower..<max(lower, upper)
      let currentNear = nearMatches.contains(current) ? current : nil
      // The current match is replaced only when it changes: a new one pops, as find's does.
      if currentNear != drawn?.currentNear || drawn == nil {
        manager.replaceEmphases(
          currentNear.flatMap { matches[$0].textRange }.flatMap { $0.max <= length ? $0 : nil }
            .map { [Emphasis(range: $0)] } ?? [],
          for: Self.currentGroup)
      }
      manager.replaceEmphases(
        nearMatches.compactMap { index in
          guard index != currentNear, let range = matches[index].textRange, range.max <= length
          else { return nil }
          return Emphasis(range: range, inactive: true)
        }, for: Self.othersGroup)
      drawn = Drawn(
        range: near, current: current, currentNear: currentNear, layoutWidth: layoutWidth)
    }

    /// The text the engine has laid out around the view: the view's, and most of the layout
    /// padding above and below it. A match outside it has no shape to draw yet.
    static func laidOutRange(_ textView: TextView) -> NSRange? {
      let visible = textView.visibleRect
      guard visible.height > 0, let layoutManager = textView.layoutManager else { return nil }
      let padding = layoutManager.verticalLayoutPadding * 0.8
      let top = max(visible.minY - padding, 0)
      let bottom = visible.maxY + padding
      let length = textView.documentRange.length
      let lines = layoutManager.lineStorage
      let start = min(
        layoutManager.textOffsetAtPoint(CGPoint(x: 0, y: top))
          ?? lines.getLine(atPosition: top)?.range.location ?? 0, length)
      let end = min(
        layoutManager.textOffsetAtPoint(CGPoint(x: .greatestFiniteMagnitude, y: bottom))
          ?? lines.getLine(atPosition: bottom)?.range.max ?? length, length)
      return NSRange(location: start, length: max(end - start, 0))
    }

    /// The index of the first match starting at or after `offset` (matches are in document order).
    private func firstMatch(atOrAfter offset: Int) -> Int {
      var low = 0
      var high = matches.count
      while low < high {
        let mid = (low + high) / 2
        if (matches[mid].textRange?.location ?? 0) < offset {
          low = mid + 1
        } else {
          high = mid
        }
      }
      return low
    }
  }
}

/// The text's scroll view with the line numbers beside it. The gutter is a view of its own,
/// beside the scroll view rather than in it, and draws the numbers of the lines the scroll view
/// shows, where it shows them.
final class FileTextContainerView: NSView {
  let scrollView = NSScrollView()
  let textView = TextView(string: "", wrapLines: true, isEditable: false)
  let gutter = LineNumberGutter()

  override init(frame: NSRect) {
    super.init(frame: frame)
    // Nothing of the file draws over the pane's title bar above it.
    clipsToBounds = true
    scrollView.borderType = .noBorder
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.automaticallyAdjustsContentInsets = false
    scrollView.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
    scrollView.documentView = textView
    gutter.textView = textView
    gutter.scrollView = scrollView
    addSubview(gutter)
    addSubview(scrollView)
    #if DEBUG
      if UITestFixture.fixtureFlag {
        let probe = CaretProbe()
        addSubview(probe)
        caretProbe = probe
      }
    #endif
  }

  /// Whether the text takes the keyboard once the view is in a window (`focusTextWhenShown`).
  private var focusesWhenShown = false
  private(set) var generation = 0

  func cancelRequests() {
    generation &+= 1
    focusesWhenShown = false
  }

  /// The text takes the keyboard now, or as soon as the view is in a window.
  func focusTextWhenShown() {
    if let window {
      DispatchQueue.main.async { [weak self, weak window, generation] in
        guard let self, let window, self.window === window, self.generation == generation else {
          return
        }
        window.makeFirstResponder(self.textView)
      }
    } else {
      focusesWhenShown = true
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard focusesWhenShown, window != nil else { return }
    focusesWhenShown = false
    focusTextWhenShown()
  }

  /// Where a caret request put the caret, for the UI tests (#903): the fixture's only.
  private(set) var caretProbe: CaretProbe?

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layout() {
    super.layout()
    layoutGutter()
  }

  /// The gutter as wide as the last line's number needs, and the scroll view the rest.
  func layoutGutter() {
    let width = gutter.width(lineCount: textView.layoutManager.lineCount)
    gutter.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
    let scrollFrame = NSRect(
      x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
    if scrollView.frame != scrollFrame { scrollView.frame = scrollFrame }
  }
}

/// The 1-based line number of each line in view, beside its first row.
final class LineNumberGutter: NSView {
  weak var textView: TextView?
  weak var scrollView: NSScrollView?
  /// What it paints under its numbers: the text's fill, nil under glass (#729).
  var fill: NSColor? {
    didSet { if fill != oldValue { needsDisplay = true } }
  }
  var numberColour = NSColor.secondaryLabelColor {
    didSet { if numberColour != oldValue { needsDisplay = true } }
  }
  var ruleColour = NSColor.separatorColor {
    didSet { if ruleColour != oldValue { needsDisplay = true } }
  }
  var font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular) {
    didSet { if font != oldValue { needsDisplay = true } }
  }

  override var isFlipped: Bool { true }
  override func isAccessibilityElement() -> Bool { false }

  /// Scrolling over the gutter scrolls the text.
  override func scrollWheel(with event: NSEvent) {
    scrollView?.scrollWheel(with: event)
  }

  // MARK: Selecting lines

  /// The line the gutter's selection is anchored on, the end of it that stays, and the selection
  /// it made: while the text's selection is still that one, Shift-click keeps the anchor.
  private var anchor: (line: Int, selection: NSRange)?
  /// Whether a press here is down, for its drag.
  private var isPressed = false
  /// While a press is down, the drag it last sent, sent again on a timer: a drag held past the
  /// gutter's top or bottom keeps scrolling and selecting with the mouse still, as one in the text
  /// does.
  private var lastDrag: NSEvent?
  private var autoscrollTimer: Timer?

  private func startAutoscroll() {
    autoscrollTimer?.invalidate()
    // The text view's own rate (`setUpMouseAutoscrollTimer`), about 45 a second.
    autoscrollTimer = Timer.scheduledTimer(withTimeInterval: 0.022, repeats: true) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.isPressed, let event = self.lastDrag else { return }
        self.mouseDragged(with: event)
      }
    }
  }

  private func stopAutoscroll() {
    autoscrollTimer?.invalidate()
    autoscrollTimer = nil
    lastDrag = nil
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      isPressed = false
      stopAutoscroll()
    }
  }

  /// A click on a line's number selects the line, with the caret's end at the line's end;
  /// Shift-click extends the selection by whole lines, and a drag selects the lines it passes.
  override func mouseDown(with event: NSEvent) {
    guard let textView, let line = line(at: event, clamped: false) else { return }
    window?.makeFirstResponder(textView)
    let anchorLine =
      event.modifierFlags.contains(.shift)
      ? anchor(extendingTo: line, in: textView) ?? line : line
    isPressed = true
    select(anchor: anchorLine, active: line, in: textView)
    startAutoscroll()
  }

  override func mouseDragged(with event: NSEvent) {
    guard isPressed, let textView, let anchorLine = anchor?.line,
      let line = line(at: event, clamped: true)
    else { return }
    lastDrag = event
    select(anchor: anchorLine, active: line, in: textView)
    textView.autoscroll(with: event)
  }

  override func mouseUp(with event: NSEvent) {
    isPressed = false
    stopAutoscroll()
  }

  private func select(anchor anchorLine: Int, active: Int, in textView: TextView) {
    textView.selectLines(anchor: anchorLine, active: active)
    anchor = textView.selectionManager.textSelections.last.map { (anchorLine, $0.range) }
  }

  /// The line whose number is at the event, or beside a later row of it. Above the first line or
  /// below the last there is none, unless `clamped`, for a drag: then the nearest.
  private func line(at event: NSEvent, clamped: Bool) -> Int? {
    guard let layoutManager = textView?.layoutManager, let scrollView,
      layoutManager.lineCount > 0
    else { return nil }
    let y = convert(event.locationInWindow, from: nil).y + scrollView.contentView.bounds.minY
    if y < 0 { return clamped ? 0 : nil }
    if let position = layoutManager.textLineForPosition(y) { return position.index }
    return clamped ? layoutManager.lineCount - 1 : nil
  }

  /// Which line stays when Shift-click extends the selection to `line`: the gutter's anchor while
  /// its selection stands; for one made in the text, its first line, or its last when `line` is
  /// above it.
  private func anchor(extendingTo line: Int, in textView: TextView) -> Int? {
    guard let range = textView.selectionManager.textSelections.last?.range else { return nil }
    if let anchor, anchor.selection == range { return anchor.line }
    guard let first = textView.layoutManager.textLineForOffset(range.location)?.index,
      let last = textView.layoutManager.textLineForOffset(
        range.length > 0 ? range.max - 1 : range.location)?.index
    else { return nil }
    return line >= first ? first : last
  }

  /// Wide enough for `lineCount`'s digits (two at least) and the padding either side.
  func width(lineCount: Int) -> CGFloat {
    let digits = max(2, String(max(1, lineCount)).count)
    let digitWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
    return ceil(CGFloat(digits) * digitWidth) + 2 * Self.padding
  }

  static let padding: CGFloat = 10

  override func draw(_ dirtyRect: NSRect) {
    // Views don't clip to their bounds since macOS 14, and the dirty rect can reach past them:
    // painting all of it covered the pane's title bar above the file.
    let dirtyRect = dirtyRect.intersection(bounds)
    guard !dirtyRect.isEmpty else { return }
    // A number cut by the gutter's edge too.
    dirtyRect.clip()
    if let fill {
      fill.setFill()
      dirtyRect.fill()
    }
    ruleColour.setFill()
    NSRect(x: bounds.width - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
    guard let textView, let layoutManager = textView.layoutManager, let scrollView else { return }

    let attributes: [NSAttributedString.Key: Any] = [
      .font: font, .foregroundColor: numberColour,
    ]
    // The gutter's top is the clip view's: a line `yPos` down the text is this far down here.
    let offset = scrollView.contentView.bounds.minY
    let rowHeight = layoutManager.estimateLineHeight()
    // Not above the text's top: at the top of the file the clip view starts the top inset above
    // it, and the engine finds no line at a negative position.
    for line in layoutManager.linesStartingAt(
      max(0, dirtyRect.minY + offset), until: dirtyRect.maxY + offset)
    {
      let label = "\(line.index + 1)" as NSString
      let size = label.size(withAttributes: attributes)
      let firstRow = min(line.height, rowHeight)
      label.draw(
        at: NSPoint(
          x: bounds.width - size.width - Self.padding,
          y: line.yPos - offset + (firstRow - size.height) / 2),
        withAttributes: attributes)
    }
  }
}

/// The line and column a caret request put the caret at, as an invisible static text the UI tests
/// read (#903). Only the UI-test fixture makes one.
final class CaretProbe: NSView {
  private var position = ""

  override init(frame: NSRect) {
    super.init(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityIdentifier("fileTab.caret")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func report(line: Int, column: Int) {
    position = "\(line):\(column)"
    setAccessibilityValue(position)
    setAccessibilityLabel(position)
  }
}
