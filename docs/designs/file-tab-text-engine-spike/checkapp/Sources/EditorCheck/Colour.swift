import AppKit
import CodeEditTextView

final class ColourTable {
  struct Span { let start: Int; let end: Int; let colour: NSColor }
  private var cache: [Int: [Span]] = [:]
  var lineRange: (Int) -> NSRange = { _ in NSRange() }
  var text: (NSRange) -> String = { _ in "" }
  private let words = try! NSRegularExpression(pattern: "\\w+")
  private let palette: [NSColor] = [.systemPink, .systemBlue, .systemGreen, .systemOrange]
  var lookups = 0

  func clear() { cache.removeAll(keepingCapacity: true) }
  func invalidate(lineStart: Int) { cache.removeValue(forKey: lineStart) }

  /// Spans of the line that contains `offset`, plus that line's range.
  func spans(containing offset: Int) -> (NSRange, [Span]) {
    lookups += 1
    let line = lineRange(offset)
    if let hit = cache[line.location] { return (line, hit) }
    let s = text(line)
    let ns = s as NSString
    let out = words.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
      Span(
        start: line.location + m.range.location, end: line.location + NSMaxRange(m.range),
        colour: palette[abs(ns.substring(with: m.range).hashValue) % 4])
    }
    cache[line.location] = out
    return (line, out)
  }
}

let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

final class ColourRenderDelegate: TextLayoutManagerRenderDelegate {
  let table: ColourTable
  init(table: ColourTable) { self.table = table }
  func lineFragmentView(for lineFragment: LineFragment) -> LineFragmentView {
    let v = ColourFragmentView()
    v.table = table
    ColourFragmentView.live.add(v)
    return v
  }
}

final class ColourFragmentView: LineFragmentView {
  static let live = NSHashTable<ColourFragmentView>.weakObjects()
  weak var table: ColourTable?

  override func draw(_ dirtyRect: NSRect) {
    guard let frag = lineFragment, let table, let ctx = NSGraphicsContext.current?.cgContext else { return }
    ctx.saveGState()
    defer { ctx.restoreGState() }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSubpixelPositioning(true)
    ctx.setShouldSubpixelPositionFonts(true)
    ctx.setAllowsFontSubpixelQuantization(true)
    ctx.setShouldSubpixelQuantizeFonts(true)
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    let baseline = frag.height - frag.descent + frag.heightDifference / 2
    let (_, spans) = table.spans(containing: frag.documentRange.location)
    var x: CGFloat = 0
    for content in frag.contents {
      defer { x += content.width }
      guard case .text(let line) = content.data else { continue }
      // CTLine string indices count from the start of the whole text line.
      let docStart = frag.documentRange.location - CTLineGetStringRange(line).location
      var si = 0  // span cursor; runs and glyphs go left to right in string order for LTR text
      for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let n = CTRunGetGlyphCount(run)
        guard n > 0 else { continue }
        let attrs = CTRunGetAttributes(run) as NSDictionary
        let font = attrs[kCTFontAttributeName] as! CTFont
        var glyphs = [CGGlyph](repeating: 0, count: n)
        var pos = [CGPoint](repeating: .zero, count: n)
        var idx = [CFIndex](repeating: 0, count: n)
        CTRunGetGlyphs(run, CFRange(), &glyphs)
        CTRunGetPositions(run, CFRange(), &pos)
        CTRunGetStringIndices(run, CFRange(), &idx)
        for k in 0..<n { pos[k].x += x; pos[k].y = baseline }
        // Group consecutive glyphs of one colour into one draw call.
        var groupStart = 0
        var groupColour: NSColor? = nil
        func colour(at k: Int) -> NSColor {
          let off = docStart + idx[k]
          if si > 0, si <= spans.count, spans[si - 1].start > off { si = 0 }  // RTL or reordering: restart
          while si < spans.count, spans[si].end <= off { si += 1 }
          return si < spans.count && spans[si].start <= off ? spans[si].colour : .labelColor
        }
        func flush(_ end: Int) {
          guard end > groupStart, let c = groupColour else { return }
          ctx.setFillColor(c.cgColor)
          glyphs.withUnsafeBufferPointer { g in
            pos.withUnsafeBufferPointer { p in
              CTFontDrawGlyphs(font, g.baseAddress! + groupStart, p.baseAddress! + groupStart, end - groupStart, ctx)
            }
          }
        }
        for k in 0..<n {
          let c = colour(at: k)
          if c !== groupColour {
            flush(k)
            groupStart = k
            groupColour = c
          }
        }
        flush(n)
      }
    }
  }
}

