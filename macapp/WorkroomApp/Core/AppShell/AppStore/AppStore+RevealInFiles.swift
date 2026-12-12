import Defaults
import Foundation

extension AppStore {
  /// Reveals `relativePath`, a file or folder in `target`'s working tree, in the inspector's Files
  /// tree (#906): `target` is selected, the inspector opens on Files, the path's folders expand,
  /// and its row is selected and scrolled to. ⌘-clicking a folder in a terminal, and a file tab's
  /// Reveal in Files, come here.
  ///
  /// The path is relative to `target`'s own tree, so this reveals in a workroom's or a project's
  /// Files. A Terminals-section target's Files follows its terminal's folder instead, which the
  /// path is not relative to: it is selected and Files opens, with nothing revealed.
  func revealInFiles(_ relativePath: String, of target: TerminalTarget) {
    guard let sid = sidebarID(for: target.id) else { return }
    if selectedTargetID != sid {
      applyLocation(target: sid, tab: nil, recordHistory: true)
    }
    // As the View menu's Files item shows Files: the setting first, then the section, then the
    // bump that re-renders the bar and inspector on the setting `@Default` reads async.
    Defaults[.showInspector] = true
    activeInspectorSection = .files
    inspectorToggles += 1
    guard !sid.isInTerminalsSection else { return }
    // The reveal waits for the tree to show `target`, which Files' own activation does once it
    // renders; pointing the tree there now saves a render, and keeps it from being dropped by
    // the tree showing anything else first.
    fileTree.activate(target: target)
    fileTree.reveal(relativePath, in: target)
  }
}

/// What a file tab's menu offers to reveal its file (#906): in the Files tree, and in Finder.
enum FileTabReveal {
  /// The Reveal in Files item.
  enum FilesItem: Equatable {
    /// Not offered: the window has no Files tree (the Quick Terminal), or the file is in a
    /// followed folder's tree, which its path is not relative to the target's.
    case hidden
    /// Offered but disabled: a file opened by path, outside the working tree.
    case disabled
    case enabled
  }

  /// The Reveal in Files item for `descriptor`, in a window that `hasFilesTree` or not. A file
  /// opened by path always has a root, so it is told apart first.
  static func filesItem(for descriptor: FileDescriptor, hasFilesTree: Bool) -> FilesItem {
    guard hasFilesTree else { return .hidden }
    if descriptor.byPath { return .disabled }
    return descriptor.root == nil ? .enabled : .hidden
  }

  /// The tooltip of a disabled Reveal in Files.
  static let notInWorkingTreeHelp = "This file isn't in the workroom's working tree."

  /// Where `descriptor`'s file is on this Mac, for Reveal in Finder; nil for a target whose files
  /// are on another host (`isLocal` false).
  static func finderPath(for descriptor: FileDescriptor, targetPath: String, isLocal: Bool)
    -> String?
  {
    guard isLocal else { return nil }
    if let absolute = descriptor.absolutePath { return absolute }
    let root = descriptor.root ?? targetPath
    return root.hasSuffix("/") ? root + descriptor.path : root + "/" + descriptor.path
  }
}
