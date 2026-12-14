import AppKit
import SwiftUI
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

/// Times the file tab's first paint (#895), repeated bracket layout and typing. The 50 ms paint
/// budget starts with a prepared document and ends when the editor's rows have drawn. Report
/// preparation separately, including how much of it still runs on the main actor.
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

  private static func displayLayers(_ layer: CALayer) {
    layer.displayIfNeeded()
    for sublayer in layer.sublayers ?? [] { displayLayers(sublayer) }
  }

  /// How many layers under `layer` hold an image: the rows drawn.
  private static func layersWithContents(_ layer: CALayer) -> Int {
    (layer.contents == nil ? 0 : 1)
      + (layer.sublayers ?? []).reduce(0) { $0 + layersWithContents($1) }
  }

  // Value: protects=the file tab's 50 ms first paint at 1 MB; fails_when=the median paint misses
  // it, or no row was drawn (the timing would be of an empty view); why_new=the file tab moved
  // to the text engine; seam=FileTextView mounted in SwiftUI; no_claim=paint
  // after highlighting lands (it lands after the first paint, off the main thread).
  func testFirstPaintOfAOneMegabyteFile() async throws {
    let content = sourceUnderOneMegabyte()
    XCTAssertGreaterThan(content.utf8.count, 900_000)
    let tokens = ThemeService.shared.tokens
    let bytes = FileContents(data: Data(content.utf8), access: .writable)

    var elapsed: [Double] = []
    var preparation: [Double] = []
    var installation: [Double] = []
    var drawn = 0
    for _ in 0..<Self.samples {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled],
        backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let document = Workroom.FileDocument(
        key: .init(directory: "/nowhere", path: "bench.swift", location: nil), owner: nil)
      let prepare = DispatchTime.now()
      let file = await document.prepare(bytes)
      let install = DispatchTime.now()
      document.apply(file)
      installation.append(Self.milliseconds(since: install))
      preparation.append(Self.milliseconds(since: prepare))
      let editor = FileTextView(
        document: document, isEditable: true, typography: .defaults, tokens: tokens,
        themeGeneration: 0, label: "bench.swift", find: FileFindModel(), findKey: 1, isFocused: true
      )

      let start = DispatchTime.now()
      let host = NSHostingView(rootView: editor.themeTokensRoot())
      window.contentView = host
      window.layoutIfNeeded()
      host.layoutSubtreeIfNeeded()
      let container = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
      container.textView.layout()
      window.displayIfNeeded()
      // The rows draw into images of their own layers, as a frame on screen draws them: off
      // screen, AppKit's display pass doesn't reach them.
      if let layer = container.layer { Self.displayLayers(layer) }
      elapsed.append(Self.milliseconds(since: start))

      drawn = container.textView.layer.map(Self.layersWithContents) ?? 0
      document.close()
      window.close()
    }
    XCTAssertGreaterThan(drawn, 10, "no rows were drawn")

    let sorted = elapsed.sorted()
    let median = sorted[sorted.count / 2]
    let line = String(
      format: "first paint, %d bytes: median %.1f ms (min %.1f, max %.1f, n=%d)",
      content.utf8.count, median, sorted.first!, sorted.last!, elapsed.count)
    print("\n=== File tab first paint benchmark (Debug) ===\n\(line)")
    print("document preparation, median ms: \(preparation.sorted()[Self.samples / 2])")
    print("main actor installation, median ms: \(installation.sorted()[Self.samples / 2])")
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
        "preparation_ms": preparation.map(BenchmarkFixtures.round),
        "installation_ms": installation.map(BenchmarkFixtures.round),
        "budget_ms": Self.budgetMilliseconds,
      ], to: BenchmarkFixtures.reportURL(named: "file-tab-paint"))
    XCTAssertLessThan(median, Self.budgetMilliseconds, line)
  }

  private static func milliseconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
  }

  /// Include the typing debounce and publishing the new parse, not just tree construction.
  func testEditToNewSyntax() async throws {
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "bench.swift", location: nil), owner: nil)
    defer { document.close() }
    let text = sourceUnderOneMegabyte()
    document.apply(FileContents(data: Data(text.utf8), access: .writable))
    try await document.waitForParse("the initial Swift benchmark parse")
    let line = (text as NSString).lineRange(for: NSRange(location: document.length / 2, length: 0))
    var samples: [Double] = []
    for _ in 0..<Self.samples {
      let start = DispatchTime.now()
      document.edit(in: NSRange(location: line.location, length: 0), with: " ")
      try await document.waitForParse("the benchmark edit")
      samples.append(Self.milliseconds(since: start))
      XCTAssertEqual(document.syntax?.utf16Length, document.length)
    }
    print(
      "file tab edit to syntax including debounce: median \(samples.sorted()[Self.samples / 2]) ms")
  }

  /// Switch away and back without changing the document. Include SwiftUI mount, line indexing
  /// and the first visible rows. A plain file keeps background parsing out of this measurement.
  func testReturningToALargeFile() throws {
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "bench.txt", location: nil), owner: nil)
    defer { document.close() }
    let text = String(repeating: sourceUnderOneMegabyte(), count: 4)
    document.apply(FileContents(data: Data(text.utf8), access: .writable))
    let tab = UUID()
    defer { TerminalTabs.shared.fileEditors.remove(tab) }
    let editor = FileTextView(
      document: document, isEditable: true, typography: .defaults,
      tokens: ThemeService.shared.tokens,
      themeGeneration: 0, label: "bench.txt", find: FileFindModel(), findKey: 1, isFocused: true,
      tabID: tab)
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    var samples: [Double] = []
    for index in 0...Self.samples {
      let start = DispatchTime.now()
      host.rootView = AnyView(editor.themeTokensRoot())
      host.layoutSubtreeIfNeeded()
      let container = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self))
      container.textView.layout()
      if let layer = container.layer { Self.displayLayers(layer) }
      if index > 0 { samples.append(Self.milliseconds(since: start)) }
      XCTAssertEqual(container.textView.documentRange.length, document.length)
      host.rootView = AnyView(EmptyView())
      host.layoutSubtreeIfNeeded()
      XCTAssertNil(host.firstSubview(of: FileTextContainerView.self))
    }
    print(
      "file tab return, \(text.utf8.count) bytes: median \(samples.sorted()[Self.samples / 2]) ms")
  }

  /// Scrolling generates layout notifications without moving the caret. Time the same redraw
  /// at a bracket with a known partner, once on arrival and again on each layout pass.
  func testRepeatedBracketLayout() async throws {
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "bench.swift", location: nil), owner: nil)
    defer { document.close() }
    let text = "f(\")\")\n" + BenchmarkFixtures.swiftSource(lines: 1_000)
    document.apply(FileContents(data: Data(text.utf8), access: .writable))
    try await document.waitForParse("bracket benchmark's initial parse")
    let container = FileTextContainerView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    let coordinator = FileTextView.Coordinator()
    coordinator.container = container
    coordinator.document = document
    let view = container.textView
    view.setText(text)
    view.layout()
    var uncached: [Double] = []
    var elapsed: [Double] = []
    for index in 0..<31 {
      // Either side of the same opening bracket. No observers here: the first draw does
      // the lookup, and the second is the layout notification for that same selection.
      view.selectionManager.setSelectedRange(NSRange(location: 1 + index % 2, length: 0))
      let lookup = DispatchTime.now()
      coordinator.drawBrackets()
      uncached.append(Self.milliseconds(since: lookup))
      let start = DispatchTime.now()
      coordinator.drawBrackets()
      elapsed.append(Self.milliseconds(since: start))
    }
    let marks = view.emphasisManager?.getEmphases(for: FileTextView.Coordinator.bracketGroup)
    XCTAssertEqual(marks?.map(\.range.location).sorted(), [1, 5])
    let median = elapsed.sorted()[elapsed.count / 2]
    print(
      "bracket layout, lookup median \(uncached.sorted()[uncached.count / 2]) ms, repeated median \(median) ms"
    )
    XCTAssertLessThan(median, 1)
  }

  /// Include the real delegate, mirrored buffer and parse scheduling on each key. A multilingual
  /// buffer makes an accidental conversion of the entire document on every key easy to see.
  func testTypingInALargeFile() throws {
    let document = Workroom.FileDocument(
      key: .init(directory: "/nowhere", path: "bench.swift", location: nil), owner: nil)
    defer { document.close() }
    let line = "let text = \"こんにちは κόσμε 👋\"\n"
    let text = String(repeating: line, count: 8_000_000 / line.utf8.count)
    document.apply(FileContents(data: Data(text.utf8), access: .writable))
    let host = NSHostingView(
      rootView: FileTextView(
        document: document, isEditable: true, typography: .defaults,
        tokens: ThemeService.shared.tokens, themeGeneration: 0, label: "bench.swift",
        find: FileFindModel(), findKey: 1, isFocused: true
      ).themeTokensRoot())
    host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
    host.layoutSubtreeIfNeeded()
    let view = try XCTUnwrap(host.firstSubview(of: FileTextContainerView.self)).textView
    var elapsed: [Double] = []
    for _ in 0..<31 {
      let start = DispatchTime.now()
      view.insertText("x")
      elapsed.append(Self.milliseconds(since: start))
    }
    XCTAssertEqual(document.edits, elapsed.count)
    let median = elapsed.sorted()[elapsed.count / 2]
    print(
      "file tab typing, \(text.utf8.count) bytes: median \(median) ms, max \(elapsed.max()!) ms")
    XCTAssertLessThan(median, 8)
  }
}
