import AppKit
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

  func testTheGutterIsAsWideAsTheLastLineNumber() {
    let gutter = container.gutter
    XCTAssertEqual(gutter.width(lineCount: 9), gutter.width(lineCount: 99))
    XCTAssertGreaterThan(gutter.width(lineCount: 1_000), gutter.width(lineCount: 999))
    XCTAssertEqual(gutter.frame.width, gutter.width(lineCount: 3_000))
    XCTAssertEqual(container.scrollView.frame.minX, gutter.frame.maxX)
  }
}
