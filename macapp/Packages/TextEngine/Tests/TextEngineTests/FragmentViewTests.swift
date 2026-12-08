import AppKit
import Testing

@testable import TextEngine

/// The text view holds views for the lines in view, not for the file: with many subviews, AppKit's
/// work for each one added grows with the count, so every keystroke would cost more in a longer file.
@Suite("Fragment views")
@MainActor
struct FragmentViewTests {
  static let text = (0..<20_000).map { "line \($0) let value = \($0)" }.joined(separator: "\n")

  @Test("A view made before it is shown lays out only what it shows, not the whole file")
  func onlyVisibleLinesGetViews() {
    let harness = EngineHarness(text: Self.text)
    let visible = harness.fragmentViews.count
    #expect(visible > 0 && visible < 200)
    let fragmentSubviews = harness.textView.subviews.filter { $0 is LineFragmentView }
    #expect(fragmentSubviews.count <= visible * 2)
  }

  @Test("Laying out again leaves the views already in place where they are")
  func layoutDoesNotReAddViews() {
    let counting = CountingRenderDelegate()
    let harness = EngineHarness(text: Self.text, renderDelegate: counting)
    let views = harness.fragmentViews.compactMap { $0 as? CountingFragmentView }
    #expect(!views.isEmpty)
    for view in views { view.treeMoves = 0 }

    harness.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: "x")
    harness.frame()
    harness.layoutManager.setNeedsLayout()
    harness.frame()

    // The edited line may get new fragments; the lines below it stay put.
    let moved = views.filter { $0.treeMoves > 0 }
    #expect(moved.count <= 2, "\(moved.count) of \(views.count) views re-added")
  }
}
