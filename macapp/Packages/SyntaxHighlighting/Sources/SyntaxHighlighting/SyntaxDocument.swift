import Foundation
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
/// Thread-safe: queries share the tree under a lock, since a tree-sitter tree isn't safe to query
/// from two threads at once.
public final class SyntaxDocument: @unchecked Sendable {
  private let layers: SyntaxLayers
  private let offsets: TextOffsetIndex
  private let lock = NSLock()

  /// The document's length in UTF-16 units.
  public var utf16Length: Int { offsets.utf16Length }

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
    let reuse = previous.flatMap {
      SyntaxLayers.Previous($0.layers, lock: $0.lock, grammar: grammar, bytes: bytes)
    }
    guard !Task.isCancelled,
      let layers = SyntaxLayers(
        bytes: bytes, grammar: grammar, highlighter: highlighter, previous: reuse,
        cancellable: true),
      !Task.isCancelled
    else { return nil }
    self.layers = layers
    offsets = TextOffsetIndex(bytes)
    if Task.isCancelled { return nil }
  }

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
    let upper = min(range.location + range.length, offsets.utf16Length)
    guard lower < upper else { return [] }
    let byteLower = offsets.utf8Offset(forUTF16: lower)
    let byteUpper = offsets.utf8Offset(forUTF16: upper, roundingUp: true)

    lock.lock()
    let spans = layers.spans(in: byteLower..<byteUpper)
    lock.unlock()

    // Spans ascend, so one cursor walks the range once.
    var cursor = offsets.cursor(atUTF8: byteLower)
    var captures: [SyntaxCapture] = []
    captures.reserveCapacity(spans.count)
    for span in spans {
      cursor.advance(toUTF8: span.byteRange.lowerBound, in: offsets)
      let start = max(cursor.utf16, lower)
      cursor.advance(toUTF8: span.byteRange.upperBound, in: offsets)
      let end = min(cursor.utf16, upper)
      guard end > start else { continue }
      captures.append(
        SyntaxCapture(range: NSRange(location: start, length: end - start), capture: span.capture))
    }
    return captures
  }
}
