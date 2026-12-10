import AppKit
import Testing

@testable import TextEngine

/// The image a drag of selected text carries: what the view shows of the selection.
@Suite("Drag image")
@MainActor
struct DragImageTests {
  @Test("With wrap off, the image is as wide as the view, not the widest line, and shows the word")
  func dragImageFitsTheView() {
    // Under `LongLineRows.threshold`, so one row, far wider than the view.
    let long = (0..<450).map { "word\($0) " }.joined()
    let harness = EngineHarness(text: long + "\nshort\n", wrap: false)
    #expect(harness.layoutManager.maxLineWidth > 10_000)

    // A word far along the long line, scrolled into view.
    let location = (long as NSString).range(of: "word300 ").location
    let selection = NSRange(location: location, length: 7)
    let wordX = harness.layoutManager.rectForOffset(location)!.minX
    harness.scroll(to: NSPoint(x: wordX - 100, y: 0))

    let image = DraggingTextRenderer(ranges: [selection], layoutManager: harness.layoutManager)!
    let visible = harness.textView.visibleRect
    #expect(image.frame.width <= visible.width)
    #expect(image.frame.minX >= visible.minX - 1)

    let rep = image.bitmapImageRepForCachingDisplay(in: image.bounds)!
    image.cacheDisplay(in: image.bounds, to: rep)
    let bitmap = Bitmap(rep: rep, origin: image.frame.origin)
    let word = NSRect(x: wordX, y: image.frame.minY, width: 60, height: image.frame.height)
    #expect(bitmap.inkPixels(in: word) > 20)
  }
}
