import AppKit

@testable import TextEngine

/// A text view in a scroll view in a borderless window that is never put on screen, as a file tab
/// holds it. Layout and drawing run on demand: `frame()` lays out and `render()` draws into a
/// bitmap, so a test never shows a window over the developer's work.
@MainActor
final class EngineHarness {
  let window: NSWindow
  let scrollView: NSScrollView
  let textView: TextView

  /// Held here: the layout manager holds its render delegate weakly.
  let renderDelegate: TextLayoutManagerRenderDelegate?

  init(
    text: String, wrap: Bool = true, size: NSSize = NSSize(width: 800, height: 600),
    font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular),
    renderDelegate: TextLayoutManagerRenderDelegate? = nil
  ) {
    self.renderDelegate = renderDelegate
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
    scrollView.hasVerticalScroller = true
    scrollView.hasHorizontalScroller = !wrap
    textView = TextView(string: text, font: font, textColor: .black, wrapLines: wrap)
    if let renderDelegate { textView.layoutManager.renderDelegate = renderDelegate }
    scrollView.documentView = textView
    window.contentView = scrollView
    textView.updateFrameIfNeeded()
    frame()
  }

  var layoutManager: TextLayoutManager { textView.layoutManager }
  var colourTable: ColourTable { textView.layoutManager.colourTable }

  /// One frame's work, without the screen: the view's layout, then the lines in view.
  func frame() {
    window.layoutIfNeeded()
    textView.layout()
  }

  /// Scrolls so `point` of the text view is the visible rect's origin, then lays out.
  func scroll(to point: NSPoint) {
    scrollView.contentView.scroll(to: point)
    scrollView.reflectScrolledClipView(scrollView.contentView)
    // The text view hears of the scroll through a notification queued on the main queue.
    while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}
    frame()
  }

  /// Draws the window's views into their layers, as a frame on screen would. Unlike `render()`,
  /// a view draws only what AppKit asks of it.
  func display() {
    window.displayIfNeeded()
    if let layer = window.contentView?.layer { Self.displayLayers(layer) }
  }

  private static func displayLayers(_ layer: CALayer) {
    layer.displayIfNeeded()
    for sublayer in layer.sublayers ?? [] { displayLayers(sublayer) }
  }

  /// The fragment views on screen now.
  var fragmentViews: [LineFragmentView] {
    Array(layoutManager.viewReuseQueue.usedViews.values).filter { $0.lineFragment != nil }
  }

  func views(ofLine index: Int) -> [LineFragmentView] {
    guard let line = layoutManager.lineStorage.getLine(atIndex: index)?.data else { return [] }
    return fragmentViews.filter { $0.lineFragment?.textLine === line }
  }

  /// What the scroll view shows, from its layers as a frame on screen draws them, in a bitmap at
  /// the screen's scale.
  func render() -> Bitmap {
    display()
    let view = scrollView.contentView
    let scale = window.backingScaleFactor
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale),
      pixelsHigh: Int(view.bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
      bitsPerPixel: 0)!
    rep.size = view.bounds.size
    let context = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    // The bitmap's first row is its top; the layers' y runs up from the bottom. (The context is
    // already at the bitmap's scale.)
    context.translateBy(x: 0, y: view.bounds.height)
    context.scaleBy(x: 1, y: -1)
    // The layer draws in its own coordinates, which a scroll moves: what shows is its bounds.
    context.translateBy(x: -view.bounds.minX, y: -view.bounds.minY)
    view.layer?.render(in: context)
    return Bitmap(rep: rep, origin: view.bounds.origin)
  }

  /// What the scroll view shows as AppKit draws its views into a snapshot (`cacheDisplay`).
  func snapshot() -> Bitmap {
    let view = scrollView.contentView
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    return Bitmap(rep: rep, origin: view.bounds.origin)
  }
}

/// Hands out fragment views that count the redraws asked of them, and counts line layouts.
final class CountingRenderDelegate: TextLayoutManagerRenderDelegate {
  var layouts = 0

  func prepareForDisplay(
    textLine: TextLine, displayData: TextLine.DisplayData, range: NSRange,
    stringRef: NSTextStorage, markedRanges: MarkedRanges?, attachments: [AnyTextAttachment]
  ) {
    layouts += 1
    textLine.prepareForDisplay(
      displayData: displayData, range: range, stringRef: stringRef, markedRanges: markedRanges,
      attachments: attachments)
  }

  func lineFragmentView(for lineFragment: LineFragment) -> LineFragmentView {
    CountingFragmentView()
  }
}

final class CountingFragmentView: LineFragmentView {
  var redrawRequests = 0
  /// Times the view was added to, moved within or taken from a view tree.
  var treeMoves = 0

  override var needsDisplay: Bool {
    didSet { if needsDisplay { redrawRequests += 1 } }
  }

  /// The part of the row its image on screen holds, in the text view's coordinates.
  var drawn: NSRect {
    guard let shownPart, let textView = superview?.superview else { return .null }
    return convert(shownPart, to: textView)
  }

  override func viewWillMove(toSuperview newSuperview: NSView?) {
    super.viewWillMove(toSuperview: newSuperview)
    treeMoves += 1
  }
}

/// A rendered bitmap, read in the text view's coordinates.
struct Bitmap {
  let rep: NSBitmapImageRep
  /// The text view point the bitmap's top-left pixel shows.
  let origin: NSPoint

  /// The pixels of `rect` (in text view points) that aren't background: not near-white and opaque.
  func inkPixels(in rect: NSRect) -> Int {
    var count = 0
    forEachPixel(in: rect) { colour in
      let brightness = (colour.redComponent + colour.greenComponent + colour.blueComponent) / 3
      if colour.alphaComponent > 0.1 && brightness < 0.8 { count += 1 }
    }
    return count
  }

  /// The pixels of `rect` close to `target` in hue: strongly that colour, not grey ink.
  func pixels(in rect: NSRect, like target: NSColor) -> Int {
    let target = target.usingColorSpace(.deviceRGB)!
    var count = 0
    forEachPixel(in: rect) { colour in
      guard colour.alphaComponent > 0.1 else { return }
      let distance =
        abs(colour.redComponent - target.redComponent)
        + abs(colour.greenComponent - target.greenComponent)
        + abs(colour.blueComponent - target.blueComponent)
      let saturation =
        max(colour.redComponent, colour.greenComponent, colour.blueComponent)
        - min(colour.redComponent, colour.greenComponent, colour.blueComponent)
      if distance < 0.6 && saturation > 0.3 { count += 1 }
    }
    return count
  }

  private func forEachPixel(in rect: NSRect, _ body: (NSColor) -> Void) {
    let scaleX = CGFloat(rep.pixelsWide) / rep.size.width
    let scaleY = CGFloat(rep.pixelsHigh) / rep.size.height
    let local = rect.offsetBy(dx: -origin.x, dy: -origin.y)
    let minX = max(0, Int(local.minX * scaleX))
    let maxX = min(rep.pixelsWide, Int(local.maxX * scaleX))
    let minY = max(0, Int(local.minY * scaleY))
    let maxY = min(rep.pixelsHigh, Int(local.maxY * scaleY))
    guard minX < maxX, minY < maxY else { return }
    for y in minY..<maxY {
      for x in minX..<maxX {
        guard let colour = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
        body(colour)
      }
    }
  }
}
