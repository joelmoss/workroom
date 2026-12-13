import AppKit
import Testing

@testable import TextEngine

/// What a screen reader costs (#894). VoiceOver asks for the caret's line after every move and
/// keystroke; the engine counts lines as rows on screen, typesetting lines out of view to count
/// them. The count of rows before each line is kept, so only the first ask in a file pays for the
/// lines before the caret, and after an edit only the lines from the edit to the caret are counted
/// again.
enum AccessibilityBudget {
  /// The first ask for the caret's line at the end of a file with wrap on, per million UTF-16
  /// units: every line before it counted in rows, once a file and width. Measured (#894) 35 ms for
  /// code, whose short ASCII lines are known to be one row without breaking them, and 200 ms for
  /// the fixture whose every other line ends in Japanese, Greek and emoji: 1.4 s for 8 MB of it.
  /// With wrap off only long lines are broken, 7 ms.
  static let firstAskPerMegabyte = 300.0
  /// An edit, then the ask for the caret's line: the typing budget's p99.
  static let editThenAskP99 = Budget.typingP99
}

@Suite(
  "Accessibility performance budgets", .serialized,
  .enabled(if: isEnabled, "TEXT_ENGINE_PERF=1 in a release build: make app-bench-text-engine"))
@MainActor
struct AccessibilityPerformanceTests {
  @Test(arguments: [Fixtures.Kind.swift8MB, .nonASCII8MB], [true, false])
  func caretLine(fixture: Fixtures.Kind, wrap: Bool) {
    let text = Fixtures.text(fixture)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    let textView = TextView(string: text, wrapLines: wrap)
    scrollView.documentView = textView
    window.contentView = scrollView
    textView.updateFrameIfNeeded()
    textView.layout()
    let label = "\(fixture) wrap \(wrap ? "on" : "off")"
    // Millions of UTF-16 units: the budget's measure.
    let megabytes = Double(textView.textStorage.length) / Double(1 << 20)

    let end = textView.documentRange.length
    textView.selectionManager.setSelectedRange(NSRange(location: end, length: 0))
    let first = Self.milliseconds { _ = textView.accessibilityInsertionPointLineNumber() }
    print("\(label): first ask for the caret's line at the end of \(megabytes) MB, \(first) ms")
    #expect(first <= AccessibilityBudget.firstAskPerMegabyte * megabytes, "\(label): first ask")

    // Typing near the end, and in the middle, each keystroke followed by the ask.
    var samples: [Double] = []
    for place in [end - 200, end / 2] {
      textView.selectionManager.setSelectedRange(NSRange(location: place, length: 0))
      _ = textView.accessibilityInsertionPointLineNumber()
      for _ in 0..<100 {
        samples.append(
          Self.milliseconds {
            textView.insertText("x")
            _ = textView.accessibilityInsertionPointLineNumber()
          })
      }
    }
    let style = Self.milliseconds { _ = textView.accessibilityStyleRange(for: end / 2) }
    print("\(label): style range in uncoloured text \(style) ms")
    #expect(style <= Budget.jumpMax, "\(label): style range \(style) ms")
    let summary = Summary(samples)
    print("\(label): edit then ask \(summary)")
    #expect(summary.p99 <= AccessibilityBudget.editThenAskP99, "\(label): edit then ask \(summary)")
  }

  /// Typing in a long line, such as a minified file's, each keystroke followed by the ask for the
  /// caret's line: only the rows from the edit to the caret are broken again, not the line.
  @Test(arguments: [LongLineFixture.oneLine4MB, .mixed], [true, false])
  func typingInALongLine(fixture: LongLineFixture, wrap: Bool) throws {
    let (text, longLines) = fixture.make()
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    let textView = TextView(string: text, wrapLines: wrap)
    scrollView.documentView = textView
    window.contentView = scrollView
    textView.updateFrameIfNeeded()
    textView.layout()
    let label = "\(fixture) wrap \(wrap ? "on" : "off")"
    let longest = try #require(longLines.max { $0.length < $1.length })
    var samples: [Double] = []
    for place in [longest.location + 1_000, longest.location + longest.length / 2] {
      textView.selectionManager.setSelectedRange(NSRange(location: place, length: 0))
      _ = textView.accessibilityInsertionPointLineNumber()
      for _ in 0..<100 {
        samples.append(
          Self.milliseconds {
            textView.insertText("x")
            _ = textView.accessibilityInsertionPointLineNumber()
          })
      }
    }
    let summary = Summary(samples)
    print("\(label): typing in a long line, then the ask \(summary)")
    #expect(summary.p99 <= Budget.typingP99, "\(label): typing in a long line \(summary)")
  }

  static func milliseconds(_ work: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    work()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
  }
}
