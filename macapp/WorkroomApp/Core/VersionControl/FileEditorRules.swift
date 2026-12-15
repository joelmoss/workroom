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
  /// The properties `key`'s `.editorconfig` files give it: none when there are none; nil when the
  /// workroom can't be reached, or, not `connecting`, its host isn't connected.
  static func properties(
    for key: FileDocuments.Key, router: RepositoryRouter, connecting: Bool = true,
    previous: EditorConfigProperties = .none
  ) async -> EditorConfigProperties? {
    guard let location = try? await FileDocument.location(of: key),
      let files = try? await router.files(for: location, connecting: connecting)
    else { return nil }
    var folders = EditorConfig.folders(above: key.path)[...]
    var found: [(folder: String, text: String)] = []
    while !folders.isEmpty {
      let batch = folders.prefix(FileConfigRead.maxPaths)
      folders = folders.dropFirst(batch.count)
      let paths = batch.map { $0.isEmpty ? ".editorconfig" : $0 + "/.editorconfig" }
      guard let contents = await read(paths, from: files) else { return nil }
      let texts = zip(batch, contents).compactMap { folder, data in
        data.flatMap { String(data: $0, encoding: .utf8) }.map { (folder: folder, text: $0) }
      }
      found.append(contentsOf: texts)
      // A stalled mount says nothing about rules in unchecked ancestors. Apply
      // fresh overrides, including a new root, without reverting to user defaults.
      if contents.count < batch.count {
        if found.isEmpty { return nil }
        return EditorConfig.properties(forFile: key.path, files: found, inheriting: previous)
      }
      if !folders.isEmpty,
        texts.contains(where: { EditorConfigFile(parsing: $0.text)?.isRoot == true })
      {
        break
      }
    }
    return EditorConfig.properties(forFile: key.path, files: found)
  }

  /// A burst of file opens can temporarily occupy all four host slots. Give them a
  /// chance to finish; never replace a known set of rules with a partial one.
  private static func read(_ paths: [String], from files: FileProviding) async -> [Data?]? {
    for delay in [10, 30, 90] {
      do {
        return try await files.readConfigs(paths: paths)
      } catch FileServiceError.busy {
        guard (try? await Task.sleep(for: .milliseconds(delay))) != nil else { return nil }
      } catch {
        return nil
      }
    }
    return try? await files.readConfigs(paths: paths)
  }
}
