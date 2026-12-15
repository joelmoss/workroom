import AppKit
import DesignSystem
import SyntaxHighlighting
import TextEngine
import WorkroomVCS
import XCTest

@testable import Workroom

@MainActor
final class FileEditorSyntaxBenchmarkTests: DaemonFileIntegrationTestCase {
  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run make app-bench-file-editor")
  }

  /// Timestamp publication itself, so the polling interval of waitForParse isn't in the sample.
  @MainActor
  private final class Listener: @MainActor TextViewDelegate, FileDocumentView {
    let document: FileDocument
    var publications: [ContinuousClock.Instant] = []
    var highlighter: FileTabHighlighter?

    init(_ document: FileDocument) { self.document = document }

    func textView(_ view: TextView, didReplaceContentsIn range: NSRange, with string: String) {
      document.didEdit(in: range, with: string, from: view)
    }

    func documentDidReplaceText(_ document: FileDocument) {}

    func documentDidChangeSyntax(_ document: FileDocument) {
      if document.syntax != nil { publications.append(.now) }
      highlighter?.setParse(document.syntax)
    }
  }

  func testEditToSyntax() async throws {
    for lines in [262, 32_502, 65_002] {
      let source = BenchmarkFixtures.swiftSource(lines: lines)
      try await measure(source, typing: "6")
      try await measure(source, typing: "65536")
    }
  }

  private func measure(_ source: String, typing digits: String) async throws {
    let document = FileDocument(
      key: .init(directory: "/nowhere", path: "bench.swift", location: nil), owner: nil)
    defer { document.close() }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    let view = TextView(string: source)
    scroll.documentView = view
    view.updateFrameIfNeeded()
    view.layout()
    let tokens = ThemeTokens(preview: nil)
    let number = try XCTUnwrap(tokens.syntaxByCategory[.number])
    let listener = Listener(document)
    listener.highlighter = FileTabHighlighter(textView: view, tokens: tokens, parsed: nil)
    defer { listener.highlighter?.stop() }
    let initial = ContinuousClock.now
    document.apply(FileContents(data: Data(source.utf8), access: .writable))
    document.attach(view, listener: listener)
    defer { document.detach(view) }
    try await document.waitForParse("initial Swift parse")
    let first = try XCTUnwrap(listener.publications.first)
    let grammar = try XCTUnwrap(document.grammar)

    var cursor = document.length / 2
    var latency: [Double] = []
    var colourLatency: [Double] = []
    var incremental: [Double] = []
    var publications = 0
    for _ in 0..<7 {
      // Each trial starts after a pause, regardless of how quickly the last one settled.
      try await Task.sleep(for: .milliseconds(160))
      // Replace a different default argument each time. Both inputs change the token's length.
      let match = document.text.range(
        of: "width: Int = 80", options: [],
        range: NSRange(location: cursor, length: document.length - cursor))
      guard match.location != NSNotFound else { return XCTFail("Missing Swift argument") }
      let start = NSMaxRange(match) - 2
      view.scrollToRange(match)
      view.layout()
      let table = view.layoutManager.colourTable
      let previous = try XCTUnwrap(document.syntax)
      listener.publications.removeAll()
      var lastEdit = ContinuousClock.now
      for (index, digit) in digits.enumerated() {
        if index > 0 { try await Task.sleep(for: .milliseconds(60)) }
        let range = NSRange(location: start + index, length: index == 0 ? 2 : 0)
        lastEdit = .now
        document.edit(in: range, with: String(digit))
      }
      // Edited characters start plain. Time until the actual highlighter colours the last
      // typed digit, not a draw call or a capture from the preceding revision.
      let last = start + digits.utf16.count - 1
      XCTAssertNil(table.colour(at: last))
      await document.parse?.value
      let deadline = lastEdit + .seconds(5)
      while table.colour(at: last) != number, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
      }
      colourLatency.append((ContinuousClock.now - lastEdit) / .milliseconds(1))
      guard table.colour(at: last) == number else { return XCTFail("Digit never coloured") }
      let published = try XCTUnwrap(listener.publications.last)
      latency.append((published - lastEdit) / .milliseconds(1))
      publications += listener.publications.count

      let syntax = try XCTUnwrap(document.syntax)
      let token = NSRange(location: start, length: digits.utf16.count)
      let line = document.text.lineRange(for: token)
      let captures = syntax.captures(in: line)
      XCTAssertEqual(document.text.substring(with: token), digits)
      XCTAssertEqual(syntax.utf16Length, document.length)
      XCTAssertTrue(captures.contains { $0.range == token && $0.capture.hasPrefix("number") })
      cursor = NSMaxRange(line)

      // Replay the same change from the preceding tree without debounce, scheduling or snapshot
      // capture. Subtracting the configured pause alone would include timer and main-actor jitter.
      let text = document.snapshot
      let (parsed, elapsed) = await Task.detached(priority: .userInitiated) {
        let began = ContinuousClock.now
        let result = SyntaxDocument(content: text, grammar: grammar, previous: previous)
        return (result, ContinuousClock.now - began)
      }.value
      XCTAssertEqual(try XCTUnwrap(parsed).captures(in: line), captures)
      incremental.append(elapsed / .milliseconds(1))
    }

    let kind = digits.count == 1 ? "single edit" : "\(digits.count)-edit burst at 60 ms"
    let delay = document.reparseDelay / .milliseconds(1)
    let median = latency.sorted()[latency.count / 2]
    let colour = colourLatency.sorted()[colourLatency.count / 2]
    let parse = incremental.sorted()[incremental.count / 2]
    print(
      "editor syntax Swift \(source.utf8.count) bytes, \(kind): n=\(latency.count), "
        + "initial apply to syntax \((first - initial) / .milliseconds(1)) ms, "
        + "publications=\(publications), last edit to syntax median \(median) ms, "
        + "to colour median \(colour) ms, final pause \(delay) ms, "
        + "incremental parse alone median \(parse) ms")
  }

  /// Edit the same declaration in a real file and near the middle of a larger Swift buffer.
  /// Keep whole files: a cut in a string or comment can change the cost of parsing the rest.
  func testTrackedSwiftTyping() async throws {
    let core = FileBenchmarkLink.macapp.appendingPathComponent("WorkroomApp/Core")
    let file = "Terminal/SavedLayout.swift"
    let savedLayout = try Data(contentsOf: core.appendingPathComponent(file))
    try await measureTyping(savedLayout, name: file)

    let paths = try run("git", ["ls-files", "*.swift"], at: core)
    var corpus = Data()
    for path in paths.split(separator: "\n") where path != file {
      let before = corpus.count
      corpus.append(try Data(contentsOf: core.appendingPathComponent(String(path))))
      corpus.append(0x0A)
      if before < 880_000, corpus.count >= 880_000 { corpus.append(savedLayout) }
      if corpus.count >= 1_800_000 { break }
    }
    XCTAssertGreaterThanOrEqual(corpus.count, 1_800_000)
    try await measureTyping(corpus, name: "Core concatenated")
  }

  /// Stress the interval where a new key can cancel an expensive parse. Use distinct
  /// complete Swift files, keeping the edited declaration near the middle of the buffer.
  func testNearLimitSwiftTyping() async throws {
    let root = FileBenchmarkLink.macapp
    let paths = try run(
      "git", ["ls-files", "WorkroomApp/Views/*.swift", "WorkroomAppTests/*.swift"], at: root)
    let probe = try Data(
      contentsOf: root.appendingPathComponent("WorkroomApp/Core/Terminal/SavedLayout.swift"))
    var corpus = Data()
    for path in paths.split(separator: "\n") {
      // Keep the probe unique and the corpus independent of the scheduling tests.
      if path.hasSuffix("FileEditorSyntaxBenchmarkTests.swift")
        || path.hasSuffix("FileDocumentsTests.swift")
      {
        continue
      }
      let file = try Data(contentsOf: root.appendingPathComponent(String(path)))
      guard corpus.count + file.count + probe.count + 2 <= 8_000_000 else { continue }
      let before = corpus.count
      corpus.append(file)
      corpus.append(0x0A)
      if before < 3_900_000, corpus.count >= 3_900_000 { corpus.append(probe) }
      if corpus.count >= 7_800_000 { break }
    }
    XCTAssertGreaterThanOrEqual(corpus.count, 7_800_000)
    try await measureTyping(corpus, name: "Near limit", nearLimit: true)
  }

  private func measureTyping(_ data: Data, name: String, nearLimit: Bool = false) async throws {
    let source = try XCTUnwrap(String(data: data, encoding: .utf8))
    let assignment = (source as NSString).range(of: "maxBytes = 8192")
    guard assignment.location != NSNotFound else { return XCTFail("Missing SavedLayout limit") }
    let document = FileDocument(
      key: .init(directory: "/nowhere", path: "SavedLayout.swift", location: nil), owner: nil)
    defer { document.close() }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    defer { withExtendedLifetime(scroll) {} }
    let view = TextView(string: source)
    scroll.documentView = view
    view.updateFrameIfNeeded()
    view.layout()
    view.scrollToRange(assignment)
    view.layout()
    let tokens = ThemeTokens(preview: nil)
    let number = try XCTUnwrap(tokens.syntaxByCategory[.number])
    let listener = Listener(document)
    view.delegate = listener
    listener.highlighter = FileTabHighlighter(textView: view, tokens: tokens, parsed: nil)
    defer { listener.highlighter?.stop() }

    // Wait on the actual parse task, then sample the table only while the visible query runs.
    // The colour timestamp includes polling jitter; publication is stamped by the listener.
    func waitForNumber(at offset: Int) async throws -> ContinuousClock.Instant {
      enum Failure: Error { case missingNumberColour(offset: Int) }
      await document.parse?.value
      let table = view.layoutManager.colourTable
      let deadline = ContinuousClock.now + .seconds(5)
      while table.colour(at: offset) != number {
        guard ContinuousClock.now < deadline else {
          throw Failure.missingNumberColour(offset: offset)
        }
        try await Task.sleep(for: .milliseconds(1))
      }
      let coloured = ContinuousClock.now
      let rect = try XCTUnwrap(view.layoutManager.rectForOffset(offset))
      XCTAssertTrue(view.visibleRect.intersects(rect), "Edited digit outside the viewport")
      return coloured
    }

    let prepared = await document.prepare(FileContents(data: data, access: .writable))
    let initialCPU = processMilliseconds()
    let initial = ContinuousClock.now
    document.apply(prepared)
    document.attach(view, listener: listener)
    defer { document.detach(view) }
    var end = NSMaxRange(assignment)
    let coloured = try await waitForNumber(at: end - 1)
    let cpu = processMilliseconds() - initialCPU
    let published = try XCTUnwrap(listener.publications.first)
    let label = "editor syntax Swift \(name) \(data.count) bytes"
    print(
      "\(label) sha256=\(FileContents.sha256(of: data)), initial prepared apply (n=1): "
        + "syntax \((published - initial) / .milliseconds(1)) ms, "
        + "visible table \((coloured - initial) / .milliseconds(1)) ms, process CPU \(cpu) ms")

    let bitmap = try XCTUnwrap(
      CGContext(
        data: nil, width: 900, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    bitmap.translateBy(x: 0, y: 64)
    bitmap.scaleBy(x: 1, y: -1)
    _ = try drawRow(in: view, at: end - 1, into: bitmap)
    let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
    XCTAssertTrue((0..<(bitmap.bytesPerRow * bitmap.height)).contains { pixels[$0] != 0 })

    // Replace the last digit, then the literal, then type the entire assignment.
    var scenarios: [(String, Int, Int, [String])] = [
      ("single", 0, end - 1, ["3", "4", "5", "6", "7"]),
      ("burst", 60, end - 4, ["16384", "32768", "65536", "32768", "16384"]),
      // Slower typing where even a large file has time to update between keys.
      ("paced", 300, end - 4, ["8192", "1024", "2048", "4096", "8192"]),
      (
        "sustained", 125, assignment.location,
        [
          "maximumCommandBytes = 8192", "maximumPayloadBytes = 4096",
          "maximumCommandBytes = 2048", "maximumPayloadBytes = 8192",
        ]
      ),
    ]
    // Warm up the cost estimate with isolated edits even on the near-limit fixture.
    if nearLimit { scenarios = Array(scenarios.prefix(1)) }
    for interval in stride(from: 150, through: 250, by: 25) {
      scenarios.append(
        (
          "steady", interval, assignment.location,
          ["maxBytes = 16384", "maxBytes = 32768", "maxBytes = 65536"]
        ))
    }
    for (kind, interval, start, trials) in scenarios {
      var samples = TypingSamples()
      let edits = document.edits
      listener.publications.removeAll()
      for input in trials {
        try await Task.sleep(for: .milliseconds(160))
        let previous = try XCTUnwrap(document.syntax)
        view.selectionManager.setSelectedRange(NSRange(location: start, length: end - start))
        let cpuStart = processMilliseconds()
        let began = ContinuousClock.now
        var last = began
        for (index, key) in input.enumerated() {
          if index > 0 {
            try await Task.sleep(until: last + .milliseconds(interval), clock: .continuous)
          }
          let character = String(key)
          last = .now
          view.insertText(character)
          samples.edit.append((ContinuousClock.now - last) / .milliseconds(1))
          view.layout()
          samples.draw.append(try drawRow(in: view, at: start + index, into: bitmap))
        }
        end = start + input.utf16.count
        let ready = try await waitForNumber(at: end - 1)
        samples.cpu += processMilliseconds() - cpuStart
        samples.wall += (ready - began) / .milliseconds(1)
        let publication = try XCTUnwrap(listener.publications.last)
        samples.syntax.append((publication - last) / .milliseconds(1))
        samples.table.append((ready - last) / .milliseconds(1))
        let range = NSRange(location: start, length: end - start)
        XCTAssertEqual(document.text.substring(with: range), input)
        let syntax = try XCTUnwrap(document.syntax)
        XCTAssertEqual(syntax.utf16Length, document.length)
        let line = document.text.lineRange(for: range)
        let captures = syntax.captures(in: line)
        XCTAssertTrue(
          captures.contains { NSMaxRange($0.range) == end && $0.capture.hasPrefix("number") })
        // Replay isolated edits outside the typing/CPU interval, as in testEditToSyntax.
        if interval == 0 {
          let text = document.snapshot
          let grammar = try XCTUnwrap(document.grammar)
          let (parsed, elapsed) = await Task.detached(priority: .userInitiated) {
            let start = ContinuousClock.now
            let result = SyntaxDocument(content: text, grammar: grammar, previous: previous)
            return (result, ContinuousClock.now - start)
          }.value
          XCTAssertEqual(try XCTUnwrap(parsed).captures(in: line), captures)
          samples.incremental.append(elapsed / .milliseconds(1))
        }
      }
      XCTAssertEqual(document.edits - edits, samples.edit.count)
      let pace = interval == 0 ? "" : " at \(interval) ms"
      samples.report("\(label) \(kind)\(pace)", publications: listener.publications.count)
    }
  }

  /// Draw just the edited row with the engine's own renderer and current colours, before
  /// waiting for the next parse. Excludes lookup, layout, bitmap allocation and presentation.
  private func drawRow(in view: TextView, at offset: Int, into bitmap: CGContext) throws -> Double {
    let row = try XCTUnwrap(
      view.subviews.lazy.compactMap { $0 as? LineFragmentView }.first {
        guard let fragment = $0.lineFragment else { return false }
        return NSLocationInRange(offset, fragment.documentRange)
      })
    let fragment = try XCTUnwrap(row.lineFragment)
    let renderer = try XCTUnwrap(row.renderer)
    bitmap.clear(CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
    let start = ContinuousClock.now
    renderer.draw(lineFragment: fragment, in: bitmap, yPos: 0)
    return (ContinuousClock.now - start) / .milliseconds(1)
  }

  private func processMilliseconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
  }

  private struct TypingSamples {
    var edit: [Double] = []
    var draw: [Double] = []
    var syntax: [Double] = []
    var table: [Double] = []
    var incremental: [Double] = []
    var cpu = 0.0
    var wall = 0.0

    func report(_ label: String, publications: Int) {
      print(
        "\(label): publications/inputs=\(publications)/\(edit.count), "
          + "first key through settled table totals: process CPU \(cpu) ms, wall \(wall) ms")
      for (metric, samples) in [
        ("insertText", edit), ("immediate offscreen row draw", draw),
        ("last key to syntax", syntax), ("last key to visible table", table),
        ("incremental parse alone", incremental),
      ] where !samples.isEmpty {
        let sorted = samples.sorted()
        let n = sorted.count
        let median = (sorted[(n - 1) / 2] + sorted[n / 2]) / 2
        let p95 = n >= 20 ? ", p95 \(sorted[n - n / 20 - 1])" : ""
        let p99 = n >= 100 ? ", p99 \(sorted[n - n / 100 - 1])" : ""
        print("\(label) \(metric) ms: n=\(n), median \(median)\(p95)\(p99), max \(sorted[n - 1])")
      }
    }
  }
}
