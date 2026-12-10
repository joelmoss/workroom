import AppKit
import CoreText

/// Draws one typeset run of a line fragment glyph by glyph, colouring each glyph from the line's
/// colour spans and skipping glyphs outside the clip (ADR 0087).
///
/// Colour is applied here, at draw time, so the text storage never holds it: recolouring a line is
/// a redraw, not an edit. A glyph no span covers draws in the colour its run was typeset with.
struct GlyphDrawing {
  /// Glyphs that start this far outside the clip still draw: an italic or a wide glyph can reach
  /// back into it.
  static let overhang: CGFloat = 64

  let context: CGContext
  /// The run's baseline origin in the context.
  let origin: CGPoint
  let clip: CGRect?
  /// The fragment's colour, sorted, in offsets from the line's start.
  let spans: [LineColour.Span]
  /// The offset, from the line's start, of the first character `CTLine` holds.
  let lineStart: Int

  func draw(_ ctLine: CTLine) {
    let stringStart = CTLineGetStringRange(ctLine).location
    guard let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] else { return }
    var cursor = SpanCursor(spans: spans, start: lineStart)
    var colours = RunColours()
    // Glyph positions below are absolute; `CTFontDrawGlyphs` adds the text position to them.
    context.textPosition = .zero
    for run in runs {
      draw(run, stringStart: stringStart, cursor: &cursor, colours: &colours)
    }
  }

  private func draw(
    _ run: CTRun, stringStart: Int, cursor: inout SpanCursor, colours: inout RunColours
  ) {
    let count = CTRunGetGlyphCount(run)
    guard count > 0 else { return }
    // Read as the dictionary Core Text gives: making a Swift one of it costs more than drawing.
    let attributes = CTRunGetAttributes(run) as NSDictionary
    // A run wholly outside the clip, as most of a wide row's are with wrap off, isn't read
    // glyph by glyph, and its underline is outside too. Glyphs are in visual order: the first is
    // the leftmost, right to left too.
    if let clip {
      var first = CGPoint.zero
      CTRunGetPositions(run, CFRange(location: 0, length: 1), &first)
      let minX = first.x + origin.x
      let maxX = minX + CGFloat(CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil))
      if maxX < clip.minX - Self.overhang || minX > clip.maxX + Self.overhang { return }
    }
    // Core Text gives every run the font it typeset it with.
    guard let runFont = attributes[NSAttributedString.Key.font] as? NSFont else { return }
    let font = runFont as CTFont
    let runColour = colours.resolve(attributes[NSAttributedString.Key.foregroundColor])

    var glyphs = [CGGlyph](repeating: 0, count: count)
    var positions = [CGPoint](repeating: .zero, count: count)
    var indices = [CFIndex](repeating: 0, count: count)
    CTRunGetGlyphs(run, CFRange(), &glyphs)
    CTRunGetPositions(run, CFRange(), &positions)
    CTRunGetStringIndices(run, CFRange(), &indices)
    // Glyph positions are in text space, which the renderer's text matrix flips for this flipped
    // view: a baseline at `origin.y` in the view is `-origin.y` there. A glyph's own `y` (an Arabic
    // vowel mark, a stacked accent) is kept as an offset from that baseline. `x` is not flipped.
    for index in 0..<count {
      positions[index].x += origin.x
      positions[index].y -= origin.y
    }

    var lower = 0
    var upper = count
    if let clip {
      let minX = clip.minX - Self.overhang
      let maxX = clip.maxX + Self.overhang
      while lower < count, positions[lower].x < minX { lower += 1 }
      while upper > lower, positions[upper - 1].x > maxX { upper -= 1 }
      guard lower < upper else {
        drawUnderline(run, attributes: attributes, colour: runColour)
        return
      }
    }

    // Colour glyphs (emoji) can't take syntax colour, and Core Text places their bitmaps on the
    // pixel grid itself: drawn as a run, they land exactly where `CTLineDraw` puts them.
    if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
      context.textPosition = origin
      CTRunDraw(run, context, CFRange(location: lower, length: upper - lower))
      // `CTFontDrawGlyphs` places glyphs from the text position too: put it back.
      context.textPosition = .zero
      return
    }

    // Consecutive glyphs of one colour go out in one call.
    var groupStart = lower
    var groupColour: CGColor?
    func flush(_ end: Int) {
      guard end > groupStart, let groupColour else { return }
      context.setFillColor(groupColour)
      glyphs.withUnsafeBufferPointer { glyphs in
        positions.withUnsafeBufferPointer { positions in
          guard let glyphs = glyphs.baseAddress, let positions = positions.baseAddress else {
            return
          }
          CTFontDrawGlyphs(
            font, glyphs + groupStart, positions + groupStart, end - groupStart, context)
        }
      }
    }
    for index in lower..<upper {
      let colour = cursor.colour(at: indices[index] - stringStart) ?? runColour
      if colour !== groupColour {
        flush(index)
        groupStart = index
        groupColour = colour
      }
    }
    flush(upper)
    drawUnderline(run, attributes: attributes, colour: runColour)
  }

  /// Underlines a run typeset with an underline style, as `CTLineDraw` does: marked text an input
  /// method is composing carries one.
  private func drawUnderline(
    _ run: CTRun, attributes: NSDictionary, colour: CGColor
  ) {
    guard let style = attributes[NSAttributedString.Key.underlineStyle] as? Int, style != 0 else {
      return
    }
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, nil))
    var first = CGPoint.zero
    CTRunGetPositions(run, CFRange(location: 0, length: 1), &first)
    let underlineColour = Self.colour(attributes[NSAttributedString.Key.underlineColor]) ?? colour
    // Below the baseline by about half the descent, one point thick (two for `.thick`).
    let thickness: CGFloat = style & NSUnderlineStyle.thick.rawValue != 0 ? 2 : 1
    let rect = CGRect(
      x: origin.x + first.x, y: origin.y + max(1, descent / 2), width: width, height: thickness)
    if let clip, !rect.intersects(clip.insetBy(dx: -Self.overhang, dy: -rect.height)) { return }
    context.setFillColor(underlineColour)
    context.fill(rect)
  }

  static func colour(_ value: Any?) -> CGColor? {
    guard let value else { return nil }
    if let colour = value as? NSColor { return colour.cgColor }
    guard CFGetTypeID(value as CFTypeRef) == CGColor.typeID else { return nil }
    return (value as! CGColor)
  }
}

/// Walks a fragment's sorted spans as its glyphs draw, mostly forwards.
struct SpanCursor {
  private let spans: [LineColour.Span]
  private let start: Int
  private var index: Int
  private let first: Int
  private var lastOffset = Int.min

  /// `start` is the line offset of string index 0 of the typeset run.
  init(spans: [LineColour.Span], start: Int) {
    self.spans = spans
    self.start = start
    // The first span ending after the fragment's first character, so a wrapped row of a long line
    // doesn't walk the line's spans from its beginning. Spans don't overlap, so their ends are sorted.
    first = spans.partitioningIndex { $0.end > start }
    index = first
  }

  /// The colour of the character at string index `stringOffset`, or `nil` if no span covers it.
  mutating func colour(at stringOffset: Int) -> CGColor? {
    guard !spans.isEmpty else { return nil }
    let offset = start + stringOffset
    // Right-to-left text and reordered glyphs go backwards: start again from the fragment's first.
    if offset < lastOffset { index = first }
    lastOffset = offset
    while index < spans.count, spans[index].end <= offset { index += 1 }
    guard index < spans.count, spans[index].start <= offset else { return nil }
    if index != resolvedIndex {
      // Resolved once per span, in the appearance the view draws in.
      resolvedIndex = index
      resolved = spans[index].colour.cgColor
    }
    return resolved
  }

  private var resolvedIndex = -1
  private var resolved: CGColor?
}

/// A line's runs mostly share one text colour: it is turned into a `CGColor` once per line, not once
/// per run. Dynamic colours resolve for the appearance drawing now, so this lives for one line only.
struct RunColours {
  private var last: (value: AnyObject, colour: CGColor)?
  private var fallback: CGColor?

  mutating func resolve(_ value: Any?) -> CGColor {
    if let value, let last, (value as AnyObject) === last.value { return last.colour }
    if let value, let colour = GlyphDrawing.colour(value) {
      last = (value as AnyObject, colour)
      return colour
    }
    if let fallback { return fallback }
    let colour = NSColor.textColor.cgColor
    fallback = colour
    return colour
  }
}
