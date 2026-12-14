import AppKit
import DesignSystem
import SwiftUI
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

extension Workroom.FileDocument {
  func waitForParse(_ operation: String, file: StaticString = #filePath, line: UInt = #line)
    async throws
  {
    let deadline = ContinuousClock.now + .seconds(5)
    while syntax == nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    _ = try XCTUnwrap(syntax, "timed out waiting for \(operation)", file: file, line: line)
  }
}

/// The file tab's text view (#895): find's matches are drawn only near the view (a file can have
/// thousands, and each is a layer), the current one in its own group and scrolled to; the line
/// numbers' gutter is as wide as the last line's number.
@MainActor
final class FileTextViewTests: XCTestCase {
  private let source = (0..<3_000).map { "line \($0) needle" }.joined(separator: "\n")
  private var window: NSWindow!
  /// The buffer the views show (#896), as a read gives it, without one.
  private lazy var document: Workroom.FileDocument = {
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "lines.txt", location: nil), owner: nil)
    document.apply(FileContents(data: Data(source.utf8), access: .writable))
    return document
  }()
  private var container: FileTextContainerView!
  private var coordinator: FileTextView.Coordinator!

  override func setUp() {
    super.setUp()
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    container = FileTextContainerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    window.contentView = container
    container.textView.setText(source)
    container.layoutGutter()
    container.textView.updateFrameIfNeeded()
    container.textView.layout()
    coordinator = FileTextView.Coordinator()
    coordinator.container = container
    coordinator.observe(container)
  }

  override func tearDown() {
    coordinator.stop()
    window.close()
    super.tearDown()
  }

  private func emphases(_ group: String) -> [NSRange] {
    container.textView.emphasisManager?.getEmphases(for: group).map(\.range) ?? []
  }

  // MARK: - Line numbers select lines

  /// Where the gutter shows line `line`'s row `row`, in its own (flipped) coordinates.
  private func gutterY(line: Int, row: Int = 0) -> CGFloat {
    let layoutManager = container.textView.layoutManager!
    let position = layoutManager.textLineForIndex(line)!
    return position.yPos + layoutManager.estimateLineHeight() * (CGFloat(row) + 0.5)
      - container.scrollView.contentView.bounds.minY
  }

  private func mouse(
    _ type: NSEvent.EventType, atGutterY y: CGFloat, flags: NSEvent.ModifierFlags = []
  ) {
    let gutter = container.gutter
    let point = gutter.convert(NSPoint(x: gutter.bounds.midX, y: y), to: nil)
    let event = NSEvent.mouseEvent(
      with: type, location: point, modifierFlags: flags, timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
      pressure: 1)!
    switch type {
    case .leftMouseDown: gutter.mouseDown(with: event)
    case .leftMouseDragged: gutter.mouseDragged(with: event)
    default: gutter.mouseUp(with: event)
    }
  }

  /// A drag held below the gutter keeps scrolling, and selecting the lines it scrolls to, while
  /// the button stays down and the mouse is still, as a drag in the text does; it stops on release.
  func testADragHeldBelowTheGutterKeepsScrolling() {
    let clip = container.scrollView.contentView
    func spin(_ seconds: TimeInterval) {
      RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
    mouse(.leftMouseDown, atGutterY: gutterY(line: 0))
    mouse(.leftMouseDragged, atGutterY: container.gutter.bounds.maxY + 30)
    let scrolled = clip.bounds.minY
    let selected = container.textView.selectionManager.textSelections.last?.range.length ?? 0

    spin(0.3)
    XCTAssertGreaterThan(clip.bounds.minY, scrolled, "it kept scrolling")
    XCTAssertGreaterThan(
      container.textView.selectionManager.textSelections.last?.range.length ?? 0, selected,
      "and selecting")

    mouse(.leftMouseUp, atGutterY: container.gutter.bounds.maxY + 30)
    let released = clip.bounds.minY
    spin(0.2)
    XCTAssertEqual(clip.bounds.minY, released, "it stops on release")
  }

  private func click(line: Int, row: Int = 0, flags: NSEvent.ModifierFlags = []) {
    mouse(.leftMouseDown, atGutterY: gutterY(line: line, row: row), flags: flags)
    mouse(.leftMouseUp, atGutterY: gutterY(line: line, row: row), flags: flags)
  }

  /// Lines `first` to `last`, whole but for the last one's line break.
  private func lines(_ first: Int, _ last: Int) -> [NSRange] {
    let layoutManager = container.textView.layoutManager!
    let start = layoutManager.textLineForIndex(first)!.range.location
    let lastLine = layoutManager.textLineForIndex(last)!.range
    let text = container.textView.string as NSString
    let end = lastLine.max - (text.substring(with: lastLine).hasSuffix("\n") ? 1 : 0)
    return [NSRange(location: start, length: end - start)]
  }

  private var selected: [NSRange] {
    container.textView.selectionManager.textSelections.map(\.range)
  }

  /// A click on a line number selects its line, and the text takes the keys: Shift-arrows and
  /// ⌘C work on it.
  func testClickingALineNumberSelectsItsLine() {
    click(line: 3)
    XCTAssertEqual(selected, lines(3, 3))
    XCTAssertTrue(window.firstResponder === container.textView)
  }

  /// Shift-click extends by whole lines, and a drag selects the lines it passes, either way.
  func testShiftClickAndDragSelectWholeLines() {
    click(line: 2)
    click(line: 5, flags: .shift)
    XCTAssertEqual(selected, lines(2, 5))

    mouse(.leftMouseDown, atGutterY: gutterY(line: 6))
    mouse(.leftMouseDragged, atGutterY: gutterY(line: 9))
    XCTAssertEqual(selected, lines(6, 9))
    mouse(.leftMouseDragged, atGutterY: gutterY(line: 4))
    XCTAssertEqual(selected, lines(4, 6))
    mouse(.leftMouseUp, atGutterY: gutterY(line: 4))
  }

  /// Shift-click moves the selection's other end: the line first clicked stays, so a second
  /// Shift-click inside the selection shortens it from that end.
  func testShiftClickKeepsTheLineFirstClicked() {
    click(line: 10)
    click(line: 5, flags: .shift)
    XCTAssertEqual(selected, lines(5, 10))
    click(line: 8, flags: .shift)
    XCTAssertEqual(selected, lines(8, 10), "line 10 stays")

    // A selection made in the text since: Shift-click extends it from its start.
    let line20 = container.textView.layoutManager.textLineForIndex(20)!.range.location
    container.textView.selectionManager.setSelectedRange(NSRange(location: line20 + 2, length: 0))
    click(line: 25, flags: .shift)
    XCTAssertEqual(selected, lines(20, 25))
  }

  /// Beside a wrapped line's later row there is no number, but the line is that one.
  func testAClickBesideAWrappedLinesLaterRowSelectsThatLine() {
    let long = (0..<300).map { "word\($0)" }.joined(separator: " ")
    container.textView.setText("short\n\(long)\nafter")
    container.textView.updateFrameIfNeeded()
    container.textView.layout()
    click(line: 1, row: 2)
    XCTAssertEqual(selected, lines(1, 1))
  }

  /// Above the first line, in the top inset, there is no line to select.
  func testAClickInTheTopInsetSelectsNothing() {
    container.textView.selectionManager.setSelectedRange(NSRange(location: 5, length: 0))
    container.scrollView.contentView.scroll(to: NSPoint(x: 0, y: -8))
    mouse(.leftMouseDown, atGutterY: 2)
    XCTAssertEqual(selected, [NSRange(location: 5, length: 0)])
  }

  func testOnlyMatchesNearTheViewAreDrawnAndTheCurrentOneIsScrolledTo() {
    let matches = FileFind.matches(in: source as NSString, needle: "needle")
    XCTAssertEqual(matches.count, 3_000)

    coordinator.applyFind(matches: matches, current: 0, generation: 1)
    XCTAssertEqual(emphases(FileTextView.Coordinator.currentGroup), [matches[0].textRange!])
    let others = emphases(FileTextView.Coordinator.othersGroup)
    XCTAssertFalse(others.isEmpty)
    XCTAssertLessThan(others.count, 200, "only the matches near the view")

    // The current match far below: scrolled to, and drawn there.
    coordinator.applyFind(matches: matches, current: 2_900, generation: 1)
    container.textView.layout()
    XCTAssertGreaterThan(container.scrollView.contentView.bounds.minY, 1_000)
    XCTAssertEqual(emphases(FileTextView.Coordinator.currentGroup), [matches[2_900].textRange!])
    XCTAssertFalse(emphases(FileTextView.Coordinator.othersGroup).contains(matches[0].textRange!))

    // Find closed: nothing drawn.
    coordinator.applyFind(matches: [], current: 0, generation: 1)
    XCTAssertTrue(emphases(FileTextView.Coordinator.currentGroup).isEmpty)
    XCTAssertTrue(emphases(FileTextView.Coordinator.othersGroup).isEmpty)
  }

  /// A scroll of a few lines draws no match again: each is a layer, and a dense search would
  /// rebuild hundreds of them per scroll tick. Leaving what was drawn draws the new ones.
  func testScrollingALittleKeepsTheMatchesDrawn() {
    // A match on every line, all 3,000 of them under find's cap.
    let matches = FileFind.matches(in: source as NSString, needle: "needle")
    coordinator.applyFind(matches: matches, current: 0, generation: 1)
    func shapeLayers() -> Set<ObjectIdentifier> {
      Set(
        (container.textView.layer?.sublayers ?? []).compactMap {
          $0 is CAShapeLayer ? ObjectIdentifier($0) : nil
        })
    }
    let before = shapeLayers()
    XCTAssertFalse(before.isEmpty)

    func scroll(to y: CGFloat) {
      container.scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
      container.scrollView.reflectScrolledClipView(container.scrollView.contentView)
      // The text view hears of the scroll on the main queue, then lays out: its layout pass
      // draws the matches.
      while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
      container.textView.layout()
    }
    scroll(to: 30)
    XCTAssertEqual(shapeLayers(), before, "a few lines down, the same layers")
    scroll(to: 20_000)
    XCTAssertTrue(shapeLayers().isDisjoint(with: before), "far down, the matches there")
    XCTAssertFalse(shapeLayers().isEmpty)
  }

  /// A bracket's partner out of view when the caret reached it is marked once a scroll lays its
  /// line out: a mark made before then has nowhere to go.
  func testABracketsPartnerOutOfViewIsMarkedOnceScrolledTo() throws {
    let text = "{\n" + String(repeating: "x\n", count: 2_000) + "}"
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "braces.txt", location: nil), owner: nil)
    document.apply(FileContents(data: Data(text.utf8), access: .writable))
    container.textView.setText(text)
    container.textView.layout()
    coordinator.document = document
    container.textView.selectionManager.setSelectedRange(NSRange(location: 0, length: 0))
    let close = (text as NSString).length - 1
    XCTAssertEqual(
      emphases(FileTextView.Coordinator.bracketGroup),
      [NSRange(location: 0, length: 1), NSRange(location: close, length: 1)])

    container.scrollView.contentView.scroll(to: NSPoint(x: 0, y: container.textView.frame.maxY))
    container.scrollView.reflectScrolledClipView(container.scrollView.contentView)
    while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
    container.textView.layout()
    let target = try XCTUnwrap(container.textView.layoutManager.rectForOffset(close))
    let marks = (container.textView.layer?.sublayers ?? []).filter { $0 is CAShapeLayer }
    XCTAssertTrue(
      marks.contains { $0.frame.intersects(target) },
      "the closing brace is marked where it is drawn")
  }

  /// Typing beside a bracket keeps its marks while the edit waits to be parsed again (#900):
  /// brackets in strings are still skipped, by the last parse's strings shifted past the edit.
  func testBracketMarksStayThroughAnEditBeforeTheNextParse() throws {
    // The `)` in the string is no partner: the `(` at 1 pairs with the `)` at the end.
    let text = "f(\")\")"
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "a.rb", location: nil), owner: nil)
    document.apply(FileContents(data: Data(text.utf8), access: .writable))
    let view = FileTextView(
      document: document, isEditable: true, typography: EditorTypography(size: 12),
      tokens: ThemeTokens(preview: nil), themeGeneration: 0, label: "a.rb",
      find: FileFindModel(), findKey: 1, isFocused: true)
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let textView = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self)).textView
    let parsed = Date().addingTimeInterval(5)
    while document.syntax == nil, Date() < parsed {
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertNotNil(document.syntax)
    func marks() -> [NSRange] {
      textView.emphasisManager?.getEmphases(for: FileTextView.Coordinator.bracketGroup)
        .map(\.range).sorted { $0.location < $1.location } ?? []
    }
    textView.selectionManager.setSelectedRange(NSRange(location: 5, length: 0))
    XCTAssertEqual(marks(), [NSRange(location: 1, length: 1), NSRange(location: 5, length: 1)])

    textView.insertText("x")
    XCTAssertNil(document.syntax, "the edit waits to be parsed again")
    XCTAssertEqual(
      marks(), [NSRange(location: 1, length: 1), NSRange(location: 6, length: 1)],
      "the marks stay on the pair, the string's `)` still skipped")
  }

  func testStationaryCaretRechecksThePartnerAfterAnEditAndAReparse() async throws {
    let file = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "a.swift", location: nil), owner: nil)
    defer { file.close() }
    file.apply(FileContents(data: Data("f(1)".utf8), access: .writable))
    coordinator.document = file
    coordinator.showText(of: file, tokens: ThemeTokens(preview: nil))
    file.attach(container.textView, listener: coordinator)
    try await file.waitForParse("the initial parse of f(1)")
    let group = FileTextView.Coordinator.bracketGroup
    container.textView.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    XCTAssertEqual(emphases(group).map(\.location).sorted(), [1, 3])

    // Another tab adds a comment containing a close paren. Until the parse arrives, that
    // paren looks like the partner. The caret stays at 1 throughout.
    file.edit(in: NSRange(location: 3, length: 0), with: " // )\n")
    coordinator.drawBrackets()
    XCTAssertEqual(emphases(group).map(\.location).sorted(), [1, 7])
    try await file.waitForParse("the reparse after inserting a comment")
    XCTAssertEqual(emphases(group).map(\.location).sorted(), [1, 9])
  }

  /// The caret is drawn in the theme's text colour, and follows a theme change: the engine's own
  /// default resolved once, to white in a light theme on a Mac in Dark Mode.
  func testTheCaretIsTheThemesTextColour() throws {
    let find = FileFindModel()
    func tokens(dark: Bool) -> ThemeTokens {
      ThemeTokens(
        preview: ThemePreview(
          name: dark ? "dark fixture" : "light fixture",
          background: dark
            ? NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1)
            : NSColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1),
          foreground: dark
            ? NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1)
            : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 1),
          palette: (0..<8).map { _ in NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1) }))
    }
    func view(_ tokens: ThemeTokens, generation: Int) -> FileTextView {
      FileTextView(
        document: document, isEditable: true, typography: EditorTypography(size: 12),
        tokens: tokens, themeGeneration: generation, label: "lines.txt", find: find,
        findKey: 1, isFocused: true)
    }
    let light = tokens(dark: false)
    let host = NSHostingView(rootView: view(light, generation: 0))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let shown = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    XCTAssertEqual(shown.textView.selectionManager.insertionPointColor, light.nsFg)

    let dark = tokens(dark: true)
    host.rootView = view(dark, generation: 1)
    host.layoutSubtreeIfNeeded()
    XCTAssertEqual(shown.textView.selectionManager.insertionPointColor, dark.nsFg)
  }

  /// A file whose indentation comes out at the engine's own default (tabs, 4 wide: a Go file)
  /// still draws its tabs 4 spaces wide, not at Core Text's stops.
  func testTabsAtTheDefaultWidthAreDrawnAtThatWidth() throws {
    let view = FileTextView(
      document: document, isEditable: true, typography: EditorTypography(size: 12),
      tokens: ThemeTokens(preview: nil), themeGeneration: 0, label: "lines.txt",
      find: FileFindModel(), findKey: 1, isFocused: true, indentation: .tabs(4))
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let textView = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self)).textView
    let style = try XCTUnwrap(textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle)
    let space = (" " as NSString).size(withAttributes: [.font: textView.font]).width
    XCTAssertEqual(style.defaultTabInterval, space * 4, accuracy: 0.01)
  }

  /// VoiceOver calls the text by its file's name, and says when it is read-only (#894); the label
  /// follows the file becoming writable.
  func testVoiceOverNamesTheTextByItsFileAndSaysWhenItIsReadOnly() throws {
    func view(isEditable: Bool) -> FileTextView {
      FileTextView(
        document: document, isEditable: isEditable, typography: EditorTypography(size: 12),
        tokens: ThemeTokens(preview: nil), themeGeneration: 0, label: "lines.txt",
        find: FileFindModel(), findKey: 1, isFocused: true)
    }
    let host = NSHostingView(rootView: view(isEditable: false))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let textView = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self)).textView
    XCTAssertEqual(textView.accessibilityLabel(), "lines.txt, read-only")
    host.rootView = view(isEditable: true)
    host.layoutSubtreeIfNeeded()
    XCTAssertEqual(textView.accessibilityLabel(), "lines.txt")
  }

  // MARK: - Switching tabs

  func testReturningToTheSameTabReusesItsSelectionScrollAndSharedHistory() throws {
    let tab = UUID()
    defer { TerminalTabs.shared.fileEditors.remove(tab) }
    var editor = focusView(isFocused: true, takesKeyboard: false)
    editor.tabID = tab
    let host = NSHostingView(rootView: AnyView(editor))
    host.frame = window.contentView!.bounds
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let first = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    let view = first.textView
    view.layout()
    view.insertText("A")
    let selection = NSRange(location: 4000, length: 3)
    view.selectionManager.setSelectedRange(selection)
    view.scrollToRange(selection, center: true)
    view.layout()
    let top = first.scrollView.contentView.bounds.minY
    XCTAssertGreaterThan(top, 0)

    host.rootView = AnyView(EmptyView())
    host.layoutSubtreeIfNeeded()
    XCTAssertNil(first.window)
    XCTAssertNil(view.delegate)
    XCTAssertFalse(view.undoManager === document.undoManager)
    var readOnly = focusView(isFocused: true, takesKeyboard: false, isEditable: false)
    readOnly.tabID = tab
    host.rootView = AnyView(readOnly)
    host.layoutSubtreeIfNeeded()
    let returned = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    XCTAssertTrue(returned === first)
    XCTAssertEqual(view.selectionManager.textSelections.map(\.range), [selection])
    XCTAssertEqual(returned.scrollView.contentView.bounds.minY, top, accuracy: 1)
    XCTAssertEqual(view.accessibilityLabel(), "lines.txt, read-only")
    XCTAssertFalse(view.isEditable)
    XCTAssertTrue(view.undoManager === document.undoManager)
    host.rootView = AnyView(editor)
    host.layoutSubtreeIfNeeded()
    view.selectionManager.setSelectedRange(NSRange(location: 1, length: 0))
    view.insertText("B")
    view.perform(NSSelectorFromString("undo:"), with: nil)
    XCTAssertEqual(document.snapshot, "A" + source, "typing before switching is a separate edit")
    view.perform(NSSelectorFromString("undo:"), with: nil)
    XCTAssertEqual(document.snapshot, source)
  }

  func testEditingWhileHiddenInvalidatesTheParkedEditorEvenAtTheSameLength() throws {
    let tab = UUID()
    defer { TerminalTabs.shared.fileEditors.remove(tab) }
    var editor = focusView(isFocused: true, takesKeyboard: false)
    editor.tabID = tab
    let host = NSHostingView(rootView: AnyView(editor))
    host.frame = window.contentView!.bounds
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let first = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    host.rootView = AnyView(EmptyView())
    host.layoutSubtreeIfNeeded()
    XCTAssertTrue(document.isEvictable)
    document.edit(in: NSRange(location: 0, length: 4), with: "LINE")
    XCTAssertTrue(first.textView.string.hasPrefix("line"), "a parked editor isn't mirrored")
    host.rootView = AnyView(editor)
    host.layoutSubtreeIfNeeded()
    let next = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    XCTAssertFalse(first === next)
    XCTAssertTrue(next.textView.string.hasPrefix("LINE"))
  }

  func testClosedAndSupersededEditorsCannotReturnToTheCache() {
    let cache = FileEditorCache()
    let tab = UUID()
    let replacement = FileTextView.Coordinator()
    let old = FileTextView.Coordinator()
    old.container = container
    old.document = document
    old.themeGeneration = 0
    XCTAssertNil(cache.take(tab, for: document, theme: 0, owner: old))
    XCTAssertNil(cache.take(tab, for: document, theme: 0, owner: replacement))
    cache.park(tab, owner: old)
    XCTAssertNil(cache.take(tab, for: document, theme: 0, owner: old))
    cache.remove(tab)
    cache.park(tab, owner: old)
    XCTAssertNil(cache.take(tab, for: document, theme: 0, owner: replacement))
  }

  func testOnlyFourRecentlyHiddenEditorsAreKept() {
    let cache = FileEditorCache()
    let tabs = (0..<5).map { _ in UUID() }
    coordinator.document = document
    coordinator.themeGeneration = 0
    for tab in tabs {
      let editor = FileTextContainerView()
      coordinator.container = editor
      _ = cache.take(tab, for: document, theme: 0, owner: coordinator)
      withExtendedLifetime(editor) { cache.park(tab, owner: coordinator) }
    }
    XCTAssertNil(cache.take(tabs[0], for: document, theme: 0, owner: coordinator))
    XCTAssertNotNil(cache.take(tabs[1], for: document, theme: 0, owner: coordinator))
    XCTAssertNil(cache.take(tabs[2], for: document, theme: 1, owner: coordinator))
  }

  // MARK: - Taking the keyboard

  /// How many times the view told its tab it took the keyboard.
  private var keyboardTakenCount = 0

  private func focusView(isFocused: Bool, takesKeyboard: Bool, isEditable: Bool = true)
    -> FileTextView
  {
    FileTextView(
      document: document, isEditable: isEditable, typography: EditorTypography(size: 12),
      tokens: ThemeTokens(preview: nil), themeGeneration: 0, label: "lines.txt",
      find: FileFindModel(), findKey: 1, isFocused: isFocused,
      takesKeyboard: takesKeyboard,
      onKeyboardTaken: { [weak self] in self?.keyboardTakenCount += 1 })
  }

  /// Spins the run loop until `done`, or about a second.
  private func spin(until done: () -> Bool) {
    let deadline = Date().addingTimeInterval(1)
    while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
  }

  /// The view in a window beside a text field holding the keyboard, as a terminal or the Files
  /// tree would.
  private func show(_ view: FileTextView) throws -> (
    host: NSHostingView<FileTextView>, text: TextView, other: NSTextField
  ) {
    let other = NSTextField()
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    let root = NSView(frame: host.frame)
    root.addSubview(other)
    root.addSubview(host)
    window.contentView = root
    window.makeFirstResponder(other)
    host.layoutSubtreeIfNeeded()
    let text = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self)).textView
    return (host, text, other)
  }

  private func holdsKeyboard(_ responder: NSResponder) -> Bool {
    window.firstResponder === responder
      || (window.firstResponder as? NSText)?.delegate === responder
  }

  /// A file opened in a new tab takes the keyboard as its text shows, so typing edits it, and
  /// tells its tab once.
  func testAFileJustOpenedTakesTheKeyboard() throws {
    let shown = try show(focusView(isFocused: true, takesKeyboard: true))
    spin { holdsKeyboard(shown.text) && keyboardTakenCount > 0 }
    XCTAssertTrue(holdsKeyboard(shown.text))
    XCTAssertEqual(keyboardTakenCount, 1)
  }

  /// A file already on screen and focused that is opened again (Return on it in Files, ⌘P to it)
  /// takes the keyboard when its tab asks, with nothing else about the view changed. An unfocused
  /// view of it takes nothing and leaves the request standing.
  func testAFileAlreadyShownTakesTheKeyboardWhenItsTabAsks() throws {
    let shown = try show(focusView(isFocused: false, takesKeyboard: false))
    shown.host.rootView = focusView(isFocused: false, takesKeyboard: true)
    shown.host.layoutSubtreeIfNeeded()
    spin { holdsKeyboard(shown.text) }
    XCTAssertFalse(holdsKeyboard(shown.text), "an unfocused view takes nothing")
    XCTAssertEqual(keyboardTakenCount, 0)

    shown.host.rootView = focusView(isFocused: true, takesKeyboard: false)
    shown.host.layoutSubtreeIfNeeded()
    spin { holdsKeyboard(shown.text) }
    XCTAssertFalse(holdsKeyboard(shown.text), "no request, no keyboard")

    shown.host.rootView = focusView(isFocused: true, takesKeyboard: true)
    shown.host.layoutSubtreeIfNeeded()
    spin { holdsKeyboard(shown.text) }
    XCTAssertTrue(holdsKeyboard(shown.text))
  }

  /// Once the text has taken the keyboard, a redraw before the tab has stopped asking doesn't take
  /// it back from where the user moved it, such as find's field opened at once.
  func testARequestTakesTheKeyboardOnce() throws {
    let shown = try show(focusView(isFocused: true, takesKeyboard: true))
    spin { holdsKeyboard(shown.text) }
    XCTAssertTrue(holdsKeyboard(shown.text))

    window.makeFirstResponder(shown.other)
    shown.host.rootView = focusView(isFocused: true, takesKeyboard: true)
    shown.host.layoutSubtreeIfNeeded()
    spin { holdsKeyboard(shown.text) }
    XCTAssertFalse(holdsKeyboard(shown.text))
    XCTAssertEqual(keyboardTakenCount, 1)
  }

  /// A view of the file that shows with no request leaves the keyboard where it is.
  func testAFileShownWithoutARequestLeavesTheKeyboard() throws {
    let shown = try show(focusView(isFocused: true, takesKeyboard: false))
    spin { holdsKeyboard(shown.text) }
    XCTAssertFalse(holdsKeyboard(shown.text))
    XCTAssertTrue(holdsKeyboard(shown.other))
  }

  /// Settings ▸ Editor's line height and caret reach a file already shown: the engine takes each,
  /// and a block draws its character in the theme's background.
  func testTheLineHeightAndCaretSettingsReachTheText() throws {
    let find = FileFindModel()
    let tokens = ThemeTokens(preview: nil)
    func view(lineHeight: Double, shape: EditorCaretShape, blinks: Bool) -> FileTextView {
      FileTextView(
        document: document, isEditable: true,
        typography: EditorTypography(
          size: 12, lineHeight: lineHeight, caretShape: shape, caretBlinks: blinks),
        tokens: tokens, themeGeneration: 0, label: "lines.txt", find: find, findKey: 1,
        isFocused: true)
    }
    let host = NSHostingView(rootView: view(lineHeight: 1, shape: .bar, blinks: true))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let textView = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self)).textView
    XCTAssertEqual(textView.lineHeight, 1)
    XCTAssertEqual(textView.selectionManager.caretShape, .bar)
    XCTAssertTrue(textView.selectionManager.caretBlinks)

    host.rootView = view(lineHeight: 1.5, shape: .block, blinks: false)
    host.layoutSubtreeIfNeeded()
    XCTAssertEqual(textView.lineHeight, 1.5)
    XCTAssertEqual(textView.selectionManager.caretShape, .block)
    XCTAssertFalse(textView.selectionManager.caretBlinks)
    XCTAssertEqual(textView.selectionManager.caretTextColor, tokens.nsBg)
  }

  /// Zoom (or Settings ▸ Editor) changes the font of a file already shown: every line takes the
  /// new size, those out of view too, and the line numbers follow it.
  func testAFontChangeOnALoadedFileResizesEveryLineAndTheGutter() throws {
    let find = FileFindModel()
    func view(_ size: Double, wraps: Bool = true, override: Bool? = nil) -> FileTextView {
      FileTextView(
        document: document, isEditable: true,
        typography: EditorTypography(size: size, softWrap: wraps), softWrapOverride: override,
        tokens: ThemeService.shared.tokens, themeGeneration: 0, label: "lines.txt", find: find,
        findKey: 1, isFocused: true)
    }
    let host = NSHostingView(rootView: view(12))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let shown = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    shown.textView.layout()
    XCTAssertEqual(
      shown.scrollView.contentView.bounds.minY, -shown.scrollView.contentInsets.top,
      "a file opens at its top, the top inset above it")
    let height = shown.textView.layoutManager.estimatedHeight()
    let gutterWidth = shown.gutter.frame.width

    host.rootView = view(24)
    host.layoutSubtreeIfNeeded()
    shown.textView.layout()
    XCTAssertEqual(shown.textView.font.pointSize, 24)
    XCTAssertGreaterThan(
      shown.textView.layoutManager.estimatedHeight(), height * 1.8,
      "lines out of view take the new size too")
    XCTAssertGreaterThan(shown.gutter.frame.width, gutterWidth)
    XCTAssertEqual(shown.gutter.font.pointSize, 22)

    // Wrap off: the text scrolls sideways.
    host.rootView = view(24, wraps: false)
    host.layoutSubtreeIfNeeded()
    XCTAssertFalse(shown.textView.wrapLines)
    XCTAssertTrue(shown.scrollView.hasHorizontalScroller)

    // The tab's own View ▸ Soft Wrap wins over Settings ▸ Editor's.
    host.rootView = view(24, wraps: false, override: true)
    host.layoutSubtreeIfNeeded()
    XCTAssertTrue(shown.textView.wrapLines)
  }

  /// Find is shared by every pane: a file tab draws its matches only once they are in its own
  /// text, not another pane's from before its text was handed over.
  func testAFileTabDrawsOnlyMatchesInItsOwnText() async throws {
    let find = FileFindModel()
    find.open()
    find.setNeedle("needle")
    find.setSource(text: source, key: "the other pane")
    await find.pendingSearch?.value
    XCTAssertFalse(find.matches.isEmpty)
    let host = NSHostingView(
      rootView: FileTextView(
        document: document, isEditable: true, typography: EditorTypography(size: 12),
        tokens: ThemeService.shared.tokens, themeGeneration: 0, label: "lines.txt", find: find,
        findKey: "this pane", isFocused: true))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let shown = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    let current = FileTextView.Coordinator.currentGroup
    XCTAssertTrue(
      (shown.textView.emphasisManager?.getEmphases(for: current) ?? []).isEmpty,
      "not the other pane's")

    find.setSource(text: source, key: "this pane")
    await find.pendingSearch?.value
    host.layoutSubtreeIfNeeded()
    XCTAssertFalse((shown.textView.emphasisManager?.getEmphases(for: current) ?? []).isEmpty)
  }

  /// Find's current match far along an unwrapped line not laid out yet: it is scrolled to where
  /// the match is, not to the line's start. The line is 500 characters, short of the 512 at
  /// which the engine breaks a line all the same, so the match is far to the right.
  func testFindScrollsToAMatchFarAlongAnUnwrappedLine() {
    let short = (0..<200).map { "short \($0)" }.joined(separator: "\n")
    let text = short + "\n" + String(repeating: "x", count: 500) + "needle\n" + short
    let needle = (text as NSString).range(of: "needle")
    container.textView.wrapLines = false
    container.textView.setText(text)
    container.textView.updateFrameIfNeeded()
    container.textView.layout()

    coordinator.applyFind(
      matches: [FileFindMatch(line: 200, range: 500..<506, textRange: needle)],
      current: 0, generation: 1)
    let rect = try? XCTUnwrap(container.textView.layoutManager.rectForOffset(needle.location))
    XCTAssertGreaterThan(rect?.minX ?? 0, 1_000, "far to the right")
    XCTAssertTrue(
      container.textView.visibleRect.contains(rect ?? .zero),
      "in view: visible \(container.textView.visibleRect), match \(String(describing: rect))")
  }

  /// When the text reflows (a narrower pane, or wrap turned off or on), find's matches are drawn
  /// again where their text now is, not left where it was.
  func testFindDrawsItsMatchesAgainWhenTheTextReflows() {
    let text = (0..<60).map { "word\($0)" }.joined(separator: " ") + " needle\nend"
    let needle = (text as NSString).range(of: "needle")
    container.textView.setText(text)
    container.textView.updateFrameIfNeeded()
    container.textView.layout()
    coordinator.applyFind(
      matches: [FileFindMatch(line: 0, range: needle.location..<needle.max, textRange: needle)],
      current: 0, generation: 1)
    func drawnAt() -> CGFloat? {
      (container.textView.layer?.sublayers ?? []).first {
        $0 is CAShapeLayer && !$0.frame.isEmpty
      }?.frame.midY
    }
    func textAt() -> CGFloat? {
      container.textView.layoutManager.rectForOffset(needle.location)?.midY
    }
    XCTAssertEqual(drawnAt() ?? 0, textAt() ?? -100, accuracy: 3)

    // Narrower: the line wraps onto more rows, and the needle moves down.
    let before = textAt() ?? 0
    window.setContentSize(NSSize(width: 300, height: 400))
    container.frame = NSRect(x: 0, y: 0, width: 300, height: 400)
    container.layoutSubtreeIfNeeded()
    container.textView.updateFrameIfNeeded()
    container.textView.layout()
    XCTAssertGreaterThan(textAt() ?? 0, before, "the needle moved down")
    XCTAssertEqual(drawnAt() ?? 0, textAt() ?? -100, accuracy: 3, "narrower")

    // Wrap off: one row.
    container.textView.wrapLines = false
    container.textView.updateFrameIfNeeded()
    container.textView.layout()
    XCTAssertEqual(drawnAt() ?? 0, textAt() ?? -100, accuracy: 3, "wrap off")
  }

  /// A zoom lays the text out again at the new size, after find has drawn: its matches are drawn
  /// again where the text then is. With wrap off the view's text and width stay the same, which
  /// once left the redrawn matches without a shape.
  func testFindDrawsItsMatchesAgainAfterAZoom() {
    let text = "let needle = 1\nend"
    let needle = (text as NSString).range(of: "needle")
    let textView = container.textView
    textView.wrapLines = false
    textView.setText(text)
    textView.updateFrameIfNeeded()
    textView.layout()
    coordinator.applyFind(
      matches: [FileFindMatch(line: 0, range: needle.location..<needle.max, textRange: needle)],
      current: 0, generation: 1)
    func drawn() -> CGRect? {
      (textView.layer?.sublayers ?? []).first { $0 is CAShapeLayer && !$0.frame.isEmpty }?.frame
    }
    XCTAssertNotNil(drawn())

    // ⌘+, as `FileTextView.update` does it; the layout comes on the next pass.
    textView.setFont(.monospacedSystemFont(ofSize: 24, weight: .regular), textColor: .black)
    coordinator.redrawFind()
    textView.layout()
    let rect = textView.layoutManager.rectForOffset(needle.location)
    XCTAssertEqual(drawn()?.midY ?? -100, rect?.midY ?? 0, accuracy: 3, "drawn at the new size")
    XCTAssertGreaterThan(drawn()?.height ?? 0, 20, "as tall as the new size")
  }

  /// At the top of the file, a zoom in and out leaves the text where it was: the top inset
  /// above it, not more.
  func testAZoomAtTheTopKeepsTheTopInset() {
    container.scrollView.contentView.scroll(to: NSPoint(x: 0, y: -8))
    let textView = container.textView
    let font = textView.font
    textView.setFont(
      .monospacedSystemFont(ofSize: font.pointSize + 1, weight: .regular), textColor: .white)
    textView.layout()
    XCTAssertEqual(container.scrollView.contentView.bounds.minY, -8, "zoomed in")
    textView.setFont(font, textColor: .white)
    textView.layout()
    XCTAssertEqual(container.scrollView.contentView.bounds.minY, -8, "back to its size")
  }

  /// The gutter draws the numbers of the lines in view, not only its fill and rule: at the top of
  /// the file too, where the clip view starts the top inset above the text.
  func testTheGutterDrawsTheNumbersInView() throws {
    let gutter = container.gutter
    gutter.fill = .black
    gutter.ruleColour = .black
    gutter.numberColour = .white
    // At the top as the app shows it: the clip view starts the top inset above the text.
    container.scrollView.contentView.scroll(to: NSPoint(x: 0, y: -8))
    XCTAssertEqual(container.scrollView.contentView.bounds.minY, -8)
    let rep = try XCTUnwrap(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
    gutter.cacheDisplay(in: gutter.bounds, to: rep)
    var lit = 0
    for x in stride(from: 0, to: rep.pixelsWide, by: 1) {
      for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
        if let colour = rep.colorAt(x: x, y: y), colour.brightnessComponent > 0.5 { lit += 1 }
      }
    }
    XCTAssertGreaterThan(lit, 50, "numbers drawn")
  }

  /// AppKit may hand the gutter a dirty rect past its bounds (views don't clip to their bounds
  /// since macOS 14). Painting all of it covered the pane's title bar above a file tab.
  func testTheGutterPaintsNothingOutsideItsBounds() throws {
    let gutter = container.gutter
    gutter.fill = .black
    gutter.ruleColour = .black
    let margin = 30
    let width = Int(gutter.bounds.width)
    let height = Int(gutter.bounds.height) + 2 * margin
    let rep = try XCTUnwrap(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.cgContext.translateBy(x: 0, y: CGFloat(margin))
    gutter.draw(gutter.bounds.insetBy(dx: 0, dy: -CGFloat(margin)))
    NSGraphicsContext.restoreGraphicsState()

    func painted(_ rows: Range<Int>) -> Int {
      rows.reduce(0) { count, y in
        count + (0..<width).filter { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0 }.count
      }
    }
    XCTAssertGreaterThan(painted(margin..<(height - margin)), 0, "the gutter is filled")
    XCTAssertEqual(painted(0..<margin), 0, "nothing above it")
    XCTAssertEqual(painted((height - margin)..<height), 0, "nothing below it")
  }

  func testTheGutterIsAsWideAsTheLastLineNumber() {
    let gutter = container.gutter
    XCTAssertEqual(gutter.width(lineCount: 9), gutter.width(lineCount: 99))
    XCTAssertGreaterThan(gutter.width(lineCount: 1_000), gutter.width(lineCount: 999))
    XCTAssertEqual(gutter.frame.width, gutter.width(lineCount: 3_000))
    XCTAssertEqual(container.scrollView.frame.minX, gutter.frame.maxX)
  }
}

extension NSView {
  /// The first view of type `T` in this view's subtree, depth first.
  func firstSubview<T: NSView>(of type: T.Type) -> T? {
    for subview in subviews {
      if let found = subview as? T ?? subview.firstSubview(of: type) { return found }
    }
    return nil
  }
}
