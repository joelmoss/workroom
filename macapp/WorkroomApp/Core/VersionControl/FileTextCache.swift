import Foundation
import WorkroomVCS

/// The text of the files file tabs read lately (#895), so a tab switched back to, or the preview
/// tab pointed at a file again, shows it in its first frame rather than a blank one while the file
/// is read again. The read still happens, and replaces the text if the file changed.
///
/// It keeps the files read most recently, up to `byteBudget` of text, and lets the oldest go.
@MainActor
final class FileTextCache {
  /// A file as a viewer names it: on a remote host (`location`), or under `directory` here.
  struct Key: Hashable {
    let directory: String
    let path: String
    let location: RepositoryLocation?
  }

  static let shared = FileTextCache()

  /// The most text kept, in UTF-8 bytes. A file over it is not kept.
  let byteBudget: Int
  /// Oldest first.
  private var entries: [(key: Key, text: FileContentLoader.Text, bytes: Int)] = []
  private var bytes = 0

  init(byteBudget: Int = 64 * 1024 * 1024) {
    self.byteBudget = byteBudget
  }

  /// The file's text when it was last read, now the most recently used.
  func text(for key: Key) -> FileContentLoader.Text? {
    guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
    let entry = entries.remove(at: index)
    entries.append(entry)
    return entry.text
  }

  func store(_ text: FileContentLoader.Text, for key: Key) {
    remove(key)
    let size = text.content.utf8.count
    guard size <= byteBudget else { return }
    entries.append((key, text, size))
    bytes += size
    while bytes > byteBudget, !entries.isEmpty {
      bytes -= entries.removeFirst().bytes
    }
  }

  func remove(_ key: Key) {
    guard let index = entries.firstIndex(where: { $0.key == key }) else { return }
    bytes -= entries.remove(at: index).bytes
  }
}
