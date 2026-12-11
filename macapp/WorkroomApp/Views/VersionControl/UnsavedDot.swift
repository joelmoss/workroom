import DesignSystem
import SwiftUI

/// The unsaved dot (#896, #898): a file tab whose buffer is dirty shows it in its icon's place, and
/// a workroom's chip, its Open view row and a folded project's header show it while any of their
/// files is. 6pt, the unread-activity dot's size, in the accent colour: a filled dot, never the
/// VCS state's tinted glyph or status symbol.
struct UnsavedDot: View {
  /// How many files it stands for; nil on a file tab, which is one.
  var files: Int?
  @Environment(\.themeTokens) private var tokens

  static func tooltip(files: Int?) -> String {
    guard let files else { return "Unsaved changes" }
    return files == 1 ? "Unsaved changes in 1 file" : "Unsaved changes in \(files) files"
  }

  var body: some View {
    Circle()
      .fill(tokens.accent)
      .frame(width: 6, height: 6)
      .help(Self.tooltip(files: files))
      .accessibilityLabel(Self.tooltip(files: files))
  }
}
