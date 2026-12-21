import CoreGraphics
import Observation

/// A file tab keeps its zoom and pan when its viewer disappears, but never the decoded pixels.
/// Most files are text, so create the controls only when the tab shows an image.
final class FileImageState {
  @MainActor lazy var controls = ImageViewControls()
}

/// An image tab's zoom and pan (#1017), shared by its canvas, its title-bar zoom buttons and the
/// View menu's zoom commands.
///
/// Zoom is device pixels per image pixel, so 100% shows each image pixel as one screen pixel on any
/// display. Until the user zooms, the image fits the pane, never enlarged past 100%, and keeps
/// fitting as the pane resizes. `imageFrame` is where the image is drawn, in the canvas's flipped
/// point coordinates; an axis smaller than the pane is centred, a larger one pans up to its edges.
@MainActor @Observable final class ImageViewControls {
  /// The zoom steps of ⌘+ / ⌘−, as Preview has them.
  static let presets: [Double] = [0.1, 0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32]
  static let maximumZoom = 32.0

  private(set) var imagePixels: CGSize = .zero
  private(set) var viewport: CGSize = .zero
  private(set) var backingScale: CGFloat = 2
  /// The user's zoom; nil while the image fits the pane.
  private var chosenZoom: Double?
  /// The image centre's offset from the pane's centre, in points.
  private var offset: CGPoint = .zero

  init() {}

  /// Shows an image of `imagePixels` pixels, fitted.
  func load(imagePixels size: CGSize) {
    guard size != imagePixels else { return }
    imagePixels = size
    fit()
  }

  /// The canvas's size and its screen's points-to-pixels scale.
  func setViewport(_ size: CGSize, backingScale scale: CGFloat) {
    guard size != viewport || scale != backingScale else { return }
    viewport = size
    backingScale = max(scale, 1)
    clampOffset()
  }

  private var hasDimensions: Bool {
    imagePixels.width > 0 && imagePixels.height > 0 && viewport.width > 0 && viewport.height > 0
  }

  var fitZoom: Double {
    guard hasDimensions else { return 1 }
    let pixels = Double(backingScale)
    return min(
      1, Double(viewport.width) * pixels / Double(imagePixels.width),
      Double(viewport.height) * pixels / Double(imagePixels.height))
  }

  var zoom: Double { chosenZoom ?? fitZoom }
  var percent: Int { Int((zoom * 100).rounded()) }

  /// The smallest zoom: 10%, or less when that's what fits.
  private var minimumZoom: Double { min(Self.presets[0], fitZoom) }

  var imageFrame: CGRect {
    let size = displaySize(zoom)
    return CGRect(
      x: (viewport.width - size.width) / 2 + offset.x,
      y: (viewport.height - size.height) / 2 + offset.y, width: size.width, height: size.height)
  }

  /// The image pixel under `point` in the canvas.
  func imagePoint(at point: CGPoint) -> CGPoint {
    let frame = imageFrame
    let scale = Double(backingScale) / zoom
    return CGPoint(x: (point.x - frame.minX) * scale, y: (point.y - frame.minY) * scale)
  }

  /// A disabled command has no target. Actual Size also leaves fit mode when fit is already 100%.
  private func zoomTarget(for step: FileZoomStep) -> Double? {
    guard hasDimensions else { return nil }
    switch step {
    case .zoomIn:
      let current = zoom
      return Self.presets.first { $0 > current + 1e-9 }
    case .zoomOut:
      let current = zoom
      let minimum = minimumZoom
      guard current > minimum + 1e-9 else { return nil }
      return Self.presets.last { $0 < current - 1e-9 } ?? minimum
    case .actualSize:
      return chosenZoom == 1 ? nil : 1
    }
  }

  func canZoom(_ step: FileZoomStep) -> Bool { zoomTarget(for: step) != nil }

  func zoom(_ step: FileZoomStep) {
    guard let target = zoomTarget(for: step) else { return }
    setZoom(target, at: center)
  }

  func fit() {
    chosenZoom = nil
    offset = .zero
  }

  /// A pinch: `magnification` as `NSEvent.magnification` gives it, about `point`.
  func magnify(by magnification: Double, at point: CGPoint) {
    setZoom(zoom * (1 + magnification), at: point)
  }

  /// Double-click: actual size about `point`, or back to fit from actual size.
  func toggleActualSize(at point: CGPoint) {
    if chosenZoom == 1 {
      fit()
    } else {
      setZoom(1, at: point)
    }
  }

  /// Moves the image by `delta` points, as a drag or two-finger scroll does.
  func pan(by delta: CGSize) {
    offset.x += delta.width
    offset.y += delta.height
    clampOffset()
  }

  private var center: CGPoint { CGPoint(x: viewport.width / 2, y: viewport.height / 2) }

  private func displaySize(_ zoom: Double) -> CGSize {
    let scale = zoom / Double(backingScale)
    return CGSize(width: imagePixels.width * scale, height: imagePixels.height * scale)
  }

  /// Zooms to `newZoom`, keeping the image point under `anchor` where it is.
  private func setZoom(_ newZoom: Double, at anchor: CGPoint) {
    guard hasDimensions else { return }
    let clamped = min(max(newZoom, minimumZoom), Self.maximumZoom)
    let old = imageFrame
    let ratio = clamped / zoom
    let size = displaySize(clamped)
    let origin = CGPoint(
      x: anchor.x - (anchor.x - old.minX) * ratio, y: anchor.y - (anchor.y - old.minY) * ratio)
    chosenZoom = clamped
    offset = CGPoint(
      x: origin.x - (viewport.width - size.width) / 2,
      y: origin.y - (viewport.height - size.height) / 2)
    clampOffset()
  }

  private func clampOffset() {
    let size = displaySize(zoom)
    offset.x = Self.clamp(offset.x, slack: size.width - viewport.width)
    offset.y = Self.clamp(offset.y, slack: size.height - viewport.height)
  }

  private static func clamp(_ value: CGFloat, slack: CGFloat) -> CGFloat {
    guard slack > 0 else { return 0 }
    return min(max(value, -slack / 2), slack / 2)
  }
}
