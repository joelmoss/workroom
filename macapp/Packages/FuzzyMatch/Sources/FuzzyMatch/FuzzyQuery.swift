/// What the user typed into Go to File, split into the terms to match and an optional
/// `path:line` or `path:line:column` suffix.
///
/// A trailing `:<digits>` or `:<digits>:<digits>` is taken off the query and kept as the line and
/// column, 1-based as typed and not clamped. A colon at the very end, still being typed, is
/// dropped first. Only a trailing suffix counts, so `a:b.swift` keeps
/// its colon as a character to match. What is left is split on whitespace into terms, and every
/// term must match. Matching is smart-case: a query with no capital letter ignores case, and any
/// capital letter anywhere in it makes every term case-sensitive.
public struct FuzzyQuery: Sendable, Equatable {
  /// The terms to match, in the order typed, with empty ones dropped. Each is as typed: the
  /// searcher folds case itself when `isCaseSensitive` is false.
  public let terms: [String]
  /// Whether the query holds a capital letter, which makes matching case-sensitive.
  public let isCaseSensitive: Bool
  /// The line of a `path:line` suffix, as typed.
  public let line: Int?
  /// The column of a `path:line:column` suffix, as typed.
  public let column: Int?

  /// Whether the query has nothing to match. A bare `:42` is empty but still has a line.
  public var isEmpty: Bool { terms.isEmpty }

  /// Parses `raw` as typed into the Go to File field.
  public init(_ raw: String) {
    var scalars = Array(raw.unicodeScalars)
    while let last = scalars.last, last.properties.isWhitespace { scalars.removeLast() }
    // A colon still being typed (`path:` on the way to `path:12`) matches as if it weren't there.
    if scalars.last == ":" { scalars.removeLast() }

    var line: Int?
    var column: Int?
    if let (rest, number) = Self.trailingNumber(scalars) {
      if let (pathPart, first) = Self.trailingNumber(rest) {
        scalars = pathPart
        line = first
        column = number
      } else {
        scalars = rest
        line = number
      }
    }

    var text = String.UnicodeScalarView()
    text.append(contentsOf: scalars)
    terms = String(text).split(whereSeparator: { $0.isWhitespace }).map(String.init)
    isCaseSensitive = scalars.contains { $0.properties.changesWhenLowercased }
    self.line = line
    self.column = column
  }

  /// Splits a trailing `:<digits>` off `scalars`, returning what comes before the colon and the
  /// number. Returns nil when there is no such suffix or the number does not fit an `Int`.
  private static func trailingNumber(
    _ scalars: [Unicode.Scalar]
  ) -> ([Unicode.Scalar], Int)? {
    var start = scalars.endIndex
    while start > scalars.startIndex, ("0"..."9").contains(scalars[start - 1]) { start -= 1 }
    guard start < scalars.endIndex, start > scalars.startIndex, scalars[start - 1] == ":" else {
      return nil
    }
    let digits = String(String.UnicodeScalarView(scalars[start...]))
    guard let number = Int(digits) else { return nil }
    return (Array(scalars[..<(start - 1)]), number)
  }
}

/// Folds one Unicode scalar to lowercase, one scalar for one scalar, so offsets never shift. A
/// scalar whose lowercase form is several scalars is kept as it is. The query and the corpus use
/// this same function, so they always fold alike.
@inline(__always)
func foldCase(_ value: UInt32) -> UInt32 {
  if value < 0x80 {
    return value &- 0x41 < 26 ? value | 0x20 : value
  }
  guard let scalar = Unicode.Scalar(value), scalar.properties.changesWhenLowercased else {
    return value
  }
  let lower = scalar.properties.lowercaseMapping.unicodeScalars
  return lower.count == 1 ? lower.first!.value : value
}
