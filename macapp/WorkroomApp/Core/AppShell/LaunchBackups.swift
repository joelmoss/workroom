import Foundation
import WorkroomDomain
import WorkroomVCS

/// Brings back, at launch, the dirty buffers an earlier run backed up (#899): each one whose
/// workroom still exists comes back dirty in a file tab, and every other backup goes.
///
/// It waits for the first list of workrooms, since a backup's workroom can't be judged gone
/// before it: a list that never comes restores nothing and removes nothing. Every buffer's first
/// read waits for it in turn (`FileDocuments.restoring`), so a tab the saved layout brings back
/// shows its backed-up text from the start. Once every saved window is back, a backup no tab
/// shows gets a tab of its own: in the window that shows its workroom, or else in the frontmost
/// one, which selects that workroom as the sidebar does.
@MainActor
enum LaunchBackups {
  /// How long the first list of workrooms is waited for.
  static let projectsTimeout: Duration = .seconds(30)

  private static var projects: [Project]?
  private static var waiting: [CheckedContinuation<[Project]?, Never>] = []

  /// Starts the restore of `documents`' backups: once, as the shared buffers are made.
  static func start(_ documents: FileDocuments) {
    let restoring = documents.restoreBackups {
      guard let projects = await publishedProjects() else { return nil }
      return { verdict(on: $0, in: projects) }
    }
    Task {
      let keys = await restoring.value
      guard !keys.isEmpty else { return }
      // Only a buffer still dirty once its file is read gets a tab: one whose file now holds
      // the backed-up text has nothing left to show.
      for key in keys { await documents.existing(key)?.restoreSettled() }
      ProjectStore.shared.whenSessionRestored { openTabs(for: keys, documents: documents) }
    }
  }

  /// The workrooms as they were listed: called on each publish; the first is what a restore waits
  /// for.
  static func projectsPublished(_ projects: [Project]) {
    guard self.projects == nil else { return }
    self.projects = projects
    let waiters = waiting
    waiting = []
    for waiter in waiters { waiter.resume(returning: projects) }
  }

  private static func publishedProjects() async -> [Project]? {
    if let projects { return projects }
    let timeout = Task {
      try? await Task.sleep(for: projectsTimeout)
      timedOut()
    }
    defer { timeout.cancel() }
    return await withCheckedContinuation { waiting.append($0) }
  }

  private static func timedOut() {
    guard projects == nil else { return }
    let waiters = waiting
    waiting = []
    for waiter in waiters { waiter.resume(returning: nil) }
  }

  /// Whether `key`'s workroom still exists: a listed workroom on its host, not destroyed, for a
  /// remote one; here, the folder (a workroom's, a project's or one a terminal follows) on disk.
  ///
  /// A local folder that is missing is gone only when nothing says it may come back: a workroom
  /// or project still listed keeps its backup, and so does a folder on a volume not mounted now,
  /// such as an external drive that mounts after Workroom starts (#899 review).
  nonisolated static func verdict(
    on key: FileDocuments.Key, in projects: [Project], volumes: String = "/Volumes"
  ) -> FileBackupVerdict {
    guard let location = key.location else {
      var isFolder: ObjCBool = false
      if FileManager.default.fileExists(atPath: key.directory, isDirectory: &isFolder) {
        return isFolder.boolValue ? .restore : .remove
      }
      let listed = projects.contains { project in
        project.path == key.directory
          || project.workrooms.contains { $0.host == nil && $0.path == key.directory }
      }
      return listed || !isOnMountedVolume(key.directory, volumes: volumes) ? .keep : .remove
    }
    guard case .remote(let host) = location.host else { return .remove }
    let listed = projects.contains { project in
      project.workrooms.contains {
        $0.host?.id == host && $0.path == location.path && $0.host?.isDestroyed != true
      }
    }
    return listed ? .restore : .remove
  }

  /// Whether `path` is on a volume mounted now: always for one not under `volumes`, else when its
  /// mount point (`/Volumes/<name>`) is there.
  nonisolated static func isOnMountedVolume(_ path: String, volumes: String) -> Bool {
    let prefix = volumes.hasSuffix("/") ? volumes : volumes + "/"
    guard path.hasPrefix(prefix) else { return true }
    guard let name = path.dropFirst(prefix.count).split(separator: "/").first else { return true }
    return FileManager.default.fileExists(atPath: prefix + name)
  }

  /// Where a restored buffer's tab goes: its workroom's target, and the folder its path is
  /// relative to when that isn't the target's own (a followed folder's file); nil target for a
  /// followed folder, which goes in the frontmost window's selection.
  private static func place(
    of key: FileDocuments.Key, in projects: [Project]
  ) -> (target: TerminalTarget?, root: String?) {
    for project in projects {
      if let location = key.location, case .remote(let host) = location.host {
        if let workroom = project.workrooms.first(where: {
          $0.host?.id == host && $0.path == location.path
        }) {
          return (workroom.target(inProject: project.path), nil)
        }
        continue
      }
      if project.path == key.directory { return (project.rootTarget, nil) }
      if let workroom = project.workrooms.first(where: {
        $0.host == nil && $0.path == key.directory
      }) {
        return (workroom.target(inProject: project.path), nil)
      }
    }
    return (nil, key.location == nil ? key.directory : nil)
  }

  /// Opens a tab for each restored buffer no tab shows, and makes a preview tab of one a normal
  /// tab: its text is the user's edit.
  private static func openTabs(for keys: [FileDocuments.Key], documents: FileDocuments) {
    let projects = projects ?? []
    let stores = WindowRegistry.shared.allStores
    let held = stores.flatMap { store in store.allHeldTabs.map { (store, $0.tab, $0.target) } }
    for key in keys where documents.isDirty(key) {
      let (wanted, root) = place(of: key, in: projects)
      let showing = held.first { _, tab, target in
        guard case .file(let descriptor) = tab.content, descriptor.path == key.path else {
          return false
        }
        if let wanted { return target.id == wanted.id && descriptor.root == root }
        return descriptor.root == key.directory
      }
      if let (store, tab, target) = showing {
        if case .file(let descriptor) = tab.content, descriptor.isPreview {
          store.terminals.openFilePersistent(
            FileDescriptor(path: key.path, isPreview: false, root: descriptor.root), for: target)
        }
        continue
      }
      open(key, root: root, in: wanted, stores: stores)
    }
  }

  private static func open(
    _ key: FileDocuments.Key, root: String?, in wanted: TerminalTarget?, stores: [AppStore]
  ) {
    let store: AppStore?
    if let wanted {
      store =
        stores.first { $0.selectedTargetID.flatMap($0.target(for:))?.id == wanted.id }
        ?? stores.first { $0.allHeldTabs.contains { $0.target.id == wanted.id } }
        ?? WindowRegistry.shared.frontStore ?? stores.first
    } else {
      store = WindowRegistry.shared.frontStore ?? stores.first
    }
    guard let store else { return }
    if let wanted, store.selectedTarget?.id != wanted.id,
      let sid = store.sidebarID(for: wanted.id)
    {
      store.selectWorkroomTab(sid)
    }
    guard
      let target = wanted.flatMap({ store.terminalTarget(forID: $0.id) }) ?? store.selectedTarget
    else { return }
    store.whenHostLayoutRestored(target) { [terminals = store.terminals] target in
      terminals.openFilePersistent(
        FileDescriptor(path: key.path, isPreview: false, root: root), for: target)
    }
  }
}
