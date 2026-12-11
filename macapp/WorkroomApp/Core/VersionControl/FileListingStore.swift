import Combine
import Foundation
import WorkroomSystem
import WorkroomVCS

/// The listing of each repository's paths, one per repository for the whole app (ADR 0089): what
/// the Files tree builds its rows from and what Go to File searches. Whichever needs a repository's
/// listing first lists it, with the git listing commands Files has always used
/// (`FileTreeModel.listTree`); the other finds it here.
///
/// A listing is **fresh** while something watches its repository and no change has arrived since it
/// was listed: a window that has the workroom selected (`AppStore.workroomFileWatcher`), or a Files
/// tree showing it. A listing nobody watches, or one a change has reached since, is **stale**: it
/// is still shown, and listed again in the background by whoever asks next. A remote repository is
/// never watched from this Mac, so its listing is always stale.
///
/// One listing per repository at a time: an ask while one runs waits for it, unless a change
/// arrived after it started, when exactly one more runs after it. Cancelling an asker stops its
/// wait, never the listing, which on a host has already been sent.
@MainActor
final class FileListingStore {
  /// The app's store. Tests make their own.
  static let shared = FileListingStore()

  /// A listing finished for the repository with this key (`FileTreeModel.treeKey`), changed or
  /// not, or failed: observers re-read `tree(for:)` and `failure(for:)`.
  let didList = PassthroughSubject<String, Never>()
  /// A repository's listing went stale: a change arrived, or nothing watches it any more.
  let didGoStale = PassthroughSubject<String, Never>()

  private let runner: StatusCommandRunning
  private let router: RepositoryRouter
  /// The last listing of the repositories used most recently, by key.
  private var trees: RecentRepositoryCache<FileTreeModel.BuiltTree>
  /// Why the last listing of a repository failed, when it did and kept no tree.
  private var failures: [String: FileTreeModel.ListResult] = [:]
  /// Repositories whose listing a change has reached since it was listed.
  private var stale: Set<String> = []
  /// What watches each repository now, by key.
  /// Held weakly: a watcher that goes away without saying so (a closed window's tree) stops
  /// counting.
  private var watchers: [String: [ObjectIdentifier: WeakWatcher]] = [:]
  private struct WeakWatcher {
    weak var object: AnyObject?
  }
  /// The folders on this Mac that resolved to each key, as watchers name them before their
  /// symlinks are resolved: what a change notice by path is matched against.
  private var aliases: [String: Set<String>] = [:]
  private struct Run {
    let id: UUID
    let task: Task<FileTreeModel.TreeListing, Never>
    /// A change arrived after this run started: its answer may miss it.
    var outdated = false
  }
  private var runs: [String: Run] = [:]
  /// How many listings this store has started, by key. For tests.
  private(set) var listingCount: [String: Int] = [:]

  init(
    runner: StatusCommandRunning = StatusCommandRunner(), router: RepositoryRouter = .shared,
    capacity: Int = 8
  ) {
    self.runner = runner
    self.router = router
    trees = RecentRepositoryCache(capacity: capacity)
  }

  // MARK: Reading

  /// The last listing of `location`, stale or not.
  func tree(for location: RepositoryLocation) -> FileTreeModel.BuiltTree? {
    trees.value(for: FileTreeModel.treeKey(location))
  }

  /// Why `location`'s last listing failed, when it has no tree to show.
  func failure(for location: RepositoryLocation) -> FileTreeModel.ListResult? {
    failures[FileTreeModel.treeKey(location)]
  }

  /// Whether `location`'s listing can be used as it is: listed, watched, and unchanged since.
  func isFresh(_ location: RepositoryLocation) -> Bool {
    let key = FileTreeModel.treeKey(location)
    if pinned.contains(key) { return true }
    return location.host == .local && trees.value(for: key) != nil && !stale.contains(key)
      && isWatched(key)
  }

  /// Whether anything still alive watches the repository with this key.
  private func isWatched(_ key: String) -> Bool {
    if watchers[key]?.values.contains(where: { $0.object != nil }) == true { return true }
    return aliases[key]?.contains { path in
      watchedPaths[path]?.values.contains { $0.object != nil } == true
    } ?? false
  }

  /// What watches each folder on this Mac, by the path its watcher names: the window's watch of
  /// its selected workroom, which knows a path and no location.
  private var watchedPaths: [String: [ObjectIdentifier: WeakWatcher]] = [:]

  /// `watcher` keeps the listing of the folder at `path` on this Mac current, and stops watching
  /// whatever else it watched. Nil: it watches nothing now.
  func watch(path: String?, by watcher: AnyObject) {
    let id = ObjectIdentifier(watcher)
    if let path, watchedPaths[path]?[id] != nil { return }
    for (watched, var holders) in watchedPaths where holders[id] != nil {
      holders[id] = nil
      watchedPaths[watched] = holders.isEmpty ? nil : holders
      // Nobody keeps it current from here on.
      for (key, names) in aliases where names.contains(watched) && !isWatched(key) {
        markStale(key)
      }
    }
    if let path { watchedPaths[path, default: [:]][id] = WeakWatcher(object: watcher) }
  }

  /// The last listing of the repository with this key (`FileTreeModel.treeKey`).
  func tree(forKey key: String) -> FileTreeModel.BuiltTree? { trees.value(for: key) }

  /// Whether a listing of `location` is running.
  func isListing(_ location: RepositoryLocation) -> Bool {
    runs[FileTreeModel.treeKey(location)] != nil
  }

  // MARK: Watching

  /// `watcher` keeps `location`'s listing current from now on, and its changes reach the store
  /// through `noteChange`. `alias` is the folder it watches, as it names it.
  func beginWatching(_ location: RepositoryLocation, by watcher: AnyObject, alias: String? = nil) {
    let key = FileTreeModel.treeKey(location)
    watchers[key, default: [:]][ObjectIdentifier(watcher)] = WeakWatcher(object: watcher)
    remember(alias: alias, for: location)
  }

  /// `watcher` no longer watches `location`. With nothing else watching it, its listing is stale.
  func endWatching(_ location: RepositoryLocation, by watcher: AnyObject) {
    let key = FileTreeModel.treeKey(location)
    guard watchers[key]?.removeValue(forKey: ObjectIdentifier(watcher)) != nil else { return }
    if !isWatched(key) {
      watchers[key] = nil
      markStale(key)
    }
  }

  /// `watcher` watches nothing any more.
  func endAllWatching(by watcher: AnyObject) {
    let id = ObjectIdentifier(watcher)
    for key in Array(watchers.keys) where watchers[key]?[id] != nil {
      watchers[key]?[id] = nil
      if !isWatched(key) {
        watchers[key] = nil
        markStale(key)
      }
    }
  }

  /// Remember that `alias`, a folder on this Mac, is `location`.
  func remember(alias: String?, for location: RepositoryLocation) {
    guard let alias, location.host == .local else { return }
    aliases[FileTreeModel.treeKey(location), default: []].insert(alias)
  }

  /// A change arrived in `location`'s repository: its listing is stale.
  func noteChange(_ location: RepositoryLocation) {
    markStale(FileTreeModel.treeKey(location))
  }

  /// A change arrived in the folder at `path` on this Mac, as a watcher names it: every listing of
  /// that folder is stale.
  func noteChange(atPath path: String) {
    for (key, names) in aliases where names.contains(path) { markStale(key) }
    let local = FileTreeModel.treeKey(localPath: path)
    if trees.value(for: local) != nil || runs[local] != nil { markStale(local) }
  }

  private func markStale(_ key: String) {
    if var run = runs[key] {
      run.outdated = true
      runs[key] = run
    }
    guard stale.insert(key).inserted else { return }
    didGoStale.send(key)
  }

  // MARK: Listing

  /// List `location` now, or join the listing running, and return how it went: the new tree, word
  /// that it is the tree already held, or why there is none.
  @discardableResult
  func list(_ location: RepositoryLocation) async -> FileTreeModel.TreeListing {
    let key = FileTreeModel.treeKey(location)
    if pinned.contains(key) { return .unchanged }
    if let run = runs[key], !run.outdated { return await run.task.value }
    if let run = runs[key] {
      // A change arrived since it started: wait for it, then list once more, shared by everyone
      // who asks meanwhile.
      _ = await run.task.value
      if let next = runs[key], next.id != run.id { return await next.task.value }
    }
    return await start(location, key: key).value
  }

  private func start(_ location: RepositoryLocation, key: String)
    -> Task<FileTreeModel.TreeListing, Never>
  {
    let id = UUID()
    let held = trees.value(for: key)
    stale.remove(key)
    listingCount[key, default: 0] += 1
    // The result is stored before the task returns it, so whoever awaits the run, Files or
    // Go to File, finds the new listing in the store when it resumes.
    let task = Task { @MainActor [weak self, runner, router] in
      var result = await FileTreeModel.listTree(
        location: location, runner: runner, router: router, unless: held?.signature,
        previousIgnored: held?.ignored ?? "")
      if case .tree(var built) = result,
        built.roots.contains(where: { $0.path == ".gitmodules" && !$0.isDirectory })
      {
        built.submodules = await Self.submodules(of: location, runner: runner, router: router)
        result = .tree(built)
      }
      self?.finish(id: id, key: key, result: result)
      return result
    }
    runs[key] = Run(id: id, task: task)
    return task
  }

  private func finish(id: UUID, key: String, result: FileTreeModel.TreeListing) {
    guard let run = runs[key], run.id == id else { return }
    runs[key] = nil
    if run.outdated { stale.insert(key) }
    switch result {
    case .unchanged:
      failures[key] = nil
    case .tree(let built):
      failures[key] = nil
      trees.store(built, for: key)
    case .other(let other):
      switch other {
      case .tooLarge, .unavailable:
        trees.remove(key)
        failures[key] = other
      case .failed, .interrupted, .transient:
        // A host that didn't answer, or a failure of the moment: the earlier listing is still the
        // best answer there is, and Go to File shows it, saying so. It stays, stale.
        stale.insert(key)
        if trees.value(for: key) == nil { failures[key] = other }
      case .listing:
        break
      }
    }
    didList.send(key)
  }

  /// The submodules `location`'s `.gitmodules` names, read where the repository is, on this Mac
  /// or its host. git lists each submodule's folder as if it were a file. None when it can't be
  /// read.
  private static func submodules(
    of location: RepositoryLocation, runner: StatusCommandRunning, router: RepositoryRouter
  ) async -> Set<String> {
    guard let files = try? await router.files(for: location, runner: runner),
      let data = try? await files.read(
        path: ".gitmodules", symlinks: .followWithinRoot, maxBytes: 256 * 1024),
      let text = String(data: data, encoding: .utf8)
    else { return [] }
    return submodulePaths(text)
  }

  /// The submodule paths a `.gitmodules` file names: each `path = …` line.
  nonisolated static func submodulePaths(_ gitmodules: String) -> Set<String> {
    var paths = Set<String>()
    for line in gitmodules.split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: "=", maxSplits: 1)
      guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "path" else {
        continue
      }
      let path = parts[1].trimmingCharacters(in: .whitespaces)
      if !path.isEmpty { paths.insert(path.hasSuffix("/") ? String(path.dropLast()) : path) }
    }
    return paths
  }

  /// Forget `location`'s listing: its folder stopped listing.
  func forget(_ location: RepositoryLocation) {
    trees.remove(FileTreeModel.treeKey(location))
  }

  /// Listings that are never listed again: the UI-test fixture's, whose folders are no
  /// repositories.
  private var pinned: Set<String> = []

  /// Hold `tree` as `location`'s listing. For tests and the UI-test fixture, whose listing is
  /// `pinned`: fresh for good, and never listed.
  func seed(_ tree: FileTreeModel.BuiltTree, for location: RepositoryLocation, pinned: Bool = false)
  {
    let key = FileTreeModel.treeKey(location)
    if pinned { self.pinned.insert(key) }
    trees.store(tree, for: key)
    failures[key] = nil
    stale.remove(key)
    didList.send(key)
  }
}

extension FileTreeModel.BuiltTree {
  /// Every file the listing names, repository-relative, in the tree's order: what Go to File
  /// searches. Folders are never listed (#903), so neither is an ignored folder, nor a repository
  /// inside the working tree, nor a submodule, which git lists as if it were a file; nothing
  /// inside an ignored folder is either.
  var files: [String] {
    let skipped = nestedRepositories.union(submodules)
    var files: [String] = []
    func collect(_ nodes: [FileNode]) {
      for node in nodes {
        if let children = node.children {
          collect(children)
        } else if !skipped.contains(node.path) {
          files.append(node.path)
        }
      }
    }
    collect(roots)
    return files
  }
}
