import AppKit

/// One replacement of text: `range` in the text before it is replaced by `string`. `limit` is the
/// text's length before the replacement.
///
/// Upstream took this, and the helpers below, from the TextStory and Rearrange packages. The engine
/// used only these few, so they are written here and the package has no dependencies.
public struct TextMutation: Hashable {
  public let string: String
  public let range: NSRange
  public let limit: Int

  public init(string: String, range: NSRange, limit: Int) {
    self.string = string
    self.range = range
    self.limit = limit
  }
}

extension NSTextStorage {
  /// The text in `range`, or `nil` when `range` isn't inside the text.
  public func substring(from range: NSRange) -> String? {
    guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
      range.max <= length
    else { return nil }
    return (string as NSString).substring(with: range)
  }

  /// The mutation that undoes `mutation` once it has been applied to this text, made before it is.
  func inverseMutation(for mutation: TextMutation) -> TextMutation {
    guard let replaced = substring(from: mutation.range) else {
      preconditionFailure("mutation range \(mutation.range) is outside the text (\(length))")
    }
    let insertedLength = (mutation.string as NSString).length
    return TextMutation(
      string: replaced,
      range: NSRange(location: mutation.range.location, length: insertedLength),
      limit: length - mutation.range.length + insertedLength)
  }

  /// The offset just after the nearest character before `location` that is in `set`, or 0 when there
  /// is none.
  func findPrecedingOccurrenceOfCharacter(in set: CharacterSet, from location: Int) -> Int? {
    let text = string as NSString
    var index = min(location - 1, length - 1)
    while index >= 0 {
      if text.character(at: index, isIn: set) { return index + 1 }
      index -= 1
    }
    return 0
  }

  /// The offset of the nearest character at or after `location` that is in `set`, or `nil`.
  func findNextOccurrenceOfCharacter(in set: CharacterSet, from location: Int) -> Int? {
    let text = string as NSString
    var index = max(location, 0)
    while index < length {
      if text.character(at: index, isIn: set) { return index }
      index += 1
    }
    return nil
  }
}

extension NSString {
  fileprivate func character(at index: Int, isIn set: CharacterSet) -> Bool {
    // A surrogate half is checked as U+FFFD, as upstream's one-unit substring decoded it: so an
    // emoji counts as a word boundary, the replacement character not being alphanumeric.
    let scalar = Unicode.Scalar(character(at: index)) ?? "\u{FFFD}"
    return set.contains(scalar)
  }
}

extension IndexSet {
  /// The offsets of every range in `ranges`.
  init(ranges: [NSRange]) {
    self.init()
    for range in ranges { insert(range: range) }
  }

  /// Adds the offsets of `range`; a `notFound` range adds nothing.
  mutating func insert(range: NSRange) {
    guard range.location != NSNotFound, let bounds = Range(range) else { return }
    insert(integersIn: bounds)
  }

  /// Whether every offset of `range` is in the set.
  func contains(integersIn range: NSRange) -> Bool {
    guard range.location != NSNotFound, let bounds = Range(range) else { return false }
    return contains(integersIn: bounds)
  }
}

extension NSRange {
  /// `NSNotFound` as a range.
  public static let notFound = NSRange(location: NSNotFound, length: 0)

  /// The empty range at 0.
  public static let zero = NSRange(location: 0, length: 0)

  /// The offset just past the range's end.
  public var max: Int { NSMaxRange(self) }

  /// The range cut to end at or before `limit`. A `notFound` range is returned unchanged.
  public func clamped(to limit: Int) -> NSRange {
    guard location != NSNotFound else { return self }
    let start = Swift.min(location, limit)
    return NSRange(location: start, length: Swift.min(max, limit) - start)
  }

  /// The part of this range in `line`, in offsets from the line's start: empty, at the nearer end,
  /// when they don't overlap.
  func relative(to line: NSRange) -> NSRange {
    let start = Swift.min(Swift.max(location, line.location), line.max)
    let end = Swift.max(Swift.min(max, line.max), start)
    return NSRange(location: start - line.location, length: end - start)
  }

  /// The range moved by `delta`, or `nil` when that would start before 0 or it is `notFound`.
  public func shifted(by delta: Int) -> NSRange? {
    guard location != NSNotFound, location + delta >= 0 else { return nil }
    return NSRange(location: location + delta, length: length)
  }
}
