import Foundation

/// Which target a file opened by path belongs to (#906, ADR 0091): the root or workroom whose
/// working tree holds it, the deepest when several do. Its buffer is that target's, and its tab
/// opens where that target is shown, so a file has one buffer whoever opens it.
///
/// A file in a repository's git folder belongs to the worktree it is about: under
/// `<root>/.git/worktrees/<name>/` to the workroom whose worktree that is (`git commit`'s
/// `COMMIT_EDITMSG` in a workroom), anywhere else under `<root>/.git/` to the root (owner decision,
/// 2026-12-12). Such a file, and any file in no working tree, opens by its path: a `.git/` file is
/// no working-tree file, and a file tab of one opened by path can be edited.
enum OpenByPathOwner {
  /// A root or workroom, as ownership weighs it.
  struct Candidate: Equatable {
    let id: TerminalTarget.ID
    /// Its working tree, on its host.
    let folder: String
    /// For a workroom, its project's root folder; nil for a root.
    let root: String?
  }

  /// Who owns a path, and how its tab names it.
  struct Owned: Equatable {
    let id: TerminalTarget.ID
    /// The path relative to the owner's working tree; nil for a file opened by its path (`.git/`).
    let relative: String?
  }

  /// The owner of `path`, an absolute, lexically clean path on the candidates' host; nil when no
  /// working tree holds it. `worktreeFolder` says where a root's worktree `name` is checked out,
  /// when that can be read (its `gitdir` file); else a workroom whose folder is named `name`.
  static func owner(
    of path: String, among candidates: [Candidate],
    worktreeFolder: (_ root: String, _ name: String) -> String? = { _, _ in nil }
  ) -> Owned? {
    let wanted = trimmed(path)
    let holding = candidates.filter {
      let folder = trimmed($0.folder)
      return !folder.isEmpty
        && (wanted == folder || wanted.hasPrefix(folder == "/" ? "/" : folder + "/"))
    }
    guard let deepest = holding.max(by: { trimmed($0.folder).count < trimmed($1.folder).count })
    else { return nil }
    let folder = trimmed(deepest.folder)
    let relative =
      wanted == folder ? "" : String(wanted.dropFirst(folder == "/" ? 1 : folder.count + 1))
    let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
    guard let git = parts.firstIndex(of: ".git") else {
      return Owned(id: deepest.id, relative: relative.isEmpty ? nil : relative)
    }
    // `<root>/.git/worktrees/<name>/…`: the workroom checked out as worktree `name`.
    if git == 0, deepest.root == nil, parts.count > 3, parts[1] == "worktrees" {
      let name = String(parts[2])
      let workrooms = candidates.filter { $0.root.map(trimmed) == folder }
      let checkedOut = worktreeFolder(folder, name).map(trimmed)
      if let match = workrooms.first(where: { trimmed($0.folder) == checkedOut })
        ?? workrooms.first(where: { ($0.folder as NSString).lastPathComponent == name })
      {
        return Owned(id: match.id, relative: nil)
      }
    }
    return Owned(id: deepest.id, relative: nil)
  }

  /// Where a root's worktree `name` is checked out on this Mac: its `gitdir` file names the
  /// worktree's `.git`, whose folder it is. Nil when it can't be read.
  static func localWorktreeFolder(root: String, name: String) -> String? {
    let file = "\(root)/.git/worktrees/\(name)/gitdir"
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
    let gitFile = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard gitFile.hasPrefix("/") else { return nil }
    return (gitFile as NSString).deletingLastPathComponent
  }

  static func trimmed(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }
}
