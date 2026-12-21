import CoreGraphics

/// Draws an image tab's image: a checkerboard behind its transparent pixels, then the image,
/// sharp-edged once each image pixel covers more than one screen pixel.
enum ImageCanvas {
  static let checkerSize: CGFloat = 8
  static let checkerLight = CGColor(gray: 1, alpha: 1)
  static let checkerDark = CGColor(gray: 0.8, alpha: 1)

  /// Draws into a flipped context whose units are points.
  static func draw(_ image: CGImage, in frame: CGRect, zoom: Double, context: CGContext) {
    guard !frame.isEmpty else { return }
    context.saveGState()
    defer { context.restoreGState() }
    let visible = frame.intersection(context.boundingBoxOfClipPath)
    guard !visible.isNull, !visible.isEmpty else { return }
    context.setFillColor(checkerLight)
    context.fill(visible)
    context.setFillColor(checkerDark)
    let size = checkerSize
    let firstColumn = Int(((visible.minX - frame.minX) / size).rounded(.down))
    let firstRow = Int(((visible.minY - frame.minY) / size).rounded(.down))
    let lastColumn = Int(((visible.maxX - frame.minX) / size).rounded(.up))
    let lastRow = Int(((visible.maxY - frame.minY) / size).rounded(.up))
    var squares: [CGRect] = []
    for row in firstRow..<max(lastRow, firstRow) {
      for column in firstColumn..<max(lastColumn, firstColumn) where (row + column) % 2 == 1 {
        squares.append(
          CGRect(
            x: frame.minX + CGFloat(column) * size, y: frame.minY + CGFloat(row) * size,
            width: size, height: size
          ).intersection(visible))
      }
    }
    context.fill(squares)
    context.interpolationQuality = zoom > 1 ? .none : .high
    // CGContext draws images upright in unflipped space; flip about the frame for a flipped context.
    context.translateBy(x: 0, y: frame.minY + frame.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: frame)
  }
}
