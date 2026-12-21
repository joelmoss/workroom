import AppKit
import Defaults
import EditorRules
import ImageIO
import SyntaxHighlighting
import TextEngine
import UniformTypeIdentifiers
import WorkroomVCS

/// The buffers of the files open in file tabs (#896): one per file per workroom, shared by every
/// tab, split and window that shows the file, with its dirty state, its undo history and its save.
///
/// A file tab's text view doesn't hold the file's text; its `FileDocument` does. Each view shows a
/// copy of it (its own storage, since each tab has its own zoom) and the document keeps the copies
/// the same: an edit in one view is applied to the document and mirrored into the others
/// (`TextView.applyMirroredEdit`). Undo is the document's, shared by its views.
///
/// It keeps every document with unsaved changes, every document a view shows, and the clean ones
/// used most recently up to `byteBudget`, so a tab switched back to shows its text in its first
/// frame, with its undo history, while the file is read again.
@MainActor
@Observable
final class FileDocuments {
  /// A file as a file tab names it: on a remote host (`location`), or under `directory` here.
  struct Key: Hashable {
    let directory: String
    let path: String
    let location: RepositoryLocation?
  }

  /// The app's buffers. Made at launch (`AppDelegate`), which starts the restore of the backups an
  /// earlier run left (#899) before any tab reads a file.
  static let shared: FileDocuments = {
    let documents = FileDocuments(backups: FileBackupStore.forCurrentEnvironment)
    if documents.backups != nil { LaunchBackups.start(documents) }
    documents.followAutoSaveSettings()
    return documents
  }()

  @ObservationIgnored let router: RepositoryRouter
  /// Clean documents no view shows, in UTF-16 units (two bytes of pixels count as one unit).
  @ObservationIgnored let byteBudget: Int
  /// Trees can cost many times their source. Keep a separate allowance for recently hidden
  /// files, including dirty ones, measured in UTF-16 units of the parsed snapshot.
  @ObservationIgnored let syntaxBudget: Int
  /// Where dirty buffers are backed up (#899); nil keeps no backups.
  @ObservationIgnored let backups: FileBackupStore?
  /// The longest a dirty buffer goes without a backup of its latest text.
  @ObservationIgnored let backupInterval: Duration
  /// The files with unsaved changes: what a tab strip reads for its dots. Observed, unlike the
  /// documents themselves, which a view's body makes as it first shows one.
  private(set) var dirtyKeys: Set<Key> = []
  @ObservationIgnored private var documents: [Key: FileDocument] = [:]
  /// Keys by last use, oldest first.
  @ObservationIgnored private var used: [Key] = []

  // MARK: Auto save (#931)

  /// When documents save without ⌘S: `shared` follows Settings ▸ Editor's Auto Save, tests set it
  /// themselves, and any other instance leaves it off.
  @ObservationIgnored var autoSave = FileAutoSave.off
  @ObservationIgnored private var autoSaveWatch: Task<Void, Never>?
  @ObservationIgnored private var windowObservers: [NSObjectProtocol] = []

  /// Keeps `autoSave` to the preferences, and saves on every window or app change for the modes
  /// that do.
  func followAutoSaveSettings() {
    autoSave = .current
    autoSaveWatch = Task { @MainActor [weak self] in
      for await _ in Defaults.updates([.editorAutoSave, .editorAutoSaveDelay], initial: false) {
        self?.autoSave = .current
      }
    }
    let center = NotificationCenter.default
    let names = [NSWindow.didResignMainNotification, NSApplication.didResignActiveNotification]
    windowObservers = names.map { name in
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.autoSaveAll(.windowChange) }
      }
    }
  }

  /// Auto saves every document that `trigger` saves in the current mode (`FileDocument.autoSave`).
  func autoSaveAll(_ trigger: FileAutoSave.Trigger) {
    for document in documents.values { document.autoSave(trigger) }
  }

  /// Whether the file's buffer has unsaved changes.
  func isDirty(_ key: Key) -> Bool { dirtyKeys.contains(key) }

  /// How many saves of each file have landed this run, kept after its buffer goes: what
  /// `workroom open --wait` reports as `saved` (#906).
  @ObservationIgnored private var saveCounts: [Key: Int] = [:]

  func saveCount(_ key: Key) -> Int { saveCounts[key] ?? 0 }

  fileprivate func noteSaved(_ key: Key) { saveCounts[key, default: 0] += 1 }

  fileprivate func setDirty(_ key: Key, _ dirty: Bool) {
    if dirty { dirtyKeys.insert(key) } else { dirtyKeys.remove(key) }
    #if DEBUG
      if dirty { UITestFixture.bufferDirtied(key) }
    #endif
  }

  /// The files whose buffers are changed or deleted on disk (#897), for their tabs' glyph and
  /// tooltip and the unsaved changes sheet. Observed, as `dirtyKeys` is.
  private(set) var diskStates: [Key: FileDocument.Disk] = [:]

  /// Posted, with the file's `Key` as its object, when a buffer's change on disk is settled or the
  /// buffer goes: its Compare tabs close (#897).
  static let compareEnded = Notification.Name("FileDocuments.compareEnded")

  fileprivate func setDisk(_ key: Key, _ disk: FileDocument.Disk, was: FileDocument.Disk) {
    diskStates[key] = disk == .inStep ? nil : disk
    if case .changed = was, !Self.isChanged(disk) {
      NotificationCenter.default.post(name: Self.compareEnded, object: key)
    }
  }

  private static func isChanged(_ disk: FileDocument.Disk) -> Bool {
    if case .changed = disk { true } else { false }
  }

  /// The file's document if one is open, without making one: what a Compare tab reads.
  func existingDocument(for key: Key) -> FileDocument? { documents[key] }

  init(
    router: RepositoryRouter = .shared, byteBudget: Int = 32 * 1024 * 1024,
    syntaxBudget: Int = 2 * 1024 * 1024,
    backups: FileBackupStore? = nil, backupInterval: Duration = .seconds(2)
  ) {
    self.router = router
    self.byteBudget = byteBudget
    self.syntaxBudget = syntaxBudget
    self.backups = backups
    self.backupInterval = backupInterval
  }

  // MARK: Backups (#899)

  /// The files an earlier run left backups of, as the backup folder lists them at launch.
  @ObservationIgnored private var backedUp: Task<Set<Key>, Never>?
  /// The restore of those backups. A buffer with one waits for it before its first read, so a tab
  /// the saved layout brings back shows its backed-up text, never the file's for a moment; every
  /// other buffer waits only for the folder's listing.
  @ObservationIgnored private var restoring: Task<[Key], Never>?

  /// How long a backup's workroom is looked for on disk: a folder on a network volume that doesn't
  /// answer keeps its backup for a later launch.
  nonisolated static let verdictTimeout: Duration = .seconds(5)

  /// Waits for the launch's restore of backups to begin every buffer it restores.
  func restoreSettled() async {
    _ = await restoring?.value
  }

  /// Whether the buffer must wait for a restore before its first read.
  func awaitsRestore(_ key: Key) async -> Bool {
    guard let backedUp, await backedUp.value.contains(key) else { return false }
    return true
  }

  /// Brings back the buffers backed up by an earlier run (#899). `verdict` says what becomes of
  /// each backup: restored, removed (its workroom is gone) or kept for a later launch. When it
  /// can't say at all (the workrooms never loaded), nothing is restored and nothing removed. The
  /// task's value is the restored buffers' keys, for their tabs; each restore finishes on its own,
  /// as its file is read.
  ///
  /// `verdict` runs off the main thread, under `verdictTimeout`: it may look for a folder on disk.
  @discardableResult
  func restoreBackups(
    verdict: @escaping () async -> (@Sendable (Key) -> FileBackupVerdict)?
  ) -> Task<[Key], Never> {
    guard let backups else { return Task { [] } }
    let loading = Task.detached { backups.load() }
    backedUp = Task { Set(await loading.value.compactMap(\.key)) }
    let task = Task {
      let found = await loading.value
      guard !found.isEmpty, let decide = await verdict() else { return [Key]() }
      var restored: [Key] = []
      for backup in found {
        guard let key = backup.key else { continue }
        switch await Self.decide(key, within: Self.verdictTimeout, decide) {
        case .keep: continue
        case .remove: backups.remove(key)
        case .restore:
          if self.document(for: key).beginRestore(backup) { restored.append(key) }
        }
      }
      return restored
    }
    restoring = task
    return task
  }

  /// `decide`'s verdict on `key`, on a thread of its own; `.keep` when it doesn't answer in time.
  nonisolated private static func decide(
    _ key: Key, within limit: Duration, _ decide: @escaping @Sendable (Key) -> FileBackupVerdict
  ) async -> FileBackupVerdict {
    let answered = AnsweredOnce()
    return await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        let verdict = decide(key)
        if answered.claim() { continuation.resume(returning: verdict) }
      }
      Task.detached {
        try? await Task.sleep(for: limit)
        if answered.claim() { continuation.resume(returning: .keep) }
      }
    }
  }

  /// The first of two racers to claim it answers.
  private final class AnsweredOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
      lock.withLock {
        defer { claimed = true }
        return !claimed
      }
    }
  }

  /// Writes every dirty buffer's backup now and waits for it: before a quit that counts on them
  /// (ADR 0090). False when one couldn't be written.
  func flushBackups() -> Bool {
    guard let backups else { return true }
    for document in documents.values where document.isDirty { document.backUpNow() }
    return backups.flush()
  }

  /// The file's document, made (and not yet read) the first time it is asked for.
  func document(for key: Key) -> FileDocument {
    touch(key)
    if let document = documents[key] { return document }
    let document = FileDocument(key: key, owner: self)
    documents[key] = document
    watch(key)
    evict()
    return document
  }

  // MARK: Watching (#897)

  /// The folder a document's file is in, as its watch covers it: a working tree here or on a host.
  struct Watched: Hashable {
    let directory: String
    let location: RepositoryLocation?

    init(_ key: Key) {
      directory = key.directory
      location = key.location
    }
  }

  /// One watch per folder that has a document, in any window, selected or not: a change on disk
  /// reaches every buffer of the file. It goes with the folder's last document.
  @ObservationIgnored private var watches: [Watched: (watcher: HostFileWatcher, root: WatchRoot)] =
    [:]

  /// The real path the watch resolved its folder to, from the watch's own task: what its changed
  /// paths start with.
  final class WatchRoot: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String?
    var current: String? { lock.withLock { path } }
    func set(_ path: String?) { lock.withLock { self.path = path } }
  }

  private func watch(_ key: Key) {
    let watched = Watched(key)
    guard watches[watched] == nil else { return }
    // A followed folder can be the home folder or a volume's root, whose churn never rests: its
    // buffers are checked as their tabs show instead (#807 review, finding 3).
    if key.location == nil,
      HostFileWatcher.isTooBroadToWatch(
        (key.directory as NSString).standardizingPath, home: NSHomeDirectory())
    {
      return
    }
    let root = WatchRoot()
    let location = key.location
    let watcher = HostFileWatcher(
      router: router,
      // What a buffer can show: never a change inside `.git` alone.
      admit: { paths, overflow in
        overflow || paths.isEmpty || paths.contains { !Self.isGitMetadata($0) }
      },
      resolveLocation: { path in
        let resolved: RepositoryLocation? =
          if let location { location } else { await GitRepositoryProbe.localLocation(path) }
        root.set(resolved?.path)
        return resolved
      },
      localFallback: location == nil,
      onChange: { [weak self] paths, overflow in
        self?.diskChanged(in: watched, root: root.current, paths: paths, overflow: overflow)
      })
    watcher.start(path: location?.path ?? key.directory)
    watches[watched] = (watcher, root)
  }

  /// Stops the folder's watch once no document is left in it.
  private func unwatchIfUnused(_ key: Key) {
    let watched = Watched(key)
    guard !documents.keys.contains(where: { Watched($0) == watched }) else { return }
    watches.removeValue(forKey: watched)?.watcher.stop()
  }

  private func diskChanged(in watched: Watched, root: String?, paths: [String], overflow: Bool) {
    for document in documents.values where Watched(document.key) == watched {
      guard overflow || paths.isEmpty || Self.touches(paths, document.key.path, root: root)
      else { continue }
      Task { await document.checkDisk() }
    }
  }

  /// Whether a change to `paths` may change the file at `relative`: the file itself, or a folder
  /// it is in (removed, say), under `root`. With no root known yet, a path that ends with the
  /// file's is enough; a check that finds nothing changed costs one read.
  nonisolated static func touches(_ paths: [String], _ relative: String, root: String?) -> Bool {
    let suffix = "/" + relative
    return paths.contains { path in
      if path.hasSuffix(suffix) { return true }
      guard let root else { return false }
      if path == root { return true }
      guard path.hasPrefix(root + "/") else { return false }
      return relative.hasPrefix(path.dropFirst(root.count + 1) + "/")
    }
  }

  nonisolated static func isGitMetadata(_ path: String) -> Bool {
    path.hasSuffix("/.git") || path.contains("/.git/")
  }

  /// The file's document, if there is one: no read starts.
  func existing(_ key: Key) -> FileDocument? { documents[key] }

  /// Every document with unsaved changes.
  var dirty: [FileDocument] { documents.values.filter(\.isDirty) }

  /// The documents with unsaved changes to files of the working copy at `directory` on
  /// `location`'s host (nil: this Mac), by path: what the commit sheet warns of (#898). Reads
  /// `dirtyKeys`, so a view that shows them redraws as they change.
  func dirty(in directory: String, location: RepositoryLocation?) -> [FileDocument] {
    dirtyKeys.filter { $0.directory == directory && $0.location == location }
      .compactMap { documents[$0] }
      .sorted { $0.key.path < $1.key.path }
  }

  /// Forgets the document and its changes: Don't Save, when its last tab closes.
  func discard(_ key: Key) {
    guard let document = documents.removeValue(forKey: key) else { return }
    setDirty(key, false)
    backups?.remove(key)
    if diskStates.removeValue(forKey: key) != nil {
      NotificationCenter.default.post(name: Self.compareEnded, object: key)
    }
    document.close()
    used.removeAll { $0 == key }
    unwatchIfUnused(key)
  }

  // MARK: Renamed and deleted from the Files tree (#902)

  /// Whether `path` is the item at `item`, or inside it when it is a folder.
  nonisolated static func path(_ path: String, isAtOrUnder item: String) -> Bool {
    path == item || path.hasPrefix(item + "/")
  }

  /// The buffers of the item at `path` in the folder `directory` on `location`'s host (nil: this
  /// Mac): the file's, or every file's in the folder. Matched by where each file is on its host,
  /// not by the folder it was opened under, so a file opened from a subfolder's tree is found from
  /// its parent's too (#902).
  func keys(at path: String, in directory: String, location: RepositoryLocation?) -> [Key] {
    let (item, host) = (Key.join(directory, path), Key.host(of: location))
    return documents.keys.filter {
      $0.host == host && Self.path($0.absolutePath, isAtOrUnder: item)
    }
    .sorted { $0.absolutePath < $1.absolutePath }
  }

  /// The item at `old` was renamed to `new` (#902): each of its buffers moves to its new path with
  /// its text, unsaved changes, undo history and backup, so nothing typed is lost. A buffer already
  /// open at a new path (one deleted on disk, say) is a file the rename replaced nothing of: a
  /// clean one is let go for the moved one, a dirty one stays and the moved one keeps its old path.
  /// Returns each buffer's old and new key.
  @discardableResult
  func move(from old: String, to new: String, in directory: String, location: RepositoryLocation?)
    -> [(from: Key, to: Key)]
  {
    let (oldItem, newItem) = (Key.join(directory, old), Key.join(directory, new))
    var movedKeys: [(from: Key, to: Key)] = []
    defer {
      // A buffer whose folder moved is watched there now (Codex on #945).
      for (from, to) in movedKeys {
        watch(to)
        unwatchIfUnused(from)
      }
    }
    for key in keys(at: old, in: directory, location: location) {
      guard let moved = key.moved(from: oldItem, to: newItem) else { continue }
      if documents[moved] != nil {
        guard !isDirty(moved) else { continue }
        discard(moved)
      }
      guard let document = documents.removeValue(forKey: key) else { continue }
      let dirty = isDirty(key)
      setDirty(key, false)
      backups?.remove(key)
      if let disk = diskStates.removeValue(forKey: key) {
        diskStates[moved] = disk
        // A Compare tab names the old path.
        NotificationCenter.default.post(name: Self.compareEnded, object: key)
      }
      used = used.map { $0 == key ? moved : $0 }
      if let saves = saveCounts.removeValue(forKey: key) { saveCounts[moved] = saves }
      documents[moved] = document
      document.moved(to: moved)
      movedKeys.append((key, moved))
      if dirty {
        setDirty(moved, true)
        document.backUpNow()
      }
      Task { await document.checkDisk() }
    }
    return movedKeys
  }

  private func touch(_ key: Key) {
    used.removeAll { $0 == key }
    used.append(key)
  }

  /// Keep the most recent clean buffers and, independently, the most recent trees that fit.
  /// An oversized tree shouldn't displace all the smaller files when its tab goes away.
  func evict() {
    var kept = 0
    var remaining = syntaxBudget
    for key in used.reversed() {
      guard let document = documents[key], !document.hasViews else { continue }
      if document.isEvictable {
        kept += document.length
        if let image = document.image { kept += image.bytesPerRow * image.height / 2 }
        if kept > byteBudget {
          documents[key] = nil
          used.removeAll { $0 == key }
          document.close()
          diskStates[key] = nil  // a clean buffer of a deleted file
          unwatchIfUnused(key)
          continue
        }
      }
      // During a typing pause the old tree is still held for incremental parsing, even
      // after a deletion that left the buffer itself much smaller.
      if let seed = document.parseSeed {
        if seed.utf16Length > remaining {
          document.releaseSyntax()
        } else {
          remaining -= seed.utf16Length
        }
      }
    }
  }
}

extension FileDocuments.Key {
  /// `path` under `directory`, as one path on the host.
  nonisolated static func join(_ directory: String, _ path: String) -> String {
    if path.isEmpty { return directory }
    return directory.hasSuffix("/") ? directory + path : directory + "/" + path
  }

  /// Where the file is on its host.
  nonisolated var absolutePath: String { Self.join(directory, path) }

  /// The host the file is on; nil for this Mac.
  nonisolated var host: UUID? { Self.host(of: location) }

  /// The host `location` is on; nil for this Mac.
  nonisolated static func host(of location: RepositoryLocation?) -> UUID? {
    guard case .remote(let id) = location?.host else { return nil }
    return id
  }

  /// This key once the item at `oldItem` (a path on its host) is at `newItem`, or nil when the file
  /// isn't in it. The folder it is relative to moves too when the rename takes it along.
  nonisolated func moved(from oldItem: String, to newItem: String) -> Self? {
    func rebased(_ path: String) -> String? {
      guard FileDocuments.path(path, isAtOrUnder: oldItem) else { return nil }
      return newItem + path.dropFirst(oldItem.count)
    }
    if let movedDirectory = rebased(directory) {
      // A file opened by path on a host names its folder in its location too.
      var movedLocation = location
      if let host, location?.path == directory {
        movedLocation = try? RepositoryLocation.remote(host: host, path: movedDirectory)
      }
      return Self(directory: movedDirectory, path: path, location: movedLocation)
    }
    guard let movedFile = rebased(absolutePath) else { return nil }
    let prefix = directory.hasSuffix("/") ? directory : directory + "/"
    guard movedFile.hasPrefix(prefix) else { return nil }
    return Self(
      directory: directory, path: String(movedFile.dropFirst(prefix.count)), location: location)
  }

  /// The file a file tab of `target` shows: under the descriptor's own root when it has one (a
  /// followed folder's file, #809), otherwise the target's, on the target's host.
  init(file descriptor: FileDescriptor, in target: TerminalTarget) {
    if descriptor.byPath, let folder = descriptor.root {
      // A file opened by path (#906) is on the target's machine, in its own folder there: read
      // and saved with that folder as its root, so `.git/` is no part of the path it is judged by.
      self.init(
        directory: folder, path: descriptor.path,
        location: target.remoteHost.flatMap {
          try? RepositoryLocation.remote(host: $0, path: folder)
        })
      return
    }
    self.init(
      directory: descriptor.root ?? target.path, path: descriptor.path,
      location: descriptor.root == nil ? target.remoteLocation : nil)
  }

  /// The buffer a diff tab of `target` is of: Compare's (#897).
  init(diff descriptor: DiffDescriptor, in target: TerminalTarget) {
    self.init(
      directory: descriptor.repositoryRoot ?? target.path, path: descriptor.path,
      location: descriptor.repositoryRoot == nil ? target.remoteLocation : nil)
  }
}

/// Why a save failed, as its banner says it.
enum FileSaveFailure: Error, Equatable {
  /// The file's remote host isn't connected: the save failed at once, without trying it.
  case hostOffline
  /// The host's daemon predates the File service's `write`.
  case hostTooOld
  case failed(String)

  var message: String {
    switch self {
    case .hostOffline: "Couldn't save: host is offline"
    case .hostTooOld: "Couldn't save: the host's Workroom is too old to save files"
    case .failed(let reason): "Couldn't save: \(reason)"
    }
  }

  init(_ error: Error) {
    switch error {
    case let failure as FileSaveFailure: self = failure
    case FileServiceError.writeUnsupported: self = .hostTooOld
    case FileServiceError.createUnsupported:
      self = .failed("the host's Workroom is too old to create a file that was deleted")
    case RepositoryRoutingError.unavailable(_): self = .hostOffline
    case let error as LocalizedError:
      self = .failed(error.errorDescription ?? "\(error)")
    default: self = .failed("\(error)")
    }
  }
}

/// A view showing a document: told when the document changes beyond an edit it mirrors.
@MainActor
protocol FileDocumentView: AnyObject {
  /// The document's whole text was replaced: read again from disk while clean.
  func documentDidReplaceText(_ document: FileDocument)
  /// The document's parse changed: a new one, or nil while an edit waits to be parsed again.
  func documentDidChangeSyntax(_ document: FileDocument)
}

/// One file's buffer (`FileDocuments`).
@MainActor
@Observable
final class FileDocument {
  enum Status: Equatable {
    case loading
    case ready
    case binary
    case tooLarge
    case failed(String)
  }

  /// Changed only when its file is renamed from the Files tree (#902, `FileDocuments.move`).
  private(set) var key: FileDocuments.Key
  /// The read: its text, or why there is none. An empty file is an empty text.
  private(set) var status: Status = .loading
  /// Bumped by every change to the text, an edit or a read that replaced it.
  private(set) var revision = 0
  /// Bumped by every edit (typed, pasted, undone or redone, in any of its views), and not by a
  /// read: what turns a preview tab into a normal one.
  private(set) var edits = 0
  /// Whether the text differs from what was last loaded or saved.
  private(set) var isDirty = false
  /// Whether Workroom will write the file, and if not why.
  private(set) var access: FileAccess = .writable
  /// A save is under way. Typing goes on meanwhile.
  private(set) var isSaving = false
  /// The pane shows activity only for writes slow enough to notice.
  private(set) var showsSaving = false
  /// A **new file** (#906): opened by `workroom open` at a path that doesn't exist yet, in a folder
  /// that does. It starts empty and clean, its first save creates the file (even while clean), and
  /// closing it unsaved creates nothing. False once a save, or someone else, creates it.
  private(set) var isNewFile = false
  /// Whether a save has something to do: changes, or a file to create, because it was deleted on
  /// disk (#897) or is new (#906), even while the buffer is clean, or an auto save left lines the
  /// save rules would change (#931). File ▸ Save's precondition.
  var hasSomethingToSave: Bool {
    isDirty || disk == .deleted || isNewFile || sparedRevision == revision
  }
  /// The revision an auto save wrote with the caret lines spared from the save rules (#931): ⌘S
  /// saves it again with the rules in full while the buffer still holds it.
  private(set) var sparedRevision: Int?
  /// Why the last save failed; nil once one succeeds. Each of the document's tabs shows it.
  private(set) var saveFailure: FileSaveFailure?
  /// Set when a save found the file changed on disk since it was loaded: the hash of what is there
  /// now, which an overwrite sends back.
  private(set) var conflict: String?
  /// The grammar that colours it, from its path or else its shebang; nil leaves it plain.
  private(set) var grammar: GrammarID?
  /// A close is asking about it or saving it for one (`FileCloseGuard`). It shows its own "changed
  /// on disk" question, so its tabs don't show theirs, and auto save holds off meanwhile (#931).
  var isClosing = false
  /// The person chose to drop its changes for a flow that discards it later, once it succeeds (a
  /// delete): auto save holds off until it goes, or until it is edited again (#931).
  var isDiscardChosen = false
  /// How the file on disk stands against the buffer (#897): what its tabs' banners show.
  private(set) var disk: Disk = .inStep {
    didSet {
      guard disk != oldValue else { return }
      owner?.setDisk(key, disk, was: oldValue)
      // A backup says whether the file was deleted.
      if disk == .deleted || oldValue == .deleted { backupChanged() }
    }
  }
  /// The file's text on disk while it is changed on disk and is text: what Compare shows on its
  /// left, and what Reload takes. Nil for a file that became binary or too large.
  private(set) var diskText: String?
  /// What the workroom's `.editorconfig` files say of the file (#900, ADR 0091): read when the
  /// buffer opens and again on every save.
  private(set) var editorConfig: EditorConfigProperties = .none
  /// The indentation the file's lines showed when it opened (#900); nil when they showed too few
  /// indented lines to tell.
  private(set) var detectedIndent: DetectedIndent?

  /// How a buffer's file on disk stands against it.
  enum Disk: Hashable {
    /// As the buffer last loaded or saved it, or a clean buffer that took what is there now.
    case inStep
    /// Changed since the buffer loaded it, while the buffer is dirty: the hash of what is there
    /// now, nil when the file became too large to read.
    case changed(String?)
    /// Deleted: the buffer keeps its text, and a save creates the file again.
    case deleted
  }

  /// The file's picture when its bytes are an image ImageIO decodes, not text (#1017). Only with
  /// status `.binary`: a read-only buffer with no text to edit or save. Nil otherwise.
  private(set) var image: CGImage?
  /// A file's panes share decoded pixels, but each has its own size, scroll position and zoom.
  private(set) var imageControls: [UUID: ImageViewControls] = [:]

  func attachImage(in tab: UUID, controls: ImageViewControls) {
    imageControls[tab] = controls
  }

  func detachImage(in tab: UUID, controls: ImageViewControls) {
    guard imageControls[tab] === controls else { return }
    imageControls[tab] = nil
    owner?.evict()
  }

  /// The text. Only `edit` and a read change it.
  @ObservationIgnored private(set) var text = NSMutableString()
  /// The text as last loaded or saved: what `isDirty` compares with.
  @ObservationIgnored private var savedText: NSString = ""
  /// Only these UTF-16 ranges can differ from the saved text. While lengths differ,
  /// one span separates the matching prefix and suffix. Nil means no proof.
  @ObservationIgnored private var editedSpans: [NSRange]?
  /// The hash of the bytes on disk as last loaded or saved: a save's guard.
  @ObservationIgnored private(set) var savedSHA256 = FileContents.sha256(of: Data())
  /// The file's permission bits as last loaded or saved: what a deleted file gets back (#897).
  @ObservationIgnored private var savedMode: UInt32?
  /// A UTF-8 byte order mark the file starts with. The text leaves it out; a save puts it back.
  @ObservationIgnored private var byteOrderMark = false
  /// The current parse, nil while an edit waits to be parsed again.
  @ObservationIgnored private(set) var syntax: SyntaxDocument?
  /// The parser derives its own change from the two snapshots. It can reuse this tree even
  /// when bracket matching can no longer map the old strings and comments to current offsets.
  @ObservationIgnored private(set) var parseSeed: SyntaxDocument?
  /// Oldest first, each range in the text as it then was. Nil if any edit wasn't tracked.
  @ObservationIgnored private var editsSinceParse: [(range: NSRange, length: Int)]?
  @ObservationIgnored private(set) var parse: Task<Void, Never>?
  @ObservationIgnored private var reading: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  @ObservationIgnored private var writingRevision: Int?
  @ObservationIgnored private var pendingSave: TextSnapshot?
  /// The caret offsets whose lines the pending save's rules spare (#931); nil applies the rules
  /// everywhere.
  @ObservationIgnored private var pendingCarets: [Int]?
  /// After Delay's timer (#931): one per burst of typing, which sleeps until the last edit's wait
  /// runs out.
  @ObservationIgnored private var autoSaving: Task<Void, Never>?
  @ObservationIgnored private var lastEdit = ContinuousClock.now
  /// The write under way spares caret lines from the save rules (#931).
  @ObservationIgnored private var writingCarets = false
  /// ⌘S came during that write: a save with the rules in full follows it, of the text it leaves.
  @ObservationIgnored private var fullSaveFollows = false
  /// Bumped by each save that lands: a read begun before one is stale.
  @ObservationIgnored private var saves = 0
  @ObservationIgnored private var hasRead = false
  /// Whether an `.editorconfig` read has reached the workroom, and the first such read under way.
  @ObservationIgnored private var hasReadEditorConfig = false
  @ObservationIgnored private var readingEditorConfig: Task<Void, Never>?
  /// What a file changed on disk holds, for Reload.
  @ObservationIgnored private var diskContents: PreparedFile?
  /// The hash Keep Mine chose to replace: the next save's guard, until the file changes again.
  @ObservationIgnored private var keptOver: String?
  /// Keep Mine was chosen over a file too large to read, whose hash is unknown (#897).
  @ObservationIgnored private var keptOverUnread = false
  /// A check of the disk under way, and whether another was asked for while it ran.
  @ObservationIgnored private var checking: Task<Void, Never>?
  @ObservationIgnored private var checkAgain = false
  /// A check found a save under way: it runs again once the save lands.
  @ObservationIgnored private var checkAfterSave = false
  /// A reload from disk is being applied: its edit isn't the user's.
  @ObservationIgnored private var isReloading = false
  /// Restored from a backup whose file had changed or couldn't be read (#899): the text it was
  /// edited from is unknown, so it is dirty until saved, whatever it holds.
  @ObservationIgnored private var savedTextUnknown = false
  /// The backup waiting to be written: the first change after the last one starts it.
  @ObservationIgnored private var backingUp: Task<Void, Never>?
  /// A backup of this buffer may be on disk: what a clean buffer has to remove.
  @ObservationIgnored private var hasBackup = false
  /// The restore of a backup, from launch.
  @ObservationIgnored private var restoringBackup: Task<Void, Never>?
  /// Bumped as each write starts, after the save rules' edits. Even a failed write can
  /// produce a new conflict that a pending Reload mustn't dismiss.
  @ObservationIgnored private(set) var writesStarted = 0
  /// Whether the file's indentation has been looked for: once, when it opens.
  @ObservationIgnored private var hasDetectedIndent = false
  /// One history for every view of the document.
  @ObservationIgnored let undoManager = CEUndoManager()
  @ObservationIgnored private var views: [Attached] = []
  @ObservationIgnored private weak var owner: FileDocuments?

  private struct Attached {
    weak var textView: TextView?
    weak var listener: (any FileDocumentView)?
  }

  /// Learn the cost of copying and incrementally parsing this buffer, not the much
  /// more expensive first parse. Group rapid edits when a parse would barely finish
  /// before the next key. A pause returns to the single-edit delay.
  struct ParsePacing {
    private var cost: Duration?
    private var lastEdit: ContinuousClock.Instant?

    mutating func record(_ elapsed: Duration) {
      cost = cost.map { ($0 + elapsed) / 2 } ?? elapsed
    }

    mutating func delay(length: Int, at now: ContinuousClock.Instant) -> Duration {
      defer { lastEdit = now }
      // Until a parse finishes, use the constant-time UTF-16 length. Cap the delay
      // for an isolated edit, not the estimated work that follows it.
      let estimate = cost ?? .milliseconds(length / 20_000)
      let pause = min(.milliseconds(100), max(.milliseconds(32), estimate + estimate / 4))
      guard let lastEdit else { return pause }
      let gap = now - lastEdit
      // Even at a moderate pace, avoid starting work the next key would cancel.
      // Treat a longer break as a fresh edit regardless of a slow sample.
      let burst: Duration = estimate >= .milliseconds(20) ? .milliseconds(150) : .milliseconds(85)
      let window = min(.milliseconds(300), max(burst, pause + estimate))
      if gap < window {
        return max(pause, gap + .milliseconds(20))
      }
      return pause
    }
  }

  @ObservationIgnored private var pacing = ParsePacing()
  @ObservationIgnored private(set) var reparseDelay = Duration.zero
  /// The largest file read: `FileContentLoader.maxBytes`, the File service's ceiling.
  static let maxBytes = FileContentLoader.maxBytes
  nonisolated static let byteOrderMarkBytes = Data([0xEF, 0xBB, 0xBF])

  init(key: FileDocuments.Key, owner: FileDocuments?) {
    self.key = key
    self.owner = owner
  }

  /// The text's length in UTF-16 units.
  var length: Int { text.length }
  /// A clean buffer already has an immutable copy. Reuse it for the editor and Find instead
  /// of bridging the mutable text for each one on open.
  var snapshot: String { (isDirty || savedTextUnknown ? text : savedText) as String }
  /// Whether typing may change it.
  var isEditable: Bool { status == .ready && access == .writable }
  /// Whether `FileDocuments` may let it go: clean, no view showing it, no save running.
  var isEvictable: Bool { !isDirty && !isSaving && !hasViews }
  fileprivate var hasViews: Bool { !imageControls.isEmpty || views.contains { $0.textView != nil } }

  // MARK: Reading

  /// Reads the file, the first time, and checks it again each time a tab shows it (`checkDisk`).
  /// Returns once the read is done; a read already running is waited for, not repeated.
  func read() async {
    // A backup of this buffer may be about to be restored (#899).
    if !hasRead, reading == nil, let owner, await owner.awaitsRestore(key) {
      await owner.restoreSettled()
    }
    if hasRead {
      await checkDisk()
      return
    }
    if let reading {
      await reading.value
      return
    }
    let task = Task { await self.performRead() }
    reading = task
    await task.value
    reading = nil
  }

  /// Where `key`'s file is: its host's location, or the local checkout `directory` is in, resolved
  /// off the main actor under a timeout.
  static func location(of key: FileDocuments.Key) async throws -> RepositoryLocation {
    if let location = key.location { return location }
    guard let location = await GitRepositoryProbe.localLocation(key.directory) else {
      throw FileSaveFailure.failed("the workroom's folder couldn't be found")
    }
    return location
  }

  struct DecodedText: Sendable {
    let text: String
    let byteOrderMark: Bool
    let roundTrips: Bool
  }

  /// Copy the UTF-16 buffer at the instant of the request. Converting it to a Swift string can
  /// take a frame on its own. Only the immutable copy crosses actors, never the mutable original.
  private struct TextSnapshot: @unchecked Sendable {
    let revision: Int
    let text: NSString

    @MainActor init(_ document: FileDocument) {
      revision = document.revision
      text = document.text.copy() as! NSString
    }

    /// JSONEncoder walks a bridged UTF-16 string one scalar at a time. Decode contiguous
    /// units in bulk on the backup queue. ASCII already bridges cheaply.
    var backupText: String {
      withExtendedLifetime(text) {
        guard let units = CFStringGetCharactersPtr(text) else { return text as String }
        return String(
          decoding: UnsafeBufferPointer(start: units, count: text.length), as: UTF16.self)
      }
    }

    func compared(to disk: String) async -> DiskChange {
      await Task.detached(priority: .userInitiated) {
        let (range, replacement) = FileDocument.difference(from: text, to: disk as NSString)
        return DiskChange(revision: revision, range: range, replacement: replacement)
      }.value
    }
  }

  fileprivate struct DiskChange: Sendable {
    let revision: Int
    let range: NSRange
    let replacement: String

    var isEmpty: Bool { range.length == 0 && replacement.isEmpty }
  }

  /// The immutable result of a read. Decode, check the encoding and sample indentation together,
  /// before returning to the main actor. A later Reload can reuse the same decoded text.
  struct PreparedFile: Sendable {
    let contents: FileContents
    let decoded: DecodedText?
    let indent: DetectedIndent?
    /// The decoded picture, for bytes that are not text but are an image.
    let image: DecodedImage?
    /// The file may stay behind a Reload banner while the user keeps typing.
    fileprivate var change: DiskChange?

    nonisolated init(_ contents: FileContents, detectIndent: Bool) {
      self.contents = contents
      decoded = FileDocument.decode(contents.data)
      indent = detectIndent ? decoded.flatMap { IndentDetection.detect($0.text) } : nil
      image = decoded == nil ? DecodedImage(contents.data) : nil
    }
  }

  /// A fully decoded image, upright as its EXIF orientation says. `CGImage` is immutable.
  struct DecodedImage: @unchecked Sendable {
    let cgImage: CGImage
    /// The most pixels decoded, so a small file can't claim gigabytes of memory (256 MP).
    nonisolated static let maxPixels = 256 * 1024 * 1024

    nonisolated static func longestSide(of source: CGImageSource) -> Int? {
      guard let identifier = CGImageSourceGetType(source),
        let type = UTType(identifier as String), type.conforms(to: .image),
        CGImageSourceGetCount(source) > 0,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        width > 0, height > 0, width <= maxPixels / height
      else { return nil }
      return max(width, height)
    }

    nonisolated init?(_ data: Data) {
      guard data.count <= FileContentLoader.maxBytes,
        let source = CGImageSourceCreateWithData(data as CFData, nil),
        let side = Self.longestSide(of: source)
      else { return nil }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
      else { return nil }
      cgImage = image
    }
  }

  func prepare(_ contents: FileContents) async -> PreparedFile {
    let detect = !hasDetectedIndent
    return await Task.detached(priority: .userInitiated) {
      PreparedFile(contents, detectIndent: detect)
    }.value
  }

  private enum ReadOutcome {
    case success(PreparedFile)
    case unchanged(hash: String, mode: UInt32?, access: FileAccess)
    case failure(Error)
  }

  /// The file's bytes as they are now, or why there are none. The first read that reaches the
  /// file reads its `.editorconfig` too, and each one after until that read does: a tab restored
  /// while its host was offline gets it once the host is back, not at its next save.
  private func readFile(knownHash: String? = nil) async -> ReadOutcome {
    do {
      let location = try await Self.location(of: key)
      let files = try await (owner?.router ?? .shared).files(for: location)
      let contents: FileContents
      if let knownHash {
        switch try await files.checkContents(
          path: key.path, maxBytes: Self.maxBytes, knownSHA256: knownHash)
        {
        case .unchanged(let mode, let access):
          startEditorConfigRead()
          return .unchanged(hash: knownHash, mode: mode, access: access)
        case .changed(let file): contents = file
        }
      } else {
        contents = try await files.readContents(path: key.path, maxBytes: Self.maxBytes)
      }
      startEditorConfigRead()
      return .success(await prepare(contents))
    } catch {
      return .failure(error)
    }
  }

  private func startEditorConfigRead() {
    if !hasReadEditorConfig, readingEditorConfig == nil {
      readingEditorConfig = Task {
        await readEditorConfig()
        readingEditorConfig = nil
      }
    }
  }

  /// Makes the buffer a new file (#906): empty, clean and ready to type in, with no read of a file
  /// that isn't there. A buffer that has read a file already is left as it is: the file exists.
  func startAsNewFile() {
    guard !hasRead || status != .ready else { return }
    reading?.cancel()
    reading = nil
    isNewFile = true
    hasRead = true
    grammar = SyntaxLanguage.grammar(forPath: key.path, firstLine: nil)
    savedText = ""
    savedTextUnknown = false
    savedSHA256 = FileContents.sha256(of: Data())
    savedMode = nil
    setAccess(.writable)
    status = .ready
    replaceText(with: "")
    updateDirty()
  }

  private func performRead() async {
    guard !isDirty, !isSaving, !isNewFile else { return }
    let started = (revision: revision, saves: saves)
    let outcome = await readFile()
    // Typed into, or saved, while it was read, even if since saved clean again: what is on
    // screen wins, and the bytes read may predate the save.
    guard !Task.isCancelled, !isDirty, !isSaving, revision == started.revision,
      saves == started.saves
    else { return }
    switch outcome {
    case .failure(FileServiceError.tooLarge): setStatus(.tooLarge)
    case .failure: if !hasRead || status != .ready { setStatus(.failed("File unavailable")) }
    case .success(let contents): apply(contents)
    case .unchanged: return  // Only checks send a hash.
    }
    hasRead = true
  }

  /// Reads the `.editorconfig` files that apply to the file again (#900). When they can't be
  /// reached, those last read still apply. Not `connecting`, an offline host isn't connected
  /// first: a save fails at once instead (ADR 0088).
  func readEditorConfig(connecting: Bool = true) async {
    guard
      let properties = await EditorConfigReader.properties(
        for: key, router: owner?.router ?? .shared, connecting: connecting, previous: editorConfig)
    else { return }
    hasReadEditorConfig = true
    if properties != editorConfig { editorConfig = properties }
  }

  private func setStatus(_ status: Status) {
    guard self.status != status else { return }
    self.status = status
    if status != .binary { image = nil }
    guard status != .ready else { return }
    // A placeholder holds no text, so there is nothing left to save: a dirty buffer reloaded onto
    // a file now binary or too large is clean (#897).
    savedText = ""
    // And no bytes it stands for: the file coming back as it was is a change to take, not one
    // to skip. A binary file's own hash is set after this, by `apply`.
    savedSHA256 = ""
    replaceText(with: "")
    updateDirty()
  }

  /// Tests show a buffer synchronously without a file service.
  func apply(_ contents: FileContents) {
    apply(PreparedFile(contents, detectIndent: !hasDetectedIndent))
  }

  /// Takes a read's text, or why it has none.
  ///
  /// A disk check or banner reload brings the change against the current revision (#897).
  /// Apply it as one undoable edit so every view keeps its selections and scroll.
  func apply(_ file: PreparedFile) {
    if let change = file.change, change.revision != revision { return }
    let contents = file.contents
    guard let decoded = file.decoded else {
      setStatus(contents.data.count > Self.maxBytes ? .tooLarge : .binary)
      savedSHA256 = contents.sha256
      if status == .binary, image !== file.image?.cgImage { image = file.image?.cgImage }
      return
    }
    if image != nil { image = nil }
    savedSHA256 = contents.sha256
    if let mode = contents.mode { savedMode = mode }
    byteOrderMark = decoded.byteOrderMark
    setAccess(decoded.roundTrips ? contents.access : .readOnly(.notUTF8))
    if grammar == nil || status != .ready {
      grammar = SyntaxLanguage.grammar(
        forPath: key.path, firstLine: FileContentLoader.shebang(of: decoded.text))
    }
    let shown = status == .ready
    let unchanged = shown && (file.change?.isEmpty ?? text.isEqual(to: decoded.text))
    status = .ready
    savedText = decoded.text as NSString
    savedTextUnknown = false
    if unchanged {
      updateDirty(confirmedRevision: revision)
    } else if shown, let change = file.change {
      replace(in: change.range, with: change.replacement, fromDisk: true, source: decoded.text)
    } else {
      replaceText(with: decoded.text, indent: file.indent)
    }
  }

  private func setAccess(_ access: FileAccess) {
    guard access != self.access else { return }
    self.access = access
    for view in views { view.textView?.isEditable = isEditable }
  }

  /// Record one replacement in the buffer's history, whether or not a view is open.
  private func replace(
    in range: NSRange, with replacement: String, fromDisk: Bool, source: String? = nil
  ) {
    guard range.length > 0 || !replacement.isEmpty else { return }
    isReloading = fromDisk
    defer { isReloading = false }
    undoManager.registerBufferMutation(
      TextMutation(string: replacement, range: range, limit: text.length),
      replaced: text.substring(with: range), isDiskReload: fromDisk)
    text.replaceCharacters(in: range, with: replacement)
    for view in views {
      view.textView?.applyMirroredEdit(in: range, with: replacement)
      if fromDisk { view.textView?.layoutManager.refreshLineEnding() }
    }
    edited(change: (range, (replacement as NSString).length), source: source)
  }

  /// The one range of `old` that differs from `new`, between the longest start and end they
  /// share, and what `new` has there. As small as it can be, so a caret outside it stays put, but
  /// never inside a character two UTF-16 units long, such as an emoji.
  nonisolated static func difference(from old: NSString, to new: NSString) -> (NSRange, String) {
    let oldLength = old.length
    let newLength = new.length
    var start = 0
    let shortest = min(oldLength, newLength)
    // An external edit often leaves megabytes untouched. Skip matching blocks before looking
    // for the exact boundary. Compare UTF-16 literally: canonical equivalents may differ on disk.
    let block = min(shortest, 4096)
    var left = [unichar](repeating: 0, count: block)
    var right = left
    func sameBlock(_ a: Int, _ b: Int) -> Bool {
      old.getCharacters(&left, range: NSRange(location: a, length: block))
      new.getCharacters(&right, range: NSRange(location: b, length: block))
      return memcmp(left, right, block * MemoryLayout<unichar>.stride) == 0
    }
    while block > 0, start + block <= shortest, sameBlock(start, start) { start += block }
    while start < shortest, old.character(at: start) == new.character(at: start) { start += 1 }
    // The prefix both share can end between the halves of a surrogate pair they share the first
    // half of (😀 and 😁): the pair goes into the range whole.
    if start > 0, UTF16.isLeadSurrogate(old.character(at: start - 1)) { start -= 1 }
    var end = 0
    while block > 0, end + block <= shortest - start,
      sameBlock(oldLength - end - block, newLength - end - block)
    {
      end += block
    }
    while end < shortest - start,
      old.character(at: oldLength - 1 - end) == new.character(at: newLength - 1 - end)
    {
      end += 1
    }
    if end > 0, UTF16.isTrailSurrogate(old.character(at: oldLength - end)) { end -= 1 }
    let range = NSRange(location: start, length: oldLength - end - start)
    let replacement = new.substring(
      with: NSRange(location: start, length: newLength - end - start))
    return (range, replacement)
  }

  // MARK: Changes on disk (#897)

  /// A matching hash lets the host skip sending the file. Only skip when we still have the
  /// pixels or text: a placeholder, new file or backup without its base needs a full read.
  var knownDiskHash: String? {
    if image != nil { return savedSHA256 }
    guard status == .ready, !isNewFile, !savedTextUnknown else { return nil }
    return keptOver ?? savedSHA256
  }

  /// Checks the file on disk against the buffer, after its watch saw a change (or a gap in which
  /// it might have missed one), or a tab showed it again. A clean buffer takes a changed file; a
  /// dirty one is `changed`, or clean when the file now holds its text; a file gone is `deleted`.
  /// A check asked for while one runs runs once more after it.
  func checkDisk() async {
    guard hasRead else { return await read() }
    if let checking {
      checkAgain = true
      await checking.value
      return
    }
    let task = Task {
      repeat {
        checkAgain = false
        await performCheck()
      } while checkAgain
    }
    checking = task
    await task.value
    checking = nil
  }

  private func performCheck() async {
    // A save under way: checked once it lands, against what it wrote.
    guard !isSaving else {
      checkAfterSave = true
      return
    }
    let saves = saves
    let path = key
    var outcome = await readFile(knownHash: knownDiskHash)
    if case .success(var file) = outcome, let decoded = file.decoded,
      file.contents.sha256 != savedSHA256, file.contents.sha256 != keptOver
    {
      // Compare immutable text off the main actor. Typing during the comparison invalidates
      // the offsets, not the read. A save or rename invalidates the read itself.
      while status == .ready, !Task.isCancelled, self.saves == saves, !isSaving, key == path {
        let change = await TextSnapshot(self).compared(to: decoded.text)
        guard revision == change.revision else { continue }
        file.change = change
        outcome = .success(file)
        break
      }
    }
    // Let go while it read (closed with Don't Save, say): what it read is no one's (#897 review).
    if Task.isCancelled || key != path { return }
    if let owner, owner.existingDocument(for: key) !== self { return }
    // A save began or landed meanwhile: the bytes read may predate it.
    if isSaving {
      checkAfterSave = true
      return
    }
    guard saves == self.saves else {
      checkAgain = true
      return
    }
    switch outcome {
    case .failure(FileServiceError.notFound) where isNewFile:
      // A new file not saved yet: there is nothing on disk to be in step with.
      settle(.inStep)
    case .failure(FileServiceError.notFound):
      // Only text can be saved again. Drop the pixels and their hash so even an identical
      // replacement will be read and decoded again.
      if status == .ready {
        settle(.deleted)
      } else if image != nil {
        setStatus(.failed("File unavailable"))
      }
    case .failure(FileServiceError.tooLarge):
      // Kept over a file too large to read: its hash is unknown, so it stays kept until the
      // file reads again.
      if keptOverUnread { return settle(.inStep) }
      if isDirty { settle(.changed(nil)) } else { setStatus(.tooLarge) }
    case .failure:
      // A host offline, a timeout: nothing known. The watch's next gap asks again.
      break
    case .success(let contents):
      took(contents)
    case .unchanged(let hash, let mode, let access):
      // Reload or Keep Mine may have changed the base while the check was in flight.
      guard hash == savedSHA256 || hash == keptOver else {
        checkAgain = true
        return
      }
      unchanged(hash: hash, mode: mode, access: access)
    }
  }

  private func unchanged(hash: String, mode: UInt32?, access: FileAccess?) {
    settle(.inStep)
    // Permissions alone can change, and a later recreation needs the latest mode.
    if let mode { savedMode = mode }
    if let access, hash == savedSHA256, status == .ready, self.access != .readOnly(.notUTF8) {
      setAccess(access)
    }
  }

  /// What a check read.
  private func took(_ file: PreparedFile) {
    let contents = file.contents
    // A new file someone else created: from now on it is the file there.
    isNewFile = false
    if contents.sha256 == savedSHA256 || contents.sha256 == keptOver {
      // The disk may be binary after Keep Mine. Its bytes say nothing about the
      // encoding of the recovered text.
      let access = file.decoded.map { $0.roundTrips ? contents.access : .readOnly(.notUTF8) }
      unchanged(hash: contents.sha256, mode: contents.mode, access: access)
      return
    }
    keptOver = nil
    keptOverUnread = false
    guard isDirty, status == .ready else {
      settle(.inStep)
      apply(file)
      return
    }
    let decoded = file.decoded
    if let decoded, file.change?.isEmpty ?? text.isEqual(to: decoded.text) {
      // The file holds the buffer's text: nothing to choose between.
      settle(.inStep)
      apply(file)
      return
    }
    diskContents = file
    diskText = decoded?.text
    disk = .changed(contents.sha256)
  }

  /// The disk as `state`, forgetting the changed file's contents for any other state, and for a
  /// file too large to have been read.
  private func settle(_ state: Disk) {
    disk = state
    if state == .changed(nil) || state == .inStep || state == .deleted {
      diskContents = nil
      diskText = nil
    }
  }

  /// Reload, from a changed-on-disk banner: the buffer takes the file, as one edit undo takes
  /// back. Undoing it brings back the buffer's text, dirty, and no banner.
  ///
  /// Only onto text: a file now binary or too large would leave a placeholder, and the buffer's
  /// text with no way back (#897 review), so the banner's Reload is off for it.
  @discardableResult
  func reloadFromDisk() -> Task<Void, Never>? {
    guard case .changed(let hash?) = disk, let file = diskContents, let diskText, !isSaving
    else { return nil }
    if file.change?.revision == revision {
      finishReload(file)
      return nil
    }

    // Typing since the banner appeared invalidated its offsets. Compare the buffer as of
    // the click. Never discard text typed *after* the click, or supersede a newer choice.
    let before = TextSnapshot(self)
    let path = key
    let writes = writesStarted
    return Task { [weak self] in
      let change = await before.compared(to: diskText)
      guard let self, !Task.isCancelled, self.key == path, self.revision == change.revision,
        !self.isSaving, self.writesStarted == writes, self.disk == .changed(hash),
        var current = self.diskContents
      else { return }
      if let owner = self.owner, owner.existingDocument(for: path) !== self { return }
      current.change = change
      self.finishReload(current)
    }
  }

  private func finishReload(_ file: PreparedFile) {
    settle(.inStep)
    keptOver = nil
    keptOverUnread = false
    conflict = nil
    apply(file)
  }

  /// Keep Mine, from a changed-on-disk banner: the next save replaces the file without asking,
  /// unless it changes on disk again.
  func keepMine() {
    guard case .changed(let sha256) = disk else { return }
    keptOver = sha256
    keptOverUnread = sha256 == nil
    settle(.inStep)
  }

  nonisolated private static let jpegHeader: [UInt8] = [0xFF, 0xD8, 0xFF]

  /// JPEG comments can fill the entire sample before the first NUL. Check the start marker too,
  /// so the Latin 1 fallback doesn't take those bytes for text.
  nonisolated static func isBinary(_ head: Data) -> Bool {
    head.contains(0) || head.starts(with: jpegHeader)
  }

  /// Nil for a file that isn't text. A UTF-8 file's text is exact, its byte order mark set aside;
  /// any other is shown as Windows Latin 1, read-only, since a save of it couldn't give back the
  /// same bytes (`roundTrips`).
  nonisolated static func decode(_ data: Data) -> DecodedText? {
    if isBinary(data.prefix(8192)) { return nil }
    let byteOrderMark = data.starts(with: byteOrderMarkBytes)
    let body = byteOrderMark ? data.dropFirst(byteOrderMarkBytes.count) : data[...]
    if let text = String(data: body, encoding: .utf8) {
      // `String` keeps every byte of valid UTF-8 (CR, CRLF, no final newline), but check, since a
      // save writes the text back.
      return DecodedText(
        text: text, byteOrderMark: byteOrderMark, roundTrips: Data(text.utf8) == body)
    }
    let text =
      String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    return DecodedText(text: text, byteOrderMark: false, roundTrips: false)
  }

  /// The whole text, from a read: every view takes it, and the undo history goes, since its edits
  /// were to a text that is no longer there.
  private func replaceText(with string: String, indent: DetectedIndent? = nil) {
    text = NSMutableString(string: string)
    revision &+= 1
    undoManager.clearStack()
    releaseSyntax()
    for view in views {
      guard let listener = view.listener else { continue }
      listener.documentDidReplaceText(self)
    }
    if !hasDetectedIndent, status == .ready {
      hasDetectedIndent = true
      detectedIndent = indent
    }
    scheduleParse(after: .zero, source: string)
  }

  // MARK: Views

  /// Shows the document in `textView`: it takes the text and the shared undo history, and its
  /// edits come back through `didEdit`. `listener` hears of a new text or parse.
  func attach(_ textView: TextView, listener: any FileDocumentView) {
    let first = !hasViews
    views.removeAll { $0.textView == nil || $0.textView === textView }
    views.append(Attached(textView: textView, listener: listener))
    textView.isEditable = isEditable
    textView.shareUndoManager(undoManager)
    // Both a fresh editor and a parked one come through here. Leave its text, selection and
    // existing colours in place while the first parse or a cancelled reparse catches up.
    if first, grammar != nil, syntax == nil, parse == nil {
      scheduleParse(after: .zero, source: isDirty ? nil : snapshot)
    }
  }

  func detach(_ textView: TextView) {
    undoManager.detach(textView)
    views.removeAll { $0.textView == nil || $0.textView === textView }
    if !hasViews { cancelParse() }
    owner?.evict()
  }

  /// An edit typed (or pasted, undone, redone) in `source`, one of the document's views, already
  /// in its storage: applied to the text and mirrored into every other view.
  func didEdit(in range: NSRange, with string: String, from source: TextView) {
    text.replaceCharacters(in: range, with: string)
    for view in views {
      guard let other = view.textView, other !== source else { continue }
      other.applyMirroredEdit(in: range, with: string)
    }
    edited(change: (range, (string as NSString).length))
    scheduleAutoSave()
  }

  /// An edit made other than by typing in a view (a test, or a command): applied to the text and
  /// every view.
  func edit(in range: NSRange, with string: String) {
    text.replaceCharacters(in: range, with: string)
    for view in views {
      view.textView?.applyMirroredEdit(in: range, with: string)
    }
    edited(change: (range, (string as NSString).length))
    scheduleAutoSave()
  }

  /// `change`: the range replaced and its new length, or nil for an untracked edit.
  private func edited(change: (range: NSRange, length: Int)? = nil, source: String? = nil) {
    if text.length == 0 { parseSeed = nil }
    // Only ordinary typing shifts bracket offsets. A prepared replacement can have
    // a known range for dirty checking but needs a fresh set of syntax offsets.
    if source == nil, parseSeed != nil, let change, let count = editsSinceParse?.count,
      count < Self.maxEditsSinceParse
    {
      editsSinceParse?.append(change)
    } else {
      editsSinceParse = nil
    }
    revision &+= 1
    // A reload from disk changes the text but is no edit of the user's (#897).
    if !isReloading { edits &+= 1 }
    updateDirty(confirmedRevision: isReloading ? revision : nil, change: change)
    if syntax != nil {
      syntax = nil
      notifySyntax()
    }
    // Formatting and reloads already have the complete immutable text. Only typing needs
    // to wait for a pause before taking another snapshot.
    reparseDelay = source == nil && grammar != nil ? pacing.delay(length: length, at: .now) : .zero
    scheduleParse(after: reparseDelay, source: source)
  }

  private func updateDirty(
    confirmedRevision: Int? = nil, change: (range: NSRange, length: Int)? = nil
  ) {
    if let change {
      trackEdit(in: change.range, length: change.length)
    } else {
      // A read, save or untracked replacement invalidates the proof.
      editedSpans = nil
    }
    // Undo can return to the previous disk text while a different snapshot is on its way.
    // Keep the buffer in the close guard until we know which bytes actually landed.
    let dirty =
      isSaving || savedTextUnknown || text.length != savedText.length
      || (confirmedRevision != revision && !matchesSavedText())
    defer { backupChanged() }
    guard dirty != isDirty else { return }
    isDirty = dirty
    owner?.setDirty(key, dirty)
    // Undone back to clean while changed on disk: there is nothing left to choose between, so
    // the buffer takes the file, as a clean one does (#897 review).
    if !dirty, case .changed = disk { Task { await checkDisk() } }
  }

  private func trackEdit(in range: NSRange, length: Int) {
    guard isDirty else {
      editedSpans = [NSRange(location: range.location, length: length)]
      return
    }
    guard let spans = editedSpans else { return }
    if length != range.length || text.length != savedText.length {
      // Offsets shifted. Union in pre-edit coordinates, then adjust the end.
      let span = spans.reduce(range) { $0.union($1) }
      editedSpans = [NSRange(location: span.location, length: span.length - range.length + length)]
    } else if let index = spans.firstIndex(where: {
      $0.location <= range.upperBound && range.location <= $0.upperBound
    }) {
      editedSpans?[index] = spans[index].union(range)
    } else if spans.count < 64 {
      // No offsets shifted: the gap between distant replacements is still identical.
      editedSpans?.append(range)
    } else {
      editedSpans = nil
    }
  }

  /// Called only at equal lengths. Compare UTF-16 units literally, even when the edge of
  /// the edit is inside a composed character. Most replacements and undos touch one unit.
  private func matchesSavedText() -> Bool {
    guard let spans = editedSpans, spans.reduce(0, { $0 + $1.length }) <= 4096 else {
      return text.isEqual(to: savedText as String)
    }
    for span in spans {
      for i in span.location..<span.upperBound
      where text.character(at: i) != savedText.character(at: i) {
        return false
      }
    }
    return true
  }

  // MARK: Backups (#899)

  /// The buffer changed: a dirty one is backed up once `backupInterval` has passed since this first
  /// change, with its text as it is then, and a clean one's backup goes. Never on the keystroke's
  /// own path: the text is copied when the timer fires, and written off the main thread.
  private func backupChanged() {
    // A buffer already let go (Don't Save while its save was under way) backs up nothing, and
    // removes nothing of a buffer opened since for the same file (#899 review).
    guard let backups = owner?.backups, owner?.existingDocument(for: key) === self else { return }
    guard isDirty else {
      backingUp?.cancel()
      backingUp = nil
      if hasBackup { backups.remove(key) }
      hasBackup = false
      return
    }
    guard backingUp == nil, let interval = owner?.backupInterval else { return }
    backingUp = Task { [weak self] in
      guard (try? await Task.sleep(for: interval)) != nil, let self else { return }
      self.backingUp = nil
      self.backUpNow()
    }
  }

  /// Writes the backup of the text as it is now, if the buffer is dirty.
  func backUpNow() {
    backingUp?.cancel()
    backingUp = nil
    guard isDirty, status == .ready, let backups = owner?.backups,
      owner?.existingDocument(for: key) === self
    else { return }
    hasBackup = true
    let snapshot = TextSnapshot(self)
    let base = keptOver ?? savedSHA256
    let deleted = disk == .deleted
    backups.write { [key, byteOrderMark, savedMode, now = Date()] in
      FileBackup(
        key: key, text: snapshot.backupText, baseSHA256: base,
        byteOrderMark: byteOrderMark, mode: savedMode, deleted: deleted, savedAt: now)
    }
  }

  /// Starts restoring `backup` into the buffer, which hasn't read its file yet: its first read
  /// waits for the restore. False for a buffer that already has text of its own.
  func beginRestore(_ backup: FileBackup) -> Bool {
    guard !hasRead, reading == nil, status == .loading else { return false }
    hasBackup = true
    let task = Task { await self.performRestore(backup) }
    reading = task
    restoringBackup = task
    Task {
      await task.value
      reading = nil
    }
    return true
  }

  /// Waits for a restore under way, if there is one.
  func restoreSettled() async {
    await restoringBackup?.value
  }

  /// The backup's text over the file as it is now. When the file is still the one the text was
  /// edited from, the buffer loads it and takes the text as one edit, which undo takes back.
  /// Otherwise it shows the text, dirty, and the file stands as #897 says: changed, too large or
  /// deleted on disk. A file that can't be read (a host offline) is checked once it can be.
  private func performRestore(_ backup: FileBackup) async {
    let outcome = await readFile()
    guard !Task.isCancelled else { return }
    defer { hasRead = true }
    if case .success(let file) = outcome, file.contents.sha256 == backup.baseSHA256,
      !backup.deleted, let decoded = file.decoded
    {
      // Compare before publishing the editable document. Nothing can type into the base
      // text while we await the difference, and restore is still a single undo step.
      let (range, replacement) = await Task.detached {
        Self.difference(from: decoded.text as NSString, to: backup.text as NSString)
      }.value
      guard !Task.isCancelled else { return }
      apply(file)
      byteOrderMark = backup.byteOrderMark
      replace(in: range, with: replacement, fromDisk: false, source: backup.text)
      return
    }
    let indent = await Task.detached { IndentDetection.detect(backup.text) }.value
    guard !Task.isCancelled else { return }
    showRestored(backup, indent: indent)
    switch outcome {
    case .success(let file):
      if let decoded = file.decoded, decoded.roundTrips {
        setAccess(file.contents.access)
      }
      took(file)
    case .failure(FileServiceError.notFound): settle(.deleted)
    case .failure(FileServiceError.tooLarge): settle(.changed(nil))
    case .failure, .unchanged: break
    }
  }

  /// The backup's text, dirty, with no text known to have been edited from.
  private func showRestored(_ backup: FileBackup, indent: DetectedIndent?) {
    status = .ready
    grammar = SyntaxLanguage.grammar(
      forPath: key.path, firstLine: FileContentLoader.shebang(of: backup.text))
    savedSHA256 = backup.baseSHA256
    savedMode = backup.mode
    byteOrderMark = backup.byteOrderMark
    savedText = ""
    savedTextUnknown = true
    replaceText(with: backup.text, indent: indent)
    edits &+= 1
    updateDirty()
  }

  private func notifySyntax() {
    for view in views {
      view.listener?.documentDidChangeSyntax(self)
    }
  }

  private func cancelParse() {
    parse?.cancel()
    parse = nil
  }

  fileprivate func releaseSyntax() {
    cancelParse()
    pacing = ParsePacing()
    syntax = nil
    parseSeed = nil
    editsSinceParse = nil
  }

  /// Parses the text off the main thread once typing has paused, and hands the parse to the views.
  private func scheduleParse(after delay: Duration, source: String? = nil) {
    cancelParse()
    guard let grammar, status == .ready, text.length > 0 else { return }
    // A read, restore or save can change a hidden buffer. Wait for its first view rather
    // than rebuilding a tree outside the cache budget. Standalone documents parse on demand.
    guard owner == nil || hasViews else { return }
    let revision = revision
    parse = Task { [weak self] in
      if delay > .zero {
        guard (try? await Task.sleep(for: delay)) != nil else { return }
      }
      guard !Task.isCancelled, self?.revision == revision else { return }
      let start = ContinuousClock.now
      let previous = self?.parseSeed
      let snapshot = source == nil ? self.map(TextSnapshot.init) : nil
      let worker = Task.detached(priority: .userInitiated) { () -> SyntaxDocument? in
        guard !Task.isCancelled, let text = source ?? snapshot.map({ $0.text as String }) else {
          return nil
        }
        return SyntaxDocument(content: text, grammar: grammar, previous: previous)
      }
      let parsed = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard let self, !Task.isCancelled, self.revision == revision else { return }
      if delay > .zero, previous != nil, parsed != nil {
        self.pacing.record(ContinuousClock.now - start)
      }
      self.parse = nil
      self.syntax = parsed
      self.parseSeed = parsed
      self.editsSinceParse = parsed == nil ? nil : []
      self.notifySyntax()
    }
  }

  /// The most edits bracket matching shifts ranges through before waiting for the next parse.
  static let maxEditsSinceParse = 1_000

  /// The strings and comments in `window` of the text (#900): the parse's, or while an edit waits
  /// to be parsed again the last parse's, shifted past the edits since. A string an edit went
  /// across is left out. Nil when there is no parse to go on.
  func stringsAndComments(in window: NSRange) -> [NSRange]? {
    func skipped(_ parse: SyntaxDocument, in range: NSRange) -> [NSRange] {
      parse.captures(in: range)
        .filter { $0.capture.contains("string") || $0.capture.contains("comment") }
        .map(\.range)
    }
    if let syntax, syntax.utf16Length == text.length { return skipped(syntax, in: window) }
    guard let lastParse = parseSeed, let editsSinceParse else { return nil }
    // Where `window` was before the edits: as far back as they added, as far on as they took.
    var added = 0
    var taken = 0
    for edit in editsSinceParse {
      added += max(edit.length - edit.range.length, 0)
      taken += max(edit.range.length - edit.length, 0)
    }
    guard lastParse.utf16Length + added - taken == text.length else { return nil }
    let start = max(window.location - added, 0)
    let then = NSRange(
      location: start, length: min(window.max + taken, lastParse.utf16Length) - start)
    return skipped(lastParse, in: then).compactMap { range in
      editsSinceParse.reduce(Optional(range)) { range, edit in
        range.flatMap { Self.shift($0, past: edit) }
      }
    }
  }

  /// Where `range` is after `edit`: moved by one before it (text typed at its start too), longer
  /// or shorter by one inside it, as it was for one after it (text typed at its end too); nil
  /// for one across its start or end.
  static func shift(_ range: NSRange, past edit: (range: NSRange, length: Int)) -> NSRange? {
    let delta = edit.length - edit.range.length
    if edit.range.max <= range.location {
      return NSRange(location: range.location + delta, length: range.length)
    }
    if edit.range.location >= range.max { return range }
    guard edit.range.location >= range.location, edit.range.max <= range.max else { return nil }
    return NSRange(location: range.location, length: range.length + delta)
  }

  // MARK: Saving

  /// All ranges are relative to the requested revision. The single replacement is for detached
  /// buffers and very large batches; views normally take each change so selections stay put.
  private struct PreparedSave: Sendable {
    let edits: [SaveRules.Edit]
    let text: String
    let bytes: Data
    /// Caret lines kept something the rules in full would have changed (#931).
    let spared: Bool

    nonisolated init(
      _ request: TextSnapshot, rules: SaveRules, bom: Bool, keepingLinesAt carets: [Int] = []
    ) {
      let source = request.text as String
      edits = rules.edits(for: source, keepingLinesAt: carets)
      spared = !carets.isEmpty && rules.edits(for: source) != edits
      text = edits.isEmpty ? source : SaveRules.applying(edits, to: source)
      var data = bom ? FileDocument.byteOrderMarkBytes : Data()
      data.append(contentsOf: text.utf8)
      bytes = data
    }
  }

  /// Saves the text: through the daemon of the host that holds the file, guarded by the hash of
  /// what it last loaded or saved (ADR 0088). Typing goes on while it runs. Its dirty mark goes
  /// only once the write is confirmed and the text still matches what was written.
  ///
  /// `overwriting`: the hash of the file now on disk, from a `conflict`, to replace it anyway.
  ///
  /// A file deleted on disk is created again, clean buffer or not, in its folder if that is still
  /// there (#897). After Keep Mine, the file it kept over is what the save replaces.
  ///
  /// It reads the `.editorconfig` files again and applies their rules to the requested text
  /// (#900). If the buffer still holds that revision, its tabs show those edits as one undo step.
  ///
  /// `keepingCaretLines`: an auto save while typing (#931), whose rules spare the lines the
  /// carets are on and add no line ending after a caret at the end.
  @discardableResult
  func save(overwriting diskSHA256: String? = nil, keepingCaretLines: Bool = false)
    -> Task<Void, Never>?
  {
    guard isEditable else { return nil }
    if let saving {
      let explicit = !keepingCaretLines && diskSHA256 == nil
      if diskSHA256 == nil, revision != (pendingSave?.revision ?? writingRevision) {
        pendingSave = TextSnapshot(self)
        pendingCarets = keepingCaretLines ? caretOffsets : nil
      } else if explicit, revision == pendingSave?.revision {
        // An explicit save of the queued revision applies the rules in full.
        pendingCarets = nil
      } else if explicit, pendingSave == nil, writingCarets {
        // ⌘S while an auto save spares the caret lines: the rules in full follow it.
        fullSaveFollows = true
      }
      return saving
    }
    guard hasSomethingToSave || diskSHA256 != nil else { return nil }
    let key = key
    let router = owner?.router ?? .shared
    pendingSave = TextSnapshot(self)
    pendingCarets = keepingCaretLines ? caretOffsets : nil
    isSaving = true
    conflict = nil
    let task = Task { [weak self] in
      guard let self else { return }
      let feedback = Task {
        guard (try? await Task.sleep(for: .milliseconds(150))) != nil, !Task.isCancelled else {
          return
        }
        self.showsSaving = true
      }
      var confirmedRevision: Int?
      defer {
        feedback.cancel()
        self.showsSaving = false
        self.saving = nil
        self.isSaving = false
        self.pendingSave = nil
        self.pendingCarets = nil
        self.writingRevision = nil
        self.writingCarets = false
        self.fullSaveFollows = false
        self.updateDirty(confirmedRevision: confirmedRevision)
        if self.checkAfterSave {
          self.checkAfterSave = false
          Task { await self.checkDisk() }
        }
      }
      // One task for the entire sequence, so a close waits for the last acknowledgement.
      var overwrite = diskSHA256
      repeat {
        guard await self.write(key: key, router: router, overwriting: overwrite) else { return }
        confirmedRevision = self.writingRevision
        // A follow-up always guards against the bytes just confirmed, never an old override.
        overwrite = nil
        if self.fullSaveFollows {
          // Taken now, so it holds the edits the write's own rules made.
          self.fullSaveFollows = false
          if self.pendingSave == nil { self.pendingSave = TextSnapshot(self) }
          self.pendingCarets = nil
        }
      } while self.pendingSave != nil && self.key == key
    }
    saving = task
    return task
  }

  // MARK: Auto save (#931)

  /// Whether an auto save may write it now: while it is the file's buffer, in step with the file
  /// on disk, with no conflict, no close asking about it, no discard chosen for it and no text
  /// being composed in an input method.
  private var mayAutoSave: Bool {
    owner?.existingDocument(for: key) === self && disk == .inStep && conflict == nil
      && !isClosing && !isDiscardChosen && !isComposing
  }

  /// Whether a close saves it rather than ask (On Focus Change): what leaving its tab would do.
  var autoSavesOnClose: Bool {
    owner?.autoSave.mode == .onFocusChange && isDirty && mayAutoSave
  }

  /// Text being composed in an input method, in one of its views: a save's rules would move the
  /// text from under the composition.
  private var isComposing: Bool { views.contains { $0.textView?.hasMarkedText() == true } }

  /// Auto save (#931): saves the changes when Settings ▸ Editor's Auto Save saves on `trigger`
  /// and the document may be auto saved (`mayAutoSave`). With After Delay, leaving a file (a
  /// focus or window change) finishes the save rules an auto save spared its caret lines from.
  func autoSave(_ trigger: FileAutoSave.Trigger) {
    guard let owner, mayAutoSave else { return }
    let mode = owner.autoSave.mode
    let finishesSpared =
      trigger != .delay && mode == .afterDelay && !isDirty && sparedRevision == revision
    guard finishesSpared || (isDirty && trigger.saves(in: mode)),
      let task = save(keepingCaretLines: trigger == .delay)
    else { return }
    // A conflict the watch hadn't seen yet: its changed-on-disk bar stops the next auto save
    // asking again.
    Task { [weak self] in
      await task.value
      guard let self, self.conflict != nil else { return }
      await self.checkDisk()
    }
  }

  /// Starts After Delay's timer for a user's edit, or moves its end on.
  private func scheduleAutoSave() {
    // An edit wants the buffer again, whatever a delete still to finish was told.
    isDiscardChosen = false
    guard owner?.autoSave.mode == .afterDelay else { return }
    lastEdit = .now
    guard autoSaving == nil else { return }
    autoSaving = Task { [weak self] in
      // A changed delay or mode applies when the timer next looks.
      while let due = self?.autoSaveDue {
        if due > .now {
          guard (try? await Task.sleep(until: due, clock: .continuous)) != nil else { return }
        } else if self?.delayedSaveWaits == true {
          // A close question or a composition: the save waits another delay, then looks again.
          self?.lastEdit = .now
        } else {
          self?.autoSaving = nil
          self?.autoSave(.delay)
          return
        }
      }
    }
  }

  /// A close is asking about it, or text is being composed: After Delay's save waits for either.
  private var delayedSaveWaits: Bool { isClosing || isComposing }

  /// The last edit plus the delay as it stands now; nil once the document has no owner.
  private var autoSaveDue: ContinuousClock.Instant? { owner.map { lastEdit + $0.autoSave.delay } }

  /// Where every view's carets and selection ends are, in UTF-16 offsets.
  private var caretOffsets: [Int] {
    views.flatMap { view -> [Int] in
      guard let textView = view.textView else { return [] }
      return textView.selectionManager.textSelections.flatMap {
        [$0.range.location, $0.range.max]
      }
    }
  }

  /// The save rules' edits, made in the text and every view as one undo step. Each is its own
  /// edit, so a caret elsewhere stays where it was; past a thousand of them, one edit replaces
  /// the text between the first and the last.
  private func applySaveEdits(_ save: PreparedSave) {
    let edits = save.edits
    guard let first = edits.first, let last = edits.last else { return }
    let recorder = views.first { $0.textView != nil }?.textView
    guard let recorder, edits.count <= 1000 else {
      let range = first.range.union(last.range)
      let new = save.text as NSString
      let changed = NSRange(
        location: range.location, length: range.length + new.length - text.length)
      replace(in: range, with: new.substring(with: changed), fromDisk: false, source: save.text)
      return
    }
    undoManager.beginUndoGrouping()
    for edit in edits.reversed() {
      text.replaceCharacters(in: edit.range, with: edit.string)
      for view in views {
        view.textView?.applyMirroredEdit(
          in: edit.range, with: edit.string, registersUndo: view.textView === recorder)
      }
    }
    undoManager.endUndoGrouping()
    edited(source: save.text)
  }

  /// For a remote source file already clean under both possible edits, the response cannot
  /// affect the saved bytes. In the transfer benchmark the scan still saved time at 4 MB,
  /// but at 8 MB it delayed the save on the low-latency link.
  private func preparedWithoutRules() async -> PreparedSave? {
    guard let location = key.location, location.host != .local,
      key.path.split(separator: "/").last != ".editorconfig",
      let candidate = pendingSave, candidate.text.length <= 4 * 1024 * 1024
    else { return nil }
    return await Task.detached(priority: .userInitiated) { [byteOrderMark] () -> PreparedSave? in
      guard SaveRules(true, true).edits(for: candidate.text as String).isEmpty else { return nil }
      return PreparedSave(candidate, rules: SaveRules(false, false), bom: byteOrderMark)
    }.value
  }

  /// One attempt. Only a confirmed write can be followed by another one.
  private func write(
    key: FileDocuments.Key, router: RepositoryRouter, overwriting overwrite: String?
  ) async -> Bool {
    // Always refresh the rules, including indentation. Another explicit Save may replace
    // the pending snapshot during the scan, in which case wait for the rules as usual.
    async let refresh: Void = readEditorConfig(connecting: false)
    let candidate = pendingSave?.revision
    var ready = await preparedWithoutRules()
    if candidate != pendingSave?.revision { ready = nil }
    if ready == nil { await refresh }
    guard isEditable, self.key == key, let request = pendingSave else { return false }
    let carets = pendingCarets ?? []
    pendingSave = nil
    pendingCarets = nil
    writingRevision = request.revision
    writingCarets = !carets.isEmpty
    let prepared: PreparedSave
    if let ready {
      prepared = ready
    } else {
      let rules = EditorRulesResolver.saveRules(
        config: editorConfig, settings: EditorSettings.current)
      prepared = await Task.detached(priority: .userInitiated) { [byteOrderMark] in
        PreparedSave(request, rules: rules, bom: byteOrderMark, keepingLinesAt: carets)
      }.value
    }
    guard isEditable, self.key == key else { return false }
    if let owner, owner.existingDocument(for: key) !== self { return false }
    if revision == request.revision {
      applySaveEdits(prepared)
      writingRevision = revision
    }
    writesStarted &+= 1
    let expected: FileWriteGuard
    if let overwrite {
      expected = .sha256(overwrite)
    } else if disk == .deleted || isNewFile {
      expected = .absent(mode: savedMode)
    } else {
      expected = .sha256(keptOver ?? savedSHA256)
    }
    // Use the last confirmed save, not the text when a queued request was captured.
    // Only the writer that can use it materialises this immutable base, off the main actor.
    let base: (@Sendable () -> Data)?
    if let location = key.location, location.host != .local, !savedTextUnknown,
      expected == .sha256(savedSHA256), overwrite == nil, keptOver == nil
    {
      base = { [saved = savedText as String, byteOrderMark] in
        var data = byteOrderMark ? FileDocument.byteOrderMarkBytes : Data()
        data.append(contentsOf: saved.utf8)
        return data
      }
    } else {
      base = nil
    }
    let result: Result<FileWriteResult, Error>
    do {
      let location = try await Self.location(of: key)
      let writer = try await router.fileWriter(for: location)
      func submit() async throws -> FileWriteResult {
        try await writer.write(
          path: key.path, content: prepared.bytes, expecting: expected, base: base)
      }
      do {
        result = .success(try await submit())
      } catch FileServiceError.writeSlotBusy where ready != nil {
        // Our parallel lookup can take the last slot. Only this explicit pre-dispatch
        // refusal is safe to resubmit, once, on the same lease with the same guard.
        await refresh
        try Task.checkCancellation()
        guard isEditable, self.key == key else { return false }
        if let owner, owner.existingDocument(for: key) !== self { return false }
        result = .success(try await submit())
      }
    } catch {
      result = .failure(error)
    }
    await refresh
    switch result {
    case .success(let written):
      saves &+= 1
      isNewFile = false
      owner?.noteSaved(self.key)
      savedSHA256 = written.sha256
      savedMode = written.mode
      savedText = prepared.text as NSString
      savedTextUnknown = false
      sparedRevision = prepared.spared ? writingRevision : nil
      saveFailure = nil
      conflict = nil
      keptOver = nil
      keptOverUnread = false
      settle(.inStep)
      return true
    case .failure(FileServiceError.conflict(let diskSHA256)):
      // Kept over a file too large to read, whose hash was unknown, this asks: the file may have
      // changed again since Keep Mine (#897 review).
      conflict = diskSHA256
    case .failure(FileServiceError.notFound) where expected.isAbsent:
      saveFailure = .failed("its folder no longer exists")
    case .failure(FileServiceError.notFound):
      // Deleted since the buffer last looked: its banner says so, and the next save creates it.
      settle(.deleted)
    case .failure(let error):
      saveFailure = FileSaveFailure(error)
    }
    return false
  }

  /// Waits for a save under way, including a requested follow-up.
  func saveSettled() async {
    await saving?.value
  }

  /// Closes the "changed on disk" sheet without saving: the buffer stays dirty.
  func dismissConflict() { conflict = nil }

  /// Closes a save failure's banner. It comes back if the next save fails too.
  func dismissSaveFailure() { saveFailure = nil }

  /// Its file was renamed from the Files tree (#902): the buffer is now `newKey`'s, with its text,
  /// its unsaved changes and its undo history, and takes the colour of its new name. Its file on
  /// disk is checked again at the new path: a watch that saw the old path go first may have found
  /// it deleted.
  fileprivate func moved(to newKey: FileDocuments.Key) {
    key = newKey
    guard status == .ready else { return }
    let renamed = SyntaxLanguage.grammar(
      forPath: key.path, firstLine: FileContentLoader.shebang(of: text as String))
    guard renamed != grammar else { return }
    grammar = renamed
    releaseSyntax()
    notifySyntax()
    scheduleParse(after: .zero)
  }

  /// The document is let go: its parse stops, and its views stop mirroring.
  func close() {
    pendingSave = nil
    pendingCarets = nil
    autoSaving?.cancel()
    autoSaving = nil
    backingUp?.cancel()
    backingUp = nil
    releaseSyntax()
    reading?.cancel()
    checking?.cancel()
    views = []
  }
}
