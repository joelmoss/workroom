import Foundation
import XCTest

@testable import SyntaxHighlighting

/// A parse can finish before the timer wakes up, or race the cancellation request. Only
/// a task that returns no document gives us a cancellation latency.
private struct CancellationSamples {
  private(set) var waits: [Double] = []
  private(set) var completed = 0

  mutating func cancel(_ task: Task<SyntaxDocument?, Never>) async {
    let start = DispatchTime.now().uptimeNanoseconds
    task.cancel()
    let document = await task.value
    let wait = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    if document == nil {
      waits.append(wait)
    } else {
      completed += 1
    }
  }
}

/// Times `SyntaxHighlighter.spans` (parse, query, resolve) on generated Swift and Python sources:
/// a typical 70 KB file and the 2 MB byte cap for Swift, and 70 KB of Python, whose query leans on
/// `#match?` predicates. The sources are generated, not read from the repo, so two runs months
/// apart time the same input.
///
/// A benchmark, not a test: it skips unless `WORKROOM_BENCH=1` reaches the test process, which
/// `make app-bench-highlighting` arranges (a release build, the one users run), and it asserts only
/// what keeps its numbers honest. Run it before and after a highlighter change and compare.
/// The benchmark's report holds every test of one run: each test writes the same file.
final class SyntaxHighlightingBenchmarkReportTests: XCTestCase {
  func testCompletedParseDoesNotContributeToCancellationLatency() async throws {
    let task = Task { SyntaxDocument(content: "let x = 1", grammar: .swift) }
    let document = await task.value
    XCTAssertNotNil(document)
    var samples = CancellationSamples()
    await samples.cancel(task)
    let empty = SyntaxHighlightingBenchmarkTests.timing(
      "cancel", samples.waits, spans: 0, completed: samples.completed)
    XCTAssertEqual(empty.row["completed"] as? Int, 1)
    XCTAssertEqual(empty.row["samples"] as? [Double], [])
    XCTAssertNil(empty.row["median"])
    XCTAssertTrue(empty.line.contains("n=0"))

    await samples.cancel(Task { nil })
    XCTAssertEqual(samples.waits.count, 1)
    XCTAssertEqual(samples.completed, 1)
  }

  func testP99UsesNearestRankAndPreservesSampleOrder() {
    let values = (1...200).reversed().map { Double($0) }
    let timing = SyntaxHighlightingBenchmarkTests.timing("edit", values, spans: 0)
    XCTAssertEqual(timing.row["p99"] as? Double, 198)
    XCTAssertEqual(timing.row["samples"] as? [Double], values)
    XCTAssertTrue(timing.line.contains("p99 198.0 ms"))
  }

  func testATestAddsToTheReportOfItsOwnRunAndReplacesAnOlderRun() throws {
    let first = try SyntaxHighlightingBenchmarkTests.reportData(
      existing: nil, run: "a", timings: [["fixture": "whole file"]])
    let second = try SyntaxHighlightingBenchmarkTests.reportData(
      existing: first, run: "a", timings: [["fixture": "range"]])
    XCTAssertEqual(try fixtures(in: second), ["whole file", "range"])

    let later = try SyntaxHighlightingBenchmarkTests.reportData(
      existing: second, run: "b", timings: [["fixture": "range"]])
    XCTAssertEqual(try fixtures(in: later), ["range"], "an older run's report is replaced")
  }

  private func fixtures(in data: Data) throws -> [String] {
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let timings = try XCTUnwrap(object["timings_ms"] as? [[String: Any]])
    return timings.compactMap { $0["fixture"] as? String }
  }
}

final class SyntaxHighlightingBenchmarkTests: XCTestCase {

  private static let environment = ProcessInfo.processInfo.environment
  private static let samples = 7

  private var report: [[String: Any]] = []
  private var lines: [String] = []

  override func setUpWithError() throws {
    try super.setUpWithError()
    try XCTSkipUnless(
      Self.environment["WORKROOM_BENCH"] == "1",
      "benchmark: run it with `make app-bench-highlighting`")
  }

  // Value: protects=a comparable before/after timing of the highlighter; fails_when=a fixture
  // highlights to nothing (a broken grammar or query would time an early return); why_new=no
  // repeatable highlighter timing existed; seam=none; no_claim=any speed threshold.
  func testHighlighterTimings() throws {
    let fixtures: [(name: String, grammar: GrammarID, source: String, comment: String)] = [
      ("swift 70 KB", .swift, Self.swiftSource(bytes: 70_000), "//"),
      ("swift 1.9 MB (byte cap)", .swift, Self.swiftSource(bytes: 1_900_000), "//"),
      ("python 70 KB", .python, Self.pythonSource(bytes: 70_000), "#"),
      // Markdown parses each paragraph and code fence again with its own grammar (`SyntaxLayers`).
      ("markdown 70 KB", .markdown, Self.markdownSource(bytes: 70_000), "Paragraph"),
      ("markdown 1.9 MB (byte cap)", .markdown, Self.markdownSource(bytes: 1_900_000), "Paragraph"),
    ]
    for fixture in fixtures {
      // The first call of a grammar pays its load and query compile; keep that out of the samples.
      _ = SyntaxHighlighter.shared.spans(for: "x", grammar: fixture.grammar)
      var elapsed: [Double] = []
      var spanCount = 0
      for sample in 0..<Self.samples {
        // A different trailing comment per sample, so none is served from the spans cache.
        let source = fixture.source + "\n\(fixture.comment) sample \(sample)\n"
        let start = DispatchTime.now()
        let spans = SyntaxHighlighter.shared.spans(for: source, grammar: fixture.grammar)
        elapsed.append(
          Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
        spanCount = spans.count
      }
      XCTAssertGreaterThan(spanCount, 0, "\(fixture.name) highlighted to nothing")
      record(fixture.name, elapsed, spans: spanCount)
    }
    print("\n=== Syntax highlighting benchmark (release) ===")
    for line in lines { print(line) }
    try writeReport()
  }

  // Value: protects=a comparable timing of a file tab's highlight (#895): one parse of a whole
  // file, then a query of the part in view, which mustn't grow with the file; fails_when=a fixture
  // range highlights to nothing; why_new=file tabs query a range of a parsed document, which the
  // whole-file timing above doesn't time; seam=none; no_claim=any speed threshold.
  func testDocumentRangeTimings() throws {
    XCTAssertTrue(Thread.isMainThread, "The last release must run on the editor's thread")
    let fixtures: [(name: String, grammar: GrammarID, source: (Int) -> String, bytes: Int)] = [
      ("swift 1 MB", .swift, Self.swiftSource, 1_000_000),
      ("swift 8 MB", .swift, Self.swiftSource, 8_000_000),
      ("markdown 1 MB", .markdown, Self.markdownSource, 1_000_000),
      ("markdown 8 MB", .markdown, Self.markdownSource, 8_000_000),
    ]
    for fixture in fixtures {
      let name = fixture.name
      let source = fixture.source(fixture.bytes)
      _ = SyntaxHighlighter.shared.spans(for: "x", grammar: fixture.grammar)
      let start = DispatchTime.now()
      let document = try XCTUnwrap(SyntaxDocument(content: source, grammar: fixture.grammar))
      let parse = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
      record("\(name) parse", [parse], spans: 0)

      // A screen and its margin: about 8 KB, at places spread through the file.
      var elapsed: [Double] = []
      var captureCount = 0
      for sample in 0..<Self.samples {
        let location = document.utf16Length / Self.samples * sample
        let range = NSRange(location: location, length: min(8_192, document.utf16Length - location))
        let start = DispatchTime.now()
        captureCount = document.captures(in: range).count
        elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
        XCTAssertGreaterThan(captureCount, 0, "\(name) at \(location) highlighted to nothing")
      }
      record("\(name) range of 8 KB", elapsed, spans: captureCount)

      // What the editor waits for when it replaces a parse, including any lazy layers above.
      let isReleased = { [weak document] in document == nil }
      let drop = DispatchTime.now()
      withExtendedLifetime(consume document) {}
      let release = Double(DispatchTime.now().uptimeNanoseconds - drop.uptimeNanoseconds) / 1e6
      XCTAssertTrue(isReleased())
      record("\(name) main-thread release", [release], spans: 0)
    }
    print("\n=== Syntax document benchmark (release) ===")
    for line in lines { print(line) }
    try writeReport()
  }

  /// A keystroke in a Swift number, inside a code fence for Markdown. Keep the displayed
  /// document alive and time just the next snapshot's construction, off the main thread.
  func testDocumentEditTimings() async throws {
    for grammar: GrammarID in [.swift, .markdown] {
      for size in [1, 8] {
        let bytes = size * 1_000_000
        let name = "\(grammar) \(size) MB"
        let source =
          grammar == .swift ? Self.swiftSource(bytes: bytes) : Self.markdownSource(bytes: bytes)
        let previous = try XCTUnwrap(SyntaxDocument(content: source, grammar: grammar))
        let middle = source.index(source.startIndex, offsetBy: source.count / 2)
        let marker = grammar == .swift ? "width: Int = " : "width: "
        let match = try XCTUnwrap(source.range(of: marker, range: middle..<source.endIndex))
        let number = match.upperBound
        var edited = source
        edited.insert("1", at: number)
        let location = number.utf16Offset(in: source)
        let range = NSRange(location: location, length: 3)
        var elapsed: [Double] = []
        for _ in 0..<Self.samples {
          let start = DispatchTime.now()
          let document = SyntaxDocument(content: edited, grammar: grammar, previous: previous)
          elapsed.append(
            Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
          let result = try XCTUnwrap(document)
          XCTAssertEqual(result.utf16Length, previous.utf16Length + 1)
          XCTAssertTrue(result.captures(in: range).contains { $0.capture.hasPrefix("number") })
        }
        record("\(name) single edit", elapsed, spans: 0)

        // Supersede a cold parse after it has started. Time only the wait after cancel().
        var samples = CancellationSamples()
        for _ in 0..<3 {
          let (started, signal) = AsyncStream<Void>.makeStream()
          let task = Task.detached {
            signal.finish()
            return SyntaxDocument(content: source, grammar: grammar)
          }
          for await _ in started {}
          try await Task.sleep(for: .milliseconds(25))
          await samples.cancel(task)
        }
        record("\(name) cancel after 25 ms", samples.waits, spans: 0, completed: samples.completed)
      }
    }
    print("\n=== Syntax document edits (release) ===")
    for line in lines { print(line) }
    try writeReport()
  }

  /// Each keystroke starts from the last displayed snapshot, including its first screen query.
  /// Time construction and that query separately, excluding text edits, checks and old-tree
  /// release. Keep structural changes in their own series so their tail isn't diluted.
  func testSuccessiveDocumentEditTimings() async throws {
    let bytes = 8_000_000
    try measureEdits("swift 8 MB successive edits", .swift, Self.swiftSource(bytes: bytes))
    try measureEdits(
      "markdown 8 MB successive fence edits", .markdown, Self.markdownSource(bytes: bytes))
    // About 20 KB per section: promoting an H2 to H1 changes the parent of subsequent
    // sections and edits the heading the preceding parser part uses as lookahead.
    try measureEdits(
      "markdown 8 MB successive heading promotions", .markdown,
      Self.markdownSource(bytes: bytes, headingEvery: 40), promoteHeading: true)
    print("\n=== Successive syntax document edits (release) ===")
    for line in lines { print(line) }
    try writeReport()
  }

  private func measureEdits(
    _ name: String, _ grammar: GrammarID, _ source: String, promoteHeading: Bool = false
  ) throws {
    var text = source
    var previous = try XCTUnwrap(SyntaxDocument(content: text, grammar: grammar))
    var build: [Double] = []
    var query: [Double] = []
    var captureCount = 0
    let samples = 200
    let width = grammar == .swift ? "width: Int = " : "width: "
    let marker = promoteHeading ? "## Section " : width
    for sample in 0..<samples {
      // These fixtures are ASCII. Visit each of 200 bands once, in a reproducible order
      // that jumps around the file (73 and 200 are coprime). Leave room for a full screen.
      let offset = 4096 + (sample * 73 % samples) * (source.utf8.count / samples)
      let start = text.utf8.index(text.startIndex, offsetBy: offset)
      let match = try XCTUnwrap(text.range(of: marker, range: start..<text.endIndex))
      let index = promoteHeading ? match.lowerBound : match.upperBound
      let location = index.utf16Offset(in: text)
      if promoteHeading {
        text.remove(at: index)
      } else {
        text.insert("1", at: index)
      }
      let screen = NSRange(location: location - 4096, length: 8192)
      let before = DispatchTime.now().uptimeNanoseconds
      let next = SyntaxDocument(content: text, grammar: grammar, previous: previous)
      let built = DispatchTime.now().uptimeNanoseconds
      let captures = next?.captures(in: screen)
      let queried = DispatchTime.now().uptimeNanoseconds
      build.append(Double(built - before) / 1e6)
      query.append(Double(queried - built) / 1e6)

      previous = try XCTUnwrap(next)
      XCTAssertEqual(previous.utf16Length, text.utf16.count)
      let visible = try XCTUnwrap(captures)
      captureCount = visible.count
      let edited = NSRange(location: location, length: promoteHeading ? 1 : 3)
      XCTAssertTrue(
        visible.contains {
          $0.range == edited
            && (promoteHeading
              ? $0.capture == "punctuation.special" : $0.capture.hasPrefix("number"))
        }, "\(name) sample \(sample) at \(location)")
      // Compare the entire screen with a cold parse at both ends of the snapshot chain.
      if sample == 0 || sample == samples - 1 {
        let fresh = try XCTUnwrap(SyntaxDocument(content: text, grammar: grammar))
        XCTAssertEqual(visible, fresh.captures(in: screen))
      }
    }
    record(name, build, spans: 0)
    record("\(name) screen of 8 KB", query, spans: captureCount)
  }

  /// Time constructing the snapshot and its first visible query separately. Check the screen
  /// against a fresh parse for both content edits and changes to the block structure.
  func testMarkdownEditTimings() throws {
    for size in [1, 8] {
      let source = Self.markdownSource(bytes: size * 1_000_000)
      let previous = try XCTUnwrap(SyntaxDocument(content: source, grammar: .markdown))
      let middle = source.index(source.startIndex, offsetBy: source.count / 2)
      for (name, from, to) in [
        ("prose", "**why**", "**whys**"),
        ("list item", "two **bold**", "two **boldest**"),
        ("fence language", "```swift", "```python"),
        ("new heading", "Call `load", "### Call `load"),
      ] {
        let match = try XCTUnwrap(source.range(of: from, range: middle..<source.endIndex))
        let edited = source.replacingCharacters(in: match, with: to)
        let location = match.lowerBound.utf16Offset(in: source)
        let screen = NSRange(location: location - 4096, length: 8192)
        let expected = try XCTUnwrap(SyntaxDocument(content: edited, grammar: .markdown))
          .captures(in: screen)
        XCTAssertFalse(expected.isEmpty)
        var build: [Double] = []
        var query: [Double] = []
        for _ in 0..<Self.samples {
          let start = DispatchTime.now().uptimeNanoseconds
          let next = SyntaxDocument(content: edited, grammar: .markdown, previous: previous)
          let built = DispatchTime.now().uptimeNanoseconds
          let captures = next?.captures(in: screen)
          query.append(Double(DispatchTime.now().uptimeNanoseconds - built) / 1e6)
          build.append(Double(built - start) / 1e6)
          XCTAssertEqual(captures, expected)
        }
        record("markdown \(size) MB \(name)", build, spans: 0)
        record("markdown \(size) MB \(name) screen", query, spans: expected.count)
      }
    }
    for line in lines { print(line) }
    try writeReport()
  }

  /// A single large example rather than thousands of small ones: the edited layer itself
  /// has to be reparsed in this case.
  func testLargeFenceEditTimings() throws {
    for size in [1, 8] {
      let source = "```swift\n" + Self.swiftSource(bytes: size * 1_000_000) + "\n```\n"
      let startBuild = DispatchTime.now().uptimeNanoseconds
      let previous = try XCTUnwrap(SyntaxDocument(content: source, grammar: .markdown))
      record(
        "markdown \(size) MB fence initial",
        [Double(DispatchTime.now().uptimeNanoseconds - startBuild) / 1e6], spans: 0)
      let middle = source.index(source.startIndex, offsetBy: source.count / 2)
      let number = try XCTUnwrap(source.range(of: "width: Int = ", range: middle..<source.endIndex))
        .upperBound
      var edited = source
      edited.insert("1", at: number)
      let range = NSRange(location: number.utf16Offset(in: source), length: 3)
      var elapsed: [Double] = []
      for _ in 0..<Self.samples {
        let start = DispatchTime.now().uptimeNanoseconds
        let document = SyntaxDocument(content: edited, grammar: .markdown, previous: previous)
        elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        let result = try XCTUnwrap(document)
        XCTAssertTrue(result.captures(in: range).contains { $0.capture.hasPrefix("number") })
      }
      record("markdown \(size) MB single large fence", elapsed, spans: 0)
    }
    for line in lines { print(line) }
    try writeReport()
  }

  // MARK: - Fixtures

  /// Repeats a varied Swift snippet, each copy with its own names, until `bytes` is reached.
  private static func swiftSource(bytes: Int) -> String {
    var out = "import Foundation\n\n"
    var n = 0
    while out.utf8.count < bytes {
      out += """
        /// Doc comment for item \(n): the quick brown fox.
        struct Item\(n): Codable, Equatable {
          let id: Int
          var name: String = "item \(n)"
          private(set) var tags: [String] = ["a", "b"]

          // A plain comment.
          func describe(width: Int = 80) -> String {
            guard width > 0 else { return "" }
            let total = tags.reduce(0) { $0 + $1.count } * \(n)
            return "\\(name) [\\(id)] \\(total) \\(width)"
          }
        }

        enum State\(n) {
          case idle, running(progress: Double), failed(Error?)
        }

        @MainActor
        final class Store\(n): ObservableObject {
          @Published var items: [Item\(n)] = []
          static let shared = Store\(n)()
          func load() async throws {
            let data = try await URLSession.shared.data(from: URL(string: "https://example.com/\(n)")!)
            items = try JSONDecoder().decode([Item\(n)].self, from: data.0)
            if items.isEmpty { throw CocoaError(.fileNoSuchFile) }
          }
        }


        """
      n += 1
    }
    return out
  }

  /// Repeats a varied Markdown snippet until `bytes` is reached: headings, paragraphs with code
  /// spans, links and emphasis, a list, a quote, and fenced code in a bundled language and an
  /// unknown one, so every layer `SyntaxLayers` makes is timed.
  private static func markdownSource(bytes: Int) -> String {
    markdownSource(bytes: bytes, headingEvery: 1)
  }

  private static func markdownSource(bytes: Int, headingEvery: Int) -> String {
    var out = "# Notes\n\n"
    var n = 0
    while out.utf8.count < bytes {
      let prefix = n.isMultiple(of: headingEvery) ? "## " : ""
      out += """
        \(prefix)Section \(n): the `item\(n)` API

        Call `load(\(n))` first, then read [the guide](https://example.com/\(n)) for **why** it
        matters. A _second_ sentence wraps onto a new line, as prose in a README does.

        - one `flag\(n)` set
        - two **bold** words
        - three [links][ref\(n)]

        > A quote with `code` in it,
        > over two lines.

        ```swift
        let item\(n) = Item(id: \(n), name: "item \(n)")
        print(item\(n).describe(width: 80))
        ```

        ```text
        plain output \(n)
        ```

        [ref\(n)]: https://example.com/ref/\(n)


        """
      n += 1
    }
    return out
  }

  /// Repeats a varied Python snippet until `bytes` is reached: constants, builtins and
  /// constructors, the captures the Python query gates with `#match?`.
  private static func pythonSource(bytes: Int) -> String {
    var out = "import os\nimport sys\n\n"
    var n = 0
    while out.utf8.count < bytes {
      out += """
        MAX_ITEMS_\(n) = \(n) * 2
        default_name_\(n) = "item \(n)"


        class Item\(n)(object):
            \"\"\"Doc string for item \(n).\"\"\"

            def __init__(self, name=default_name_\(n), tags=None):
                self.name = name
                self.tags = list(tags or [])

            def describe(self, width=80):
                # A plain comment.
                total = sum(len(tag) for tag in self.tags) * \(n)
                if width <= 0:
                    return ""
                return f"{self.name} [{total}] {width}"


        def load_\(n)(path):
            with open(path) as handle:
                return [Item\(n)(line.strip()) for line in handle if len(line) > MAX_ITEMS_\(n)]


        """
      n += 1
    }
    return out
  }

  // MARK: - Reporting

  private func record(_ fixture: String, _ values: [Double], spans: Int, completed: Int? = nil) {
    let timing = Self.timing(fixture, values, spans: spans, completed: completed)
    report.append(timing.row)
    lines.append(timing.line)
  }

  fileprivate static func timing(
    _ fixture: String, _ values: [Double], spans: Int, completed: Int? = nil
  ) -> (row: [String: Any], line: String) {
    var row: [String: Any] = [
      "fixture": fixture, "samples": values.map(round), "spans": spans,
    ]
    let completions = completed.map { ", completed=\($0)" } ?? ""
    if let completed { row["completed"] = completed }
    let sorted = values.sorted()
    guard let minimum = sorted.first, let maximum = sorted.last else {
      return (row, "\(fixture): no cancellations (n=0\(completions))")
    }
    let median = sorted[sorted.count / 2]
    row["median"] = round(median)
    row["min"] = round(minimum)
    row["max"] = round(maximum)
    var tail = ""
    if sorted.count >= 100 {
      // Nearest rank: ceil(0.99 * n), i.e. sample 198 of 200 in ascending order.
      let p99 = sorted[sorted.count - sorted.count / 100 - 1]
      row["p99"] = round(p99)
      tail = String(format: ", p99 %.1f ms", p99)
    }
    let line = String(
      format: "%@: median %.1f ms%@ (min %.1f, max %.1f, n=%d%@, %d spans)", fixture, median,
      tail, minimum, maximum, values.count, completions, spans)
    return (row, line)
  }

  /// This run: when it started, once for all its tests.
  private static let run = ISO8601DateFormatter().string(from: Date())

  private func writeReport() throws {
    let url: URL
    if let path = Self.environment["WORKROOM_BENCH_OUT"], !path.isEmpty {
      url = URL(fileURLWithPath: path)
    } else {
      // macapp/DerivedData/Benchmarks: git-ignored, and found again next to the build.
      let stamp = Self.run.replacingOccurrences(of: ":", with: "")
      url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("DerivedData/Benchmarks/syntax-highlighting-\(stamp).json")
    }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try Self.reportData(
      existing: try? Data(contentsOf: url), run: Self.run, timings: report)
    try data.write(to: url)
    print("Benchmark JSON: \(url.path)")
  }

  /// The report with `timings` added: after the timings already written by this run's other
  /// tests, or alone when `existing` is an older run's (or nothing).
  static func reportData(existing: Data?, run: String, timings: [[String: Any]]) throws -> Data {
    var earlier: [[String: Any]] = []
    if let existing,
      let object = try? JSONSerialization.jsonObject(with: existing) as? [String: Any],
      object["run"] as? String == run
    {
      earlier = object["timings_ms"] as? [[String: Any]] ?? []
    }
    let object: [String: Any] = [
      "run": run,
      "date": ISO8601DateFormatter().string(from: Date()),
      "os": ProcessInfo.processInfo.operatingSystemVersionString,
      "configuration": "Release",
      "timings_ms": earlier + timings,
    ]
    return try JSONSerialization.data(
      withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
  }

  private static func round(_ value: Double) -> Double {
    (value * 10).rounded() / 10
  }
}
