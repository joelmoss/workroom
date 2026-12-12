import Defaults
import EditorRules
import Foundation
import TextEngine
import WorkroomVCS

/// Settings ▸ Editor's Indent using: Detect, Tabs or Spaces (#900).
enum EditorIndentStyleSetting: String, CaseIterable, Identifiable, Sendable, Defaults.Serializable,
  Defaults.PreferRawRepresentable
{
  case detect
  case tabs
  case spaces

  var id: Self { self }

  var label: String {
    switch self {
    case .detect: "Detect"
    case .tabs: "Tabs"
    case .spaces: "Spaces"
    }
  }

  /// The style it fixes; nil for Detect.
  var style: IndentStyle? {
    switch self {
    case .detect: nil
    case .tabs: .tab
    case .spaces: .space
    }
  }
}

extension EditorSettings {
  /// The width Settings offers for an indent level and a tab.
  static let widthRange = 1...8

  /// Settings ▸ Editor's Indentation and On Save as they stand.
  static var current: EditorSettings {
    EditorSettings(
      indentStyle: Defaults[.editorIndentStyle], indentWidth: Defaults[.editorIndentWidth],
      tabWidth: Defaults[.editorTabWidth],
      trimTrailingWhitespace: Defaults[.editorTrimTrailingWhitespace],
      insertFinalNewline: Defaults[.editorInsertFinalNewline])
  }

  /// The settings from their stored values: an indent width outside the range is Detect.
  init(
    indentStyle: EditorIndentStyleSetting, indentWidth: Int, tabWidth: Int,
    trimTrailingWhitespace: Bool, insertFinalNewline: Bool
  ) {
    self.init(
      indentStyle: indentStyle.style,
      indentWidth: Self.widthRange.contains(indentWidth) ? indentWidth : nil,
      tabWidth: min(max(tabWidth, Self.widthRange.lowerBound), Self.widthRange.upperBound),
      trimTrailingWhitespace: trimTrailingWhitespace, insertFinalNewline: insertFinalNewline)
  }

  /// Every preference these settings are kept in.
  static let keys: [Defaults._AnyKey] = [
    .editorIndentStyle, .editorIndentWidth, .editorTabWidth, .editorTrimTrailingWhitespace,
    .editorInsertFinalNewline,
  ]
}

extension ResolvedIndentation {
  /// As the text engine takes it.
  var textIndentation: TextIndentation {
    TextIndentation(usesTabs: usesTabs, width: width, tabWidth: tabWidth)
  }
}

/// Reads the `.editorconfig` files that apply to a file (#900, ADR 0091): in its folder and each
/// above it up to the root of the workroom, or of the repository it is in, never past it, so a
/// file reads the same rules on this Mac and on a host. Read through the host's file service, as
/// the file itself is. One that can't be read or is broken counts as none.
enum EditorConfigReader {
  /// The most of an `.editorconfig` read.
  static let maxBytes = 64 * 1024

  /// The properties `key`'s `.editorconfig` files give it: none when there are none; nil when the
  /// workroom can't be reached, or, not `connecting`, its host isn't connected.
  static func properties(
    for key: FileDocuments.Key, router: RepositoryRouter, connecting: Bool = true
  ) async -> EditorConfigProperties? {
    guard let location = try? await FileDocument.location(of: key),
      let files = try? await router.files(for: location, connecting: connecting)
    else { return nil }
    let folders = EditorConfig.folders(above: key.path)
    let texts = await withTaskGroup(of: (Int, String?).self) { group in
      for (index, folder) in folders.enumerated() {
        group.addTask {
          let path = folder.isEmpty ? ".editorconfig" : folder + "/.editorconfig"
          guard let contents = try? await files.readContents(path: path, maxBytes: maxBytes)
          else { return (index, nil) }
          return (index, String(data: contents.data, encoding: .utf8))
        }
      }
      var texts = [String?](repeating: nil, count: folders.count)
      for await (index, text) in group { texts[index] = text }
      return texts
    }
    let found = zip(folders, texts).compactMap { folder, text in
      text.map { (folder: folder, text: $0) }
    }
    return EditorConfig.properties(forFile: key.path, files: found)
  }
}
