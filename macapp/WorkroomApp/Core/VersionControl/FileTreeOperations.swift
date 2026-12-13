import AppKit
import DaemonConnection
import WorkroomSystem
import WorkroomVCS

/// Where the Files tree's operations act (#902): the tree's files on their host, and the names
/// their file tabs and buffers know them by.
struct FileTreeScope: Equatable {
  /// The repository, or plain folder, the tree lists: every operation's root.
  let location: RepositoryLocation
  /// `FileDocuments.Key.directory` and `.location` of the tree's files, as a file opened from the
  /// tree names it (`FileDocuments.Key(file:in:)`).
  let documentDirectory: String
  let documentLocation: RepositoryLocation?

  /// On this Mac, a delete moves the item to the Bin; a host has none, so there it is permanent.
  var isOnThisMac: Bool { location.host == .local }

  func key(_ path: String) -> FileDocuments.Key {
    FileDocuments.Key(directory: documentDirectory, path: path, location: documentLocation)
  }

  /// Where the item at `path` is on its host.
  func absolutePath(_ path: String) -> String { FileDocuments.Key.join(documentDirectory, path) }

  /// Whether `key`'s file is the item at `path`, or in it: on the same host, wherever the tab was
  /// opened from (a subfolder's tree, a breadcrumb away).
  func contains(_ key: FileDocuments.Key, at path: String) -> Bool {
    key.host == FileDocuments.Key.host(of: documentLocation)
      && FileDocuments.path(key.absolutePath, isAtOrUnder: absolutePath(path))
  }
}

/// The file tabs of every window, as the Files tree's operations change them (#902): a rename
/// points them at the new path, and a delete closes them.
@MainActor
protocol FileTreeTabs {
  func retarget(in scope: FileTreeScope, from old: String, to new: String)
  func close(in scope: FileTreeScope, at path: String)
}

/// What a permanent delete on a host asks (Q6, Q18 of #902): one alert, listing the files whose
/// unsaved changes the delete drops.
struct FileDeleteQuestion: Equatable {
  let name: String
  let isFolder: Bool
  let unsaved: [FileCloseGuard.Row]
}

/// The Files tree's New File, New Folder, Rename, Duplicate and Delete (#902), for one window's
/// tree: each through the daemon of the host that holds the files (`FileOperating`), except Move
/// to Bin on this Mac (`FilesBin`). Each keeps the tree, the file tabs and their buffers in step,
/// and says what it did to VoiceOver.
@MainActor
final class FileTreeOperations {
  @MainActor
  struct Environment {
    var fileOperator: (RepositoryLocation) async throws -> FileOperating = {
      try await RepositoryRouter.shared.fileOperator(for: $0)
    }
    var trasher: Trashing = SystemTrasher()
    var documents: FileDocuments = .shared
    var tabs: FileTreeTabs = WindowFileTabs()
    /// Buffers a rename moved, for the `workroom open --wait`s on them.
    var movedBuffers: ([(from: FileDocuments.Key, to: FileDocuments.Key)]) -> Void = {
      OpenByPath.shared.moved($0)
    }
    /// The unsaved changes question before a Move to Bin.
    var askUnsaved: FileCloseGuard.Asker = { await FileCloseGuard.ask($0) }
    /// A host's delete question: true for Delete.
    var confirmDelete: (FileDeleteQuestion) async -> Bool = { await FileDeleteAlert.ask($0) }
    var showError: (_ title: String, _ message: String) -> Void = { _, _ in }
    var announce: (String) -> Void = { message in
      NSAccessibility.post(
        element: NSApp as Any, notification: .announcementRequested,
        userInfo: [
          .announcement: message,
          .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
    /// Opens a file the tree made in a normal file tab, its editor focused: the tree-relative
    /// path, and the buffer's key.
    var openFile: (String, FileDocuments.Key) -> Void = { _, _ in }
  }

  let tree: FileTreeModel
  var environment: Environment

  init(tree: FileTreeModel, environment: Environment = Environment()) {
    self.tree = tree
    self.environment = environment
  }

  private var editing: FileTreeEditing { tree.editing }

  /// What an operation started on: the tree it showed, and the editing session then. The user
  /// may move to another workroom while it runs; the tree, its name row and the tabs opened are
  /// then left alone, while the buffers and the tabs of the files it changed still follow.
  private struct Origin {
    let location: RepositoryLocation
    let session: Int
  }

  private func origin(_ scope: FileTreeScope) -> Origin {
    Origin(location: scope.location, session: editing.session)
  }

  private func stillShows(_ origin: Origin) -> Bool {
    tree.operationLocation == origin.location && editing.session == origin.session
  }

  // MARK: Availability

  /// Learns whether the tree's host can do the operations, for the items it disables. An offline
  /// host says nothing: its items stay on, and an operation says why it failed.
  func checkAvailability(_ scope: FileTreeScope) async {
    let operating = try? await environment.fileOperator(scope.location)
    guard tree.operationLocation == scope.location else { return }
    editing.unavailableReason =
      operating.map { $0.canOperate } == false
      ? FileServiceError.operationsUnsupported.errorDescription : nil
  }

  // MARK: New File, New Folder and Rename

  /// Commits the name field: makes the new item, or renames.
  func commitDraft(_ scope: FileTreeScope) async {
    guard let draft = editing.draft, !editing.committing else { return }
    let name = editing.field.name
    switch draft {
    case .new(let folder, let kind):
      if let problem = FileTreeEditing.problem(with: name, allowsFolders: true) {
        return editing.finish(error: problem)
      }
      await create(FileTreeEditing.path(name, in: folder), kind: kind, scope)
    case .rename(let path, let isFolder):
      let current = (path as NSString).lastPathComponent
      if name == current { return editing.cancel() }
      if let problem = FileTreeEditing.problem(with: name, allowsFolders: false) {
        return editing.finish(error: problem)
      }
      await rename(
        path, isFolder: isFolder, to: FileTreeEditing.path(name, in: draft.folder), scope)
    }
  }

  private func create(_ path: String, kind: FileTreeEditing.Kind, _ scope: FileTreeScope) async {
    let origin = origin(scope)
    editing.startCommit()
    do {
      let operating = try await environment.fileOperator(scope.location)
      let made =
        switch kind {
        case .file: try await operating.createFile(path: path)
        case .folder: try await operating.createDirectory(path: path)
        }
      environment.announce("Created \(Self.name(of: made))")
      guard stillShows(origin) else { return }
      editing.finish(error: nil)
      tree.noteCreated(made, isFolder: kind == .folder)
      // A new file's editor takes the focus, so its row doesn't.
      tree.selectAfterListing(made, focus: kind == .folder)
      tree.reloadAfterChange()
      if kind == .file { environment.openFile(made, scope.key(made)) }
    } catch {
      failedDraft(
        error, origin,
        title: kind == .file ? "Couldn't create the file" : "Couldn't create the folder")
    }
  }

  private func rename(_ path: String, isFolder: Bool, to new: String, _ scope: FileTreeScope)
    async
  {
    // A buffer with unsaved changes already at the new name (its file deleted on disk, its tab
    // still open) would meet the moved one: the name is refused before anything moves.
    let waiting = environment.documents.keys(
      at: new, in: scope.documentDirectory, location: scope.documentLocation
    ).filter(environment.documents.isDirty)
    if !waiting.isEmpty {
      return editing.finish(
        error: "“\(Self.name(of: new))” has unsaved changes in an open tab. Close it, or choose "
          + "another name.")
    }
    let origin = origin(scope)
    editing.startCommit()
    do {
      let operating = try await environment.fileOperator(scope.location)
      let renamed = try await operating.rename(path: path, to: new)
      // The buffers first, so a tab pointed at the new path finds its buffer there, edits and all.
      let moved = environment.documents.move(
        from: path, to: renamed, in: scope.documentDirectory, location: scope.documentLocation)
      environment.movedBuffers(moved)
      environment.tabs.retarget(in: scope, from: path, to: renamed)
      environment.announce("Renamed to \(Self.name(of: renamed))")
      guard stillShows(origin) else { return }
      editing.finish(error: nil)
      tree.noteRenamed(from: path, to: renamed)
      tree.selectAfterListing(renamed)
      tree.reloadAfterChange()
    } catch {
      failedDraft(error, origin, title: "Couldn't rename “\(Self.name(of: path))”")
    }
  }

  /// A name the user can fix is said under the field; anything else in an alert, and the tree is
  /// listed again, as it is on disk now. Once the tree has moved on, every failure is an alert.
  private func failedDraft(_ error: Error, _ origin: Origin, title: String) {
    guard stillShows(origin) else { return failed(error, origin, title: title) }
    if let problem = Self.nameProblem(error) { return editing.finish(error: problem) }
    editing.finish(error: nil)
    failed(error, origin, title: title)
  }

  /// A failure that is the name's own: taken, or refused for where it would go.
  nonisolated static func nameProblem(_ error: Error) -> String? {
    switch error {
    case FileServiceError.exists(let path):
      "“\(name(of: path))” already exists. Choose another name."
    case FileServiceError.refused(let reason) where reason == "inside .git":
      FileTreeEditing.gitProblem
    default: nil
    }
  }

  // MARK: Duplicate

  func duplicate(_ path: String, _ scope: FileTreeScope) async {
    guard !editing.isBusy(path) else { return }
    let origin = origin(scope)
    let isFolder = tree.rows.contains { $0.node.path == path && $0.node.isDirectory }
    editing.setBusy(path, true)
    defer { if stillShows(origin) { editing.setBusy(path, false) } }
    do {
      let operating = try await environment.fileOperator(scope.location)
      let copy = try await operating.duplicate(path: path)
      environment.announce("Created \(Self.name(of: copy))")
      guard stillShows(origin) else { return }
      tree.noteCreated(copy, isFolder: isFolder)
      tree.selectAfterListing(copy)
      tree.reloadAfterChange()
    } catch {
      failed(error, origin, title: "Couldn't duplicate “\(Self.name(of: path))”")
    }
  }

  // MARK: Delete

  /// Moves the item to the Bin on this Mac, asking first only about unsaved changes it would drop;
  /// deletes it for good on a host, after one question that lists them (Q6, Q7, Q18 of #902).
  func delete(_ path: String, isFolder: Bool, _ scope: FileTreeScope) async {
    guard !editing.isBusy(path) else { return }
    let name = Self.name(of: path)
    let unsaved = unsavedEntries(at: path, scope)
    let discarding: [FileDocuments.Key]
    if scope.isOnThisMac {
      guard let decided = await decideUnsaved(unsaved) else { return }
      discarding = decided
    } else {
      let rows = unsaved.map { FileCloseGuard.Row(key: $0.key) }
      guard
        await environment.confirmDelete(
          FileDeleteQuestion(name: name, isFolder: isFolder, unsaved: rows))
      else { return }
      discarding = unsaved.map(\.key)
    }
    let origin = origin(scope)
    // Before the delete: a listing that lands while it runs takes the item's row away.
    let neighbour = tree.neighbourIfDeleted(path)
    editing.setBusy(path, true)
    defer { if stillShows(origin) { editing.setBusy(path, false) } }
    do {
      if scope.isOnThisMac {
        // On GCD: a slow or stalled volume never holds the main actor. The trasher is only read
        // there, while this awaits.
        nonisolated(unsafe) let bin = FilesBin(
          root: scope.location.path, trasher: environment.trasher)
        try await runBlocking { try bin.moveToBin(path: path) }
      } else {
        let operating = try await environment.fileOperator(scope.location)
        _ = try await operating.delete(path: path)
      }
    } catch {
      // The buffers stay, changes and all, for the item that stays.
      return failed(error, origin, title: "Couldn't delete “\(name)”")
    }
    // The item is gone: its tabs close and its buffers go, the discarded changes with them.
    environment.tabs.close(in: scope, at: path)
    for key in discarding { environment.documents.discard(key) }
    for key in environment.documents.keys(
      at: path, in: scope.documentDirectory, location: scope.documentLocation)
    where !environment.documents.isDirty(key) {
      environment.documents.discard(key)
    }
    environment.announce(scope.isOnThisMac ? "Moved \(name) to the Bin" : "Deleted \(name)")
    guard stillShows(origin) else { return }
    tree.noteDeleted(path, neighbour: neighbour)
    tree.reloadAfterChange()
  }

  /// The dirty buffers of the files at `path`, as the unsaved changes question lists them.
  private func unsavedEntries(at path: String, _ scope: FileTreeScope) -> [FileCloseGuard.Entry] {
    environment.documents.keys(
      at: path, in: scope.documentDirectory, location: scope.documentLocation
    )
    .filter(environment.documents.isDirty)
    .compactMap { environment.documents.existing($0).map { FileCloseGuard.Entry(document: $0) } }
  }

  /// Discard or Cancel for the unsaved changes a Move to Bin drops: the keys to discard, nil for
  /// Cancel.
  private func decideUnsaved(_ unsaved: [FileCloseGuard.Entry]) async -> [FileDocuments.Key]? {
    guard !unsaved.isEmpty else { return [] }
    return await FileCloseGuard.decide(unsaved, for: .moveToBin, ask: environment.askUnsaved)
  }

  // MARK: Failures

  private func failed(_ error: Error, _ origin: Origin, title: String) {
    if stillShows(origin) { tree.reloadAfterChange() }
    environment.showError(title, Self.message(for: error))
    environment.announce(title)
  }

  /// What an alert says of a failure.
  nonisolated static func message(for error: Error) -> String {
    switch error {
    case FileSaveFailure.hostOffline, RepositoryRoutingError.unavailable(_):
      return "The host is offline. Try again once it's connected."
    case FileServiceError.notFound:
      return "It's no longer there. The Files tree now shows what's on disk."
    case FileServiceError.refused(let reason) where reason == "not writable":
      return "You don't have permission to change it."
    case FileServiceError.refused(let reason) where reason.hasSuffix(" is not readable"):
      let path = reason.dropLast(" is not readable".count)
      return "You don't have permission to read “\(path)”."
    case FileServiceError.refused(let reason) where reason.hasPrefix("this volume can't rename"):
      return "Its volume can't rename without risking replacing another file, so Workroom "
        + "doesn't rename there."
    case HostConnectionError.requestTimedOut:
      return "The host didn't answer in time. It may still be finishing: the Files tree shows "
        + "what's there now."
    case let error as LocalizedError:
      return error.errorDescription ?? "\(error)"
    default:
      return "\(error)"
    }
  }

  nonisolated static func name(of path: String) -> String {
    (path as NSString).lastPathComponent
  }
}

/// `FileTreeTabs` over every window's tabs and the Quick Terminal's.
@MainActor
struct WindowFileTabs: FileTreeTabs {
  var holders: () -> [any TerminalRequestHolder] = { TerminalRequests.shared.holders() }

  func retarget(in scope: FileTreeScope, from old: String, to new: String) {
    let (oldItem, newItem) = (scope.absolutePath(old), scope.absolutePath(new))
    for (holder, target, tab, file) in fileTabs(in: scope, at: old) {
      let key = FileDocuments.Key(file: file, in: target)
      guard let moved = key.moved(from: oldItem, to: newItem) else { continue }
      // The folder the tab's path is relative to moved with the rename: the tab names it. A host
      // terminal's own folder isn't named that way (a named root is this Mac's), so it stays.
      let rootMoved = moved.directory != key.directory
      guard !rootMoved || file.root != nil || target.remoteHost == nil else { continue }
      let root = rootMoved ? moved.directory : nil
      holder.terminals.retargetFile(forTab: tab.id, in: target, to: moved.path, root: root)
    }
  }

  func close(in scope: FileTreeScope, at path: String) {
    for (holder, target, tab, _) in fileTabs(in: scope, at: path) {
      holder.terminals.closeTab(tab.id, for: target)
    }
  }

  private func fileTabs(in scope: FileTreeScope, at path: String)
    -> [(any TerminalRequestHolder, TerminalTarget, TerminalTab, FileDescriptor)]
  {
    var found: [(any TerminalRequestHolder, TerminalTarget, TerminalTab, FileDescriptor)] = []
    for holder in holders() {
      for targetID in holder.terminals.heldTargetIDs {
        guard let target = holder.terminalTarget(forID: targetID) else { continue }
        for tab in holder.terminals.allTabs(for: target) {
          guard case .file(let file) = tab.content else { continue }
          let key = FileDocuments.Key(file: file, in: target)
          guard scope.contains(key, at: path) else { continue }
          found.append((holder, target, tab, file))
        }
      }
    }
    return found
  }
}
