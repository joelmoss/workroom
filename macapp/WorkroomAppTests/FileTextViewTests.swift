import AppKit
import SwiftUI
import TextEngine
import XCTest

@testable import Workroom

/// The file tab's text view (#895): find's matches are drawn only near the view (a file can have
/// thousands, and each is a layer), the current one in its own group and scrolled to; the line
/// numbers' gutter is as wide as the last line's number.
@MainActor
final class FileTextViewTests: XCTestCase {
  private let source = (0..<3_000).map { "line \($0) needle" }.joined(separator: "\n")
  private var window: NSWindow!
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

  /// Zoom (or Settings ▸ Editor) changes the font of a file already shown: every line takes the
  /// new size, those out of view too, and the line numbers follow it.
  func testAFontChangeOnALoadedFileResizesEveryLineAndTheGutter() throws {
    let find = FileFindModel()
    func view(_ size: CGFloat, wraps: Bool = true) -> FileTextView {
      FileTextView(
        content: source, contentID: 1, grammar: nil,
        font: .monospacedSystemFont(ofSize: size, weight: .regular), wraps: wraps,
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
        content: source, contentID: 1, grammar: nil,
        font: .monospacedSystemFont(ofSize: 12, weight: .regular), wraps: true,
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
  fileprivate func firstSubview<T: NSView>(of type: T.Type) -> T? {
    for subview in subviews {
      if let found = subview as? T ?? subview.firstSubview(of: type) { return found }
    }
    return nil
  }
}
