//
//  LineFragmentView.swift
//  CodeEditTextView
//
//  Created by Khan Winter on 8/14/23.
//

import AppKit

/// Displays a line fragment.
open class LineFragmentView: NSView {
  public weak var lineFragment: LineFragment?
  public weak var renderer: LineFragmentRenderer?
  #if DEBUG_LINE_INVALIDATION
    private var backgroundAnimation: CABasicAnimation?
  #endif

  open override var isFlipped: Bool {
    true
  }

  open override var isOpaque: Bool {
    false
  }

  open override func hitTest(_ point: NSPoint) -> NSView? { nil }

  public override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
  }

  required public init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  #if DEBUG_LINE_INVALIDATION
    /// Setup background animation from random color to clear when this fragment is invalidated.
    private func setupBackgroundAnimation() {
      self.wantsLayer = true

      let randomColor = NSColor(
        red: CGFloat.random(in: 0...1),
        green: CGFloat.random(in: 0...1),
        blue: CGFloat.random(in: 0...1),
        alpha: 0.3
      )

      self.layer?.backgroundColor = randomColor.cgColor

      let animation = CABasicAnimation(keyPath: "backgroundColor")
      animation.fromValue = randomColor.cgColor
      animation.toValue = NSColor.clear.cgColor
      animation.duration = 1.0
      animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
      animation.fillMode = .forwards
      animation.isRemovedOnCompletion = false
      self.layer?.add(animation, forKey: "backgroundColorAnimation")

      DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) {
        self.layer?.backgroundColor = NSColor.clear.cgColor
      }
    }
  #endif

  open override func prepareForReuse() {
    super.prepareForReuse()
    lineFragment = nil

    #if DEBUG_LINE_INVALIDATION
      setupBackgroundAnimation()
    #endif
  }

  /// Set a new line fragment for this view, updating view size.
  /// - Parameter newFragment: The new fragment to use.
  /// For a long line's row: the typesetting of it this view shows (``LineFragment/shapeGeneration``),
  /// so a layout pass only moves the view while the row is typeset the same.
  var shownShape = -1

  open func setLineFragment(
    _ newFragment: LineFragment, fragmentRange: NSRange, renderer: LineFragmentRenderer
  ) {
    needsDisplay = true
    self.lineFragment = newFragment
    self.renderer = renderer
    self.frame.size = CGSize(width: newFragment.width, height: newFragment.scaledHeight)
  }

  // MARK: - The row's image

  // The row is drawn into an image of its own, which a sublayer shows, rather than by AppKit into
  // the view's layer. AppKit draws a layer-backed view again whenever it moves, and an edit or
  // settling a long line moves every row below it (#893): an image is drawn again only when the
  // row, its look or the part of it in view changes.

  open override var wantsUpdateLayer: Bool { Self.drawsImages }
  /// Off, AppKit draws rows into their layers, as it did before: tests compare the two.
  nonisolated(unsafe) static var drawsImages = true

  /// A row wider than the scroll view (wrap off) is drawn in tiles this wide: in a frame only
  /// those in view, and between frames those a sideways scroll may bring into it. Any other row
  /// is one image.
  static let tileWidth: CGFloat = 256

  /// The images on screen, by tile (0 for a row drawn whole), with the part of the view each shows.
  private var tiles: [Int: (layer: CALayer, part: CGRect)] = [:]
  private var shownTiled = false
  private var shownScale: CGFloat = 0
  /// Whether the images are to be drawn again: what they show changed.
  private var isStale = true
  /// Set while asking for tiles a sideways scroll brought into view, which leaves the others.
  private var asksForTiles = false
  /// How many images of the row have been drawn (tests).
  private(set) var imageDraws = 0

  /// The part of the view, in its coordinates, its images show (tests).
  var shownPart: CGRect? {
    let parts = tiles.values.filter { $0.layer.contents != nil }.map(\.part)
    return parts.isEmpty ? nil : parts.dropFirst().reduce(parts[0]) { $0.union($1) }
  }

  open override func setNeedsDisplay(_ invalidRect: NSRect) {
    if !asksForTiles { isStale = true }
    super.setNeedsDisplay(invalidRect)
  }

  open override var needsDisplay: Bool {
    didSet { if needsDisplay, !asksForTiles { isStale = true } }
  }

  open override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  open override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsDisplay = true
  }

  /// The tiles to show: none while the row is out of view, as AppKit draws only what is in view;
  /// else the row whole (tile 0), or with it much wider than the scroll view, the tiles in view.
  /// With the scroll view's width, which ``tilesAhead(tiled:shown:visibleWidth:)`` needs.
  private func tilesToShow() -> (tiled: Bool, tiles: ClosedRange<Int>?, visibleWidth: CGFloat) {
    guard !bounds.isEmpty else { return (false, nil, 0) }
    guard let scrollView = enclosingScrollView else { return (false, 0...0, 0) }
    let visible = scrollView.documentVisibleRect
    // Wider than the view, a frame draws only the part in view: a long line's rows with wrap off
    // are two or three screens wide, and drawn whole they doubled what a jump or a scroll drew.
    let tiled = bounds.width > visible.width + Self.tileWidth
    // Not `visibleRect`: a view that doesn't clip (since macOS 14) doesn't cut that to its bounds.
    guard let document = scrollView.documentView else { return (tiled, 0...0, visible.width) }
    let inView = convert(visible, from: document).intersection(bounds)
    guard !inView.isEmpty else { return (tiled, nil, visible.width) }
    guard tiled else { return (false, 0...0, visible.width) }
    let first = Int((inView.minX / Self.tileWidth).rounded(.down))
    let last = Int((inView.maxX / Self.tileWidth).rounded(.up)) - 1
    return (true, first...max(first, last), visible.width)
  }

  /// The tiles a row in view has drawn between frames, in order: all of it, when it is at most
  /// four screens wide, as a long line's rows are with wrap off; else those a screen either side
  /// of the view, and the row's first screen. Typing scrolls the view sideways a little past its
  /// edge, and Return, Home or typing on into the next row back to a row's start: the tiles are
  /// then there, as a row drawn whole has them. A row wider still keeps four screens' tiles at
  /// most, not the row's: it can be millions of points wide.
  private func tilesAhead(tiled: Bool, shown: ClosedRange<Int>?, visibleWidth: CGFloat) -> [Int] {
    guard let shown else { return [] }
    guard tiled else { return [0] }
    let last = max(Int((bounds.width / Self.tileWidth).rounded(.up)) - 1, 0)
    if bounds.width <= visibleWidth * 4 { return Array(0...last) }
    let screen = Int((visibleWidth / Self.tileWidth).rounded(.up))
    let around = max(shown.lowerBound - screen, 0)...min(shown.upperBound + screen, last)
    let start = 0...min(screen, last)
    return Array(Set(around).union(start)).sorted()
  }

  /// The part of the view a tile shows.
  private func part(ofTile tile: Int, tiled: Bool) -> CGRect {
    guard tiled else { return bounds }
    return CGRect(
      x: CGFloat(tile) * Self.tileWidth, y: 0, width: Self.tileWidth, height: bounds.height
    ).intersection(bounds)
  }

  /// Has what a scroll or a move brought into view drawn: the row, or with wrap off its tiles.
  func showPartInView() {
    guard !isStale else { return }
    let (tiled, needed, _) = tilesToShow()
    guard let needed, tiled != shownTiled || needed.contains(where: { tiles[$0] == nil })
    else { return }
    asksForTiles = true
    needsDisplay = true
    asksForTiles = false
  }

  /// Whether the row is in view with tiles to draw between frames (``drawAhead()``).
  var hasTilesToDrawAhead: Bool {
    // A view without a layer draws in `draw(_:)`, with nothing to draw ahead.
    guard Self.drawsImages, window != nil, layer != nil else { return false }
    let (tiled, shown, visibleWidth) = tilesToShow()
    guard tiled, shown != nil else { return false }
    let ahead = tilesAhead(tiled: tiled, shown: shown, visibleWidth: visibleWidth)
    return isStale || tiled != shownTiled || ahead.contains { tiles[$0] == nil }
  }

  /// Draws, between frames, the tiles in view and those a sideways scroll may bring into it.
  func drawAhead() {
    guard Self.drawsImages else { return }
    drawTiles(ahead: true)
  }

  open override func updateLayer() {
    drawTiles(ahead: false)
  }

  /// Draws the tiles in view that are missing, and with `ahead` those around them.
  private func drawTiles(ahead: Bool) {
    guard let layer else { return }
    let scale = window?.backingScaleFactor ?? layer.contentsScale
    let (tiled, needed, visibleWidth) = tilesToShow()
    if isStale || scale != shownScale || tiled != shownTiled {
      for tile in tiles.values { tile.layer.removeFromSuperlayer() }
      tiles = [:]
    }
    isStale = false
    shownScale = scale
    shownTiled = tiled
    guard let needed else { return }
    let around = tilesAhead(tiled: tiled, shown: needed, visibleWidth: visibleWidth)
    // Tiles well away from those drawn ahead, which include those in view, go.
    let kept = Set(around.flatMap { ($0 - 2)...($0 + 2) })
    for (index, tile) in tiles where !kept.contains(index) {
      tile.layer.removeFromSuperlayer()
      tiles[index] = nil
    }
    let drawn = ahead ? around : Array(needed)
    // Tiles side by side are drawn as one image, cut into them: a draw costs much the same however
    // wide it is, so a row is drawn once, not once a tile.
    var runs: [ClosedRange<Int>] = []
    for index in drawn where tiles[index] == nil {
      if let last = runs.last, last.upperBound + 1 == index {
        runs[runs.count - 1] = last.lowerBound...index
      } else {
        runs.append(index...index)
      }
    }
    for run in runs {
      let part = self.part(ofTile: run.lowerBound, tiled: tiled)
        .union(self.part(ofTile: run.upperBound, tiled: tiled))
      guard !part.isEmpty,
        let image = image(of: part, size: pixelSize(of: part, scale), scale: scale)
      else { continue }
      for index in run {
        let tilePart = self.part(ofTile: index, tiled: tiled)
        let size = pixelSize(of: tilePart, scale)
        let pixels = CGRect(
          x: ((tilePart.minX - part.minX) * scale).rounded(), y: 0,
          width: (size.width * scale).rounded(), height: CGFloat(image.height))
        let tile = CALayer()
        tile.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        // Whole pixels, from the part's top left, so the image is never scaled to fit: the row's
        // height needn't be.
        tile.frame = CGRect(origin: tilePart.origin, size: size)
        tile.contentsScale = scale
        tile.contents = run.count == 1 ? image : image.cropping(to: pixels)
        layer.addSublayer(tile)
        tiles[index] = (tile, tilePart)
        imageDraws += 1
      }
    }
  }

  /// `part`'s size grown to whole pixels.
  private func pixelSize(of part: CGRect, _ scale: CGFloat) -> CGSize {
    CGSize(
      width: (part.width * scale).rounded(.up) / scale,
      height: (part.height * scale).rounded(.up) / scale)
  }

  /// `origin` on the screen's nearest pixel, where ``setFrameOrigin(_:)`` puts the view.
  func onPixels(_ origin: NSPoint) -> NSPoint {
    let scale = window?.backingScaleFactor ?? 2
    return NSPoint(
      x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale)
  }

  /// Puts the view on the screen's pixels: its image, drawn on them, then shows crisp, and moving
  /// it by whole pixels needn't draw it again. It is at most half a pixel from where it was asked
  /// to be: a quarter of a point on a Retina screen, half a point on others.
  open override func setFrameOrigin(_ newOrigin: NSPoint) {
    super.setFrameOrigin(onPixels(newOrigin))
    // An edit above can bring it up into view with no scroll.
    showPartInView()
  }

  /// The row's `part`, drawn at `scale` into an image of `size` from its top left, as the view
  /// would draw it there.
  private func image(of part: CGRect, size: CGSize, scale: CGFloat) -> CGImage? {
    guard let lineFragment, let renderer, !part.isEmpty else { return nil }
    let width = Int((size.width * scale).rounded())
    let height = Int((size.height * scale).rounded())
    let space = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    guard width > 0, height > 0,
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
          | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    // The view's coordinates: flipped, from the part's origin.
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    context.translateBy(x: -part.minX, y: -part.minY)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    effectiveAppearance.performAsCurrentDrawingAppearance {
      drawRow(lineFragment, renderer: renderer, in: context, clip: part)
    }
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
  }

  /// Draws the line fragment where AppKit asks: in a snapshot of the view (`cacheDisplay`), as on
  /// screen its image shows it.
  open override func draw(_ dirtyRect: NSRect) {
    guard let lineFragment, let renderer, let context = NSGraphicsContext.current?.cgContext else {
      return
    }
    // With wrap off this view is as wide as its whole line: draw only the part on screen.
    let visible = visibleRect
    drawRow(
      lineFragment, renderer: renderer, in: context,
      clip: visible.isEmpty ? dirtyRect : dirtyRect.intersection(visible))
  }

  private func drawRow(
    _ lineFragment: LineFragment, renderer: LineFragmentRenderer, in context: CGContext,
    clip dirtyRect: CGRect
  ) {
    renderer.draw(lineFragment: lineFragment, in: context, yPos: 0.0, clip: dirtyRect)
  }
}
