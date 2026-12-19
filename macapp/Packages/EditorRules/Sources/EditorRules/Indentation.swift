import Foundation

/// What indentation a file's own lines show, found once when it opens (#900).
public struct DetectedIndent: Equatable, Sendable {
  public var usesTabs: Bool
  /// The most common step between lines indented with spaces: 2, 4 or 8. Nil with tabs, or when
  /// no step is any of those.
  public var width: Int?

  public init(usesTabs: Bool, width: Int?) {
    self.usesTabs = usesTabs
    self.width = width
  }
}

public enum IndentDetection {
  /// Fewer indented lines than this tell nothing: the language's default stands.
  public static let minimumIndentedLines = 5

  /// The file's indentation from its first `maxLines` lines: tabs when more of its indented lines
  /// start with a tab than with a space, else spaces. Nil with too few indented lines.
  public static func detect(_ text: String, maxLines: Int = 10_000) -> DetectedIndent? {
    var tabLines = 0
    var spaceLines = 0
    var steps: [Int: Int] = [:]
    var previousSpaces: Int?
    var seen = 0
    text.enumerateLines { line, stop in
      seen += 1
      if seen >= maxLines { stop = true }
      // Only the leading ASCII whitespace matters. Don't copy a whole (possibly huge) line.
      let bytes = line.utf8
      let spaces = bytes.prefix { $0 == 0x20 }
      let rest = bytes[spaces.endIndex...]
      guard let first = rest.first else { return }
      if first == 0x09 {
        guard rest.contains(where: { $0 != 0x20 && $0 != 0x09 }) else { return }
        if spaces.isEmpty { tabLines += 1 } else { spaceLines += 1 }
        previousSpaces = nil
        return
      }
      let width = spaces.count
      if width > 0 { spaceLines += 1 }
      if let previousSpaces, width > previousSpaces {
        let step = width - previousSpaces
        if [2, 4, 8].contains(step) { steps[step, default: 0] += 1 }
      }
      previousSpaces = width
    }
    guard tabLines + spaceLines >= minimumIndentedLines else { return nil }
    if tabLines > spaceLines { return DetectedIndent(usesTabs: true, width: nil) }
    let width = steps.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key
    return DetectedIndent(usesTabs: false, width: width)
  }
}

/// Settings ▸ Editor's Indentation and On Save values. A nil style or width is Detect.
public struct EditorSettings: Equatable, Sendable {
  public var indentStyle: IndentStyle?
  public var indentWidth: Int?
  public var tabWidth: Int
  public var trimTrailingWhitespace: Bool
  public var insertFinalNewline: Bool

  public init(
    indentStyle: IndentStyle? = nil, indentWidth: Int? = nil, tabWidth: Int = 4,
    trimTrailingWhitespace: Bool = false, insertFinalNewline: Bool = false
  ) {
    self.indentStyle = indentStyle
    self.indentWidth = indentWidth
    self.tabWidth = tabWidth
    self.trimTrailingWhitespace = trimTrailingWhitespace
    self.insertFinalNewline = insertFinalNewline
  }
}

/// A file's indentation once every source has had its say.
public struct ResolvedIndentation: Equatable, Sendable {
  public var usesTabs: Bool
  public var width: Int
  public var tabWidth: Int

  public init(usesTabs: Bool, width: Int, tabWidth: Int) {
    self.usesTabs = usesTabs
    self.width = width
    self.tabWidth = tabWidth
  }
}

/// The language's own indentation, by the file's name: what applies when nothing else says.
public enum LanguageIndent {
  private static let tabNames: Set<String> = ["Makefile", "makefile", "GNUmakefile"]
  private static let tabExtensions: Set<String> = ["go", "mk"]
  private static let fourExtensions: Set<String> = ["py", "pyi", "pyw", "swift", "rs", "sql"]
  private static let twoNames: Set<String> = [
    "Gemfile", "Rakefile", "Guardfile", "Podfile", "Brewfile", ".bashrc", ".bash_profile",
    ".zshrc", ".zprofile", ".profile",
  ]
  private static let twoExtensions: Set<String> = [
    "rb", "rake", "gemspec", "ru", "js", "jsx", "mjs", "cjs", "ts", "mts", "cts", "tsx", "json",
    "jsonc", "yml", "yaml", "toml", "html", "htm", "xhtml", "css", "md", "markdown", "sh", "bash",
    "zsh",
  ]

  /// Tabs, or spaces and how many: nil width for tabs, which indent a tab's width.
  public static func forPath(_ path: String) -> (usesTabs: Bool, width: Int?) {
    let name = (path as NSString).lastPathComponent
    let ext = (name as NSString).pathExtension.lowercased()
    if tabNames.contains(name) || tabExtensions.contains(ext) { return (true, nil) }
    if fourExtensions.contains(ext) { return (false, 4) }
    if twoNames.contains(name) || twoExtensions.contains(ext) { return (false, 2) }
    return (false, 4)
  }
}

/// Whether a save trims trailing whitespace and adds a missing final newline.
public struct SaveRules: Equatable, Sendable {
  public var trimTrailingWhitespace: Bool
  public var insertFinalNewline: Bool

  public init(_ trimTrailingWhitespace: Bool, _ insertFinalNewline: Bool) {
    self.trimTrailingWhitespace = trimTrailingWhitespace
    self.insertFinalNewline = insertFinalNewline
  }

  /// One change a save makes to the text, in its offsets before any change.
  public struct Edit: Equatable, Sendable {
    public var range: NSRange
    public var string: String
  }

  /// What a save changes in `text`, ascending and not overlapping: the spaces and tabs at the end
  /// of each line taken away, and a line ending added at the end, in the text's own.
  ///
  /// Lines holding one of `offsets` (UTF-16 offsets of carets or selection ends) keep their
  /// trailing whitespace, and a caret at the very end gets no line ending after it. This is what
  /// an auto save while typing needs (#931).
  public func edits(for text: String, keepingLinesAt offsets: [Int] = []) -> [Edit] {
    let string = text as NSString
    var edits: [Edit] = []
    if trimTrailingWhitespace {
      var start = 0
      while start < string.length {
        var end = 0
        var contentsEnd = 0
        string.getLineStart(
          nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
        var trimmed = contentsEnd
        while trimmed > start, [0x20, 0x09].contains(string.character(at: trimmed - 1)) {
          trimmed -= 1
        }
        if trimmed < contentsEnd, !offsets.contains(where: { start <= $0 && $0 <= contentsEnd }) {
          edits.append(
            Edit(range: NSRange(location: trimmed, length: contentsEnd - trimmed), string: ""))
        }
        guard end > start else { break }
        start = end
      }
    }
    // What the text ends with once trimmed: a last line of only spaces is gone by then.
    var end = string.length
    if let last = edits.last, NSMaxRange(last.range) == end { end = last.range.location }
    if insertFinalNewline, end > 0, !Self.lineBreaks.contains(string.character(at: end - 1)),
      !offsets.contains(string.length)
    {
      edits.append(
        Edit(range: NSRange(location: string.length, length: 0), string: lineEnding(of: string)))
    }
    return edits
  }

  /// The UTF-16 units that end a line (`CharacterSet.newlines`). None is half of a surrogate
  /// pair, so a text ending in an emoji counts as not ending its line.
  private static let lineBreaks: Set<unichar> = [
    0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029,
  ]

  /// The first line ending in `text`; a line feed when it has none.
  private func lineEnding(of text: NSString) -> String {
    let found = text.rangeOfCharacter(from: CharacterSet(charactersIn: "\r\n"))
    guard found.location != NSNotFound else { return "\n" }
    if text.character(at: found.location) == 0x0D {
      return found.location + 1 < text.length && text.character(at: found.location + 1) == 0x0A
        ? "\r\n" : "\r"
    }
    return "\n"
  }

  /// `text` with `edits` made.
  public static func applying(_ edits: [Edit], to text: String) -> String {
    let result = NSMutableString(string: text)
    for edit in edits.reversed() { result.replaceCharacters(in: edit.range, with: edit.string) }
    return result as String
  }
}

/// The order a file tab's rules come in (ADR 0091): `.editorconfig`, then a fixed setting in
/// Settings ▸ Editor, then what the file's own lines show, then the language's default.
public enum EditorRulesResolver {
  /// A tab's drawn width: `tab_width`, else a numeric `indent_size`, else the setting. Detection
  /// never changes it.
  public static func tabWidth(config: EditorConfigProperties, settings: EditorSettings) -> Int {
    if let width = config.tabWidth { return width }
    if case .columns(let width) = config.indentSize { return width }
    return max(1, settings.tabWidth)
  }

  public static func indentation(
    path: String, config: EditorConfigProperties, settings: EditorSettings,
    detected: DetectedIndent?
  ) -> ResolvedIndentation {
    let tabWidth = tabWidth(config: config, settings: settings)
    let language = LanguageIndent.forPath(path)
    let usesTabs =
      config.indentStyle.map { $0 == .tab } ?? settings.indentStyle.map { $0 == .tab }
      ?? detected?.usesTabs ?? language.usesTabs
    let explicit: Int? =
      switch config.indentSize {
      case .columns(let width): width
      case .tab: tabWidth
      case nil: settings.indentWidth
      }
    let width =
      explicit
      ?? (usesTabs
        ? tabWidth : detected?.width ?? language.width ?? 4)
    return ResolvedIndentation(usesTabs: usesTabs, width: max(1, width), tabWidth: tabWidth)
  }

  public static func saveRules(config: EditorConfigProperties, settings: EditorSettings)
    -> SaveRules
  {
    SaveRules(
      config.trimTrailingWhitespace ?? settings.trimTrailingWhitespace,
      config.insertFinalNewline ?? settings.insertFinalNewline)
  }
}
