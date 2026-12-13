import Foundation
import WorkroomVCS

/// The Files tree's Move to Bin on this Mac (#902). It goes through the Trash (`Trashing`), not the
/// daemon, so Finder's Put Back restores the item and no permission prompt appears. Because it
/// bypasses the daemon, it applies the File service's containment rules itself: a
/// repository-relative path, never outside the root or through `.git`. The folder holding the item
/// is resolved through its links and must still be inside the root's real path; the item itself is
/// never followed, so a link goes to the Bin, not what it points at.
struct FilesBin {
  /// The repository root on this Mac.
  let root: String
  let trasher: Trashing

  func moveToBin(path: String) throws {
    try trasher.trash(contained(path))
  }

  /// The item's URL in its real folder, once the path is proved to stay in the root.
  private func contained(_ relative: String) throws -> URL {
    let parts = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard !relative.hasPrefix("/"), let leaf = parts.last, !parts.contains("..") else {
      throw FileServiceError.refused("outside the repository root")
    }
    guard !parts.contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }) else {
      throw FileServiceError.refused("inside .git")
    }
    guard parts.allSatisfy({ $0 != "." }) else {
      throw FileServiceError.refused("outside the repository root")
    }
    let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL
    let realFolder = realRoot.appendingPathComponent(parts.dropLast().joined(separator: "/"))
      .resolvingSymlinksInPath().standardizedFileURL
    // By component, so `/a/bc` is not inside `/a/b`.
    guard realFolder.pathComponents.starts(with: realRoot.pathComponents) else {
      throw FileServiceError.refused("outside the repository root")
    }
    let inside = realFolder.pathComponents.dropFirst(realRoot.pathComponents.count)
    guard !inside.contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }) else {
      throw FileServiceError.refused("inside .git")
    }
    let item = realFolder.appendingPathComponent(leaf)
    // `lstat`: the item itself, a link as a link.
    var info = stat()
    guard lstat(item.path, &info) == 0 else {
      throw FileServiceError.notFound(relative)
    }
    return item
  }
}
