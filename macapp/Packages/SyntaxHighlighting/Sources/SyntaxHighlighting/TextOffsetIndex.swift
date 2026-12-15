import Foundation

/// Converts offsets in a UTF-8 text between its bytes (what tree-sitter counts) and its UTF-16
/// units (what `NSString` and a text view count), without walking from the start.
///
/// It keeps a checkpoint every `checkpointEvery` UTF-16 units, so a conversion walks at most that
/// much text, wherever in the file it is: a one-line 4 MB file converts as fast at its end as at
/// its start.
struct TextOffsetIndex: Sendable {
  private let bytes: [UInt8]
  /// Each checkpoint's UTF-16 offset and byte offset, at a scalar's start, ascending.
  private let utf16Marks: [Int]
  private let utf8Marks: [Int]
  /// The text's length in UTF-16 units.
  let utf16Length: Int

  init(_ bytes: [UInt8], checkpointEvery spacing: Int = 4096) {
    self.bytes = bytes
    var utf16Marks = [0]
    var utf8Marks = [0]
    utf16Marks.reserveCapacity(bytes.count / spacing + 2)
    utf8Marks.reserveCapacity(bytes.count / spacing + 2)
    var utf8 = 0
    var utf16 = 0
    var next = spacing
    bytes.withUnsafeBytes { buffer in
      while utf8 < buffer.count {
        // Eight ASCII bytes are also eight UTF-16 units. Stop at a checkpoint or the first
        // word with a high bit set, where the usual scalar walk handles the entire character.
        if utf8 + 8 <= buffer.count, utf16 + 8 <= next,
          buffer.loadUnaligned(fromByteOffset: utf8, as: UInt64.self) & 0x8080_8080_8080_8080 == 0
        {
          utf8 += 8
          utf16 += 8
        } else {
          let (length, units) = Self.scalar(at: utf8, in: bytes)
          utf8 += length
          utf16 += units
        }
        if utf16 >= next, utf8 < buffer.count {
          utf16Marks.append(utf16)
          utf8Marks.append(utf8)
          next = utf16 + spacing
        }
      }
    }
    self.utf16Marks = utf16Marks
    self.utf8Marks = utf8Marks
    utf16Length = utf16
  }

  /// The byte offset of the UTF-16 offset `target`. An offset inside a scalar (between the halves
  /// of a surrogate pair) gives the scalar's start, or with `roundingUp` its end.
  func utf8Offset(forUTF16 target: Int, roundingUp: Bool = false) -> Int {
    let target = min(max(target, 0), utf16Length)
    let mark = Self.lastIndex(in: utf16Marks, notAbove: target)
    var utf8 = utf8Marks[mark]
    var utf16 = utf16Marks[mark]
    while utf16 < target, utf8 < bytes.count {
      let (length, units) = Self.scalar(at: utf8, in: bytes)
      if utf16 + units > target { return roundingUp ? utf8 + length : utf8 }
      utf8 += length
      utf16 += units
    }
    return utf8
  }

  /// The UTF-16 offset of the byte offset `target`. An offset inside a scalar gives the scalar's
  /// start.
  func utf16Offset(forUTF8 target: Int) -> Int {
    let target = min(max(target, 0), bytes.count)
    let mark = Self.lastIndex(in: utf8Marks, notAbove: target)
    var cursor = Cursor(utf8: utf8Marks[mark], utf16: utf16Marks[mark])
    cursor.advance(toUTF8: target, in: bytes)
    return cursor.utf16
  }

  /// A cursor at `utf8`, for walking forward through ascending offsets from there.
  func cursor(atUTF8 utf8: Int) -> Cursor {
    let utf8 = min(max(utf8, 0), bytes.count)
    return Cursor(utf8: utf8, utf16: utf16Offset(forUTF8: utf8))
  }

  /// A place in the text, in both counts, that moves forward only.
  struct Cursor {
    private(set) var utf8: Int
    private(set) var utf16: Int

    fileprivate init(utf8: Int, utf16: Int) {
      self.utf8 = utf8
      self.utf16 = utf16
    }

    /// Moves to the scalar that holds byte `target` (to its start), or stays when it is behind.
    mutating func advance(toUTF8 target: Int, in index: TextOffsetIndex) {
      advance(toUTF8: target, in: index.bytes)
    }

    fileprivate mutating func advance(toUTF8 target: Int, in bytes: [UInt8]) {
      let target = min(target, bytes.count)
      while utf8 < target {
        let (length, units) = TextOffsetIndex.scalar(at: utf8, in: bytes)
        if utf8 + length > target { return }
        utf8 += length
        utf16 += units
      }
    }
  }

  /// The length in bytes, and in UTF-16 units, of the scalar starting at `offset`. A stray
  /// continuation byte counts as one of each (`String` never produces one).
  @inline(__always)
  private static func scalar(at offset: Int, in bytes: [UInt8]) -> (length: Int, units: Int) {
    let lead = bytes[offset]
    let length =
      if lead < 0x80 { 1 } else if lead & 0xE0 == 0xC0 { 2 } else if lead & 0xF0 == 0xE0 {
        3
      } else if lead & 0xF8 == 0xF0 { 4 } else { 1 }
    return (min(length, bytes.count - offset), length == 4 ? 2 : 1)
  }

  /// The index of the last mark at or below `value`; marks start at 0, so there is always one.
  private static func lastIndex(in marks: [Int], notAbove value: Int) -> Int {
    var low = 0
    var high = marks.count - 1
    while low < high {
      let mid = (low + high + 1) / 2
      if marks[mid] <= value { low = mid } else { high = mid - 1 }
    }
    return low
  }
}
