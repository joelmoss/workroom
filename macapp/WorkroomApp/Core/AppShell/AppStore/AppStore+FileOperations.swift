import Foundation

/// The Files tree's operations (#902) for this window: what its rows' menus, its empty space's
/// menu and its keyboard call. `FileTreeOperations` does the work.
extension AppStore {
  func makeFileTreeOperations() -> FileTreeOperations {
    var environment = FileTreeOperations.Environment()
    environment.trasher = services.trasher
    environment.askUnsaved =
      closeFlow.askUnsavedForTesting ?? { [weak self] in
        await FileCloseGuard.ask($0, in: self?.hostWindow)
      }
    environment.showError = { [weak self] title, message in
      guard let self else { return }
      modals.errorTitle = title
      modals.errorMessage = message
    }
    // A file the tree just made opens with its text taking the keyboard, as any file opened from
    // the tree to keep does (`openFilePersistent(path:)`).
    environment.openFile = { [weak self] path, _ in self?.openFilePersistent(path: path) }
    #if DEBUG
      UITestFixture.configureFileTreeOperations(&environment)
    #endif
    return FileTreeOperations(tree: fileTree, environment: environment)
  }

  /// Where the Files tree's operations act now: the tree's files, named as a file opened from the
  /// tree names them (`openFilePersistent(path:)`). Nil while the tree shows nothing.
  var fileTreeScope: FileTreeScope? {
    guard let location = fileTree.operationLocation, let target = selectedTarget else {
      return nil
    }
    let key = FileDocuments.Key(
      file: FileDescriptor(path: "", isPreview: false, root: filesFileRoot), in: target)
    return FileTreeScope(
      location: location, documentDirectory: key.directory, documentLocation: key.location)
  }

  /// Starts a New File or New Folder row in `folder` (tree-relative; "" for the tree's top),
  /// opening the folder so the row shows.
  func beginNewFileTreeItem(_ kind: FileTreeEditing.Kind, in folder: String) {
    if !folder.isEmpty, !fileTree.expanded.contains(folder) {
      fileTree.expanded.formUnion(FileTreeModel.revealAncestors(of: folder) + [folder])
    }
    fileTree.editing.begin(.new(folder: folder, kind: kind))
  }

  /// Starts renaming the item at `node` in place.
  func beginRenameInFileTree(_ node: FileNode) {
    fileTree.userSelected(node.path)
    fileTree.editing.begin(.rename(path: node.path, isFolder: node.isDirectory), name: node.name)
  }

  func commitFileTreeDraft() {
    guard let scope = fileTreeScope else { return fileTree.editing.cancel() }
    Task { await fileTreeOperations.commitDraft(scope) }
  }

  func duplicateInFileTree(_ node: FileNode) {
    guard let scope = fileTreeScope else { return }
    Task { await fileTreeOperations.duplicate(node.path, scope) }
  }

  func deleteInFileTree(_ node: FileNode) {
    guard let scope = fileTreeScope else { return }
    Task { await fileTreeOperations.delete(node.path, isFolder: node.isDirectory, scope) }
  }

  /// Whether a delete from the tree moves the item to the Bin (this Mac) or deletes it for good.
  var fileTreeDeletesToBin: Bool { fileTree.operationLocation?.host == .local }

  /// Learns whether the tree's host can do the operations, for the menu items it disables: now,
  /// and again each time a remote host connects, since an update of Workroom there (which the
  /// tooltip asks for) or a reconnect to an older one changes the answer. Runs until cancelled.
  func checkFileTreeOperations() async {
    guard let scope = fileTreeScope else { return }
    await fileTreeOperations.checkAvailability(scope)
    guard !scope.isOnThisMac else { return }
    var lease: HostConnectionManager.Lease?
    for await snapshot in await HostConnectionManager.shared.updates(for: scope.location.host)
    where snapshot.status == .connected && snapshot.lease != lease {
      lease = snapshot.lease
      await fileTreeOperations.checkAvailability(scope)
    }
  }
}
