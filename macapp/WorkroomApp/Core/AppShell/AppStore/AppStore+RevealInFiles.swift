import Foundation

extension AppStore {
  /// Reveals `relativePath`, a file or folder in `target`'s working tree, in the inspector's Files
  /// tree (#906): `target` is selected, the inspector opens on Files, the path's folders expand,
  /// and its row is selected and scrolled to. ⌘-clicking a folder in a terminal, and a file tab's
  /// Reveal in Files, come here.
  func revealInFiles(_ relativePath: String, of target: TerminalTarget) {
    // Implemented in the Files-tree lane.
  }
}
