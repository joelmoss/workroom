import AppKit
import CoreText

/// Finds where a long line's rows break, a chunk of the line at a time (ADR 0087, #893), so its
/// rows can be laid out without typesetting the whole line.
///
/// A chunk always starts at a row's start, and breaking from a row's start depends only on the text
/// from there on, so a chunk breaks exactly where the whole line does. The chunk's last row is
/// dropped unless the chunk ends the line: the text after the chunk might have continued it. The
/// breaks are the ``Typesetter``'s: the same Core Text suggestion, then the same step back to a
/// space or punctuation mark for the word strategy.
struct RowBreaker {
  let width: CGFloat
  let strategy: LineBreakStrategy

  /// The lengths of the rows from `start`, which is a row's start, broken over about
  /// `chunkLength` UTF-16 units of the line: at least one row, more than `chunkLength` units only
  /// when one row is longer.
  /// - Parameters:
  ///   - text: The line's text, by range in offsets from the line's start.
  ///   - length: The line's length.
  func rows(in text: Typesetter.LineText, length: Int, from start: Int, chunkLength: Int) -> [Int] {
    broken(in: text, length: length, from: start, after: start, chunkLength: chunkLength).lengths
  }

  /// Rows broken from a row's start, and the typesetter that broke them, which can make their
  /// CTLines.
  struct Broken {
    /// The rows' lengths, from the start broken from.
    var lengths: [Int]
    var typesetter: CTTypesetter
    /// The typeset text's range, in offsets from the line's start.
    var range: NSRange
  }

  /// `rows(in:length:from:chunkLength:)`, typesetting the text from `leadStart` (at or before
  /// `start`, at a character's start) on, so the typesetter has the text before the first row too.
  /// - Parameter prepare: Changes the text before it is typeset, such as to set its direction.
  func broken(
    in text: Typesetter.LineText, length: Int, from start: Int, after leadStart: Int,
    chunkLength: Int, prepare: (NSAttributedString) -> NSAttributedString = { $0 }
  ) -> Broken {
    let lead = start - leadStart
    var chunk = max(chunkLength, 1)
    while true {
      let piece = prepare(
        self.piece(of: text, length: length, from: leadStart, chunk: lead + chunk))
      let end = leadStart + piece.length
      let typesetter = CTTypesetterCreateWithAttributedString(piece)
      var rows: [Int] = []
      var position = lead
      while position < piece.length {
        let suggested = typesetter.suggestLineBreak(
          using: piece, strategy: strategy,
          subrange: NSRange(location: position, length: piece.length - position),
          constrainingWidth: width)
        let next = min(max(suggested, position + 1), piece.length)
        // Only a chunk that ends the line knows its last row ends there.
        if next == piece.length && end < length { break }
        rows.append(next - position)
        position = next
      }
      if !rows.isEmpty || end == length {
        return Broken(
          lengths: rows, typesetter: typesetter,
          range: NSRange(location: leadStart, length: piece.length))
      }
      // One row is longer than the chunk: break it again over more of the line.
      chunk *= 2
    }
  }

  /// How far past a chunk's end is read to find where the character there ends.
  static let lookahead = 64

  /// The text from `start`, about `chunk` units of it, ending on a whole character: a cluster cut
  /// in two, such as half a family emoji, shapes differently and moves the breaks before it.
  private func piece(of text: Typesetter.LineText, length: Int, from start: Int, chunk: Int)
    -> NSAttributedString
  {
    let end = min(length, start + chunk)
    guard end < length else { return text(NSRange(location: start, length: end - start)) }
    let readEnd = min(length, end + Self.lookahead)
    let read = text(NSRange(location: start, length: readEnd - start))
    let cluster = (read.string as NSString).rangeOfComposedCharacterSequence(at: end - start)
    let cut =
      cluster.location > 0 ? cluster.location : min(cluster.max, read.length)
    return read.attributedSubstring(from: NSRange(location: 0, length: cut))
  }

  /// `rows(in:length:from:chunkLength:)` for a whole string, for tests and short lines.
  func rows(in text: NSAttributedString, from start: Int, chunkLength: Int) -> [Int] {
    rows(
      in: { text.attributedSubstring(from: $0) }, length: text.length, from: start,
      chunkLength: chunkLength)
  }
}
