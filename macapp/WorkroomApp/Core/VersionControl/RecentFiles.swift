import Foundation

/// The files opened lately in each workroom, newest first (#903): what Go to File lists before
/// anything is typed. A file counts however it opened in a file tab: from Files, from Changes, from
/// Go to File or from a terminal, since every one of them opens through `TerminalPanes`' openers,
/// which record it here.
///
/// Kept per workroom or project, by its target, and for a file of a standalone terminal's
/// repository by that repository's folder (`key(target:root:)`). Kept across launches with the
/// windows' state, in `session.json` (`SessionFile.recentFiles`), never in `UserDefaults`.
@MainActor
final class RecentFiles {
  static let shared = RecentFiles()

  /// How many files each workroom remembers.
  nonisolated static let limit = 20
  /// How many workrooms' lists are kept: a cap on what a session file can ask to restore.
  nonisolated static let workroomLimit = 200

  /// Each key's files, newest first.
  private var lists: [String: [String]] = [:]
  /// When each key was last added to, so the oldest go past `workroomLimit`. Lists loaded from
  /// the session count down from -1, before anything used this session.
  private var touched: [String: Int] = [:]
  private var clock = 0
  private var loaded = false
  /// Reads the saved lists, once, the first time any is asked for. A seam for tests.
  private let load: () -> [RecentFilesEntry]?
  /// Told when a list changes, so the session is saved.
  var didChange: () -> Void

  init(
    load: @escaping () -> [RecentFilesEntry]? = {
      SavedLayoutCoordinator.shared.savedRecentFiles()
    },
    didChange: @escaping () -> Void = { SavedLayoutCoordinator.shared.markDirty() }
  ) {
    self.load = load
    self.didChange = didChange
  }

  /// The key a file opened in `target` is remembered under: the repository folder it is relative
  /// to, when that isn't the target's own (a standalone terminal's repository), else the target.
  nonisolated static func key(target: TerminalTarget.ID, root: String?) -> String {
    if let root { return "repo|" + root }
    return "target|" + target.encoded
  }

  /// `key`'s files, newest first.
  func files(for key: String) -> [String] {
    loadIfNeeded()
    return lists[key] ?? []
  }

  /// `path` was opened under `key`: it goes to the front.
  func record(_ path: String, for key: String) {
    loadIfNeeded()
    var list = lists[key] ?? []
    if list.first == path { return }
    list.removeAll { $0 == path }
    list.insert(path, at: 0)
    if list.count > Self.limit { list.removeLast(list.count - Self.limit) }
    lists[key] = list
    clock += 1
    touched[key] = clock
    if lists.count > Self.workroomLimit,
      let oldest = touched.min(by: { $0.value < $1.value })?.key
    {
      lists[oldest] = nil
      touched[oldest] = nil
    }
    didChange()
  }

  /// Drop `key`'s files that `exists` no longer lists: deleted or renamed since.
  func prune(_ key: String, keeping exists: (String) -> Bool) {
    loadIfNeeded()
    guard let list = lists[key] else { return }
    let kept = list.filter(exists)
    guard kept.count != list.count else { return }
    lists[key] = kept.isEmpty ? nil : kept
    didChange()
  }

  /// What the session file keeps: the lists used most recently first, so a cap on load keeps
  /// those. The order changes only when a list is used, so an unchanged session writes nothing.
  func capture() -> [RecentFilesEntry]? {
    // Read first, so a save before anything asked for them keeps the lists saved last time.
    loadIfNeeded()
    guard !lists.isEmpty else { return nil }
    return lists.keys
      .sorted { (touched[$0] ?? .min, $1) > (touched[$1] ?? .min, $0) }
      .map { RecentFilesEntry(key: $0, files: lists[$0] ?? []) }
  }

  private func loadIfNeeded() {
    guard !loaded else { return }
    loaded = true
    // Saved newest first: each loaded list is older than the one before it, and older than any
    // used this session, so the cap drops the least recently used.
    for (index, entry) in (load() ?? []).prefix(Self.workroomLimit).enumerated()
    where !entry.files.isEmpty {
      lists[entry.key] = Array(entry.files.prefix(Self.limit))
      touched[entry.key] = -1 - index
    }
  }
}

/// One workroom's recent files as the session file keeps them (#903). Its field names are the
/// file's contract.
struct RecentFilesEntry: Codable, Hashable, Sendable {
  var key: String
  var files: [String]
}
