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
        isFocused: true)
    }
    let host = NSHostingView(rootView: view(12))
    host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let shown = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
    shown.textView.layout()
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
