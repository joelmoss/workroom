import AppKit
import SyntaxHighlighting
import TextEngine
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

  static let shared = FileDocuments()

  @ObservationIgnored let router: RepositoryRouter
  /// The most text kept in clean documents no view shows, in UTF-16 units.
  @ObservationIgnored let byteBudget: Int
  /// The files with unsaved changes: what a tab strip reads for its dots. Observed, unlike the
  /// documents themselves, which a view's body makes as it first shows one.
  private(set) var dirtyKeys: Set<Key> = []
  @ObservationIgnored private var documents: [Key: FileDocument] = [:]
  /// Keys by last use, oldest first.
  @ObservationIgnored private var used: [Key] = []

  /// Whether the file's buffer has unsaved changes.
  func isDirty(_ key: Key) -> Bool { dirtyKeys.contains(key) }

  fileprivate func setDirty(_ key: Key, _ dirty: Bool) {
    if dirty { dirtyKeys.insert(key) } else { dirtyKeys.remove(key) }
  }

  init(router: RepositoryRouter = .shared, byteBudget: Int = 32 * 1024 * 1024) {
    self.router = router
    self.byteBudget = byteBudget
  }

  /// The file's document, made (and not yet read) the first time it is asked for.
  func document(for key: Key) -> FileDocument {
    touch(key)
    if let document = documents[key] { return document }
    let document = FileDocument(key: key, owner: self)
    documents[key] = document
    evict()
    return document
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
    document.close()
    used.removeAll { $0 == key }
  }

  private func touch(_ key: Key) {
    used.removeAll { $0 == key }
    used.append(key)
  }

  /// Lets go of the clean documents no view shows, oldest first, while they hold more than
  /// `byteBudget`.
  func evict() {
    var kept = 0
    for key in used.reversed() {
      guard let document = documents[key], document.isEvictable else { continue }
      kept += document.length
      if kept > byteBudget {
        documents[key] = nil
        used.removeAll { $0 == key }
        document.close()
      }
    }
  }
}

extension FileDocuments.Key {
  /// The file a file tab of `target` shows: under the descriptor's own root when it has one (a
  /// followed folder's file, #809), otherwise the target's, on the target's host.
  init(file descriptor: FileDescriptor, in target: TerminalTarget) {
    self.init(
      directory: descriptor.root ?? target.path, path: descriptor.path,
      location: descriptor.root == nil ? target.remoteLocation : nil)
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

  let key: FileDocuments.Key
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
  /// Why the last save failed; nil once one succeeds. Each of the document's tabs shows it.
  private(set) var saveFailure: FileSaveFailure?
  /// Set when a save found the file changed on disk since it was loaded: the hash of what is there
  /// now, which an overwrite sends back.
  private(set) var conflict: String?
  /// The grammar that colours it, from its path or else its shebang; nil leaves it plain.
  private(set) var grammar: GrammarID?
  /// A close is asking about it (`FileCloseGuard`), which shows its own "changed on disk"
  /// question: its tabs don't show theirs meanwhile.
  var isClosing = false

  /// The text. Only `edit` and a read change it.
  @ObservationIgnored private(set) var text = NSMutableString()
  /// The text as last loaded or saved: what `isDirty` compares with.
  @ObservationIgnored private var savedText: NSString = ""
  /// The hash of the bytes on disk as last loaded or saved: a save's guard.
  @ObservationIgnored private(set) var savedSHA256 = FileContents.sha256(of: Data())
  /// A UTF-8 byte order mark the file starts with. The text leaves it out; a save puts it back.
  @ObservationIgnored private var byteOrderMark = false
  /// The parse of the text as of `syntaxRevision`, nil while an edit waits to be parsed again.
  @ObservationIgnored private(set) var syntax: SyntaxDocument?
  @ObservationIgnored private var syntaxRevision = -1
  @ObservationIgnored private var parse: Task<Void, Never>?
  @ObservationIgnored private var reading: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  /// Bumped by each save that lands: a read begun before one is stale.
  @ObservationIgnored private var saves = 0
  @ObservationIgnored private var hasRead = false
  /// One history for every view of the document.
  @ObservationIgnored let undoManager = CEUndoManager()
  @ObservationIgnored private var views: [Attached] = []
  @ObservationIgnored private weak var owner: FileDocuments?

  private struct Attached {
    weak var textView: TextView?
    weak var listener: (any FileDocumentView)?
  }

  /// How long typing must pause before the text is parsed again.
  static let reparseDelay: Duration = .milliseconds(250)
  /// The largest file read: `FileContentLoader.maxBytes`, the File service's ceiling.
  static let maxBytes = FileContentLoader.maxBytes
  nonisolated static let byteOrderMarkBytes = Data([0xEF, 0xBB, 0xBF])

  init(key: FileDocuments.Key, owner: FileDocuments?) {
    self.key = key
    self.owner = owner
  }

  /// The text's length in UTF-16 units.
  var length: Int { text.length }
  /// Whether typing may change it.
  var isEditable: Bool { status == .ready && access == .writable }
  /// Whether `FileDocuments` may let it go: clean, no view showing it, no save running.
  var isEvictable: Bool { !isDirty && !isSaving && views.allSatisfy { $0.textView == nil } }

  // MARK: Reading

  /// Reads the file, the first time, and again each time a tab shows it: a clean document takes
  /// what is on disk now; a dirty one keeps its text (#897 says when the file changed under it).
  /// Returns once the read is done; a read already running is waited for, not repeated.
  func read() async {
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
  private static func location(of key: FileDocuments.Key) async throws -> RepositoryLocation {
    if let location = key.location { return location }
    guard let location = await GitRepositoryProbe.localLocation(key.directory) else {
      throw FileSaveFailure.failed("the workroom's folder couldn't be found")
    }
    return location
  }

  private func performRead() async {
    guard !isDirty, !isSaving else { return }
    let started = (revision: revision, saves: saves)
    let outcome: Result<FileContents, Error>
    do {
      let location = try await Self.location(of: key)
      let files = try await (owner?.router ?? .shared).files(for: location)
      outcome = .success(try await files.readContents(path: key.path, maxBytes: Self.maxBytes))
    } catch {
      outcome = .failure(error)
    }
    // Typed into, or saved, while it was read, even if since saved clean again: what is on
    // screen wins, and the bytes read may predate the save.
    guard !isDirty, !isSaving, revision == started.revision, saves == started.saves else { return }
    switch outcome {
    case .failure(FileServiceError.tooLarge): setStatus(.tooLarge)
    case .failure: if !hasRead || status != .ready { setStatus(.failed("File unavailable")) }
    case .success(let contents): apply(contents)
    }
    hasRead = true
  }

  private func setStatus(_ status: Status) {
    guard self.status != status else { return }
    self.status = status
    if status != .ready { replaceText(with: "") }
  }

  /// Takes a read's bytes: its text, or why it has none. Internal for tests, which show a buffer
  /// without a read.
  func apply(_ contents: FileContents) {
    let decoded = Self.decode(contents.data)
    guard let decoded else {
      setStatus(contents.data.count > Self.maxBytes ? .tooLarge : .binary)
      return
    }
    savedSHA256 = contents.sha256
    byteOrderMark = decoded.byteOrderMark
    access = decoded.roundTrips ? contents.access : .readOnly(.notUTF8)
    if grammar == nil || status != .ready {
      grammar = SyntaxLanguage.grammar(
        forPath: key.path, firstLine: FileContentLoader.shebang(of: decoded.text))
    }
    let unchanged = status == .ready && text.isEqual(to: decoded.text)
    status = .ready
    savedText = decoded.text as NSString
    guard !unchanged else { return }
    replaceText(with: decoded.text)
  }

  /// What a file's bytes show as. Nil for a file that isn't text (a NUL in its first 8 KB). A UTF-8
  /// file's text is exact, its byte order mark set aside; any other is shown as Windows Latin 1,
  /// read-only, since a save of it couldn't give back the same bytes (`roundTrips`).
  nonisolated static func decode(_ data: Data) -> (
    text: String, byteOrderMark: Bool, roundTrips: Bool
  )? {
    if data.prefix(8192).contains(0) { return nil }
    let byteOrderMark = data.starts(with: byteOrderMarkBytes)
    let body = byteOrderMark ? data.dropFirst(byteOrderMarkBytes.count) : data[...]
    if let text = String(data: body, encoding: .utf8) {
      // `String` keeps every byte of valid UTF-8 (CR, CRLF, no final newline), but check, since a
      // save writes the text back.
      return (text, byteOrderMark, Data(text.utf8) == body)
    }
    let text =
      String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    return (text, false, false)
  }

  /// The whole text, from a read: every view takes it, and the undo history goes, since its edits
  /// were to a text that is no longer there.
  private func replaceText(with string: String) {
    text = NSMutableString(string: string)
    revision &+= 1
    undoManager.clearStack()
    syntax = nil
    syntaxRevision = -1
    for view in views {
      guard let listener = view.listener else { continue }
      listener.documentDidReplaceText(self)
    }
    scheduleParse(after: .zero)
  }

  // MARK: Views

  /// Shows the document in `textView`: it takes the text and the shared undo history, and its
  /// edits come back through `didEdit`. `listener` hears of a new text or parse.
  func attach(_ textView: TextView, listener: any FileDocumentView) {
    views.removeAll { $0.textView == nil || $0.textView === textView }
    views.append(Attached(textView: textView, listener: listener))
    textView.isEditable = isEditable
    textView.shareUndoManager(undoManager)
  }

  func detach(_ textView: TextView) {
    views.removeAll { $0.textView == nil || $0.textView === textView }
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
    edited()
  }

  /// An edit made other than by typing in a view (a test, or a command): applied to the text and
  /// every view.
  func edit(in range: NSRange, with string: String) {
    text.replaceCharacters(in: range, with: string)
    for view in views {
      view.textView?.applyMirroredEdit(in: range, with: string)
    }
    edited()
  }

  private func edited() {
    revision &+= 1
    edits &+= 1
    updateDirty()
    if syntax != nil {
      syntax = nil
      notifySyntax()
    }
    scheduleParse(after: Self.reparseDelay)
  }

  private func updateDirty() {
    let dirty = text.length != savedText.length || !text.isEqual(to: savedText as String)
    guard dirty != isDirty else { return }
    isDirty = dirty
    owner?.setDirty(key, dirty)
  }

  private func notifySyntax() {
    for view in views {
      view.listener?.documentDidChangeSyntax(self)
    }
  }

  /// Parses the text off the main thread once typing has paused, and hands the parse to the views.
  private func scheduleParse(after delay: Duration) {
    parse?.cancel()
    guard let grammar, status == .ready, text.length > 0 else { return }
    let revision = revision
    let snapshot = text as String
    parse = Task { [weak self] in
      if delay > .zero {
        guard (try? await Task.sleep(for: delay)) != nil else { return }
      }
      let parsed = await Task.detached(priority: .userInitiated) {
        SyntaxDocument(content: snapshot, grammar: grammar)
      }.value
      guard let self, !Task.isCancelled, self.revision == revision else { return }
      self.syntax = parsed
      self.syntaxRevision = revision
      self.notifySyntax()
    }
  }

  // MARK: Saving

  /// Saves the text: through the daemon of the host that holds the file, guarded by the hash of
  /// what it last loaded or saved (ADR 0088). Typing goes on while it runs. Its dirty mark goes
  /// only once the write is confirmed and the text still matches what was written.
  ///
  /// `overwriting`: the hash of the file now on disk, from a `conflict`, to replace it anyway.
  @discardableResult
  func save(overwriting diskSHA256: String? = nil) -> Task<Void, Never>? {
    guard isEditable, !isSaving, isDirty || diskSHA256 != nil else { return nil }
    let snapshot = text.copy() as! NSString
    var bytes = byteOrderMark ? Self.byteOrderMarkBytes : Data()
    bytes.append(contentsOf: (snapshot as String).utf8)
    let expected = diskSHA256 ?? savedSHA256
    let key = key
    let router = owner?.router ?? .shared
    isSaving = true
    conflict = nil
    let task = Task { [weak self] in
      let result: Result<FileWriteResult, Error>
      do {
        let location = try await Self.location(of: key)
        let writer = try await router.fileWriter(for: location)
        result = .success(
          try await writer.write(path: key.path, content: bytes, expectedSHA256: expected))
      } catch {
        result = .failure(error)
      }
      self?.finishSave(result, snapshot: snapshot)
    }
    saving = task
    return task
  }

  /// Waits for a save under way, if there is one.
  func saveSettled() async {
    await saving?.value
  }

  private func finishSave(_ result: Result<FileWriteResult, Error>, snapshot: NSString) {
    isSaving = false
    saving = nil
    switch result {
    case .success(let written):
      saves &+= 1
      savedSHA256 = written.sha256
      savedText = snapshot
      saveFailure = nil
      conflict = nil
      updateDirty()
    case .failure(FileServiceError.conflict(let diskSHA256)):
      conflict = diskSHA256
    case .failure(let error):
      saveFailure = FileSaveFailure(error)
    }
  }

  /// Closes the "changed on disk" sheet without saving: the buffer stays dirty.
  func dismissConflict() { conflict = nil }

  /// Closes a save failure's banner. It comes back if the next save fails too.
  func dismissSaveFailure() { saveFailure = nil }

  /// The document is let go: its parse stops, and its views stop mirroring.
  func close() {
    parse?.cancel()
    reading?.cancel()
    views = []
  }
}
