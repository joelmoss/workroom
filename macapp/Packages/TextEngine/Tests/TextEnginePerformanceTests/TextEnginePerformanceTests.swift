import AppKit
import Testing

@testable import TextEngine

/// The budgets the text engine is held to (ADR 0087; `docs/designs/file-tab-text-engine-spike/
/// THRESHOLDS.md`, confirmed by the owner 2026-12-08): the main thread's time per operation, from
/// the change through layout and drawing to any run-loop work already queued. That is not time to
/// glass. Unlike the spike, the Core Animation commit is reported but not counted (the owner,
/// 2026-12-08): the engine's drawing is done before it, so what remains is the hand-off to the
/// window server, which now and then stalls for 10–28 ms whatever the engine did.
///
/// They only mean something in a release build on an idle Mac, so they run only from
/// `make app-bench-text-engine` (`TEXT_ENGINE_PERF=1`, `swift test -c release`), never in
/// `make app-package-test`.
enum Budget {
  static let typingP99 = 8.0
  static let typingMax = 16.0
  static let recolourP99 = 4.0
  static let jumpMax = 16.0
  static let scrollP99 = 8.3
}

let isEnabled: Bool = {
  #if DEBUG
    false
  #else
    ProcessInfo.processInfo.environment["TEXT_ENGINE_PERF"] == "1"
  #endif
}()

@Suite(
  "Text engine performance budgets", .serialized,
  .enabled(if: isEnabled, "TEXT_ENGINE_PERF=1 in a release build: make app-bench-text-engine"))
@MainActor
struct TextEnginePerformanceTests {
  @Test(arguments: Fixtures.Kind.allCases, [true, false])
  func budgets(fixture: Fixtures.Kind, wrap: Bool) {
    // TEXT_ENGINE_FIXTURE=swift_8mb runs one fixture, to profile it.
    if let only = ProcessInfo.processInfo.environment["TEXT_ENGINE_FIXTURE"],
      only != "\(fixture)"
    {
      return
    }
    let bench = Bench(text: Fixtures.text(fixture), wrap: wrap)
    let label = "\(fixture) wrap \(wrap ? "on" : "off")"
    let results = bench.run()
    results.report(label)

    for (place, samples) in results.typing {
      let summary = Summary(samples)
      #expect(summary.p99 <= Budget.typingP99, "\(label): typing \(place) p99 \(summary)")
      #expect(summary.max <= Budget.typingMax, "\(label): typing \(place) max \(summary)")
    }
    let recolour = Summary(results.recolour)
    #expect(recolour.p99 <= Budget.recolourP99, "\(label): recolour \(recolour)")
    let viewRecolour = Summary(results.viewRecolour)
    #expect(
      viewRecolour.p99 <= Budget.recolourP99, "\(label): recolour visible range \(viewRecolour)")
    let jumps = Summary(results.jumps)
    #expect(jumps.max <= Budget.jumpMax, "\(label): jumps \(jumps)")
    let scroll = Summary(results.scroll)
    #expect(scroll.p99 <= Budget.scrollP99, "\(label): scroll \(scroll)")
  }
}

struct Summary: CustomStringConvertible {
  let p50: Double
  let p99: Double
  let max: Double

  init(_ samples: [Double]) {
    let sorted = samples.sorted()
    func at(_ quantile: Double) -> Double {
      sorted.isEmpty ? 0 : sorted[Swift.min(sorted.count - 1, Int(Double(sorted.count) * quantile))]
    }
    p50 = at(0.5)
    p99 = at(0.99)
    max = sorted.last ?? 0
  }

  var description: String {
    String(format: "p50 %.2f / p99 %.2f / max %.2f ms", p50, p99, max)
  }
}

struct Results {
  var typing: [(String, [Double])] = []
  var recolour: [Double] = []
  var viewRecolour: [Double] = []
  var jumps: [Double] = []
  var scroll: [Double] = []
  var commits: [Double] = []

  func report(_ label: String) {
    var lines = ["\(label)"]
    for (place, samples) in typing { lines.append("  typing \(place): \(Summary(samples))") }
    lines.append("  recolour line: \(Summary(recolour))")
    lines.append("  recolour visible range: \(Summary(viewRecolour))")
    lines.append("  jumps: \(Summary(jumps))")
    lines.append("  scroll: \(Summary(scroll))")
    lines.append("  commit (not budgeted): \(Summary(commits))")
    print(lines.joined(separator: "\n"))
  }
}

/// One fixture in one text view, in a borderless window placed far off screen, coloured by a
/// stand-in highlighter as SyntaxHighlighting will colour it: the visible lines, pushed into the
/// colour table, and the edited line again after each keystroke.
@MainActor
final class Bench {
  static let size = NSSize(width: 1200, height: 900)
  static let keystroke = "let x = 42 // spike\n"
  static let keystrokesPerSeries = 150

  let window: NSWindow
  let scrollView: NSScrollView
  let textView: TextView
  let colourer = Colourer()

  init(text: String, wrap: Bool) {
    window = NSWindow(
      contentRect: NSRect(x: -20_000, y: 0, width: Self.size.width, height: Self.size.height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    scrollView = NSScrollView(frame: NSRect(origin: .zero, size: Self.size))
    scrollView.hasVerticalScroller = true
    scrollView.hasHorizontalScroller = !wrap
    textView = TextView(
      string: text, font: .monospacedSystemFont(ofSize: 12, weight: .regular), wrapLines: wrap)
    scrollView.documentView = textView
    window.contentView = scrollView
    // Far off screen, so it is drawn as a shown window is without appearing over anyone's work.
    window.orderFrontRegardless()
    window.makeFirstResponder(textView)
    textView.updateFrameIfNeeded()
    frame()
    colourVisible()
    frame()
  }

  deinit {
    MainActor.assumeIsolated { window.orderOut(nil) }
  }

  var length: Int { textView.textStorage.length }

  /// Each frame's Core Animation commit, in ms: reported beside the budgets, not counted in them.
  var commits: [Double] = []

  /// One frame: layout and drawing, the Core Animation commit, then work already queued. Returns
  /// the time spent outside the commit.
  @discardableResult
  func frame() -> Double {
    var start = DispatchTime.now().uptimeNanoseconds
    window.layoutIfNeeded()
    window.displayIfNeeded()
    // Layer-backed views draw during the commit; draw them first, so the drawing counts as the
    // engine's time and the commit holds only the hand-off to the window server.
    if let layer = window.contentView?.layer { Self.drawPending(layer) }
    var engine = Self.elapsed(since: &start)
    CATransaction.flush()
    commits.append(Self.elapsed(since: &start))
    var drained = 0
    while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource, drained < 1000 {
      drained += 1
    }
    engine += Self.elapsed(since: &start)
    return engine
  }

  private static func drawPending(_ layer: CALayer) {
    layer.displayIfNeeded()
    for sublayer in layer.sublayers ?? [] { drawPending(sublayer) }
  }

  /// Milliseconds since `start`, which moves to now.
  private static func elapsed(since start: inout UInt64) -> Double {
    let now = DispatchTime.now().uptimeNanoseconds
    defer { start = now }
    return Double(now - start) / 1_000_000
  }

  /// The engine's time for `body` and the frame after it.
  func timed(_ body: () -> Void) -> Double {
    var start = DispatchTime.now().uptimeNanoseconds
    body()
    return Self.elapsed(since: &start) + frame()
  }

  func colourVisible() {
    guard let range = textView.visibleTextRange else { return }
    colourer.colour(range, in: textView)
  }

  func moveCaret(to offset: Int) {
    textView.selectionManager.setSelectedRange(NSRange(location: offset, length: 0))
    textView.scrollSelectionToVisible()
  }

  func type(at offset: Int) -> (typing: [Double], recolour: [Double]) {
    moveCaret(to: offset)
    colourVisible()
    frame()
    // One warm-up keystroke after the caret moves, as the spike typed.
    textView.insertText("x", replacementRange: .notFound)
    frame()
    var typing: [Double] = []
    var recolour: [Double] = []
    for character in String(repeating: Self.keystroke, count: Self.keystrokesPerSeries / 20 + 1)
      .prefix(Self.keystrokesPerSeries)
    {
      typing.append(timed { textView.insertText(String(character), replacementRange: .notFound) })
      let caret = textView.selectionManager.textSelections.first?.range.location ?? 0
      guard let line = textView.layoutManager.textLineForOffset(max(0, caret - 1))?.range else {
        continue
      }
      recolour.append(timed { colourer.colour(line, in: textView) })
    }
    return (typing, recolour)
  }

  func run() -> Results {
    var results = Results()
    var generator = SeededGenerator(seed: 0x5EED)

    for (place, fraction) in [("start", 0.0), ("middle", 0.5), ("end", 1.0)] {
      let (typing, recolour) = type(at: Int(Double(length) * fraction))
      results.typing.append((place, typing))
      results.recolour += recolour
    }

    // Scroll from the middle, a third of the view at a time, then jump about the document.
    moveCaret(to: length / 2)
    frame()
    let step = Self.size.height / 3
    for index in 0..<1_500 {
      let direction: CGFloat = (index / 100) % 2 == 0 ? 1 : -1
      results.scroll.append(
        timed {
          var origin = scrollView.contentView.bounds.origin
          origin.y = max(0, origin.y + direction * step)
          scrollView.contentView.scroll(to: origin)
          scrollView.reflectScrolledClipView(scrollView.contentView)
          colourVisible()
        })
      // Every tenth step, colour the whole view again, as a reparse does: new spans for every
      // visible line, each line redrawn.
      if index % 10 == 0 { results.viewRecolour.append(timed { colourVisible() }) }
    }
    for _ in 0..<50 {
      let target = Int.random(in: 0..<length, using: &generator)
      results.jumps.append(
        timed {
          moveCaret(to: target)
          colourVisible()
        })
    }

    // Typing in the middle again, now that much of the document has been laid out and coloured.
    let (typing, recolour) = type(at: length / 2)
    results.typing.append(("middle after scrolling", typing))
    results.recolour += recolour
    results.commits = commits
    return results
  }
}

/// Colours words, a stand-in for SyntaxHighlighting: whole lines, pushed into the colour table.
@MainActor
final class Colourer {
  private let words = try! NSRegularExpression(pattern: "\\w+")
  private let palette: [NSColor] = [.systemPink, .systemBlue, .systemGreen, .systemOrange]

  func colour(_ range: NSRange, in textView: TextView) {
    let text = textView.textStorage.string as NSString
    let lines = text.lineRange(for: range)
    var spans: [ColourSpan] = []
    var index = 0
    words.enumerateMatches(in: text as String, range: lines) { match, _, _ in
      guard let match else { return }
      spans.append(ColourSpan(range: match.range, colour: palette[index % palette.count]))
      index += 1
    }
    textView.layoutManager.colourTable.setColours(spans, in: lines)
  }
}

/// A fixed sequence, so every run jumps to the same places.
struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state
  }
}
