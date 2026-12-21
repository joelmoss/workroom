import AppKit
import SwiftUI

/// Register only while visible: the menu locates the right canvas by tab, and the clean buffer
/// cache can release the pixels once the last visible pane goes away.
struct FileImageViewer: View {
  let document: FileDocument
  let image: CGImage
  let title: String
  let tabID: UUID
  let controls: ImageViewControls

  var body: some View {
    ImageViewer(image: image, title: title, controls: controls)
      .onAppear { document.attachImage(in: tabID, controls: controls) }
      .onDisappear { document.detachImage(in: tabID, controls: controls) }
  }
}

/// An image tab (#1017): a read-only view of one image, fitted to the pane without enlarging it,
/// over a checkerboard where it's transparent. Pinch zooms about the pointer, a drag or two-finger
/// scroll pans, and double-click switches between actual size and fit. `controls` holds the zoom,
/// which the pane title bar's `ImageZoomButtons` and the View menu's commands share.
struct ImageViewer: View {
  let image: CGImage
  let title: String
  let controls: ImageViewControls

  var body: some View {
    // Reading the frame here makes SwiftUI redraw the canvas whenever the zoom or pan changes.
    ImageCanvasRepresentable(
      image: image, title: title, controls: controls, frame: controls.imageFrame,
      percent: controls.percent)
  }
}

/// The title bar's zoom controls for an image tab: Zoom Out, the zoom percentage, Zoom In. Put it in
/// the pane title bar's styled button group, beside its other `PaneToolbarButton`s.
struct ImageZoomButtons: View {
  let controls: ImageViewControls

  var body: some View {
    PaneToolbarButton(
      systemImage: "minus.magnifyingglass",
      help: "Zoom Out" + Shortcuts.shared.table.hint(for: .zoomOut),
      accessibilityLabel: "Zoom Out", identifier: "pane.toolbar.imageZoomOut",
      action: { controls.zoom(.zoomOut) }
    )
    .disabled(!controls.canZoom(.zoomOut))
    Text("\(controls.percent)%")
      .font(.caption)
      .monospacedDigit()
      .foregroundStyle(.secondary)
      .frame(minWidth: 40)
      .accessibilityLabel("Zoom")
      .accessibilityValue("\(controls.percent)%")
      .accessibilityIdentifier("pane.toolbar.imageZoom")
    PaneToolbarButton(
      systemImage: "plus.magnifyingglass",
      help: "Zoom In" + Shortcuts.shared.table.hint(for: .zoomIn),
      accessibilityLabel: "Zoom In", identifier: "pane.toolbar.imageZoomIn",
      action: { controls.zoom(.zoomIn) }
    )
    .disabled(!controls.canZoom(.zoomIn))
  }
}

private struct ImageCanvasRepresentable: NSViewRepresentable {
  let image: CGImage
  let title: String
  let controls: ImageViewControls
  let frame: CGRect
  let percent: Int

  func makeNSView(context: Context) -> ImageCanvasView {
    let view = ImageCanvasView(controls: controls)
    updateNSView(view, context: context)
    return view
  }

  func updateNSView(_ view: ImageCanvasView, context: Context) {
    if view.image !== image || view.controls !== controls {
      view.controls = controls
      view.image = image
      controls.load(imagePixels: CGSize(width: image.width, height: image.height))
      view.reportViewport()
    }
    view.setAccessibilityLabel(title)
    view.setAccessibilityValue("\(percent)%")
    view.needsDisplay = true
    view.window?.invalidateCursorRects(for: view)
  }
}

/// The AppKit canvas: AppKit's pinch, scroll, drag and double-click, drawn by `ImageCanvas`.
final class ImageCanvasView: NSView {
  var controls: ImageViewControls
  var image: CGImage?
  private var dragging = false

  init(controls: ImageViewControls) {
    self.controls = controls
    super.init(frame: .zero)
    clipsToBounds = true
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityIdentifier("imageViewer.canvas")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override var isFlipped: Bool { true }
  override var isOpaque: Bool { false }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    reportViewport()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    reportViewport()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    reportViewport()
  }

  func reportViewport() {
    // While detached, assuming a different scale could clamp away a saved pan.
    controls.setViewport(
      bounds.size, backingScale: window?.backingScaleFactor ?? controls.backingScale)
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
    ImageCanvas.draw(image, in: controls.imageFrame, zoom: controls.zoom, context: context)
  }

  private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

  private var canPan: Bool {
    let frame = controls.imageFrame
    return frame.width > bounds.width + 0.5 || frame.height > bounds.height + 0.5
  }

  override func magnify(with event: NSEvent) {
    controls.magnify(by: event.magnification, at: point(event))
  }

  override func scrollWheel(with event: NSEvent) {
    // A ⌘-scroll or a plain mouse wheel without precise deltas still pans: the image has no
    // other scrolling content.
    let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
    controls.pan(
      by: CGSize(width: event.scrollingDeltaX * scale, height: event.scrollingDeltaY * scale))
  }

  override func mouseDown(with event: NSEvent) {
    if event.clickCount == 2 {
      controls.toggleActualSize(at: point(event))
      return
    }
    dragging = canPan
    if dragging { NSCursor.closedHand.push() }
  }

  override func mouseDragged(with event: NSEvent) {
    guard dragging else { return }
    controls.pan(by: CGSize(width: event.deltaX, height: event.deltaY))
  }

  override func mouseUp(with event: NSEvent) {
    if dragging { NSCursor.pop() }
    dragging = false
    window?.invalidateCursorRects(for: self)
  }

  override func resetCursorRects() {
    if canPan { addCursorRect(bounds, cursor: .openHand) }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    window?.invalidateCursorRects(for: self)
  }
}
