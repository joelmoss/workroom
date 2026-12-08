// Text engine spike (Q20). Throwaway. Usage:
//   EngineSpike <tk2|tk1|cetv> <fixture> <wrap|nowrap>
//   EngineSpike ts <swift fixture>
// Prints one JSON object per operation.
import AppKit
import CodeEditTextView
import STTextView
import TreeSitter
import TreeSitterSwift

// MARK: - Measurement

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b - a) / 1_000_000 }

var meta: [String: Any] = [:]

func report(_ op: String, _ samples: [Double]) {
  guard !samples.isEmpty else { return }
  let s = samples.sorted()
  func pct(_ p: Double) -> Double { s[min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1)] }
  var o = meta
  o["op"] = op
  o["n"] = s.count
  o["p50"] = (pct(0.5) * 100).rounded() / 100
  o["p95"] = (pct(0.95) * 100).rounded() / 100
  o["p99"] = (pct(0.99) * 100).rounded() / 100
  o["max"] = (s.last! * 100).rounded() / 100
  let data = try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
  print(String(data: data, encoding: .utf8)!)
  fflush(stdout)
}

// MARK: - Line index (TextKit arms; CodeEditTextView keeps its own)

final class LineIndex {
  var starts: [Int] = [0]
  func rebuild(_ s: NSString) {
    starts = [0]
    let n = s.length
    var buf = [unichar](repeating: 0, count: n)
    s.getCharacters(&buf, range: NSRange(location: 0, length: n))
    for i in 0..<n where buf[i] == 10 { starts.append(i + 1) }
  }
  /// First index whose start > offset.
  func upper(_ offset: Int) -> Int {
    var lo = 0, hi = starts.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if starts[mid] <= offset { lo = mid + 1 } else { hi = mid }
    }
    return lo
  }
  func line(_ offset: Int) -> Int { upper(offset) - 1 }
  func edit(_ s: NSString, edited: NSRange, delta: Int) {
    let loc = edited.location
    let oldEnd = loc + edited.length - delta
    let lo = upper(loc)
    var hi = lo
    while hi < starts.count && starts[hi] <= oldEnd { hi += 1 }
    var fresh: [Int] = []
    if edited.length > 0 {
      var buf = [unichar](repeating: 0, count: edited.length)
      s.getCharacters(&buf, range: edited)
      for i in 0..<edited.length where buf[i] == 10 { fresh.append(loc + i + 1) }
    }
    if delta != 0 { for j in hi..<starts.count { starts[j] += delta } }
    starts.replaceSubrange(lo..<hi, with: fresh)
  }
}

// MARK: - Gutter (drawn by every arm, from the arm's visible line positions)

final class Gutter: NSView {
  var lines: () -> [(Int, CGFloat)] = { [] }
  override var isFlipped: Bool { true }
  let attrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
    .foregroundColor: NSColor.secondaryLabelColor,
  ]
  override func draw(_ dirtyRect: NSRect) {
    NSColor.windowBackgroundColor.setFill()
    dirtyRect.fill()
    for (n, y) in lines() { ("\(n + 1)" as NSString).draw(at: NSPoint(x: 6, y: y), withAttributes: attrs) }
  }
}

// MARK: - Engines

protocol Engine: AnyObject {
  var scroll: NSScrollView { get }
  var responder: NSView { get }
  var length: Int { get }
  func load(_ s: String)
  func setCursor(_ loc: Int)
  func type(_ s: String)
  func selectAllDelete()
  func undo()
  func jump(_ loc: Int)
  func visibleRange() -> NSRange
  func visibleLines() -> [(Int, CGFloat)]
  func applyColors(_ spans: [(NSRange, NSColor)], in range: NSRange)
  func string(in r: NSRange) -> String
  /// Pass 5: colour is never stored; the engine asks `table` while it draws.
  func installDrawTimeColour(_ table: ColourTable)
  /// Pass 5: new colour arrived for `line`; redraw it without touching the text or its layout.
  func recolour(_ line: NSRange)
}

/// Pass 5's side table: colour spans per line, keyed by line start, computed on first draw and
/// thrown away on every edit (as Zed does after a reparse). Nothing here grows with what has been
/// coloured before the last edit.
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

  /// Long lines are coloured in chunks (as Zed does), so a keystroke recolours only the chunks
  /// that are drawn, not the whole line.
  static let chunk = 4096
  func spans(covering r: NSRange) -> [Span] {
    let line = lineRange(r.location)
    if line.length <= Self.chunk { return spans(containing: r.location).1 }
    lookups += 1
    var out: [Span] = []
    let first = (r.location - line.location) / Self.chunk
    let last = (max(r.location, NSMaxRange(r) - 1) - line.location) / Self.chunk
    if first == last, let hit = cache[line.location + first * Self.chunk] { return hit }
    for c in first...last {
      let start = line.location + c * Self.chunk
      if let hit = cache[start] { out += hit; continue }
      let len = min(Self.chunk, NSMaxRange(line) - start)
      guard len > 0 else { continue }
      let s = text(NSRange(location: start, length: len))
      let ns = s as NSString
      let got = words.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
        Span(
          start: start + m.range.location, end: start + NSMaxRange(m.range),
          colour: palette[abs(ns.substring(with: m.range).hashValue) % 4])
      }
      cache[start] = got
      out += got
    }
    return out
  }

  func invalidate(line: NSRange) {
    cache.removeValue(forKey: line.location)
    guard line.length > Self.chunk else { return }
    var start = line.location + Self.chunk
    while start < NSMaxRange(line) { cache.removeValue(forKey: start); start += Self.chunk }
  }
}

let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

class TextKitEngine: NSObject, Engine, NSTextStorageDelegate {
  let scroll: NSScrollView
  let textView: NSTextView
  let index = LineIndex()
  let tk2: Bool
  var responder: NSView { textView }

  init(tk2: Bool, wrap: Bool, size: NSSize) {
    self.tk2 = tk2
    scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = !wrap
    let content = scroll.contentSize
    if tk2 {
      textView = NSTextView(usingTextLayoutManager: true)
      textView.frame = NSRect(origin: .zero, size: content)
    } else {
      let storage = NSTextStorage()
      let lm = NSLayoutManager()
      lm.allowsNonContiguousLayout = true
      storage.addLayoutManager(lm)
      let container = NSTextContainer(size: NSSize(width: content.width, height: .greatestFiniteMagnitude))
      lm.addTextContainer(container)
      textView = NSTextView(frame: NSRect(origin: .zero, size: content), textContainer: container)
    }
    super.init()
    textView.font = font
    textView.isRichText = false
    textView.allowsUndo = true
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticDashSubstitutionEnabled = false
    textView.isAutomaticSpellingCorrectionEnabled = false
    textView.isContinuousSpellCheckingEnabled = false
    textView.isGrammarCheckingEnabled = false
    textView.smartInsertDeleteEnabled = false
    textView.minSize = NSSize(width: 0, height: content.height)
    textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.autoresizingMask = [.width]
    if wrap {
      textView.isHorizontallyResizable = false
      textView.textContainer!.widthTracksTextView = true
    } else {
      textView.isHorizontallyResizable = true
      textView.autoresizingMask = []
      textView.textContainer!.widthTracksTextView = false
      let w = Double(ProcessInfo.processInfo.environment["NOWRAP_WIDTH"] ?? "") ?? Double.greatestFiniteMagnitude
      textView.textContainer!.size = NSSize(width: CGFloat(w), height: .greatestFiniteMagnitude)
    }
    scroll.documentView = textView
    textView.textStorage!.delegate = self
    // Touching .layoutManager on a TextKit 2 view would drop it to TextKit 1: assert we never did.
    if tk2 { precondition(textView.textLayoutManager != nil, "TK2 arm fell back to TextKit 1") }
  }

  var length: Int { textView.textStorage!.length }

  func textStorage(
    _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
    range editedRange: NSRange, changeInLength delta: Int
  ) {
    guard editedMask.contains(.editedCharacters) else { return }
    index.edit(textStorage.string as NSString, edited: editedRange, delta: delta)
  }

  func load(_ s: String) {
    textView.string = s
    index.rebuild(textView.textStorage!.string as NSString)
  }
  func setCursor(_ loc: Int) {
    textView.setSelectedRange(NSRange(location: loc, length: 0))
    textView.scrollRangeToVisible(NSRange(location: loc, length: 0))
  }
  func type(_ s: String) { textView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
  func selectAllDelete() {
    textView.selectAll(nil)
    textView.deleteBackward(nil)
  }
  func undo() { textView.undoManager?.undo() }
  func jump(_ loc: Int) { setCursor(loc) }

  func visibleRange() -> NSRange {
    if tk2 {
      guard let tlm = textView.textLayoutManager, let cm = tlm.textContentManager,
        let vp = tlm.textViewportLayoutController.viewportRange
      else { return NSRange(location: 0, length: 0) }
      let a = cm.offset(from: cm.documentRange.location, to: vp.location)
      let b = cm.offset(from: cm.documentRange.location, to: vp.endLocation)
      return NSRange(location: a, length: b - a)
    }
    let lm = textView.layoutManager!
    let r = textView.visibleRect
    let g = lm.glyphRange(forBoundingRect: r, in: textView.textContainer!)
    return lm.characterRange(forGlyphRange: g, actualGlyphRange: nil)
  }

  func visibleLines() -> [(Int, CGFloat)] {
    let originY = textView.textContainerOrigin.y - scroll.contentView.bounds.minY
    var out: [(Int, CGFloat)] = []
    if tk2 {
      guard let tlm = textView.textLayoutManager, let cm = tlm.textContentManager,
        let vp = tlm.textViewportLayoutController.viewportRange
      else { return [] }
      let doc = cm.documentRange.location
      var line = -1
      tlm.enumerateTextLayoutFragments(from: vp.location, options: []) { frag in
        if frag.rangeInElement.location.compare(vp.endLocation) != .orderedAscending { return false }
        // One offset lookup for the first fragment; each later fragment is the next paragraph.
        if line < 0 { line = self.index.line(cm.offset(from: doc, to: frag.rangeInElement.location)) } else { line += 1 }
        out.append((line, frag.layoutFragmentFrame.minY + originY))
        return true
      }
      return out
    }
    let lm = textView.layoutManager!
    let vr = visibleRange()
    var li = index.line(vr.location)
    while li < index.starts.count && index.starts[li] <= NSMaxRange(vr) {
      let start = index.starts[li]
      if start >= length && length > 0 { break }
      let gi = lm.glyphIndexForCharacter(at: start)
      let rect = lm.lineFragmentRect(forGlyphAt: gi, effectiveRange: nil)
      out.append((li, rect.minY + originY))
      li += 1
    }
    return out
  }

  func applyColors(_ spans: [(NSRange, NSColor)], in range: NSRange) {
    if tk2 {
      let tlm = textView.textLayoutManager!
      let cm = tlm.textContentManager!
      let doc = cm.documentRange.location
      guard let a = cm.location(doc, offsetBy: range.location),
        let b = cm.location(a, offsetBy: range.length),
        let whole = NSTextRange(location: a, end: b)
      else { return }
      tlm.removeRenderingAttribute(.foregroundColor, for: whole)
      for (r, c) in spans {
        guard let s = cm.location(a, offsetBy: r.location - range.location),
          let e = cm.location(s, offsetBy: r.length), let tr = NSTextRange(location: s, end: e)
        else { continue }
        tlm.addRenderingAttribute(.foregroundColor, value: c, for: tr)
      }
      return
    }
    let lm = textView.layoutManager!
    lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
    for (r, c) in spans { lm.addTemporaryAttribute(.foregroundColor, value: c, forCharacterRange: r) }
  }

  func string(in r: NSRange) -> String { (textView.textStorage!.string as NSString).substring(with: r) }

  // MARK: Pass 5, TK1: colour returned by the layout manager delegate while a run is drawn.
  var table: ColourTable?
  var delegateCalls = 0
  func installDrawTimeColour(_ table: ColourTable) {
    precondition(!tk2)
    self.table = table
    table.lineRange = { [unowned self] off in
      let li = index.line(off)
      let start = index.starts[li]
      let end = li + 1 < index.starts.count ? index.starts[li + 1] : length
      return NSRange(location: start, length: end - start)
    }
    table.text = { [unowned self] r in string(in: r) }
    textView.layoutManager!.delegate = self
  }
  func recolour(_ line: NSRange) {
    table?.invalidate(lineStart: line.location)
    textView.layoutManager!.invalidateDisplay(forCharacterRange: line)
  }
}

extension TextKitEngine: NSLayoutManagerDelegate {
  func layoutManager(
    _ layoutManager: NSLayoutManager,
    shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any] = [:],
    forDrawingToScreen toScreen: Bool, atCharacterIndex charIndex: Int,
    effectiveRange effectiveCharRange: NSRangePointer?
  ) -> [NSAttributedString.Key: Any]? {
    delegateCalls += 1
    guard let table, charIndex < length else { return attrs }
    let (line, spans) = table.spans(containing: charIndex)
    // First span that ends after charIndex.
    var lo = 0, hi = spans.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if spans[mid].end <= charIndex { lo = mid + 1 } else { hi = mid }
    }
    var out = attrs
    let runEnd: Int
    if lo < spans.count, spans[lo].start <= charIndex {
      out[.foregroundColor] = spans[lo].colour
      runEnd = spans[lo].end
    } else {
      out[.foregroundColor] = NSColor.labelColor
      runEnd = lo < spans.count ? spans[lo].start : NSMaxRange(line)
    }
    if let effectiveCharRange {
      // Never claim further than the temporary-attribute run the layout manager gave us.
      let given = effectiveCharRange.pointee
      let cap = given.length > 0 && NSLocationInRange(charIndex, given) ? NSMaxRange(given) : runEnd
      effectiveCharRange.pointee = NSRange(location: charIndex, length: max(1, min(runEnd, cap) - charIndex))
    }
    return out
  }
}

/// A text storage that fixes attributes lazily, so an edit doesn't rescan the whole paragraph
/// (with a 4 MB line, NSTextStorage's eager fix walks 4 MB on every keystroke).
final class LazyTextStorage: NSTextStorage {
  private let backing = NSMutableAttributedString()
  override init() { super.init() }
  required init?(coder: NSCoder) { fatalError() }
  required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) { fatalError() }
  override var string: String { backing.string }
  override func attributes(at location: Int, effectiveRange range: NSRangePointer?) -> [NSAttributedString.Key: Any] {
    backing.attributes(at: location, effectiveRange: range)
  }
  override func replaceCharacters(in range: NSRange, with str: String) {
    beginEditing()
    backing.replaceCharacters(in: range, with: str)
    edited(.editedCharacters, range: range, changeInLength: (str as NSString).length - range.length)
    endEditing()
  }
  override func setAttributes(_ attrs: [NSAttributedString.Key: Any]?, range: NSRange) {
    beginEditing()
    backing.setAttributes(attrs, range: range)
    edited(.editedAttributes, range: range, changeInLength: 0)
    endEditing()
  }
  override var fixesAttributesLazily: Bool { true }
  // Plain-text code: no paragraph styles or attachments to fix, so skip the paragraph-wide scan.
  override func invalidateAttributes(in range: NSRange) {}
}

final class CEEngine: Engine {
  let scroll: NSScrollView
  let textView: TextView
  var responder: NSView { textView }

  init(wrap: Bool, size: NSSize) {
    scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = !wrap
    textView = TextView(string: "", font: font, wrapLines: wrap)
    scroll.documentView = textView
    textView.updateFrameIfNeeded()
  }
  var length: Int { textView.textStorage.length }
  func load(_ s: String) {
    if ProcessInfo.processInfo.environment["LAZY_STORAGE"] == "1" {
      let storage = LazyTextStorage()
      storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: s)
      textView.setTextStorage(storage)
    } else {
      textView.setText(s)
    }
    textView.updateFrameIfNeeded()
  }
  func setCursor(_ loc: Int) {
    textView.selectionManager.setSelectedRange(NSRange(location: loc, length: 0))
    textView.scrollSelectionToVisible()
  }
  func type(_ s: String) { textView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
  func selectAllDelete() {
    textView.selectAll(nil)
    textView.deleteBackward(nil)
  }
  func undo() { textView.undoManager?.undo() }
  func jump(_ loc: Int) { setCursor(loc) }
  func visibleRange() -> NSRange {
    let r = textView.visibleRect
    guard let first = textView.layoutManager.textLineForPosition(r.minY) else { return NSRange() }
    let last = textView.layoutManager.textLineForPosition(r.maxY)
    let end = last.map { NSMaxRange($0.range) } ?? length
    return NSRange(location: first.range.location, length: end - first.range.location)
  }
  func visibleLines() -> [(Int, CGFloat)] {
    let r = textView.visibleRect
    var out: [(Int, CGFloat)] = []
    guard var pos = textView.layoutManager.textLineForPosition(r.minY) else { return [] }
    while true {
      out.append((pos.index, pos.yPos - r.minY))
      guard pos.yPos + pos.height < r.maxY, let next = textView.layoutManager.textLineForIndex(pos.index + 1)
      else { break }
      pos = next
    }
    return out
  }
  func applyColors(_ spans: [(NSRange, NSColor)], in range: NSRange) {
    let ts = textView.textStorage!
    ts.beginEditing()
    ts.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
    for (r, c) in spans { ts.addAttribute(.foregroundColor, value: c, range: r) }
    ts.endEditing()
  }
  func string(in r: NSRange) -> String { (textView.textStorage.string as NSString).substring(with: r) }

  // MARK: Pass 5, CETV: its render-delegate hook supplies our own line view, which colours glyphs
  // from the side table as it draws. The text storage never holds a colour.
  var renderer: ColourRenderDelegate?
  func installDrawTimeColour(_ table: ColourTable) { installRenderer(table, colour: true, cap: nil) }
  func installRenderer(_ table: ColourTable, colour: Bool, cap: Int?) {
    table.lineRange = { [unowned self] off in
      textView.layoutManager.textLineForOffset(off)?.range ?? NSRange(location: off, length: 0)
    }
    table.text = { [unowned self] r in string(in: r) }
    let r = ColourRenderDelegate(table: table, colour: colour, cap: cap)
    renderer = r
    textView.layoutManager.renderDelegate = r
  }
  func recolour(_ line: NSRange) {
    renderer?.table.invalidate(line: line)
    for v in ColourFragmentView.live.allObjects {
      guard let f = v.lineFragment, v.superview != nil else { continue }
      if NSIntersectionRange(f.documentRange, line).length > 0 || f.documentRange.location == line.location {
        v.needsDisplay = true
      }
    }
  }
}

/// STTextView 2.4.x (TextKit 2). Colour uses its own path, rendering attributes; pass 4 semantics only.
@MainActor final class STEngine: @preconcurrency Engine {
  let scroll: NSScrollView
  let textView: STTextView
  let index = LineIndex()
  var responder: NSView { textView }
  var observer: Any?

  init(wrap: Bool, size: NSSize) {
    scroll = STTextView.scrollableTextView(frame: NSRect(origin: .zero, size: size))
    textView = scroll.documentView as! STTextView
    textView.font = font
    textView.isHorizontallyResizable = !wrap
    textView.isContinuousSpellCheckingEnabled = false
    textView.isGrammarCheckingEnabled = false
    observer = NotificationCenter.default.addObserver(
      forName: NSTextStorage.didProcessEditingNotification, object: textView.textContentStorage.textStorage, queue: nil
    ) { [unowned self] n in
      let ts = n.object as! NSTextStorage
      guard ts.editedMask.contains(.editedCharacters) else { return }
      index.edit(ts.string as NSString, edited: ts.editedRange, delta: ts.changeInLength)
    }
  }
  var storage: NSTextStorage { textView.textContentStorage.textStorage! }
  var length: Int { storage.length }
  func load(_ s: String) {
    textView.text = s
    index.rebuild(storage.string as NSString)
  }
  func setCursor(_ loc: Int) {
    textView.textSelection = NSRange(location: loc, length: 0)
    textView.scrollRangeToVisible(NSRange(location: loc, length: 0))
  }
  func type(_ s: String) { textView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
  func selectAllDelete() {
    textView.selectAll(nil)
    textView.deleteBackward(nil)
  }
  func undo() { textView.undoManager?.undo() }
  func jump(_ loc: Int) { setCursor(loc) }
  func visibleRange() -> NSRange {
    let tlm = textView.textLayoutManager, cm = textView.textContentManager
    guard let vp = tlm.textViewportLayoutController.viewportRange else { return NSRange() }
    let a = cm.offset(from: cm.documentRange.location, to: vp.location)
    let b = cm.offset(from: cm.documentRange.location, to: vp.endLocation)
    return NSRange(location: a, length: b - a)
  }
  func visibleLines() -> [(Int, CGFloat)] {
    let tlm = textView.textLayoutManager, cm = textView.textContentManager
    guard let vp = tlm.textViewportLayoutController.viewportRange else { return [] }
    let originY = -scroll.contentView.bounds.minY
    let doc = cm.documentRange.location
    var out: [(Int, CGFloat)] = []
    var line = -1
    tlm.enumerateTextLayoutFragments(from: vp.location, options: []) { frag in
      if frag.rangeInElement.location.compare(vp.endLocation) != .orderedAscending { return false }
      if line < 0 { line = self.index.line(cm.offset(from: doc, to: frag.rangeInElement.location)) } else { line += 1 }
      out.append((line, frag.layoutFragmentFrame.minY + originY))
      return true
    }
    return out
  }
  func applyColors(_ spans: [(NSRange, NSColor)], in range: NSRange) {
    let tlm = textView.textLayoutManager, cm = textView.textContentManager
    guard let a = cm.location(cm.documentRange.location, offsetBy: range.location),
      let b = cm.location(a, offsetBy: range.length), let whole = NSTextRange(location: a, end: b)
    else { return }
    tlm.removeRenderingAttribute(.foregroundColor, for: whole)
    for (r, c) in spans {
      guard let s = cm.location(a, offsetBy: r.location - range.location),
        let e = cm.location(s, offsetBy: r.length), let tr = NSTextRange(location: s, end: e)
      else { continue }
      tlm.addRenderingAttribute(.foregroundColor, value: c, for: tr)
    }
    textView.needsLayout = true
  }
  func string(in r: NSRange) -> String { (storage.string as NSString).substring(with: r) }
  func installDrawTimeColour(_ table: ColourTable) { preconditionFailure("STTextView arm runs pass 4 only") }
  func recolour(_ line: NSRange) { preconditionFailure("STTextView arm runs pass 4 only") }
}

/// Colour at draw time (when `colour`), and an optional display cap: a line is typeset only up
/// to `cap` UTF-16 units, so nothing past the cut is laid out or drawn.
final class ColourRenderDelegate: TextLayoutManagerRenderDelegate {
  let table: ColourTable
  let colour: Bool
  let cap: Int?
  init(table: ColourTable, colour: Bool = true, cap: Int? = nil) {
    self.table = table
    self.colour = colour
    self.cap = cap
  }
  func prepareForDisplay(
    textLine: TextLine, displayData: TextLine.DisplayData, range: NSRange, stringRef: NSTextStorage,
    markedRanges: MarkedRanges?, attachments: [AnyTextAttachment]
  ) {
    var r = range
    if let cap, r.length > cap {
      r.length = cap
      // Never cut between the two halves of a surrogate pair (an emoji, say).
      let last = (stringRef.string as NSString).character(at: r.location + cap - 1)
      if UTF16.isLeadSurrogate(last) { r.length -= 1 }
    }
    textLine.prepareForDisplay(
      displayData: displayData, range: r, stringRef: stringRef, markedRanges: markedRanges,
      attachments: attachments)
  }
  func lineFragmentView(for lineFragment: LineFragment) -> LineFragmentView {
    guard colour else { return LineFragmentView() }
    let v = ColourFragmentView()
    v.table = table
    ColourFragmentView.live.add(v)
    return v
  }
}

let CULL = ProcessInfo.processInfo.environment["NOCULL"] != "1"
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
    let spans = table.spans(covering: frag.documentRange)
    var x: CGFloat = 0
    for content in frag.contents {
      defer { x += content.width }
      guard case .text(let line) = content.data else { continue }
      // CTLine string indices count from the start of the whole text line.
      let docStart = frag.documentRange.location - CTLineGetStringRange(line).location
      // Span cursor: start at the first span ending after this row, so each wrapped row of a long
      // line doesn't walk the line's spans from the beginning.
      var si: Int = {
        let first = frag.documentRange.location
        var lo = 0, hi = spans.count
        while lo < hi {
          let m = (lo + hi) / 2
          if spans[m].end <= first { lo = m + 1 } else { hi = m }
        }
        return lo
      }()
      let rowStart = si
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
        // Draw only the glyphs inside the visible part of this row: with wrap off a row is as wide
        // as its whole line. Margin of 64 pt covers glyphs that overhang their origin.
        let clip = dirtyRect.intersection(visibleRect).insetBy(dx: -64, dy: 0)
        var lo = 0, hi = n
        if CULL {
          while lo < n, pos[lo].x < clip.minX { lo += 1 }
          while hi > lo, pos[hi - 1].x > clip.maxX { hi -= 1 }
          if lo >= hi { continue }
        }
        // Group consecutive glyphs of one colour into one draw call.
        var groupStart = lo
        var groupColour: NSColor? = nil
        func colour(at k: Int) -> NSColor {
          let off = docStart + idx[k]
          if si > rowStart, si <= spans.count, spans[si - 1].start > off { si = rowStart }  // RTL or reordering: restart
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
        for k in lo..<hi {
          let c = colour(at: k)
          if c !== groupColour {
            flush(k)
            groupStart = k
            groupColour = c
          }
        }
        flush(hi)
      }
    }
  }
}

// MARK: - Harness

let args = CommandLine.arguments
let arm = args[1]
let fixture = args[2]
let text = try! String(contentsOfFile: fixture, encoding: .utf8)
meta = ["arm": arm, "fixture": (fixture as NSString).lastPathComponent]

if arm == "ts" { runTreeSitter(text); exit(0) }

let wrap = args[3] == "wrap"
meta["wrap"] = wrap

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let size = NSSize(width: 1200, height: 900)
let window = NSWindow(
  contentRect: NSRect(x: -20000, y: 0, width: size.width, height: size.height), styleMask: [.borderless],
  backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
let root = NSView(frame: NSRect(origin: .zero, size: size))
window.contentView = root
window.orderFrontRegardless()

let gutterWidth: CGFloat = 56
let engine: Engine
switch arm {
case "tk2": engine = TextKitEngine(tk2: true, wrap: wrap, size: NSSize(width: size.width - gutterWidth, height: size.height))
case "tk1": engine = TextKitEngine(tk2: false, wrap: wrap, size: NSSize(width: size.width - gutterWidth, height: size.height))
case "stt": engine = MainActor.assumeIsolated { STEngine(wrap: wrap, size: NSSize(width: size.width - gutterWidth, height: size.height)) }
default: engine = CEEngine(wrap: wrap, size: NSSize(width: size.width - gutterWidth, height: size.height))
}
let gutter = Gutter(frame: NSRect(x: 0, y: 0, width: gutterWidth, height: size.height))
let noGutter = ProcessInfo.processInfo.environment["NOGUTTER"] == "1"
meta["gutter"] = !noGutter
gutter.lines = { [unowned engine] in noGutter ? [] : engine.visibleLines() }
engine.scroll.frame.origin.x = gutterWidth
root.addSubview(gutter)
root.addSubview(engine.scroll)
window.makeFirstResponder(engine.responder)

/// One frame: layout, display (text and gutter), commit, then drain work already queued.
func frame() {
  gutter.needsDisplay = true
  window.layoutIfNeeded()
  window.displayIfNeeded()
  CATransaction.flush()
  var guardCount = 0
  while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource, guardCount < 1000 { guardCount += 1 }
}

func timed(_ body: () -> Void) -> Double {
  let t0 = now()
  body()
  frame()
  return ms(t0, now())
}

let isHuge = text.utf16.count > 3_000_000
let minified = !text.contains("\n")
let typeCount = minified ? 40 : 150
let typing = Array("let x = 42 // spike\n").map(String.init)

let pass5 = ProcessInfo.processInfo.environment["PASS5"] == "1"
let table = ColourTable()
let lineCap = Int(ProcessInfo.processInfo.environment["CAP"] ?? "")
if let lineCap {
  meta["cap"] = lineCap
  (engine as! CEEngine).installRenderer(table, colour: pass5, cap: lineCap)
} else if pass5 { engine.installDrawTimeColour(table) }

// Open
report("open", [timed { engine.load(text) }])
frame()

if let dump = ProcessInfo.processInfo.environment["DUMP"] {
  if ProcessInfo.processInfo.environment["DUMP_MIDDLE"] == "1" { engine.jump(engine.length / 2); frame() }
  let env = ProcessInfo.processInfo.environment
  if let at = env["DUMP_AT"].flatMap(Int.init) { engine.jump(at); frame() }
  let dx = env["DUMP_DX"].flatMap(Double.init) ?? 0, dy = env["DUMP_DY"].flatMap(Double.init) ?? 0
  if dx != 0 || dy != 0 {
    // Scroll in small steps, drawing each, as a person scrolling would.
    let clip = engine.scroll.contentView
    for _ in 0..<10 {
      var p = clip.bounds.origin
      p.x += dx / 10; p.y += dy / 10
      clip.scroll(to: p); engine.scroll.reflectScrolledClipView(clip); frame()
    }
  }
  let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds)!
  root.cacheDisplay(in: root.bounds, to: rep)
  try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dump))
  FileHandle.standardError.write("lookups=\(table.lookups) delegateCalls=\((engine as? TextKitEngine)?.delegateCalls ?? -1)\n".data(using: .utf8)!)
  exit(0)
}

// Long-line pass: one very long line in an ordinary file. Times reaching it, typing in it,
// recolouring it and scrolling across it, to find where a display cap is needed.
if ProcessInfo.processInfo.environment["LONGLINE"] == "1" {
  meta["pass"] = "longline"
  meta["colour"] = pass5
  let ns = engine.string(in: NSRange(location: 0, length: engine.length)) as NSString
  var longest = NSRange(location: 0, length: 0)
  var at = 0
  while at < ns.length {
    let r = ns.lineRange(for: NSRange(location: at, length: 0))
    if r.length > longest.length { longest = r }
    at = NSMaxRange(r)
  }
  meta["line_length"] = longest.length
  let lineEnd = NSMaxRange(longest) - (ns.character(at: NSMaxRange(longest) - 1) == 10 ? 1 : 0)
  // Typing "inside" is in the middle of what is shown: the whole line, or the part before the cap.
  let mid = ProcessInfo.processInfo.environment["MIDOFF"].flatMap(Int.init).map { longest.location + $0 }
    ?? longest.location + min(longest.length, lineCap ?? longest.length) / 2
  let keys = Array("let x = 42 // spike ").map(String.init)
  var cursor = 0
  func typeAt(_ label: String, _ start: Int) {
    cursor = start
    engine.setCursor(cursor)
    frame()
    let warm = timed {
      engine.type(" ")
      if pass5 { table.clear() }
    }
    cursor += 1
    meta["warmup_ms"] = (warm * 100).rounded() / 100
    defer { meta.removeValue(forKey: "warmup_ms") }
    var samples: [Double] = []
    for i in 0..<40 {
      let x0 = engine.scroll.contentView.bounds.minX
      samples.append(timed {
        engine.type(keys[i % keys.count])
        if pass5 { table.clear() }
      })
      if ProcessInfo.processInfo.environment["TRACE"] == "1" {
        let x1 = engine.scroll.contentView.bounds.minX
        FileHandle.standardError.write("\(label) \(i) \(String(format: "%.2f", samples.last!)) clipX \(Int(x0))->\(Int(x1))\n".data(using: .utf8)!)
      }
      cursor += 1
    }
    report(label, samples)
  }
  // Jumps between the top of the file and the middle of the long line.
  var jumps: [Double] = []
  for i in 0..<10 {
    let target = i % 2 == 0 ? mid : 0
    jumps.append(timed { engine.jump(target) })
  }
  report("jump_to_long_line_cold", [jumps[0]])
  report("jump_to_long_line", Array(jumps.dropFirst()))
  typeAt("type_long_mid", mid)
  typeAt("type_long_end", lineEnd)
  if pass5 {
    var rec: [Double] = []
    for _ in 0..<20 { rec.append(timed { engine.recolour(longest) }) }
    report("recolour_long_line", rec)
  }
  // Scroll across the line: down through its wrapped rows, or sideways along it.
  engine.jump(longest.location)
  frame()
  let clip = engine.scroll.contentView
  var steps: [Double] = []
  meta["doc_width"] = Int(engine.scroll.documentView?.frame.width ?? -1)
  meta["clip_width"] = Int(clip.bounds.width)
  // Step while the long line is still on screen (at most 300 steps), so no step scrolls past it.
  for _ in 0..<300 {
    let vr = engine.visibleRange()
    if steps.count > 1 && NSIntersectionRange(vr, longest).length == 0 { break }
    if !wrap, clip.bounds.maxX >= (engine.scroll.documentView?.frame.width ?? 0) - 1 { break }
    steps.append(timed {
      var p = clip.bounds.origin
      if wrap { p.y += size.height / 3 } else { p.x += (size.width - gutterWidth) / 3 }
      clip.scroll(to: p)
      engine.scroll.reflectScrolledClipView(clip)
    })
  }
  meta["steps"] = steps.count
  if let first = steps.first { report("scroll_along_long_line_cold", [first]) }
  if steps.count > 1 { report("scroll_along_long_line", Array(steps.dropFirst())) }
  exit(0)
}

// Pass 4: everything on coloured text, coloured as it is exposed, as a real highlighter would.
if ProcessInfo.processInfo.environment["PASS4"] == "1" || pass5 {
  meta["pass"] = pass5 ? 5 : 4
  let palette4: [NSColor] = [.systemPink, .systemBlue, .systemGreen, .systemOrange]
  let words = try! NSRegularExpression(pattern: "\\w+")
  var coloured = IndexSet()
  var cursor = 0
  func spans(_ r: NSRange) -> [(NSRange, NSColor)] {
    let s = engine.string(in: r)
    return words.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).map { m in
      let w = (s as NSString).substring(with: m.range)
      return (NSRange(location: r.location + m.range.location, length: m.range.length), palette4[abs(w.hashValue) % 4])
    }
  }
  func exposeColour() {
    if pass5 { return }  // colour is pulled while drawing
    let vr = engine.visibleRange()
    guard vr.length > 0, let rr = Range(vr) else { return }
    let missing = IndexSet(integersIn: rr).subtracting(coloured)
    for r in missing.rangeView {
      let nr = NSRange(r)
      engine.applyColors(spans(nr), in: nr)
    }
    coloured.insert(integersIn: rr)
  }
  func currentLine() -> NSRange {
    let lo = max(0, cursor - 400), hi = min(engine.length, cursor + 400)
    let win = engine.string(in: NSRange(location: lo, length: hi - lo)) as NSString
    let local = win.lineRange(for: NSRange(location: min(cursor - lo, win.length), length: 0))
    return NSRange(location: lo + local.location, length: local.length)
  }
  func typeTracked(_ s: String) {
    engine.type(s)
    if pass5 && ProcessInfo.processInfo.environment["NOCLEAR"] != "1" { table.clear() }
    let n = (s as NSString).length
    coloured.shift(startingAt: cursor, by: n)
    cursor += n
  }
  func place(_ at: Int) {
    cursor = min(at, engine.length)
    engine.setCursor(cursor)
    exposeColour()
    frame()
  }
  func series(_ label: String) {
    var keys: [Double] = []
    var recolour: [Double] = []
    let warmNewline = timed { typeTracked("\n") }
    let warmSpace = timed { typeTracked(" ") }
    for i in 0..<typeCount {
      keys.append(timed { typeTracked(typing[i % typing.count]) })
      let line = currentLine()
      recolour.append(timed { if pass5 { engine.recolour(line) } else { engine.applyColors(spans(line), in: line) } })
    }
    meta["warmup_newline_ms"] = (warmNewline * 100).rounded() / 100
    meta["warmup_space_ms"] = (warmSpace * 100).rounded() / 100
    meta["argmax"] = keys.firstIndex(of: keys.max()!)!
    report("type_\(label)", keys)
    meta.removeValue(forKey: "warmup_newline_ms"); meta.removeValue(forKey: "warmup_space_ms")
    meta.removeValue(forKey: "argmax")
    report("recolour_line_\(label)", recolour)
  }

  exposeColour()
  frame()
  place(0); series("start")
  place(engine.length / 2); series("middle")
  place(engine.length); series("end")

  let steps = Int(ProcessInfo.processInfo.environment["SCROLL_STEPS"] ?? "1500") ?? 1500
  for (label, start) in [("top", 0), ("middle", engine.length / 2)] {
    place(start)
    let clip = engine.scroll.contentView
    var samples: [Double] = []
    for _ in 0..<steps {
      samples.append(
        timed {
          var p = clip.bounds.origin
          p.y += size.height / 3
          clip.scroll(to: p)
          engine.scroll.reflectScrolledClipView(clip)
          exposeColour()
        })
    }
    report("scroll_\(label)", samples)
  }

  struct LCG4: RandomNumberGenerator {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
  }
  var rng4 = LCG4()
  var jumps: [Double] = []
  for _ in 0..<300 {
    let target = Int.random(in: 0..<max(1, engine.length), using: &rng4)
    jumps.append(
      timed {
        cursor = target
        engine.jump(target)
        exposeColour()
      })
  }
  report("jump", jumps)

  place(engine.length / 2); series("after_scroll")
  exit(0)
}

// Typing at start, middle, end
for (label, at) in [("start", 0), ("middle", engine.length / 2), ("end", engine.length)] {
  engine.setCursor(min(at, engine.length))
  frame()
  var samples: [Double] = []
  let warm = timed { engine.type(" ") }
  for i in 0..<typeCount { samples.append(timed { engine.type(typing[i % typing.count]) }) }
  meta["warmup_ms"] = (warm * 100).rounded() / 100
  meta["argmax"] = samples.firstIndex(of: samples.max()!)!
  report("type_\(label)", samples)
  meta.removeValue(forKey: "warmup_ms"); meta.removeValue(forKey: "argmax")
}

// Undo (one coalesced typing group)
report("undo", [timed { engine.undo() }])

// Highlight colours over the visible range, while scrolled in the middle
engine.jump(engine.length / 2)
frame()
let palette: [NSColor] = [.systemPink, .systemBlue, .systemGreen, .systemOrange]
let wordRegex = try! NSRegularExpression(pattern: "\\w+")
var colourSamples: [Double] = []
for i in 0..<60 {
  let vr = engine.visibleRange()
  let s = engine.string(in: vr) as NSString
  var spans: [(NSRange, NSColor)] = []
  for (k, m) in wordRegex.matches(in: s as String, range: NSRange(location: 0, length: s.length)).enumerated() {
    spans.append((NSRange(location: vr.location + m.range.location, length: m.range.length), palette[(k + i) % 4]))
  }
  colourSamples.append(timed { engine.applyColors(spans, in: vr) })
}
meta["spans_per_apply"] = (engine.visibleRange().length / 5)
report("apply_colors", colourSamples)
meta.removeValue(forKey: "spans_per_apply")

// Scroll from the top and from the middle
for (label, start) in [("top", 0), ("middle", engine.length / 2)] {
  engine.jump(start)
  frame()
  let clip = engine.scroll.contentView
  var samples: [Double] = []
  for _ in 0..<(Int(ProcessInfo.processInfo.environment["SCROLL_STEPS"] ?? "150") ?? 150) {
    samples.append(
      timed {
        var p = clip.bounds.origin
        p.y += size.height / 3
        clip.scroll(to: p)
        engine.scroll.reflectScrolledClipView(clip)
      })
  }
  report("scroll_\(label)", samples)
}

// Far jumps
struct LCG: RandomNumberGenerator {
  var state: UInt64 = 0x9E37_79B9_7F4A_7C15
  mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state }
}
var rng = LCG()
var jumps: [Double] = []
for _ in 0..<20 { jumps.append(timed { engine.jump(Int.random(in: 0..<max(1, engine.length), using: &rng)) }) }
jumps.append(timed { engine.jump(engine.length) })
report("jump", jumps)

// Typing again after scrolling and jumping has visited much of the document (TK2 caches every
// paragraph it has laid out, and an edit walks the cache).
engine.setCursor(engine.length / 2)
frame()
do {
  var samples: [Double] = []
  for i in 0..<typeCount { samples.append(timed { engine.type(typing[i % typing.count]) }) }
  meta["argmax"] = samples.firstIndex(of: samples.max()!)!
  report("type_after_scroll", samples)
  meta.removeValue(forKey: "argmax")
}

// Paste 100 KB in the middle
let pasteText = String(text.prefix(100_000))
engine.setCursor(engine.length / 2)
frame()
report("paste_100k", [timed { engine.type(pasteText) }])

// Select all + delete
report("select_all_delete", [timed { engine.selectAllDelete() }])
_ = isHuge
exit(0)

// MARK: - Tree-sitter (engine-independent)

func runTreeSitter(_ text: String) {
  var bytes = Array(text.utf8)
  let parser = ts_parser_new()!
  ts_parser_set_language(parser, tree_sitter_swift())

  func parse(_ old: OpaquePointer?) -> OpaquePointer {
    bytes.withUnsafeBufferPointer { b in
      b.withMemoryRebound(to: CChar.self) { ts_parser_parse_string(parser, old, $0.baseAddress, UInt32(b.count))! }
    }
  }
  let t0 = now()
  var tree = parse(nil)
  report("ts_full_parse", [ms(t0, now())])

  // Query
  let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
  var scm: Data?
  if let e = FileManager.default.enumerator(at: exe.appendingPathComponent("TreeSitterSwift_TreeSitterSwift.bundle"), includingPropertiesForKeys: nil) {
    for case let u as URL in e where u.lastPathComponent == "highlights.scm" { scm = try? Data(contentsOf: u) }
  }
  guard let scm else { print("{\"error\":\"no highlights.scm\"}"); return }
  var errOff: UInt32 = 0
  var errType = TSQueryErrorNone
  let query = scm.withUnsafeBytes {
    ts_query_new(tree_sitter_swift(), $0.baseAddress!.assumingMemoryBound(to: CChar.self), UInt32(scm.count), &errOff, &errType)
  }
  guard let query else { print("{\"error\":\"query compile \(errType) at \(errOff)\"}"); return }
  let cursor = ts_query_cursor_new()!

  func queryVisible(at byte: Int) -> Int {
    let lo = UInt32(byte), hi = UInt32(min(bytes.count, byte + 4_000))  // ~ one viewport
    ts_query_cursor_set_byte_range(cursor, lo, hi)
    ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree))
    var match = TSQueryMatch()
    var captureIndex: UInt32 = 0
    var n = 0
    while ts_query_cursor_next_capture(cursor, &match, &captureIndex) { n += 1 }
    return n
  }

  // Incremental edit + reparse, typing one byte at a time in the middle
  var at = bytes.count / 2
  while at < bytes.count && bytes[at] != 10 { at += 1 }
  var row: UInt32 = 0, col: UInt32 = 0
  for b in bytes[0..<at] { if b == 10 { row += 1; col = 0 } else { col += 1 } }
  meta["has_error"] = ts_node_has_error(ts_tree_root_node(tree))
  var edits: [Double] = []
  var queries: [Double] = []
  let typed = Array("let x = 42 // spike\n".utf8)
  for i in 0..<200 {
    let ch = typed[i % typed.count]
    let t1 = now()
    bytes.insert(ch, at: at)
    var edit = TSInputEdit(
      start_byte: UInt32(at), old_end_byte: UInt32(at), new_end_byte: UInt32(at + 1),
      start_point: TSPoint(row: row, column: col), old_end_point: TSPoint(row: row, column: col),
      new_end_point: TSPoint(row: ch == 10 ? row + 1 : row, column: ch == 10 ? 0 : col + 1))
    ts_tree_edit(tree, &edit)
    let next = parse(tree)
    ts_tree_delete(tree)
    tree = next
    edits.append(ms(t1, now()))
    at += 1
    if ch == 10 { row += 1; col = 0 } else { col += 1 }
    let t2 = now()
    _ = queryVisible(at: max(0, at - 2_000))
    queries.append(ms(t2, now()))
  }
  report("ts_edit_reparse", edits)
  report("ts_query_visible", queries)
}
