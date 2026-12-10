import AppKit
import SyntaxHighlighting
import TextEngine
import XCTest

@testable import Workroom

/// Times a file tab's first paint (#895): a Swift file just under 1 MB set into the file tab's text
/// view, laid out and drawn in a window, as when the tab opens. Its budget is 50 ms.
///
/// A benchmark, not a test: it skips unless `WORKROOM_BENCH=1` reaches the test process, which
/// `make app-bench-file-tab` arranges (a Debug build, like every app-test run), and it fails when
/// the median misses the budget.
@MainActor
final class FileTabPaintBenchmarkTests: XCTestCase {

  private static let samples = 7
  private static let budgetMilliseconds = 50.0

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run it with `make app-bench-file-tab`")
  }

  /// The generated Swift source cut to the last whole line under 1 MB.
  private func sourceUnderOneMegabyte() -> String {
    let source = BenchmarkFixtures.swiftSource(lines: 40_000)
    var bytes = 0
    var end = source.startIndex
    for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
      let next = bytes + line.utf8.count + 1
      guard next < 1_000_000 else { break }
      bytes = next
      end = source.index(line.endIndex, offsetBy: 1, limitedBy: source.endIndex) ?? source.endIndex
    }
    return String(source[..<end])
  }

  // Value: protects=the file tab's 50 ms first paint at 1 MB; fails_when=the median paint misses
  // it, or nothing was laid out (the timing would be of an empty view); why_new=the file tab moved
  // to the text engine; seam=FileTextContainerView, as FileTextView builds it; no_claim=paint
  // after highlighting lands (it lands after the first paint, off the main thread).
  func testFirstPaintOfAOneMegabyteFile() throws {
    let content = sourceUnderOneMegabyte()
    XCTAssertGreaterThan(content.utf8.count, 900_000)
    let tokens = ThemeService.shared.tokens
    let font = EditorTypography.defaults.font(zoom: 0)

    var elapsed: [Double] = []
    var laidOut = 0
    for _ in 0..<Self.samples {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let container = FileTextContainerView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
      container.textView.font = font
      container.textView.textColor = tokens.nsFg
      window.contentView = container
      window.layoutIfNeeded()

      let start = DispatchTime.now()
      container.textView.setText(content)
      let highlighter = FileTabHighlighter(
        textView: container.textView, content: content, grammar: .swift, tokens: tokens)
      container.layoutGutter()
      window.layoutIfNeeded()
      container.textView.layout()
      window.displayIfNeeded()
      elapsed.append(
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)

      laidOut = container.textView.layoutManager.visibleLines().reduce(0) { count, _ in count + 1 }
      highlighter.stop()
      window.close()
    }
    XCTAssertGreaterThan(laidOut, 10, "nothing was laid out")

    let sorted = elapsed.sorted()
    let median = sorted[sorted.count / 2]
    let line = String(
      format: "first paint, %d bytes: median %.1f ms (min %.1f, max %.1f, n=%d)",
      content.utf8.count, median, sorted.first!, sorted.last!, elapsed.count)
    print("\n=== File tab first paint benchmark (Debug) ===\n\(line)")
    try BenchmarkFixtures.write(
      [
        "date": ISO8601DateFormatter().string(from: Date()),
        "os": ProcessInfo.processInfo.operatingSystemVersionString,
        "configuration": "Debug",
        "bytes": content.utf8.count,
        "median_ms": BenchmarkFixtures.round(median),
        "min_ms": BenchmarkFixtures.round(sorted.first!),
        "max_ms": BenchmarkFixtures.round(sorted.last!),
        "samples_ms": elapsed.map(BenchmarkFixtures.round),
        "budget_ms": Self.budgetMilliseconds,
      ], to: BenchmarkFixtures.reportURL(named: "file-tab-paint"))
    XCTAssertLessThan(median, Self.budgetMilliseconds, line)
  }
}
