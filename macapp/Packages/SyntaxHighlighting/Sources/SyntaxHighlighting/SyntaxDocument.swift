import Foundation
import Synchronization
import TreeSitter

/// One run of highlighted text, in UTF-16 offsets: what a text view colours.
public struct SyntaxCapture: Equatable, Sendable {
  /// UTF-16 offsets into the document.
  public let range: NSRange
  /// The winning capture name, as `HighlightSpan.capture`.
  public let capture: String

  public init(range: NSRange, capture: String) {
    self.range = range
    self.capture = capture
  }
}

/// A file parsed once, whose highlight is asked for a range at a time: the part of a file tab in
/// view, and a margin round it (#895).
///
/// Parsing is the costly part (about 75 ms for 1 MB, half a second for 8 MB) and happens once, in
/// `init`, which the caller runs off the main thread. Each `captures(in:)` then runs the
/// highlights query over that range's bytes only, so its cost follows the range, not the file.
/// Captures resolve exactly as the whole file's do (`SyntaxHighlighter`), cut to the range.
///
/// A document normally has one part. Large Markdown documents can share unchanged parts
/// across snapshots, including their lazy inline parses, even when their file offsets change.
public final class SyntaxDocument: Sendable {
  private let parts: [Part]

  /// The document's length in UTF-16 units.
  public let utf16Length: Int

  /// Parses `content` with `grammar`, and any languages embedded in it with theirs. Nil when there
  /// is nothing to parse, the grammar doesn't load, the parse fails or the task is cancelled.
  /// Pass the last displayed snapshot to reuse unchanged syntax, even if several edits have
  /// happened since then. Blocking: call it off the main thread.
  public init?(
    content: String, grammar: GrammarID, highlighter: SyntaxHighlighter = .shared,
    previous: SyntaxDocument? = nil
  ) {
    guard !Task.isCancelled, !content.isEmpty, content.utf8.count < UInt32.max else { return nil }
    let bytes = Array(content.utf8)
    let old = previous?.parts ?? []
    if grammar == .markdown, bytes.count > Self.partSize * 2 {
      guard
        let parts = Self.markdownParts(
          bytes, highlighter: highlighter,
          previous: old.first?.layers.host.loaded.grammar == .markdown ? old : [])
      else { return nil }
      self.parts = parts
    } else {
      guard
        let part = Part(
          bytes, grammar: grammar, highlighter: highlighter,
          previous: old.count == 1 ? old.first : nil)
      else { return nil }
      parts = [part]
    }
    utf16Length = parts.reduce(0) { $0 + $1.utf16Length }
    if Task.isCancelled { return nil }
  }

  // MARK: Markdown sections

  /// The block grammar groups headings into sections. The bundled queries don't colour
  /// section depth. At a confirmed ATX heading outside any container, subsequent blocks
  /// therefore highlight the same way as if the document started at that heading.
  private static let partSize = 16 * 1024

  private static func markdownParts(
    _ bytes: [UInt8], highlighter: SyntaxHighlighter, previous: [Part]
  ) -> [Part]? {
    var result: [Part] = []
    var start = 0
    var end = bytes.count
    var suffix = previous.endIndex
    // Keep a matching prefix and a tentative suffix. Compare the overlap too: editing a
    // boundary heading invalidates both neighbours. Always reparse at least one part so a
    // change immediately before the suffix must pass the heading check again.
    for part in previous.dropLast() {
      guard part.matches(bytes, at: start) else { break }
      result.append(part)
      start += part.byteCount
    }
    while suffix > result.count + 1 {
      let part = previous[suffix - 1]
      let candidate = end - part.byteCount
      guard candidate >= start, part.matches(bytes, at: candidate),
        headingEnd(in: bytes, at: candidate) != nil
      else { break }
      end = candidate
      suffix -= 1
    }

    let prefix = result.count
    var target = partSize
    while start < end {
      guard !Task.isCancelled else { return nil }
      let batch = windows(in: bytes, start: start, end: end, target: target)
      // When the edit fits the same part, keep its incremental block and fence parsing.
      let samePart = result.count == prefix && suffix == prefix + 1 && batch.first?.end == end
      let seed = samePart ? previous[prefix] : nil
      let parsed = parse(batch, in: bytes, highlighter: highlighter, seed: seed)
      for (window, part) in zip(batch, parsed) {
        guard let part, !Task.isCancelled else { return nil }
        // The next heading may really be inside a fence, an HTML block or a list. Only
        // publish the consecutive parts whose starting context we have verified.
        if window.end < bytes.count && !part.endsAtHeading() {
          // A structural change can absorb the old suffix. Grow geometrically so a long
          // unterminated fence containing many apparent headings takes linear work.
          target = 2 * part.byteCount
          while end - start <= target, suffix < previous.count {
            end += previous[suffix].byteCount
            suffix += 1
          }
          break
        }
        result.append(part)
        start = window.end
        target = partSize
      }
    }
    result.append(contentsOf: previous[suffix...])
    return result
  }

  /// Read through the heading as lookahead. The next part owns that line for painting.
  private struct Window {
    let start: Int
    let end: Int
    let through: Int
  }

  private static func windows(in bytes: [UInt8], start: Int, end: Int, target: Int) -> [Window] {
    var windows: [Window] = []
    var cursor = start
    // Only speculate a few small parts ahead. Dispatch workers don't inherit cancellation
    // from the calling Swift task, which checks for it between batches.
    while cursor < end, windows.count < 4 {
      let split = boundary(in: bytes, from: cursor + target, before: end - target) ?? end
      guard let through = split == bytes.count ? split : headingEnd(in: bytes, at: split)
      else { break }
      // Large uninterrupted blocks stay on the calling task for parser cancellation.
      let large = through - cursor > 2 * partSize
      if large && !windows.isEmpty { break }
      windows.append(Window(start: cursor, end: split, through: through))
      if large { break }
      cursor = split
    }
    return windows
  }

  private static func parse(
    _ windows: [Window], in bytes: [UInt8], highlighter: SyntaxHighlighter, seed: Part?
  ) -> [Part?] {
    @Sendable func build(_ window: Window) -> Part? {
      let input =
        window.start == 0 && window.through == bytes.count
        ? bytes : Array(bytes[window.start..<window.through])
      return Part(
        input, grammar: .markdown, highlighter: highlighter, previous: seed,
        byteCount: window.end - window.start)
    }
    guard windows.count > 1 else { return windows.map(build) }
    let results = Mutex([Part?](repeating: nil, count: windows.count))
    DispatchQueue.concurrentPerform(iterations: windows.count) { index in
      let part = build(windows[index])
      results.withLock { $0[index] = part }
    }
    return results.withLock { $0 }
  }

  private static func boundary(in bytes: [UInt8], from start: Int, before end: Int) -> Int? {
    guard start < end else { return nil }
    return bytes.withUnsafeBytes { buffer in
      let base = buffer.baseAddress!
      var cursor = start
      while let marker = memchr(base + cursor, 35, end - cursor) {
        let i = base.distance(to: UnsafeRawPointer(marker))
        if headingEnd(in: bytes, at: i) != nil { return i }
        cursor = i + 1
      }
      return nil
    }
  }

  /// A candidate at column zero after a blank line. Tree-sitter makes the actual decision.
  private static func headingEnd(in bytes: [UInt8], at i: Int) -> Int? {
    guard i >= 2, bytes[i] == 35, bytes[i - 1] == 10,
      bytes[i - 2] == 10 || (i >= 3 && bytes[i - 2] == 13 && bytes[i - 3] == 10),
      let markerEnd = bytes[i..<min(i + 7, bytes.count)].firstIndex(where: { $0 != 35 }),
      bytes[markerEnd] == 32 || bytes[markerEnd] == 9,
      let lf = bytes[i..<min(i + 1024, bytes.count)].firstIndex(of: 10)
    else { return nil }
    return lf + 1
  }

  // MARK: Incremental parsing and range queries

  /// A single replacement covers all differences. Compare bytes, not canonically equivalent
  /// strings, and widen both ends to scalar boundaries if the changed scalars share bytes.
  static func edit(from old: [UInt8], to new: [UInt8]) -> TSInputEdit? {
    let limit = min(old.count, new.count)
    var start = 0
    while start < limit, old[start] == new[start] { start += 1 }
    if start == old.count, start == new.count { return nil }
    while start > 0, start < limit, old[start] & 0xC0 == 0x80 { start -= 1 }
    var oldEnd = old.count
    var newEnd = new.count
    while oldEnd > start, newEnd > start, old[oldEnd - 1] == new[newEnd - 1] {
      oldEnd -= 1
      newEnd -= 1
    }
    while oldEnd < old.count, old[oldEnd] & 0xC0 == 0x80 {
      oldEnd += 1
      newEnd += 1
    }

    // Tree-sitter counts LF rows and byte columns, including the CR in a CRLF.
    func point(after bytes: ArraySlice<UInt8>, from point: TSPoint) -> TSPoint {
      var row = point.row
      var lineStart = bytes.startIndex - Int(point.column)
      for index in bytes.indices where bytes[index] == 10 {
        row += 1
        lineStart = index + 1
      }
      return TSPoint(row: row, column: UInt32(bytes.endIndex - lineStart))
    }
    let origin = point(after: old[..<start], from: TSPoint())
    return TSInputEdit(
      start_byte: UInt32(start), old_end_byte: UInt32(oldEnd), new_end_byte: UInt32(newEnd),
      start_point: origin, old_end_point: point(after: old[start..<oldEnd], from: origin),
      new_end_point: point(after: new[start..<newEnd], from: origin))
  }

  /// The captures in `range` (UTF-16), ascending, not overlapping, and cut to it.
  public func captures(in range: NSRange) -> [SyntaxCapture] {
    let lower = max(range.location, 0)
    let upper = min(range.location + range.length, utf16Length)
    guard lower < upper else { return [] }
    var captures: [SyntaxCapture] = []
    var base = 0
    for part in parts {
      if base >= upper { break }
      if base + part.utf16Length > lower {
        part.appendCaptures(
          from: max(0, lower - base), to: min(part.utf16Length, upper - base),
          base: base, into: &captures)
      }
      base += part.utf16Length
    }
    return captures
  }

  /// All offsets are local. Snapshots sharing a part also share its tree lock.
  private final class Part: @unchecked Sendable {
    let layers: SyntaxLayers
    let offsets: TextOffsetIndex
    let lock = NSLock()
    /// Exclude any lookahead from both counts.
    let byteCount: Int
    let utf16Length: Int

    init?(
      _ bytes: [UInt8], grammar: GrammarID, highlighter: SyntaxHighlighter,
      previous: Part?, byteCount: Int? = nil
    ) {
      let reuse = previous.flatMap {
        SyntaxLayers.Previous($0.layers, lock: $0.lock, grammar: grammar, bytes: bytes)
      }
      guard !Task.isCancelled,
        let layers = SyntaxLayers(
          bytes: bytes, grammar: grammar, highlighter: highlighter,
          previous: reuse, cancellable: true), !Task.isCancelled
      else { return nil }
      self.layers = layers
      self.byteCount = byteCount ?? bytes.count
      offsets = TextOffsetIndex(bytes)
      utf16Length =
        self.byteCount == bytes.count
        ? offsets.utf16Length : offsets.utf16Offset(forUTF8: self.byteCount)
    }

    func matches(_ bytes: [UInt8], at start: Int) -> Bool {
      // Also compare the lookahead. Walking the slice element by element in a Debug
      // editor costs more than reparsing the changed section.
      let count = layers.bytes.count
      guard start >= 0, count > 0, start + count <= bytes.count else { return false }
      return bytes.withUnsafeBytes { buffer in
        memcmp(buffer.baseAddress! + start, layers.bytes, count) == 0
      }
    }

    // Only called during construction, before the part can be shared.
    func endsAtHeading() -> Bool {
      let root = ts_tree_root_node(layers.host.tree)
      guard !ts_node_has_error(root) else { return false }
      // An unmatched front matter opener can still match a closing line much further on.
      let bom = layers.bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
      let first = layers.bytes.dropFirst(bom).drop(while: { $0 == 32 || $0 == 9 })
      if first.starts(with: "---".utf8) || first.starts(with: "+++".utf8) {
        let metadata = ts_node_named_child(root, 0)
        guard !ts_node_is_null(metadata),
          ["minus_metadata", "plus_metadata"].contains(String(cString: ts_node_type(metadata)))
        else { return false }
      }
      var node = ts_node_named_descendant_for_byte_range(
        root, UInt32(byteCount), UInt32(byteCount + 1))
      while !ts_node_is_null(node), String(cString: ts_node_type(node)) != "atx_heading" {
        node = ts_node_parent(node)
      }
      guard !ts_node_is_null(node), ts_node_start_byte(node) == byteCount,
        ts_node_end_byte(node) == layers.bytes.count
      else { return false }
      node = ts_node_parent(node)
      while !ts_node_is_null(node), String(cString: ts_node_type(node)) == "section" {
        node = ts_node_parent(node)
      }
      return ts_node_eq(node, root)
    }

    func appendCaptures(
      from lower: Int, to upper: Int, base: Int, into captures: inout [SyntaxCapture]
    ) {
      let byteLower = offsets.utf8Offset(forUTF16: lower)
      let byteUpper = offsets.utf8Offset(forUTF16: upper, roundingUp: true)
      let spans = lock.withLock { layers.spans(in: byteLower..<byteUpper) }

      // Spans ascend, so one cursor walks the range once.
      var cursor = offsets.cursor(atUTF8: byteLower)
      if captures.isEmpty { captures.reserveCapacity(spans.count) }
      for span in spans {
        cursor.advance(toUTF8: span.byteRange.lowerBound, in: offsets)
        let start = max(cursor.utf16, lower)
        cursor.advance(toUTF8: span.byteRange.upperBound, in: offsets)
        let end = min(cursor.utf16, upper)
        guard end > start else { continue }
        captures.append(
          SyntaxCapture(
            range: NSRange(location: base + start, length: end - start), capture: span.capture))
      }
    }
  }
}
