import Foundation

/// How a text indents (#900): what Tab inserts, what Shift-Tab takes away, and how wide a tab
/// character is drawn.
public struct TextIndentation: Equatable, Sendable {
  /// Whether an indent is one tab character rather than `width` spaces.
  public var usesTabs: Bool
  /// An indent level in columns: the spaces one indent inserts, and the most one outdent takes
  /// away from a line indented with spaces.
  public var width: Int
  /// How many columns a tab character is drawn across.
  public var tabWidth: Int

  public init(usesTabs: Bool, width: Int, tabWidth: Int) {
    self.usesTabs = usesTabs
    self.width = max(1, width)
    self.tabWidth = max(1, tabWidth)
  }

  /// Indenting with `width` spaces, tabs drawn as wide.
  public static func spaces(_ width: Int) -> TextIndentation {
    TextIndentation(usesTabs: false, width: width, tabWidth: width)
  }

  /// Indenting with tabs drawn `tabWidth` wide.
  public static func tabs(_ tabWidth: Int) -> TextIndentation {
    TextIndentation(usesTabs: true, width: tabWidth, tabWidth: tabWidth)
  }

  /// One indent level.
  var unit: String { usesTabs ? "\t" : String(repeating: " ", count: width) }
}

/// A language's comment markers (#900): a line comment such as `//`, and a block comment such as
/// `/*` and `*/`. Toggle Comment uses the line comment where there is one.
public struct CommentStyle: Equatable, Sendable {
  public var line: String?
  public var blockStart: String?
  public var blockEnd: String?

  public init(line: String? = nil, block: (String, String)? = nil) {
    self.line = line
    blockStart = block?.0
    blockEnd = block?.1
  }
}

/// One replacement in a text, in the text's offsets before any replacement.
struct LineEdit: Equatable {
  var range: NSRange
  var string: String
}

/// The line commands' edits (#900), worked out from the text alone: what Indent, Outdent and
/// Toggle Comment change, as replacements in ascending order that don't overlap.
enum LineEditing {
  /// The lines `ranges` touch, as their text without the line break, in order, each once. A
  /// selection that ends at the start of a line leaves that line out.
  static func lines(touchedBy ranges: [NSRange], in text: NSString) -> [NSRange] {
    var starts = Set<Int>()
    var lines: [NSRange] = []
    for range in ranges {
      let last = range.length > 0 ? range.max - 1 : range.location
      var offset = min(range.location, text.length)
      while true {
        let line = contentRange(at: offset, in: text)
        if starts.insert(line.location).inserted { lines.append(line) }
        let next = lineEnd(after: line, in: text)
        if next > last || next >= text.length || next == offset { break }
        offset = next
      }
    }
    return lines.sorted { $0.location < $1.location }
  }

  /// The line at `offset`, without its break.
  static func contentRange(at offset: Int, in text: NSString) -> NSRange {
    var start = 0
    var contentsEnd = 0
    text.getLineStart(
      &start, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: offset, length: 0))
    return NSRange(location: start, length: contentsEnd - start)
  }

  /// Where the line after `line` starts: past its break.
  private static func lineEnd(after line: NSRange, in text: NSString) -> Int {
    var end = 0
    text.getLineStart(nil, end: &end, contentsEnd: nil, for: line)
    return end
  }

  /// Whether `range` holds a line break: a selection Tab indents rather than replaces.
  static func spansLines(_ range: NSRange, in text: NSString) -> Bool {
    guard range.length > 0, range.max <= text.length else { return false }
    return text.rangeOfCharacter(from: .newlines, options: [], range: range).location != NSNotFound
  }

  /// The spaces and tabs `line` starts with.
  static func leadingWhitespace(of line: NSRange, in text: NSString) -> NSRange {
    var end = line.location
    while end < line.max, isBlank(text.character(at: end)) { end += 1 }
    return NSRange(location: line.location, length: end - line.location)
  }

  static func isBlank(_ unit: unichar) -> Bool { unit == 0x20 || unit == 0x09 }

  static func isBlankLine(_ line: NSRange, in text: NSString) -> Bool {
    leadingWhitespace(of: line, in: text).length == line.length
  }

  /// The column `offset` is at on the line starting at `lineStart`, a tab reaching the next
  /// multiple of `tabWidth`.
  static func column(of offset: Int, lineStart: Int, in text: NSString, tabWidth: Int) -> Int {
    var column = 0
    for index in lineStart..<offset {
      column = text.character(at: index) == 0x09 ? (column / tabWidth + 1) * tabWidth : column + 1
    }
    return column
  }

  /// One indent level at the start of each line but the empty ones.
  static func indent(_ lines: [NSRange], indentation: TextIndentation) -> [LineEdit] {
    lines.filter { $0.length > 0 }.map {
      LineEdit(range: NSRange(location: $0.location, length: 0), string: indentation.unit)
    }
  }

  /// One indent level off the start of each line: a tab, or up to `width` spaces.
  static func outdent(_ lines: [NSRange], in text: NSString, indentation: TextIndentation)
    -> [LineEdit]
  {
    lines.compactMap { line in
      guard line.length > 0 else { return nil }
      if text.character(at: line.location) == 0x09 {
        return LineEdit(range: NSRange(location: line.location, length: 1), string: "")
      }
      var count = 0
      while count < indentation.width, count < line.length,
        text.character(at: line.location + count) == 0x20
      {
        count += 1
      }
      guard count > 0 else { return nil }
      return LineEdit(range: NSRange(location: line.location, length: count), string: "")
    }
  }

  /// Comments or uncomments `lines`: nil when `style` has no marker to do it with, or has only
  /// block markers and the lines already hold a comment.
  static func toggleComment(_ lines: [NSRange], in text: NSString, style: CommentStyle)
    -> [LineEdit]?
  {
    let filled = lines.filter { !isBlankLine($0, in: text) }
    guard !filled.isEmpty else { return [] }
    if let marker = style.line, !marker.isEmpty {
      return toggleLineComment(filled, in: text, marker: marker)
    }
    if let start = style.blockStart, let end = style.blockEnd, !start.isEmpty, !end.isEmpty {
      return toggleBlockComment(filled, in: text, start: start, end: end)
    }
    return nil
  }

  private static func toggleLineComment(_ lines: [NSRange], in text: NSString, marker: String)
    -> [LineEdit]
  {
    let markerLength = (marker as NSString).length
    let commented = lines.allSatisfy { line in
      let code = leadingWhitespace(of: line, in: text).max
      return code + markerLength <= line.max
        && text.substring(with: NSRange(location: code, length: markerLength)) == marker
    }
    if commented {
      return lines.map { line in
        let code = leadingWhitespace(of: line, in: text).max
        var length = markerLength
        if code + length < line.max, text.character(at: code + length) == 0x20 { length += 1 }
        return LineEdit(range: NSRange(location: code, length: length), string: "")
      }
    }
    let indent = lines.map { leadingWhitespace(of: $0, in: text).length }.min() ?? 0
    return lines.map {
      LineEdit(range: NSRange(location: $0.location + indent, length: 0), string: marker + " ")
    }
  }

  /// Nil, so Toggle Comment beeps, when the lines to wrap already hold an end marker: block
  /// comments don't nest in CSS, HTML or Markdown, so the new comment would end there.
  private static func toggleBlockComment(
    _ lines: [NSRange], in text: NSString, start: String, end: String
  ) -> [LineEdit]? {
    guard let first = lines.first, let last = lines.last else { return [] }
    let from = leadingWhitespace(of: first, in: text).max
    var to = last.max
    while to > from, isBlank(text.character(at: to - 1)) { to -= 1 }
    let region = text.substring(with: NSRange(location: from, length: to - from)) as NSString
    let startLength = (start as NSString).length
    let endLength = (end as NSString).length
    if region.length >= startLength + endLength, region.hasPrefix(start), region.hasSuffix(end),
      closesAtEnd(region, start: start, end: end)
    {
      var openLength = startLength
      if from + openLength < to - endLength, text.character(at: from + openLength) == 0x20 {
        openLength += 1
      }
      var closeStart = to - endLength
      if closeStart > from + openLength, text.character(at: closeStart - 1) == 0x20 {
        closeStart -= 1
      }
      return [
        LineEdit(range: NSRange(location: from, length: openLength), string: ""),
        LineEdit(range: NSRange(location: closeStart, length: to - closeStart), string: ""),
      ]
    }
    guard region.range(of: end).location == NSNotFound else { return nil }
    return [
      LineEdit(range: NSRange(location: from, length: 0), string: start + " "),
      LineEdit(range: NSRange(location: to, length: 0), string: " " + end),
    ]
  }

  /// Whether the comment `region` opens with closes at its very end, its markers counted as if
  /// they nested: `/* a */ x /* b */` is two comments, not one to unwrap.
  private static func closesAtEnd(_ region: NSString, start: String, end: String) -> Bool {
    let startLength = (start as NSString).length
    let endLength = (end as NSString).length
    var depth = 0
    var index = 0
    func isAt(_ marker: String) -> Bool {
      region.range(
        of: marker, options: .anchored,
        range: NSRange(location: index, length: region.length - index)
      ).location != NSNotFound
    }
    while index < region.length {
      if isAt(start) {
        depth += 1
        index += startLength
      } else if isAt(end) {
        depth -= 1
        if depth == 0 { return index == region.length - endLength }
        index += endLength
      } else {
        index += 1
      }
    }
    return false
  }

  /// Where `offset` is after `edits`. `after`: text inserted exactly at it goes before it, as for
  /// a caret or a selection's end; otherwise after it, as for a selection's start, which then
  /// takes the new text in.
  static func map(_ offset: Int, through edits: [LineEdit], after: Bool) -> Int {
    var delta = 0
    for edit in edits {
      let inserted = (edit.string as NSString).length
      if edit.range.location > offset { break }
      if edit.range.length == 0 {
        if edit.range.location == offset && !after { break }
        delta += inserted
        continue
      }
      if offset >= edit.range.max {
        delta += inserted - edit.range.length
        continue
      }
      if offset == edit.range.location { break }
      // Inside text taken away: where it was.
      return edit.range.location + delta
    }
    return offset + delta
  }

  /// The text `span` of `text` covers, with `edits`, all inside it, made.
  static func apply(_ edits: [LineEdit], to text: NSString, in span: NSRange) -> String {
    var result = ""
    var cursor = span.location
    for edit in edits {
      result += text.substring(
        with: NSRange(location: cursor, length: edit.range.location - cursor))
      result += edit.string
      cursor = edit.range.max
    }
    result += text.substring(with: NSRange(location: cursor, length: span.max - cursor))
    return result
  }
}
