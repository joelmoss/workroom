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
  private let loaded: SyntaxHighlighter.Loaded
  private let bytes: [UInt8]
  private let tree: OpaquePointer
  private let offsets: TextOffsetIndex
  private let lock = NSLock()

  /// The document's length in UTF-16 units.
  public var utf16Length: Int { offsets.utf16Length }

  /// Parses `content` with `grammar`. Nil when there is nothing to parse, or the grammar doesn't
  /// load or the parse fails: the text then shows plain. Blocking: call it off the main thread.
  public init?(content: String, grammar: GrammarID, highlighter: SyntaxHighlighter = .shared) {
    guard let loaded = highlighter.load(grammar) else { return nil }
    let bytes = Array(content.utf8)
    guard let tree = SyntaxHighlighter.parse(bytes, language: loaded.language) else { return nil }
    self.loaded = loaded
    self.bytes = bytes
    self.tree = tree
    offsets = TextOffsetIndex(bytes)
  }

  deinit {
    ts_tree_delete(tree)
  }

  /// The captures in `range` (UTF-16), ascending, not overlapping, and cut to it.
  public func captures(in range: NSRange) -> [SyntaxCapture] {
    let lower = max(range.location, 0)
    let upper = min(range.location + range.length, offsets.utf16Length)
    guard lower < upper else { return [] }
    let byteLower = offsets.utf8Offset(forUTF16: lower)
    let byteUpper = offsets.utf8Offset(forUTF16: upper, roundingUp: true)

    lock.lock()
    let spans = SyntaxHighlighter.resolve(
      loaded, root: ts_tree_root_node(tree), bytes: bytes, in: byteLower..<byteUpper)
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
