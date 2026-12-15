import Foundation

public enum IndentStyle: String, Sendable, Equatable, Hashable { case tab, space }

public enum IndentSize: Sendable, Equatable, Hashable {
  case columns(Int)
  case tab
}

/// The properties of an `.editorconfig` this app reads. A nil one is not set.
public struct EditorConfigProperties: Sendable, Equatable, Hashable {
  public var indentStyle: IndentStyle?
  public var indentSize: IndentSize?
  public var tabWidth: Int?
  public var trimTrailingWhitespace: Bool?
  public var insertFinalNewline: Bool?

  public init(
    indentStyle: IndentStyle? = nil, indentSize: IndentSize? = nil, tabWidth: Int? = nil,
    trimTrailingWhitespace: Bool? = nil, insertFinalNewline: Bool? = nil
  ) {
    self.indentStyle = indentStyle
    self.indentSize = indentSize
    self.tabWidth = tabWidth
    self.trimTrailingWhitespace = trimTrailingWhitespace
    self.insertFinalNewline = insertFinalNewline
  }

  public static let none = EditorConfigProperties()

  /// Applies one `key = value` pair (both lowercased). `unset` clears the property, an invalid
  /// value or an unknown key changes nothing.
  mutating func apply(key: String, value: String) {
    switch key {
    case "indent_style":
      if value == "unset" {
        indentStyle = nil
      } else if let s = IndentStyle(rawValue: value) {
        indentStyle = s
      }
    case "indent_size":
      if value == "unset" {
        indentSize = nil
      } else if value == "tab" {
        indentSize = .tab
      } else if let n = Self.positiveInteger(value) {
        indentSize = .columns(n)
      }
    case "tab_width":
      if value == "unset" {
        tabWidth = nil
      } else if let n = Self.positiveInteger(value) {
        tabWidth = n
      }
    case "trim_trailing_whitespace":
      if value == "unset" {
        trimTrailingWhitespace = nil
      } else if let b = Self.bool(value) {
        trimTrailingWhitespace = b
      }
    case "insert_final_newline":
      if value == "unset" {
        insertFinalNewline = nil
      } else if let b = Self.bool(value) {
        insertFinalNewline = b
      }
    default:
      break
    }
  }

  /// The widest indent or tab an `.editorconfig` may set. A repository's file is not trusted: a
  /// width of a billion would make one Tab insert a gigabyte of spaces.
  public static let maximumWidth = 32

  /// A width from 1 to `maximumWidth`; anything else is skipped, as a broken value is.
  private static func positiveInteger(_ s: String) -> Int? {
    guard s.count <= 3, !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(s),
      (1...maximumWidth).contains(n)
    else {
      return nil
    }
    return n
  }

  private static func bool(_ s: String) -> Bool? {
    switch s {
    case "true": true
    case "false": false
    default: nil
    }
  }
}

/// One parsed `.editorconfig`.
public struct EditorConfigFile: Sendable, Equatable {
  public struct Entry: Sendable, Equatable {
    public let key: String
    public let value: String
  }

  public struct Section: Sendable, Equatable {
    public let pattern: String
    public let entries: [Entry]
  }

  public let isRoot: Bool
  public let sections: [Section]

  /// Nil when the text is broken: a non-blank line that is none of a comment, a section header or
  /// `key = value`, or a `key = value` before the first section that is not `root`.
  public init?(parsing text: String) {
    var isRoot = false
    var sections: [Section] = []
    var pattern: String?
    var entries: [Entry] = []
    func closeSection() {
      if let pattern { sections.append(Section(pattern: pattern, entries: entries)) }
      entries = []
    }
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    for raw in lines {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
      if line.hasPrefix("["), line.hasSuffix("]"), line.count >= 2 {
        closeSection()
        pattern = String(line.dropFirst().dropLast())
        continue
      }
      guard let eq = line.firstIndex(of: "=") else { return nil }
      let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
      guard !key.isEmpty else { return nil }
      if pattern == nil {
        guard key == "root" else { return nil }
        isRoot = value == "true"
      } else {
        entries.append(Entry(key: key, value: value))
      }
    }
    closeSection()
    self.isRoot = isRoot
    self.sections = sections
  }
}

public enum EditorConfig {
  /// The folders whose `.editorconfig` applies to `path` (repository-relative, "/"-separated, no
  /// leading slash), nearest first, ending with the root "": "a/b/c.swift" gives
  /// ["a/b", "a", ""].
  public static func folders(above path: String) -> [String] {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true).dropLast()
    var result: [String] = []
    var count = parts.count
    while count > 0 {
      result.append(parts.prefix(count).joined(separator: "/"))
      count -= 1
    }
    result.append("")
    return result
  }

  /// The properties for `path` from the `.editorconfig` files found, given as (folder, text)
  /// nearest first. A broken file is skipped. Files past the first with `root = true` are
  /// ignored. The rest apply farthest first, each section in order, later matches overriding
  /// earlier ones. On an incomplete walk, `inherited` supplies the last known rules
  /// unless a root cuts off inheritance. An explicit `unset` still clears a rule.
  public static func properties(
    forFile path: String, files: [(folder: String, text: String)],
    inheriting inherited: EditorConfigProperties = .none
  ) -> EditorConfigProperties {
    var used: [(folder: String, file: EditorConfigFile)] = []
    for (folder, text) in files {
      guard let file = EditorConfigFile(parsing: text) else { continue }
      used.append((folder, file))
      if file.isRoot { break }
    }
    var result = used.last?.file.isRoot == true ? .none : inherited
    for (folder, file) in used.reversed() {
      let relative: String
      if folder.isEmpty {
        relative = path
      } else if path.hasPrefix(folder + "/") {
        relative = String(path.dropFirst(folder.count + 1))
      } else {
        continue
      }
      for section in file.sections where EditorConfigGlob(section.pattern).matches(relative) {
        for entry in section.entries { result.apply(key: entry.key, value: entry.value) }
      }
    }
    return result
  }
}
