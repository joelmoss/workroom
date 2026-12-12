import Foundation

/// Finds the bracket that matches the one beside the caret (#900): `()`, `[]` and `{}`, never
/// `<>` or quotes. Brackets in the ranges skipped (strings and comments) neither count nor match.
public enum BracketMatching {
  private static let openers: [unichar: unichar] = [0x28: 0x29, 0x5B: 0x5D, 0x7B: 0x7D]
  private static let closers: [unichar: unichar] = [0x29: 0x28, 0x5D: 0x5B, 0x7D: 0x7B]

  /// Whether `unit` is a bracket this matches.
  public static func isBracket(_ unit: unichar) -> Bool {
    openers[unit] != nil || closers[unit] != nil
  }

  /// Whether the caret at `caret` is beside a bracket: what to check before reading the
  /// strings and comments round it.
  public static func isBesideBracket(_ caret: Int, in text: NSString) -> Bool {
    (caret > 0 && caret - 1 < text.length && isBracket(text.character(at: caret - 1)))
      || (caret >= 0 && caret < text.length && isBracket(text.character(at: caret)))
  }

  /// The bracket just before `caret`, else just after it, and its partner, as offsets. Nil when
  /// neither is a bracket, it is in a skipped range, or no partner is within `limit` characters.
  /// `skipping` is ascending and doesn't overlap.
  public static func pair(
    in text: NSString, caret: Int, skipping skipped: [NSRange], limit: Int = 10_000
  ) -> (Int, Int)? {
    for offset in [caret - 1, caret] where offset >= 0 && offset < text.length {
      let unit = text.character(at: offset)
      guard openers[unit] != nil || closers[unit] != nil else { continue }
      guard !isSkipped(offset, skipped) else { return nil }
      return partner(of: offset, in: text, skipping: skipped, limit: limit).map { (offset, $0) }
    }
    return nil
  }

  private static func partner(
    of offset: Int, in text: NSString, skipping skipped: [NSRange], limit: Int
  )
    -> Int?
  {
    let unit = text.character(at: offset)
    let forward = openers[unit] != nil
    guard let other = openers[unit] ?? closers[unit] else { return nil }
    let step = forward ? 1 : -1
    let end = forward ? min(text.length, offset + 1 + limit) : max(-1, offset - 1 - limit)
    var depth = 0
    var index = offset + step
    while index != end {
      let current = text.character(at: index)
      if current == unit || current == other, !isSkipped(index, skipped) {
        if current == unit {
          depth += 1
        } else if depth == 0 {
          return index
        } else {
          depth -= 1
        }
      }
      index += step
    }
    return nil
  }

  private static func isSkipped(_ offset: Int, _ skipped: [NSRange]) -> Bool {
    var low = 0
    var high = skipped.count
    while low < high {
      let mid = (low + high) / 2
      if skipped[mid].location + skipped[mid].length <= offset {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return low < skipped.count && skipped[low].location <= offset
  }
}
