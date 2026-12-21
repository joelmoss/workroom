import AppKit
import XCTest

@testable import Workroom

/// The image tab's zoom and pan (#1017): it fits without enlarging, 100% is one image pixel per
/// screen pixel, zoom keeps the point under the pointer still, and pan stops at the image's edges.
@MainActor
final class ImageViewerTests: XCTestCase {
  private func controls(
    image: CGSize, viewport: CGSize, backing: CGFloat = 2
  ) -> ImageViewControls {
    let controls = ImageViewControls()
    controls.load(imagePixels: image)
    controls.setViewport(viewport, backingScale: backing)
    return controls
  }

  func testALargeImageFitsThePaneAndASmallOneIsNotEnlarged() {
    let large = controls(
      image: CGSize(width: 4000, height: 1000), viewport: CGSize(width: 400, height: 300))
    // 400 pt at 2× is 800 device pixels for 4000 image pixels.
    XCTAssertEqual(large.percent, 20)
    XCTAssertEqual(large.imageFrame, CGRect(x: 0, y: 100, width: 400, height: 100))

    let small = controls(
      image: CGSize(width: 100, height: 50), viewport: CGSize(width: 400, height: 300))
    XCTAssertEqual(small.percent, 100)
    // One image pixel per device pixel: 100 px is 50 pt on a Retina screen, centred.
    XCTAssertEqual(small.imageFrame, CGRect(x: 175, y: 137.5, width: 50, height: 25))
  }

  func testFitFollowsThePaneUntilTheUserZooms() {
    let c = controls(
      image: CGSize(width: 2000, height: 2000), viewport: CGSize(width: 500, height: 500))
    XCTAssertEqual(c.percent, 50)
    c.setViewport(CGSize(width: 250, height: 250), backingScale: 2)
    XCTAssertEqual(c.percent, 25)
    c.zoom(.actualSize)
    c.setViewport(CGSize(width: 500, height: 500), backingScale: 2)
    XCTAssertEqual(c.percent, 100)
    c.fit()
    XCTAssertEqual(c.percent, 50)
  }

  func testActualSizeLocksAFittedImageAt100PercentWhenThePaneShrinks() {
    let c = controls(
      image: CGSize(width: 1000, height: 1000), viewport: CGSize(width: 500, height: 500))
    XCTAssertTrue(c.canZoom(.actualSize))
    c.zoom(.actualSize)
    XCTAssertFalse(c.canZoom(.actualSize))
    c.setViewport(CGSize(width: 250, height: 250), backingScale: 2)
    XCTAssertEqual(c.percent, 100)
  }

  func testDoubleClickLocksAndUnlocksEvenWhenFitIsActualSize() {
    let size = CGSize(width: 500, height: 500)
    let c = controls(image: CGSize(width: 1000, height: 1000), viewport: size)
    c.toggleActualSize(at: .zero)
    c.setViewport(CGSize(width: 250, height: 250), backingScale: 2)
    XCTAssertEqual(c.percent, 100)
    c.setViewport(size, backingScale: 2)
    c.toggleActualSize(at: .zero)
    c.setViewport(CGSize(width: 250, height: 250), backingScale: 2)
    XCTAssertEqual(c.percent, 50)
  }

  func testZoomCommandsWaitForBothImageAndViewport() {
    let size = CGSize(width: 500, height: 500)
    for c in [controls(image: .zero, viewport: size), controls(image: size, viewport: .zero)] {
      for step in [FileZoomStep.zoomIn, .zoomOut, .actualSize] {
        XCTAssertFalse(c.canZoom(step))
        c.zoom(step)
      }
      c.load(imagePixels: size)
      c.setViewport(CGSize(width: 125, height: 125), backingScale: 2)
      XCTAssertEqual(c.percent, 50)
    }
  }

  private func showImage(in tab: TerminalTab) throws -> ImageViewControls {
    let controls = try XCTUnwrap(tab.fileImage).controls
    let viewport = CGSize(width: 200, height: 200)
    // The canvas starts off-window. Assuming 2× here would clamp away a pan on a 1× screen.
    let canvas = ImageCanvasView(controls: controls)
    canvas.setFrameSize(viewport)
    controls.load(imagePixels: CGSize(width: 800, height: 800))
    controls.setViewport(viewport, backingScale: 1)
    return controls
  }

  func testReturningToAFileTabRestoresItsOwnPanAndZoom() throws {
    let file = FileDescriptor(path: "first.png", isPreview: false)
    let tab = TerminalTab.file(file)
    let original = try showImage(in: tab)
    original.zoom(.actualSize)
    original.pan(by: CGSize(width: 250, height: -250))
    let frame = original.imageFrame

    XCTAssertEqual(try showImage(in: .file(file)).percent, 25)
    XCTAssertEqual(try showImage(in: tab).imageFrame, frame)
  }

  func testRetargetingAPreviewResetsZoomButKeepingItOpenDoesNot() throws {
    let first = FileDescriptor(path: "first.png", isPreview: true)
    let second = FileDescriptor(path: "second.png", isPreview: true)
    var tab = TerminalTab.file(first)
    try showImage(in: tab).zoom(.actualSize)
    tab.content = .file(second)
    XCTAssertEqual(try showImage(in: tab).percent, 25)

    try showImage(in: tab).zoom(.actualSize)
    tab.content = .file(FileDescriptor(path: "text.txt", isPreview: true))
    tab.content = .file(second)
    XCTAssertEqual(try showImage(in: tab).percent, 25)

    try showImage(in: tab).zoom(.actualSize)
    tab.content = .file(FileDescriptor(path: second.path, isPreview: false))
    XCTAssertEqual(try showImage(in: tab).percent, 100)
  }

  func testActualSizeIsPhysicalPixelsOnEitherScreen() {
    let c = controls(
      image: CGSize(width: 2000, height: 1000), viewport: CGSize(width: 300, height: 300),
      backing: 1)
    c.zoom(.actualSize)
    XCTAssertEqual(c.imageFrame.size, CGSize(width: 2000, height: 1000))
    c.setViewport(CGSize(width: 300, height: 300), backingScale: 2)
    XCTAssertEqual(c.imageFrame.size, CGSize(width: 1000, height: 500))
  }

  func testZoomStepsThroughPresetsAndStopsAtTheLimits() {
    let c = controls(
      image: CGSize(width: 1000, height: 1000), viewport: CGSize(width: 500, height: 500))
    XCTAssertEqual(c.percent, 100)
    c.zoom(.zoomIn)
    XCTAssertEqual(c.percent, 150)
    c.zoom(.zoomOut)
    c.zoom(.zoomOut)
    XCTAssertEqual(c.percent, 75)
    for _ in 0..<40 { c.zoom(.zoomIn) }
    XCTAssertEqual(c.percent, 3200)
    XCTAssertFalse(c.canZoom(.zoomIn))
    for _ in 0..<40 { c.zoom(.zoomOut) }
    XCTAssertFalse(c.canZoom(.zoomOut))
    XCTAssertEqual(c.percent, 10)
  }

  func testATinyFitCanStillBeReachedByZoomingOut() {
    let c = controls(
      image: CGSize(width: 40000, height: 100), viewport: CGSize(width: 200, height: 200))
    XCTAssertEqual(c.percent, 1)
    c.zoom(.zoomIn)
    for _ in 0..<40 { c.zoom(.zoomOut) }
    XCTAssertEqual(c.percent, 1)
  }

  func testPinchKeepsThePointUnderThePointerStill() {
    let c = controls(
      image: CGSize(width: 800, height: 800), viewport: CGSize(width: 400, height: 400))
    // Fit: 100%, the image fills the pane exactly.
    let anchor = CGPoint(x: 100, y: 300)
    let before = c.imagePoint(at: anchor)
    c.magnify(by: 1, at: anchor)
    XCTAssertEqual(c.percent, 200)
    let after = c.imagePoint(at: anchor)
    XCTAssertEqual(after.x, before.x, accuracy: 0.001)
    XCTAssertEqual(after.y, before.y, accuracy: 0.001)
  }

  func testPanStopsAtTheEdgesAndASmallerAxisStaysCentred() {
    let c = controls(
      image: CGSize(width: 1600, height: 200), viewport: CGSize(width: 400, height: 400))
    c.zoom(.actualSize)
    XCTAssertEqual(c.imageFrame, CGRect(x: -200, y: 150, width: 800, height: 100))
    c.pan(by: CGSize(width: 1000, height: 1000))
    XCTAssertEqual(c.imageFrame.origin, CGPoint(x: 0, y: 150))
    c.pan(by: CGSize(width: -5000, height: 0))
    XCTAssertEqual(c.imageFrame.maxX, 400)
  }

  func testDoubleClickSwitchesBetweenFitAndActualSize() {
    let c = controls(
      image: CGSize(width: 4000, height: 4000), viewport: CGSize(width: 200, height: 200))
    XCTAssertEqual(c.percent, 10)
    c.toggleActualSize(at: CGPoint(x: 0, y: 0))
    XCTAssertEqual(c.percent, 100)
    // The corner clicked stays under the pointer.
    XCTAssertEqual(c.imageFrame.origin, .zero)
    c.toggleActualSize(at: CGPoint(x: 0, y: 0))
    XCTAssertEqual(c.percent, 10)
  }

  // MARK: Rendering

  private func render(
    _ image: CGImage, controls c: ImageViewControls, points: CGSize, scale: CGFloat
  ) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(points.width * scale),
      pixelsHigh: Int(points.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    // A flipped, point-based context, as AppKit gives a flipped view.
    context.translateBy(x: 0, y: CGFloat(rep.pixelsHigh))
    context.scaleBy(x: scale, y: -scale)
    ImageCanvas.draw(image, in: c.imageFrame, zoom: c.zoom, context: context)
    return rep
  }

  /// A 2×2 image: opaque red, transparent, transparent, opaque blue.
  private func fixture() -> CGImage {
    var pixels: [UInt8] = [255, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255]
    let context = CGContext(
      data: &pixels, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return context.makeImage()!
  }

  func testActualSizeDrawsOneImagePixelPerDevicePixelWithTheCheckerboardBehind() {
    let image = fixture()
    let c = controls(image: CGSize(width: 2, height: 2), viewport: CGSize(width: 1, height: 1))
    c.zoom(.actualSize)
    let rep = render(image, controls: c, points: CGSize(width: 1, height: 1), scale: 2)
    XCTAssertEqual(rep.colorAt(x: 0, y: 0)?.redComponent ?? 0, 1, accuracy: 0.01)
    XCTAssertEqual(rep.colorAt(x: 1, y: 1)?.blueComponent ?? 0, 1, accuracy: 0.01)
    let transparent = rep.colorAt(x: 1, y: 0)!
    XCTAssertEqual(transparent.alphaComponent, 1, accuracy: 0.01)
    XCTAssertGreaterThan(transparent.redComponent, 0.5)  // a checker square, not black
  }

  func testActualSizeDoesNotPaintOverThePaneTitleBar() throws {
    let pane = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    let c = ImageViewControls()
    let canvas = ImageCanvasView(controls: c)
    pane.addSubview(canvas)
    canvas.frame = NSRect(x: 0, y: 0, width: 100, height: 80)
    let image = try XCTUnwrap(
      CGContext(
        data: nil, width: 200, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    canvas.image = image
    c.load(imagePixels: CGSize(width: image.width, height: image.height))
    c.zoom(.actualSize)

    // Capture the whole pane. Capturing only the canvas would clip the overflow in the test.
    let rep = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
    pane.cacheDisplay(in: pane.bounds, to: rep)
    let x = rep.pixelsWide / 2
    XCTAssertEqual(rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.alphaComponent, 1, "Checkerboard")
    XCTAssertEqual(rep.colorAt(x: x, y: rep.pixelsHigh / 10)?.alphaComponent, 0, "Title bar")
  }

  func testZoomedInPixelsStaySharp() {
    let image = fixture()
    let c = controls(image: CGSize(width: 2, height: 2), viewport: CGSize(width: 64, height: 64))
    c.magnify(by: 31, at: CGPoint(x: 32, y: 32))  // 3200%: each image pixel is 32 device pixels
    let rep = render(image, controls: c, points: CGSize(width: 64, height: 64), scale: 2)
    // Device pixel 63 is the last of the red image pixel; no blending at the edge.
    XCTAssertEqual(rep.colorAt(x: 63, y: 32)?.redComponent ?? 0, 1, accuracy: 0.01)
    XCTAssertEqual(rep.colorAt(x: 32, y: 63)?.redComponent ?? 0, 1, accuracy: 0.01)
  }

  func testALargeImageFitsADownscaledRender() {
    let size = 3000
    let context = CGContext(
      data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    let image = context.makeImage()!
    let c = controls(
      image: CGSize(width: size, height: size), viewport: CGSize(width: 100, height: 50))
    let rep = render(image, controls: c, points: CGSize(width: 100, height: 50), scale: 2)
    XCTAssertEqual(rep.colorAt(x: 100, y: 50)?.greenComponent ?? 0, 1, accuracy: 0.05)
    // Outside the fitted square is the pane, not the image.
    XCTAssertEqual(rep.colorAt(x: 10, y: 50)?.alphaComponent ?? 1, 0, accuracy: 0.01)
  }
}
