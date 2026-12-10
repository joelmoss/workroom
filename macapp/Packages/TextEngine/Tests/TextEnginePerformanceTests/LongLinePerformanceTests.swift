import AppKit
import Testing

@testable import TextEngine

/// Long lines against the same budgets (ADR 0087, #893). No line is cut, however long: only the
/// rows of a long line near the view are laid out, so what is typeset, typed into and drawn stays
/// the size of a screenful however long the line is.
@Suite(
  "Long line performance budgets", .serialized,
  .enabled(if: isEnabled, "TEXT_ENGINE_PERF=1 in a release build: make app-bench-text-engine"))
@MainActor
struct LongLinePerformanceTests {
  @Test(arguments: LongLineFixture.allCases, [true, false])
  func budgets(fixture: LongLineFixture, wrap: Bool) {
    if let only = ProcessInfo.processInfo.environment["TEXT_ENGINE_FIXTURE"],
      only != "\(fixture)"
    {
      return
    }
    if let only = ProcessInfo.processInfo.environment["TEXT_ENGINE_WRAP"],
      only != (wrap ? "on" : "off")
    {
      return
    }
    let label = "\(fixture) wrap \(wrap ? "on" : "off")"
    let (text, longLines) = fixture.make()
    let start = DispatchTime.now().uptimeNanoseconds
    let bench = Bench(text: text, wrap: wrap)
    let open = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    var results = run(bench, longLines: longLines, wrap: wrap)
    results.commits = bench.commits
    results.report(label, open: open)

    for (place, samples) in results.typing {
      let summary = Summary(samples)
      #expect(summary.p99 <= Budget.typingP99, "\(label): typing \(place) p99 \(summary)")
      #expect(summary.max <= Budget.typingMax, "\(label): typing \(place) max \(summary)")
    }
    for (place, samples) in results.jumps {
      let summary = Summary(samples)
      #expect(summary.max <= Budget.jumpMax, "\(label): \(place) \(summary)")
    }
    for (place, samples, budget) in results.accepted where !samples.isEmpty {
      let summary = Summary(samples)
      #expect(summary.max <= budget, "\(label): \(place) \(summary)")
    }
    for (place, samples) in results.scroll {
      let summary = Summary(samples)
      #expect(summary.p99 <= Budget.scrollP99, "\(label): scroll \(place) \(summary)")
    }
  }

  struct Results {
    var typing: [(String, [Double])] = []
    var jumps: [(String, [Double])] = []
    var scroll: [(String, [Double])] = []
    /// Cases over the usual budgets that the owner accepted, each held to its own maximum.
    var accepted: [(String, [Double], Double)] = []
    /// Reported, not budgeted: work done in steps between frames.
    var between: [(String, [Double])] = []
    /// Each frame's hand-off to the window server, after the engine has drawn.
    var commits: [Double] = []

    func report(_ label: String, open: Double) {
      var lines = [String(format: "\(label)\n  open (not budgeted): %.0f ms", open)]
      lines.append("  commit (not budgeted): \(Summary(commits))")
      for (place, samples) in between {
        lines.append("  \(place) (between frames, not budgeted): \(Summary(samples))")
      }
      for (place, samples) in typing { lines.append("  typing \(place): \(Summary(samples))") }
      for (place, samples) in jumps { lines.append("  \(place): \(Summary(samples))") }
      for (place, samples) in scroll { lines.append("  scroll \(place): \(Summary(samples))") }
      for (place, samples, budget) in accepted where !samples.isEmpty {
        lines.append(
          String(format: "  %@ (accepted, max %.0f ms): %@", place, budget, "\(Summary(samples))"))
      }
      print(lines.joined(separator: "\n"))
    }
  }

  /// Does the work between frames as the app does, a step and a frame at a time: settling the long
  /// lines in view, then drawing ahead the rows in view. Returns each step's time and its frame's.
  func settleInSteps(_ bench: Bench) -> [Double] {
    let layout: TextLayoutManager = bench.textView.layoutManager
    var frames: [Double] = []
    while layout.hasWorkBetweenFrames, frames.count < 200 {
      frames.append(
        bench.timed {
          let deadline =
            DispatchTime.now().uptimeNanoseconds + UInt64(TextLayoutManager.settleStep * 1e9)
          layout.stepBetweenFrames { DispatchTime.now().uptimeNanoseconds >= deadline }
        })
    }
    return frames
  }

  func run(_ bench: Bench, longLines: [NSRange], wrap: Bool) -> Results {
    var results = Results()
    let longest = longLines.max(by: { $0.length < $1.length })!

    // The first jump to each long line, to its start, its middle and its end: none laid out
    // before.
    // Then settling what the jump shows, which runs a few milliseconds at a time between frames.
    var firstJumps: [Double] = []
    // With wrap off, into the middle or to the end of a line of 100,000 characters or more.
    var deepJumps: [Double] = []
    var settles: [Double] = []
    for line in longLines.prefix(50) {
      for (index, target) in [
        line.location + min(700, line.length / 2), line.location + line.length / 2, line.max,
      ].enumerated() {
        let time = bench.timed {
          bench.moveCaret(to: target)
          bench.colourVisible()
        }
        if !wrap, index > 0, line.length >= 100_000 {
          deepJumps.append(time)
        } else {
          firstJumps.append(time)
        }
        settles.append(bench.timed { bench.textView.layoutManager.settleLongLines() })
        bench.frame()
      }
    }
    results.jumps.append(("first jumps to long lines", firstJumps))
    results.accepted.append(
      ("first jumps into lines of 100,000+, wrap off", deepJumps, Budget.wrapOffDeepJumpMax))
    results.between.append(("settling what a jump shows", settles))

    // After each keystroke, the rows below the caret it left for later are settled a step a frame,
    // as between keystrokes in the app.
    var settleAfterTyping: [Double] = []

    // Typing along the longest line: 1,500 characters in (with wrap off, past the view's right
    // edge, so the view scrolls to it), in its middle and at its end. No line breaks.
    for (place, offset) in [
      ("1,500 in", min(1_500, longest.length)), ("in the middle", longest.length / 2),
      ("at the end", longest.length),
    ] {
      bench.moveCaret(to: longest.location + offset)
      bench.colourVisible()
      bench.frame()
      // A moment passes before the first key, as in the app.
      settleAfterTyping.append(contentsOf: settleInSteps(bench))
      var typing: [Double] = []
      for character in "let value = compute(index) ".cycled(150) {
        typing.append(
          bench.timed {
            bench.textView.insertText(String(character), replacementRange: .notFound)
          })
        settleAfterTyping.append(contentsOf: settleInSteps(bench))
      }
      results.typing.append(("\(place) of the longest line", typing))
    }

    // Return inside the longest line, again and again: each splits the giant line in two.
    var returns: [Double] = []
    // With wrap off, the Return that leaves two halves under the threshold, each a row again.
    var splits: [Double] = []
    var line = bench.textView.layoutManager.textLineForOffset(longest.location)!.range
    for _ in 0..<40 {
      bench.moveCaret(to: line.location + line.length / 2)
      bench.frame()
      // A moment passes before the key, as in the app.
      settleAfterTyping.append(contentsOf: settleInSteps(bench))
      let threshold = LongLineRows.threshold
      let splitsUnder =
        !wrap && line.length > threshold && line.length - line.length / 2 <= threshold
      let time = bench.timed { bench.textView.insertNewline(nil) }
      if splitsUnder { splits.append(time) } else { returns.append(time) }
      line = bench.textView.layoutManager.textLineForOffset(line.location)!.range
    }
    results.typing.append(("Return inside the longest line", returns))
    results.accepted.append(
      (
        "Return splitting a long line into halves under the threshold, wrap off", splits,
        Budget.wrapOffSplitMax
      ))
    results.between.append(
      ("frames between keys, settling and drawing ahead", settleAfterTyping))

    // Scroll down through the file, which runs through the long lines, and with wrap off across
    // the longest line and back.
    bench.moveCaret(to: 0)
    bench.frame()
    let clip = bench.scrollView.contentView
    let step = Bench.size.height / 3
    var down: [Double] = []
    var betweenScrolls: [Double] = []
    let layout: TextLayoutManager = bench.textView.layoutManager
    for index in 0..<600 {
      let direction: CGFloat = (index / 300) % 2 == 0 ? 1 : -1
      down.append(
        bench.timed {
          var origin = clip.bounds.origin
          origin.y = max(0, origin.y + direction * step)
          clip.scroll(to: origin)
          bench.scrollView.reflectScrolledClipView(clip)
          bench.colourVisible()
        })
      // The work between frames gets a step between scroll frames, as in the app.
      if layout.hasWorkBetweenFrames {
        betweenScrolls.append(
          bench.timed {
            let deadline =
              DispatchTime.now().uptimeNanoseconds + UInt64(TextLayoutManager.settleStep * 1e9)
            layout.stepBetweenFrames { DispatchTime.now().uptimeNanoseconds >= deadline }
          })
      }
    }
    results.scroll.append(("down", down))
    results.between.append(("a step between scroll frames", betweenScrolls))
    if !wrap {
      bench.moveCaret(to: longest.location)
      bench.frame()
      let width = bench.textView.frame.width - Bench.size.width
      var across: [Double] = []
      for index in 0..<200 {
        let fraction = Double(index % 100) / 100
        across.append(
          bench.timed {
            var origin = clip.bounds.origin
            origin.x = (index / 100) % 2 == 0 ? width * fraction : width * (1 - fraction)
            clip.scroll(to: origin)
            bench.scrollView.reflectScrolledClipView(clip)
            bench.colourVisible()
          })
      }
      results.scroll.append(("across", across))
    }
    return results
  }
}

extension String {
  /// This string repeated to `count` characters.
  func cycled(_ count: Int) -> String {
    String(String(repeating: self, count: count / self.count + 1).prefix(count))
  }
}

/// Files with long lines: ones of 1,000 to 1,000,000 characters among ordinary lines, in plain
/// ASCII (minified code), in mixed scripts, and with no break opportunities at all (base64, and
/// Japanese without spaces); a 4 MB file of one line; many long lines, as a file of minified JSON
/// records has; and, as its control, as many lines as dense but under 1,500 characters.
enum LongLineFixture: String, CaseIterable, CustomStringConvertible {
  case plain = "long_lines_plain"
  case mixed = "long_lines_mixed"
  case base64 = "long_lines_base64"
  case japanese = "long_lines_japanese"
  case oneLine4MB = "one_line_4mb"
  case manyLines = "many_long_lines"
  case denseControl = "dense_lines"

  var description: String { rawValue }

  static let ordinary = "    let value = compute(index, offset) // an ordinary line\n"
  static let plainUnit = "var a=function(b){return b+1};"
  static let mixedUnit = "日本語のテキスト Ελληνικά 🚀 émigré ✅ "
  static let base64Unit = "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqa2xtbm9w"
  static let japaneseUnit = "吾輩は猫である名前はまだ無いどこで生れたかとんと見当がつかぬ"

  /// The text, and the long lines' ranges (without their line breaks).
  func make() -> (String, [NSRange]) {
    let lengths = [1_000, 10_000, 100_000, 1_000_000]
    switch self {
    case .plain: return Self.file(lengths: lengths, unit: Self.plainUnit, ordinaryBetween: 300)
    case .mixed: return Self.file(lengths: lengths, unit: Self.mixedUnit, ordinaryBetween: 300)
    case .base64: return Self.file(lengths: lengths, unit: Self.base64Unit, ordinaryBetween: 300)
    case .japanese:
      return Self.file(lengths: lengths, unit: Self.japaneseUnit, ordinaryBetween: 300)
    case .oneLine4MB:
      return Self.file(lengths: [4 << 20], unit: Self.plainUnit, ordinaryBetween: 0)
    case .manyLines:
      return Self.file(
        lengths: Array(repeating: 3_000, count: 2_000), unit: Self.plainUnit, ordinaryBetween: 1)
    case .denseControl:
      return Self.file(
        lengths: Array(repeating: 1_400, count: 2_000), unit: Self.plainUnit, ordinaryBetween: 1)
    }
  }

  private static func file(lengths: [Int], unit: String, ordinaryBetween: Int) -> (
    String, [NSRange]
  ) {
    var text = ""
    var ranges: [NSRange] = []
    var offset = 0
    func append(_ part: String) {
      text += part
      offset += part.utf16.count
    }
    let filler = String(repeating: ordinary, count: ordinaryBetween)
    for (index, length) in lengths.enumerated() {
      append(filler)
      let line = Self.line(length, of: unit)
      ranges.append(NSRange(location: offset, length: line.utf16.count))
      append(line)
      if index < lengths.count - 1 || ordinaryBetween > 0 { append("\n") }
    }
    append(filler)
    return (text, ranges)
  }

  /// `unit` repeated to about `length` UTF-16 units, cut at a whole character.
  private static func line(_ length: Int, of unit: String) -> String {
    let units = unit.utf16.count
    var line = String(repeating: unit, count: length / units + 1)
    while line.utf16.count > length { line.removeLast() }
    return line
  }
}
