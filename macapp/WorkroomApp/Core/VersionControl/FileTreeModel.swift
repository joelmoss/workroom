import Combine
import CryptoKit
import Foundation
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS

/// The live data source behind the inspector's **Files** section: lists the selected target's
/// working tree (via git), builds the tree, tracks which directories are
/// expanded, and reloads when the filesystem changes. All the data-shaping is delegated to the pure
/// helpers in `FileTree.swift`; this owns the I/O + observable state.
///
/// `@MainActor` so SwiftUI reads it directly. The listing, its parse and the tree build all run
/// off the main actor (`listTree`), which hands back one finished tree; a listing whose output is
/// byte-identical to the last one builds and publishes nothing (#812 perf, F1).
@MainActor
final class FileTreeModel: ObservableObject {
  enum State: Equatable {
    /// No target selected.
    case idle
    /// Listing for the first time (no tree yet to show).
    case loading
    /// `roots` is current (may be empty — an empty repo).
    case loaded
    /// Not a git repo, or the tool is missing — nothing to list.
    case unavailable
    /// No listing, and why. `retryable` when listing again could succeed (a busy repository, an
    /// interrupted listing, a host that didn't answer); the panel offers Try Again for those.
    case failed(String, retryable: Bool)
  }

  /// The sorted root nodes of the current target's tree.
  @Published private(set) var roots: [FileNode] = []
  @Published private(set) var state: State = .idle {
    // The watch re-lists on a `git init` only while the folder lists as no repository.
    didSet { if (oldValue == .unavailable) != (state == .unavailable) { updateWatchScope() } }
  }
  /// Expanded directory paths; the panel toggles entries. Kept per tree and folder shown, and
  /// restored when the tree returns to one (#810).
  @Published var expanded: Set<String> = [] {
    didSet { updateWatchScope() }
  }

  /// The row Reveal in Files selected (#906), by repository-relative path: drawn selected, until
  /// the user clicks another row or the tree shows another folder. Nil: no row is selected.
  @Published private(set) var selectedPath: String?
  /// The revealed row the panel is to scroll to once it shows; the panel clears it when it has.
  @Published private(set) var revealScroll: RevealScroll?

  /// A scroll to a revealed row. `id` tells two reveals of one path apart, so each scrolls.
  struct RevealScroll: Equatable {
    let path: String
    let id = UUID()
  }

  /// What the Files tree's operations are making or renaming, and what they are busy with (#902).
  /// Its own object, so a keystroke in a name field redraws the field, not the tree.
  let editing = FileTreeEditing()

  /// Folders the tree made that a listing may not show (#902): git lists nothing in an empty
  /// folder, so a new one is added to the tree until it holds a file. Repository-relative.
  private var createdFolders: Set<String> = []

  /// Max rows the panel renders at once (a guard for pathologically large trees); the panel notes
  /// any overflow rather than silently truncating.
  static let renderCap = 4000

  /// What has been read of each ignored folder opened in this tree (#901), by repository-relative
  /// path. The listing names an ignored folder once and never walks it; it is read here, one level
  /// at a time, as it opens, and read again with each re-list while it is open.
  @Published private(set) var ignoredFolders: [String: IgnoredFolder] = [:]

  /// The visible rows for the current tree + expansion — what the panel iterates.
  var rows: [FileTreeRow] {
    FileTreeBuilder.flatten(roots, expanded: expanded, folders: ignoredFolders)
  }

  /// Whether the ignored folder at `path` is being read for the first time: its row's spinner.
  /// An open folder not read yet counts too: after a switch back to a workroom that left it
  /// open, it is read only once the tree has been listed again.
  func isReadingFolder(_ path: String) -> Bool {
    switch ignoredFolders[path] {
    case .loading: true
    case nil: expanded.contains(path)
    default: false
    }
  }

  /// Whether a folder the panel shows is open: what Collapse All has to fold. Not `expanded`
  /// alone, which also holds folders inside a closed one and folders since deleted.
  var showsOpenFolder: Bool {
    rows.contains { $0.node.isDirectory && expanded.contains($0.node.path) }
  }

  private var currentPath: String?
  private var currentLocation: RepositoryLocation?
  /// The repository folder the tree shows, relative to `currentPath` ("" for all of it): a
  /// followed folder inside a repository (#809). The listing is the whole repository's, so a move
  /// to another of its folders re-roots without listing again.
  private var subfolder = ""
  /// The last listing's tree, before `subfolder` picks the part shown, with the signature of the
  /// output it was built from and its directories. The three are set and cleared together.
  private var listedRoots: [FileNode] = []
  private var listingSignature: ListingSignature?
  private var listedDirectories: Set<String> = []
  /// The ignored listing the tree was built from (#901): a re-list whose ignored listing fails
  /// builds with this one again.
  private var listedIgnored = ""
  /// The listings of repositories, shared with Go to File (ADR 0089): the last tree of each
  /// repository listed lately, so a revisit shows its tree at once and re-lists in the background
  /// (#812 perf, F2), and the one listing of a repository at a time.
  let listings: FileListingStore
  /// The `treeKey` each recently activated raw path resolved to, so a revisit by path finds its
  /// tree before the path is resolved again.
  private var recentTreeKeys = RecentRepositoryCache<String>(capacity: 32)
  /// Listing a plain folder outside any repository (#809): from disk, one level at a time.
  private var isPlain = false
  /// A repository folder git lists nothing under (an ignored `build` or `node_modules`) is read
  /// from disk instead, as a plain folder is.
  private var readsSubfolderFromDisk = false
  /// The subfolder read from disk is in an ignored folder (#901): it is read as the tree reads an
  /// opened ignored folder, hidden entries and all, every entry ignored.
  private var readsIgnoredSubfolder = false
  /// Where that subfolder really is, when a terminal `cd`'d into it through a link: the watch
  /// reports changes there (#901). Nil when it is where it says.
  private var diskBaseTarget: String?
  /// Directories read from disk, by tree-relative path ("" for a plain folder's root).
  private var plainListings: [String: [FileNode]] = [:]
  /// The directory a disk-read tree starts at: "" for a plain folder, the subfolder for an ignored
  /// repository folder, nil for a tree git lists.
  private var diskBase: String? {
    if isPlain { return "" }
    return readsSubfolderFromDisk ? subfolder : nil
  }
  /// Each tree's expanded directories, by `shownFolderKey`: the 64 most recently shown. A
  /// workroom's, a project's and a followed folder's alike (#810), so switching tabs and back
  /// finds the tree as it was left. A workroom and a followed folder at its root share one.
  private var expansionMemory = RecentCache<ShownFolder, Set<String>>(capacity: 64)
  /// The folder the tree shows, and how it is listed: what its expansion is remembered under. A
  /// remote workroom's tree has no path on this Mac, so it is keyed by its location.
  private var shownFolderKey: ShownFolder? {
    if let currentPath {
      return ShownFolder(root: .path(currentPath), isPlain: isPlain, subfolder: subfolder)
    }
    guard let currentLocation, currentLocation.host != .local else { return nil }
    return ShownFolder(
      root: .remote(Self.treeKey(currentLocation)), isPlain: false, subfolder: "")
  }
  private struct ShownFolder: Hashable {
    enum Root: Hashable {
      case path(String)
      case remote(String)
    }
    var root: Root
    var isPlain: Bool
    var subfolder: String
  }
  /// The disk read in flight, and the directories asked for while it ran: at most one read plus
  /// one follow-up, however many reloads arrive (#812 perf, F6).
  private var plainTask: Task<Void, Never>?
  private var plainTaskID: UUID?
  private var plainPending: Set<String>?
  /// Ignored folders being read, and those asked for again meanwhile: at most one read per folder
  /// plus one follow-up, however many re-lists arrive.
  private var folderReads: Set<String> = []
  private var folderRereads: Set<String> = []
  /// Changed whenever `ignoredFolders` is dropped, so a read begun for the tree before cannot land
  /// in the tree after.
  private var folderGeneration = UUID()
  private let runner: StatusCommandRunning
  private var watcher: HostFileWatcher?
  /// The folder the tree watches once its existence is confirmed, kept while paused.
  private var watchRoot: String?
  /// What the watch's off-main filter compares changes against.
  private let interest = WatchInterest()
  /// Files isn't shown (#812 perf, F4): nothing is watched, and the tree re-lists once on
  /// `resume()` if it was watching when paused.
  private var paused = false
  private var dirty = false
  private var loadTask: Task<Void, Never>?
  /// The listing in flight, if any. Cancelling it stops waiting, NOT the work: on the daemon path
  /// the request has already left, and the host keeps listing until it finishes. So a burst of reloads must not each start their own — that would queue
  /// N host-side listings behind each other for one screenful of tree. See `reload()`.
  private struct Listing {
    let id: UUID
    let location: RepositoryLocation
    let task: Task<Void, Never>
    /// Its place among the reads started (`readsStarted`).
    let number: Int
  }
  /// How many listings and plain reads have started, and the latest-started of those that have
  /// landed: a reveal for an item an operation made waits for a read started after it (#902).
  private var readsStarted = 0
  private var readsLanded = 0
  /// The latest-started plain read that has landed. A tree shown at a folder git lists nothing in
  /// (`readsSubfolderFromDisk`) learns what it holds only from these: a git listing landing first
  /// says nothing about an item made there.
  private var plainReadsLanded = 0
  private var listing: Listing?
  /// A reload arrived while `listing` was in flight for the same location: run exactly one more when
  /// it finishes, so the tree still ends up reflecting the LAST change.
  private var followUp = false
  /// The re-list queued after a failure of the moment kept the tree shown (`scheduleRetry`), and
  /// how many such failures came in a row.
  private var retryTask: Task<Void, Never>?
  private var retryAttempts = 0
  /// How long the first of those re-lists waits. A seam for tests.
  private let retryDelay: Duration

  /// Where listings are routed; tests pass one whose remote hosts connect nothing.
  private let router: RepositoryRouter

  /// How long a stat or a disk read of the tree's folder may take: a stale network mount blocks one
  /// until the kernel gives up. Each runs under `GitRepositoryProbe.blockingRead`, so a read still
  /// blocked is joined rather than started again.
  private let diskReadTimeout: TimeInterval
  /// Whether a path is a folder on disk. A seam for tests.
  private let isFolder: @Sendable (String) -> Bool
  /// Reads directories of a plain folder from disk (`readPlain`). A seam for tests.
  private let readDirectories: @Sendable ([String], String) -> [String: [FileNode]]
  /// Resolves the home folder's symlinks (`home`), blocking. A seam for tests; nil for the disk.
  private let resolveHome: (@Sendable () -> String)?
  /// The home folder, canonical: a tree too broad to re-list on every change in it. Resolved off
  /// the main actor as a local tree is first watched, under `diskReadTimeout`; until then, or when
  /// that outruns it, the literal home folder, which is canonical on an ordinary Mac.
  private(set) var home = NSHomeDirectory()

  init(
    runner: StatusCommandRunning = StatusCommandRunner(), router: RepositoryRouter = .shared,
    diskReadTimeout: TimeInterval = 3,
    isFolder: @escaping @Sendable (String) -> Bool = GitRepositoryProbe.isFolder,
    readDirectories: @escaping @Sendable ([String], String) -> [String: [FileNode]] = {
      FileTreeModel.readPlain($0, under: $1)
    },
    resolveHome: (@Sendable () -> String)? = nil,
    retryDelay: Duration = .seconds(2),
    listings: FileListingStore? = nil
  ) {
    self.retryDelay = retryDelay
    // A store of its own by default, so a model made alone lists alone.
    self.listings = listings ?? FileListingStore(runner: runner, router: router)
    self.runner = runner
    self.router = router
    self.diskReadTimeout = diskReadTimeout
    self.isFolder = isFolder
    self.readDirectories = readDirectories
    self.resolveHome = resolveHome
    // A stand-in resolves under a key of its own, so it never joins or feeds the disk's read.
    homeKey = "home\u{0}" + (resolveHome == nil ? NSHomeDirectory() : UUID().uuidString)
  }
  private let homeKey: String

  deinit {
    loadTask?.cancel()
    plainTask?.cancel()
    listing?.task.cancel()
    retryTask?.cancel()
    // No `watcher?.stop()`: this model is the watcher's only owner, and `HostFileWatcher` stops its
    // watch in its own `deinit` (a nonisolated deinit can't reach the main-actor property anyway).
  }

  /// Whether the tree's folder is being watched. For tests.
  var isWatching: Bool { watcher != nil }

  /// Files stopped being shown: stop watching, keeping the tree. A change made meanwhile is caught
  /// by `resume()`.
  func pause() {
    guard !paused else { return }
    paused = true
    if watcher != nil { dirty = true }
    endWatching()
  }

  /// Files is shown again: watch again, and re-list once if the tree went unwatched. A fresh
  /// activation since the pause has listed already.
  func resume() {
    guard paused else { return }
    paused = false
    if let watchRoot, watcher == nil { startWatching(watchRoot) }
    if dirty {
      dirty = false
      reload()
    }
  }

  /// Point the model at `target`'s tree: a remote workroom's by its location on its host, which its
  /// path alone can't name (#253), and any other's by its path.
  func activate(target: TerminalTarget?) {
    guard let target, target.isRemoteWorkroom else {
      // A remote tree left `currentPath` nil, which `activate(path: nil)` takes for a no-op.
      if target == nil, currentPath == nil { return activate(location: nil) }
      return activate(path: target?.path)
    }
    // Forgotten, so a later `activate(path:)` back to that path is not taken for a no-op.
    forgetPath()
    subfolder = ""
    isPlain = false
    // No watcher refreshes a remote tree, so coming back to it is when it is read again. One this
    // app can't reach, or whose recorded path can't name a location, shows nothing, never that path
    // on this Mac.
    let location = target.remoteLocation
    if let location, currentLocation == location {
      noteRevealRoot()
      return reload()
    }
    activate(location: location)
  }

  /// Point the model at what a followed folder's Files section lists (#809), or `nil` to clear. A
  /// move between folders of one repository re-roots the tree it already has, listing nothing.
  func activate(root: FilesRoot?) {
    switch root {
    case nil:
      activate(path: nil)
    case .repository(let path, let subfolder):
      if isPlain { forgetPath() }
      if path == currentPath {
        guard subfolder != self.subfolder else { return }
        rememberExpansion()
        self.subfolder = subfolder
        expanded = recalledExpansion()
        noteRevealRoot()
        rerootListed()
        return
      }
      activate(path: path, subfolder: subfolder, plain: false)
    case .folder(let path):
      if !isPlain { forgetPath() }
      activate(path: path, subfolder: "", plain: true)
    }
  }

  /// Keep the shown folder's expansion for when the tree returns to it.
  private func rememberExpansion() {
    guard let key = shownFolderKey else { return }
    expansionMemory[key] = expanded.isEmpty ? nil : expanded
  }

  /// The expansion the shown folder had when the tree last left it.
  private func recalledExpansion() -> Set<String> {
    shownFolderKey.flatMap { expansionMemory[$0] } ?? []
  }

  /// Leave the current path, so the next activation of it is not taken for a no-op: a switch
  /// between listing modes on one path.
  private func forgetPath() {
    rememberExpansion()
    currentPath = nil
  }

  /// Point the model at a target directory (a workroom/project root), or `nil` to clear. Starts
  /// watching it and lists it. No-op if already on this path (so re-renders don't re-list).
  /// Raw paths are the local persisted-record boundary; normalization finishes before watching.
  func activate(path: String?) {
    if !isPlain, !subfolder.isEmpty, path == currentPath {
      // The repository a followed subfolder showed, at its root: the same listing, re-rooted.
      rememberExpansion()
      subfolder = ""
      expanded = recalledExpansion()
      noteRevealRoot()
      rerootListed()
      return
    }
    if isPlain, path == currentPath { forgetPath() }
    activate(path: path, subfolder: "", plain: false)
  }

  /// Show another folder of the listed repository, re-listing only if a change outside what was
  /// shown arrived meanwhile.
  private func rerootListed() {
    plainListings = [:]
    reroot()
    if interest.takeStale() { reload() } else { readOpenIgnoredFolders(unreadOnly: true) }
  }

  private func activate(path: String?, subfolder: String, plain: Bool) {
    // Compared against the RAW path, never against `currentLocation.path`: `RepositoryLocation`
    // canonicalizes (resolves symlinks — `/tmp` is `/private/tmp` on macOS), so re-selecting the
    // same on-screen target would otherwise look like a fresh activation on every re-render,
    // dropping `expanded` and re-listing. `currentPath` is this method's own bookkeeping and is
    // never overwritten by `activate(location:)`.
    guard path != currentPath else { return }
    loadTask?.cancel()
    cancelListing()
    rememberExpansion()
    currentPath = path
    self.subfolder = subfolder
    isPlain = plain
    readsSubfolderFromDisk = false
    // A folder outside any repository is read plainly: never as the ignored folder left (#901).
    readsIgnoredSubfolder = false
    diskBaseTarget = nil
    plainListings = [:]
    forgetIgnoredFolders()
    expanded = recalledExpansion()
    currentLocation = nil
    stopWatching()
    noteRevealRoot()
    guard let path else {
      clearTree()
      state = .idle
      return
    }
    // A repository listed lately shows its last tree at once; the activation re-lists it.
    if !plain, let key = recentTreeKeys.value(for: path), let cached = listings.tree(forKey: key) {
      seed(cached)
    } else {
      clearTree()
      state = .loading
    }
    loadTask = Task { [weak self] in
      do {
        let location = try await RepositoryLocation.local(path)
        guard !Task.isCancelled, let self, self.currentPath == path else { return }
        self.activate(location: location)
      } catch { self?.state = .unavailable }
    }
  }

  func activate(location: RepositoryLocation?) {
    guard currentLocation != location || (location == nil && currentPath != nil) else { return }
    loadTask?.cancel()
    cancelListing()
    stopWatching()
    // A remote tree is keyed by its location, so it is kept before that changes.
    rememberExpansion()
    currentLocation = location
    createdFolders = []
    editing.reset()
    retryAttempts = 0
    plainListings = [:]
    forgetIgnoredFolders()
    dirty = false
    expanded = recalledExpansion()
    // A local tree's root is its path, which the activation by path already noted.
    noteRevealRoot()
    guard let location else {
      clearTree()
      state = .idle
      return
    }
    let key = Self.treeKey(location)
    if let currentPath { recentTreeKeys.store(key, for: currentPath) }
    if !isPlain, let cached = listings.tree(for: location) {
      seed(cached)
    } else {
      clearTree()
      state = .loading
    }
    // A remote tree is listed by its daemon, and not watched: `HostFileWatcher` watches local paths
    // only, so it refreshes on reactivation and Reload.
    guard location.host == .local else { return reload() }
    loadTask = Task { [weak self, isFolder, diskReadTimeout, resolveHome, homeKey] in
      // Keyed as the probe keys its own folder stat, so the two join on a wedged mount. One that
      // outruns the timeout reads as unavailable. The home folder resolves beside it.
      async let folder = GitRepositoryProbe.blockingRead(
        "folder\u{0}\(location.path)", timeout: diskReadTimeout, { isFolder(location.path) })
      async let home = GitRepositoryProbe.blockingRead(homeKey, timeout: diskReadTimeout) {
        resolveHome?() ?? VCSStatusService.canonicalPath(NSHomeDirectory())
      }
      let exists = await folder ?? false
      let resolvedHome = await home
      guard !Task.isCancelled, let self, self.currentLocation == location else { return }
      if let resolvedHome { self.home = resolvedHome }
      guard exists else {
        // Gone: a revisit must not show its last tree.
        self.listings.forget(location)
        self.forgetTree()
        self.state = .unavailable
        return
      }
      self.watchRoot = location.path
      // Hidden before its watch started: unwatched from here on, so its return re-lists.
      if self.paused { self.dirty = true } else { self.startWatching(location.path) }
      self.reload()
    }
  }

  /// Show `cached` as the listed tree.
  private func seed(_ cached: BuiltTree) {
    listedRoots = cached.roots
    listingSignature = cached.signature
    listedDirectories = cached.directories
    listedIgnored = cached.ignored
    if state != .loaded { state = .loaded }
    reroot()
    applyPendingReveal()
  }

  /// Drop the listed tree and what is shown of it.
  private func clearTree() {
    Self.releaseOffMain(listedRoots)
    listedRoots = []
    listingSignature = nil
    listedDirectories = []
    listedIgnored = ""
    if !roots.isEmpty { roots = [] }
    forgetIgnoredFolders()
  }

  /// Drop what was read of ignored folders: another tree is shown, or this one went away.
  private func forgetIgnoredFolders() {
    folderGeneration = UUID()
    folderReads = []
    folderRereads = []
    if !ignoredFolders.isEmpty { ignoredFolders = [:] }
  }

  /// Drop the listed tree: the folder stopped listing. The shared listing decides for itself what
  /// it keeps of a failure (`FileListingStore.finish`).
  private func forgetTree() {
    clearTree()
  }

  /// Free a replaced tree away from the main actor: tens of thousands of nodes take a while.
  private static func releaseOffMain(_ nodes: [FileNode]) {
    guard !nodes.isEmpty else { return }
    DispatchQueue.global(qos: .utility).async { withExtendedLifetime(nodes) {} }
  }

  private func stopWatching() {
    endWatching()
    watchRoot = nil
  }

  /// Stop the watch, telling the listings it no longer keeps the tree's listing current.
  private func endWatching() {
    watcher?.stop()
    watcher = nil
    listings.endAllWatching(by: self)
  }

  /// Re-list the current target (a manual refresh, or after a watched filesystem change). Keeps the
  /// existing tree visible while the new listing runs.
  ///
  /// At most ONE listing per location is in flight, plus at most one follow-up. Each `reload()` used
  /// to cancel the previous listing and start another, which was free while cancelling killed the
  /// child process; through the daemon it only abandons the wait, so a burst of watch events would
  /// stack that many listings on the host.
  func reload() {
    guard let location = currentLocation else { return }
    if isPlain { return listPlain(visibleDirectories, at: location) }
    interest.clearStale()
    if let listing, listing.location == location {
      followUp = true
      return
    }
    cancelListing()
    startListing(location)
  }

  private func cancelListing() {
    retryTask?.cancel()
    retryTask = nil
    plainTask?.cancel()
    plainTask = nil
    plainTaskID = nil
    plainPending = nil
    listing?.task.cancel()
    listing = nil
    followUp = false
  }

  private func startListing(_ location: RepositoryLocation) {
    let id = UUID()
    readsStarted += 1
    let number = readsStarted
    let previous = listingSignature
    let listings = listings
    let task = Task { [weak self] in
      // The shared listing (ADR 0089): one per repository, whoever asks.
      let result = Self.relative(
        await listings.list(location), to: previous, in: listings, location)
      self?.finishListing(id: id, location: location, result: result)
    }
    listing = Listing(id: id, location: location, task: task, number: number)
  }

  private func finishListing(id: UUID, location: RepositoryLocation, result: TreeListing) {
    // Keyed by id, not just location: a listing that was cancelled and replaced by a fresh one for
    // the SAME location (switch away and back) must not paint or retire its successor. A target that
    // has since been replaced is dropped too.
    guard let landed = listing, landed.id == id, currentLocation == location else { return }
    listing = nil
    readsLanded = max(readsLanded, landed.number)
    apply(result, at: location)
    if followUp {
      followUp = false
      startListing(location)
    }
  }

  private func apply(_ result: TreeListing, at location: RepositoryLocation) {
    switch result {
    case .unchanged:
      retryAttempts = 0
      // The same output as the tree shown: nothing to build or publish. A folder git lists
      // nothing under is read from disk, which git's output says nothing about.
      if readsSubfolderFromDisk {
        reroot()
      } else if state != .loaded {
        state = .loaded
      }
      pruneCreatedFolders(at: location)
      // The listing names an ignored folder, never what is in it: open ones are read again.
      readOpenIgnoredFolders()
      listedSinceReveal = true
      applyPendingReveal()
    case .tree(let built):
      retryAttempts = 0
      let replaced = listedRoots
      listedRoots = built.roots
      listingSignature = built.signature
      listedDirectories = built.directories
      listedIgnored = built.ignored
      // A folder the tree made that git lists now (it holds a file) needs no adding: a later
      // listing then shows it gone when it goes, on a host as on this Mac.
      createdFolders = createdFolders.filter {
        Self.lookUp($0, in: built.roots, folders: [:]) == .missing
      }
      if state != .loaded { state = .loaded }
      reroot()
      pruneCreatedFolders(at: location)
      Self.releaseOffMain(replaced)
      readOpenIgnoredFolders()
      listedSinceReveal = true
      applyPendingReveal()
    case .other(let other):
      apply(other)
      // A re-list that failed for a reason of the moment keeps the tree shown, with no Try Again
      // and no header Refresh on a local tree, and the change that asked for it is spent: list
      // again by itself, backing off while the failure lasts.
      switch other {
      case .interrupted, .transient:
        if state == .loaded { scheduleRetry(location) }
      default:
        break
      }
    }
  }

  /// Re-list `location` after `retryDelay`, doubling per failure in a row up to 30 seconds. One
  /// retry at a time; a switch to another tree cancels it, and a hidden Files lists on its return.
  private func scheduleRetry(_ location: RepositoryLocation) {
    guard retryTask == nil else { return }
    if paused {
      dirty = true
      return
    }
    let delay = min(retryDelay * (1 << min(retryAttempts, 4)), .seconds(30))
    retryAttempts += 1
    retryTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, let self, self.currentLocation == location else { return }
      self.retryTask = nil
      if self.paused {
        self.dirty = true
        return
      }
      self.reload()
    }
  }

  private func apply(_ result: ListResult) {
    switch result {
    case .listing:
      // `listTree` reports a listing as a built tree, never as paths.
      break
    case .failed(let error):
      forgetTree()
      // Only a host that didn't answer may answer next time. One that is asleep, gone, signed
      // out of or made by an older build fails the same way until the user acts.
      let retryable = if case .unavailable = error { true } else { false }
      state = .failed(error.localizedDescription, retryable: retryable)
    case .tooLarge:
      forgetTree()
      // Listing again lists the same too-large tree.
      state = .failed(FileServiceError.listingTruncated.localizedDescription, retryable: false)
    case .unavailable:
      forgetTree()
      state = .unavailable
    case .interrupted:
      // An external kill, not evidence `path` stopped being a repo — leave whatever tree/state
      // is already showing alone (the same "keep the existing tree visible" contract this
      // function already promises while a listing is in flight) rather than blanking it. With nothing
      // showing yet there is nothing to keep, and staying `.loading` would spin for good.
      if state == .loading {
        state = .failed("The file listing was interrupted.", retryable: true)
      }
    case .transient(let message):
      // As `.interrupted`: the service said no this time, which says nothing about the tree.
      if state == .loading { state = .failed(message, retryable: true) }
    }
  }

  /// List again after a failure that may not recur: the panel's Try Again. Shows the loader while
  /// it lists, so the click is seen to do something; a failure again shows its message again.
  func retry() {
    guard case .failed(_, retryable: true) = state, currentLocation != nil else { return }
    state = .loading
    reload()
  }

  /// Expand/collapse a directory row. No-op for files. A disk-read directory is read again each
  /// time it opens, showing what was read before meanwhile; a listed one re-lists if a change it
  /// may show arrived while it was collapsed.
  func toggle(_ node: FileNode) {
    guard node.isDirectory else { return }
    if expanded.contains(node.path) {
      expanded.remove(node.path)
      return
    }
    expanded.insert(node.path)
    didOpen([node.path], allLazy: node.isLazyFolder)
  }

  /// Read what opening `folders` shows: each ignored folder (#901) they open, at any depth, read
  /// again, showing what was read before meanwhile (it may have changed while it was closed, a
  /// reinstall of node_modules); a disk-read tree's newly shown directories; a re-list if a change
  /// they may show arrived while they were closed. `allLazy`: every one is an ignored folder, read
  /// on its own.
  private func didOpen(_ folders: [String], allLazy: Bool) {
    func opens(_ path: String) -> Bool {
      folders.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
    for path in openIgnoredFolders where opens(path) {
      readIgnoredFolder(path)
    }
    if allLazy {
      return
    } else if diskBase != nil, let location = currentLocation {
      listPlain(visibleDirectories.filter(opens), at: location)
    } else if interest.takeStale() {
      reload()
    } else {
      // An ignored folder left open inside this one shows again: read it if it never was.
      readOpenIgnoredFolders(unreadOnly: true)
    }
  }

  /// Collapse every directory, at every level: the Files header's Collapse All. The tree's folder
  /// then remembers no expansion.
  func collapseAll() {
    guard !expanded.isEmpty else { return }
    expanded = []
  }

  /// Show the part of the listed tree under `subfolder`. Where git lists nothing (an ignored or
  /// empty folder), the folder is read from disk instead, so it never reads as empty when it
  /// isn't; its paths stay relative to the repository's root.
  private func reroot() {
    defer { updateWatchScope() }
    var nodes: [FileNode]? = FileTreeBuilder.adding(folders: shownCreatedFolders, to: listedRoots)
    var walked = ""
    var inIgnored = false
    for component in subfolder.split(separator: "/").map(String.init) {
      walked = walked.isEmpty ? component : walked + "/" + component
      let path = walked
      let folder = nodes?.first { $0.isDirectory && $0.path == path }
      // An ignored folder's listed `[]` says nothing of what it holds: it is read from disk.
      if folder?.isIgnored == true { inIgnored = true }
      nodes = folder?.isIgnored == false ? folder?.children : nil
    }
    // Where the new subfolder really is comes with its first read.
    diskBaseTarget = nil
    if let nodes {
      readsSubfolderFromDisk = false
      readsIgnoredSubfolder = false
      setRoots(nodes)
      return
    }
    if readsIgnoredSubfolder != inIgnored {
      // Read the other way, what was read is no longer what shows.
      plainListings = [:]
      readsIgnoredSubfolder = inIgnored
    }
    readsSubfolderFromDisk = true
    if plainListings[subfolder] == nil { state = .loading }
    if let location = currentLocation {
      // An expansion recalled for the folder (#810) lists its directories too.
      listPlain(visibleDirectories, at: location)
    }
  }

  /// Publish `nodes` only when they differ, so a re-read that changed nothing re-renders nothing.
  private func setRoots(_ nodes: [FileNode]) {
    if roots != nodes { roots = nodes }
  }

  /// The directories the tree shows: the folder it starts at, and each expanded directory below
  /// it whose ancestors are all expanded. What a reload re-reads and what the watch looks at.
  private var visibleDirectories: [String] {
    let base = diskBase ?? subfolder
    return [base] + expanded.filter { Self.isVisible($0, below: base, expanded: expanded) }.sorted()
  }

  /// Whether `directory` shows below `base`: each folder between them is expanded.
  nonisolated static func isVisible(_ directory: String, below base: String, expanded: Set<String>)
    -> Bool
  {
    guard directory != base, base.isEmpty || directory.hasPrefix(base + "/") else { return false }
    var parent = (directory as NSString).deletingLastPathComponent
    while parent != base {
      guard !parent.isEmpty, expanded.contains(parent) else { return false }
      parent = (parent as NSString).deletingLastPathComponent
    }
    return true
  }

  // MARK: Reveal in Files (#906)

  /// The tree a reveal is for: a target's own, by the path `activate(path:)` takes or, for a
  /// remote workroom, its location. A followed folder's or a plain folder's tree is none.
  enum RevealRoot: Hashable {
    case path(String)
    case remote(RepositoryLocation)
  }

  /// A reveal waiting for its tree to list, or for the ignored folders on its way to be read.
  private struct PendingReveal {
    let path: String
    /// Nil: the tree shown now, whatever it is (an item a Files tree operation made, #902).
    let root: RevealRoot?
    /// An item an operation made: only a read started after this many (`readsStarted`) can say
    /// it isn't there, and once found the row takes the keyboard and VoiceOver's focus (`focus`).
    var after: Int? = nil
    var focus = false
  }
  private var pendingReveal: PendingReveal?
  /// The root the tree shows, as reveals name it, when last noted (`noteRevealRoot`).
  private var shownRevealRoot: RevealRoot?
  /// Whether a listing has landed since the tree showed its root: until one has, a seeded tree
  /// that lacks a revealed path may only be out of date.
  private var listedSinceReveal = false

  /// The tree shown now, as a reveal names it; nil for a followed or plain folder's.
  private var revealRoot: RevealRoot? {
    guard !isPlain, subfolder.isEmpty else { return nil }
    if let currentPath { return .path(currentPath) }
    if let currentLocation, currentLocation.host != .local { return .remote(currentLocation) }
    return nil
  }

  /// The tree `activate(target:)` shows for `target`; nil for a remote workroom with no location.
  static func revealRoot(for target: TerminalTarget) -> RevealRoot? {
    guard target.isRemoteWorkroom else { return .path(target.path) }
    return target.remoteLocation.map(RevealRoot.remote)
  }

  /// `path` as the tree names it: repository-relative, with no leading `./` or `/` and no
  /// trailing `/`. Empty for the root itself.
  nonisolated static func revealPath(_ path: String) -> String {
    path.split(separator: "/", omittingEmptySubsequences: true)
      .filter { $0 != "." }
      .joined(separator: "/")
  }

  /// The folders that open to show `path` (tree-relative), outermost first: each of its ancestors
  /// below `base` (the folder the tree shows, "" for its root). Never `path` itself, nor `base`
  /// or anything above it. Empty for a path outside `base`.
  nonisolated static func revealAncestors(of path: String, below base: String = "") -> [String] {
    let path = revealPath(path)
    let base = revealPath(base)
    guard !path.isEmpty, path != base, base.isEmpty || path.hasPrefix(base + "/") else {
      return []
    }
    let parts = path.split(separator: "/").map(String.init)
    let baseDepth = base.isEmpty ? 0 : base.split(separator: "/").count
    var ancestors: [String] = []
    var walked = ""
    for (index, part) in parts.dropLast().enumerated() {
      walked = walked.isEmpty ? part : walked + "/" + part
      if index >= baseDepth { ancestors.append(walked) }
    }
    return ancestors
  }

  /// Reveal `path`, repository-relative, in `target`'s tree: its folders open and its row is
  /// selected and scrolled to. Waits for the tree to show `target` and list, and is dropped if
  /// the tree moves to another folder first.
  func reveal(_ path: String, in target: TerminalTarget) {
    guard let root = Self.revealRoot(for: target) else { return }
    reveal(path, root: root)
  }

  func reveal(_ path: String, root: RevealRoot) {
    let path = Self.revealPath(path)
    guard !path.isEmpty else { return }
    pendingReveal = PendingReveal(path: path, root: root)
    applyPendingReveal()
  }

  /// The user clicked the row at `path`: it is the selected row, and a reveal still waiting is
  /// dropped. The selection is what the keyboard (#902) and the Files tree's operations act on.
  func userSelected(_ path: String) {
    pendingReveal = nil
    if selectedPath != path { selectedPath = path }
  }

  // MARK: Operations (#902)

  /// Where the tree's files are: what the Files tree's operations act on. Nil while it shows none.
  var operationLocation: RepositoryLocation? { currentLocation }

  /// The folder the tree starts at, tree-relative ("" for the whole repository or folder): where
  /// New File and New Folder make an item from empty space.
  var shownFolder: String { subfolder }

  /// Selects `path` and scrolls to it once a listing shows it: the item an operation made or
  /// renamed. Call it before `reload()`: only a read started after it decides the item isn't
  /// there, so one already under way, which may not have it, doesn't drop it. With `focus`, the
  /// row then takes the keyboard and VoiceOver's focus (`focusedAfterReveal`).
  func selectAfterListing(_ path: String, focus: Bool = true) {
    let path = Self.revealPath(path)
    guard !path.isEmpty else { return }
    pendingReveal = PendingReveal(path: path, root: nil, after: readsStarted, focus: focus)
    applyPendingReveal()
  }

  /// The row an operation revealed, for the panel to focus; the panel clears it once it has.
  @Published var focusedAfterReveal: String?

  /// Lists again after the tree's own change on disk (#902). The shared listing under way may have
  /// read the disk before the change, and a host's tree has no watcher to say so: it is marked
  /// stale first, so this listing waits for a fresh one rather than joining it.
  func reloadAfterChange() {
    if let currentLocation, !isPlain { listings.noteChange(currentLocation) }
    reload()
  }

  /// Clears the selection: its item went.
  func clearSelection() {
    pendingReveal = nil
    if selectedPath != nil { selectedPath = nil }
  }

  /// The tree made the item at `path`: each folder on its way, and `path` itself when it is a
  /// folder, that the listing lacks shows from now on, empty or not, since git lists nothing in
  /// an empty folder. A tree read from disk (a plain folder, or a subfolder git lists nothing in)
  /// shows empty folders as they are, so it adds none.
  func noteCreated(_ path: String, isFolder: Bool) {
    guard !isPlain, !readsSubfolderFromDisk else { return }
    let folders = (Self.revealAncestors(of: path) + (isFolder ? [path] : [])).filter {
      Self.lookUp($0, in: listedRoots, folders: [:]) == .missing
    }
    guard !folders.isEmpty else { return }
    createdFolders.formUnion(folders)
    reroot()
  }

  /// The item at `old` is now at `new`: the folders open in it, and the empty folders the tree
  /// made in it, stay open and shown under their new paths.
  func noteRenamed(from old: String, to new: String) {
    func moved(_ path: String) -> String {
      FileDocuments.path(path, isAtOrUnder: old) ? new + path.dropFirst(old.count) : path
    }
    setCreatedFolders(Set(createdFolders.map(moved)))
    let renamed = Set(expanded.map(moved))
    if renamed != expanded { expanded = renamed }
    if let selectedPath, FileDocuments.path(selectedPath, isAtOrUnder: old) {
      self.selectedPath = moved(selectedPath)
    }
  }

  /// Where the selection goes if the item at `path` goes: read before the operation starts, while
  /// the tree still shows the item, since a listing may land first and take its row away.
  func neighbourIfDeleted(_ path: String) -> String? {
    guard let selectedPath, FileDocuments.path(selectedPath, isAtOrUnder: path) else { return nil }
    return Self.neighbour(of: path, in: rows)
  }

  /// The item at `path` is gone: nothing in it stays open, selected or shown. A selection in it
  /// moves to `neighbour` (`neighbourIfDeleted`, read before the delete), and that row takes the
  /// keyboard, as in Xcode's navigator: ⌘⌫ again deletes the next item, and the keyboard never
  /// drops out of the tree with the row it was on.
  func noteDeleted(_ path: String, neighbour: String? = nil) {
    let inside = { (other: String) in FileDocuments.path(other, isAtOrUnder: path) }
    // A neighbour says the selection was in the item when the delete started: a listing that
    // landed since may have cleared it already.
    let selectionWent = neighbour != nil || (selectedPath.map(inside) ?? false)
    setCreatedFolders(createdFolders.filter { !inside($0) })
    let kept = expanded.filter { !inside($0) }
    if kept != expanded { expanded = kept }
    guard selectionWent else { return }
    if selectedPath.map(inside) ?? false { clearSelection() }
    if let neighbour { selectAfterListing(neighbour, focus: true) }
  }

  /// The folders the tree made are now `folders`: the tree is built again when they changed, since
  /// a listing never names an empty folder, and so never shows one going or moving (#902).
  private func setCreatedFolders(_ folders: Set<String>) {
    guard folders != createdFolders else { return }
    createdFolders = folders
    reroot()
  }

  /// The row after `path` and everything in it, or else the row before it: where the selection
  /// goes when the item at `path` does.
  nonisolated static func neighbour(of path: String, in rows: [FileTreeRow]) -> String? {
    let items = rows.filter { $0.note == nil }.map(\.node.path)
    guard let index = items.firstIndex(of: path) else { return nil }
    let after = items[(index + 1)...].first { !FileDocuments.path($0, isAtOrUnder: path) }
    return after ?? (index > 0 ? items[index - 1] : nil)
  }

  /// The folders the tree made. One removed outside the app goes at the next listing
  /// (`pruneCreatedFolders`).
  private var shownCreatedFolders: Set<String> { createdFolders }

  /// Drops the folders the tree made that a local listing finds gone from disk since: Finder or a
  /// shell removed them. Read off the main actor, bounded as every listing read is; a host's tree
  /// keeps them until it moves, since it has no cheap way to look.
  private func pruneCreatedFolders(at location: RepositoryLocation) {
    guard !createdFolders.isEmpty, location.host == .local else { return }
    let folders = createdFolders
    let root = location.path
    Task { [weak self] in
      let present = await GitRepositoryProbe.blockingRead(
        "created\u{0}\(root)\u{0}\(folders.sorted().joined(separator: "\u{0}"))", timeout: 3
      ) { Self.presentFolders(folders, under: root) }
      guard let self, let present, self.currentLocation == location else { return }
      let kept = self.createdFolders.filter { !folders.contains($0) || present.contains($0) }
      guard kept != self.createdFolders else { return }
      self.createdFolders = kept
      self.reroot()
    }
  }

  /// Which of `folders`, relative to `root`, are folders on disk. Blocking: run off the main actor.
  nonisolated static func presentFolders(_ folders: Set<String>, under root: String) -> Set<String>
  {
    folders.filter {
      var isFolder: ObjCBool = false
      return FileManager.default.fileExists(
        atPath: (root as NSString).appendingPathComponent($0), isDirectory: &isFolder)
        && isFolder.boolValue
    }
  }

  /// The panel scrolled to the revealed row.
  func didScrollToReveal(_ scroll: RevealScroll) {
    if revealScroll == scroll { revealScroll = nil }
  }

  /// Note the root the tree now shows. Another root clears the selection, and drops a reveal
  /// waiting for any root but the new one.
  private func noteRevealRoot() {
    let root = revealRoot
    guard root != shownRevealRoot else { return }
    shownRevealRoot = root
    listedSinceReveal = false
    if selectedPath != nil { selectedPath = nil }
    if revealScroll != nil { revealScroll = nil }
    if let pending = pendingReveal, pending.root != root { pendingReveal = nil }
  }

  /// Where a revealed path is in the tree as shown and read so far.
  enum RevealLookup: Equatable {
    case found
    /// Inside an ignored folder that has not been read yet.
    case waiting
    case missing
  }

  /// Where `path` is among `roots`, walking through `folders` (what was read of ignored folders)
  /// where the listing stops.
  /// `below` is the folder `roots` are the children of ("" for the top): a tree shown at a
  /// subfolder lists only what is in it, by paths from the top.
  nonisolated static func lookUp(
    _ path: String, in roots: [FileNode], folders: [String: IgnoredFolder], below: String = ""
  ) -> RevealLookup {
    var nodes = roots
    var walked = below
    var rest = Substring(path)
    if !below.isEmpty {
      guard path.hasPrefix(below + "/") else { return .missing }
      rest = path.dropFirst(below.count + 1)
    }
    for part in rest.split(separator: "/").map(String.init) {
      walked = walked.isEmpty ? part : walked + "/" + part
      let current = walked
      guard let node = nodes.first(where: { $0.path == current }) else { return .missing }
      if current == path { return .found }
      guard node.isDirectory else { return .missing }
      guard node.isLazyFolder else {
        nodes = node.children ?? []
        continue
      }
      switch folders[current] {
      case .loaded(let children): nodes = children
      case .failed: return .missing
      case .loading, nil: return .waiting
      }
    }
    return .missing
  }

  /// Apply the waiting reveal once the tree shows its root and has listed: open the folders on
  /// its way and select its row. It stays waiting while a folder on its way is being read, and
  /// for a listing when the tree shown came from the cache without it; a path the tree doesn't
  /// have selects nothing, leaving its folders open as far as they go.
  private func applyPendingReveal() {
    guard let pending = pendingReveal, pending.root == nil || pending.root == revealRoot,
      state == .loaded
    else { return }
    // A reveal of the tree shown now (an operation's) walks from the folder the tree is at.
    let below = pending.root == nil ? subfolder : ""
    let opening = Self.revealAncestors(of: pending.path, below: below).filter {
      !expanded.contains($0)
    }
    if !opening.isEmpty {
      expanded.formUnion(opening)
      let allLazy = opening.allSatisfy { folder in
        rows.first { $0.node.path == folder }?.node.isLazyFolder ?? true
      }
      didOpen(opening, allLazy: allLazy)
    }
    switch Self.lookUp(pending.path, in: roots, folders: ignoredFolders, below: below) {
    case .found:
      pendingReveal = nil
      if selectedPath != pending.path { selectedPath = pending.path }
      revealScroll = RevealScroll(path: pending.path)
      if pending.focus { focusedAfterReveal = pending.path }
    case .waiting:
      break
    case .missing:
      if let after = pending.after {
        // The selection stays where the operation put it until a read that started after it
        // says the item isn't there.
        guard (readsSubfolderFromDisk ? plainReadsLanded : readsLanded) > after else { break }
        pendingReveal = nil
        if selectedPath == pending.path { selectedPath = nil }
      } else {
        if selectedPath != nil { selectedPath = nil }
        if listedSinceReveal { pendingReveal = nil }
      }
    }
  }

  // MARK: Ignored folders (#901)

  /// The ignored folders open in the rows shown now.
  private var openIgnoredFolders: [String] {
    rows.compactMap { row in
      row.note == nil && row.node.isLazyFolder && expanded.contains(row.node.path)
        ? row.node.path : nil
    }
  }

  /// Read each ignored folder open in the tree: all of them after a re-list, or only those never
  /// read (`unreadOnly`) when more of the tree shows.
  private func readOpenIgnoredFolders(unreadOnly: Bool = false) {
    for path in openIgnoredFolders where !unreadOnly || ignoredFolders[path] == nil {
      readIgnoredFolder(path)
    }
  }

  /// Read one level of the ignored folder at `path` where its files are, through the same File
  /// service the listing uses. One read per folder at a time, plus one follow-up.
  private func readIgnoredFolder(_ path: String) {
    guard let location = currentLocation else { return }
    if folderReads.contains(path) {
      folderRereads.insert(path)
      return
    }
    folderReads.insert(path)
    // A first read shows the spinner; a re-read keeps what shows, entries or a failure's note.
    if ignoredFolders[path] == nil { ignoredFolders[path] = .loading }
    let generation = folderGeneration
    Task { [weak self, runner, router] in
      let read = await FileTreeModel.readFolder(
        path, location: location, runner: runner, router: router)
      self?.finishFolderRead(path, read: read, generation: generation)
    }
  }

  private func finishFolderRead(_ path: String, read: IgnoredFolder, generation: UUID) {
    guard generation == folderGeneration else { return }
    folderReads.remove(path)
    switch (read, ignoredFolders[path]) {
    case (.failed(let failure), .loaded?) where !failure.lasts:
      // A re-read that failed for a reason of the moment keeps the entries shown. One that will
      // fail the same way (the folder is gone, or grew too big to list) replaces them with its
      // note, so they don't pass for current.
      break
    default:
      if ignoredFolders[path] != read { ignoredFolders[path] = read }
    }
    if folderRereads.remove(path) != nil { readIgnoredFolder(path) }
    updateWatchScope()
    // A folder inside it that was left open shows again.
    readOpenIgnoredFolders(unreadOnly: true)
    // A reveal inside it waited for this read.
    applyPendingReveal()
  }

  /// One level of the ignored folder at `path` as tree nodes, all ignored, or why it could not be
  /// read.
  nonisolated static func readFolder(
    _ path: String, location: RepositoryLocation, runner: StatusCommandRunning,
    router: RepositoryRouter
  ) async -> IgnoredFolder {
    do {
      let files = try await router.files(for: location, runner: runner)
      let entries = try await files.listDirectory(path: path)
      return .loaded(FileTreeBuilder.ignoredNodes(entries, in: path))
    } catch {
      return .failed(FolderReadFailure(error))
    }
  }

  /// The folders read from ignored folders: directories the watch knows of, so a change inside a
  /// closed one only marks the tree stale.
  private var readFolderDirectories: Set<String> {
    var directories = Set<String>()
    for case .loaded(let nodes) in ignoredFolders.values {
      for node in nodes where node.isDirectory { directories.insert(node.path) }
    }
    return directories
  }

  // MARK: Plain folders (#809)

  /// List `directories` (tree-relative, "" for the root) from disk, off the main actor, and graft
  /// them into the tree from `diskBase` down. Hidden entries are left out, as `ls` and Finder leave
  /// them. A base that cannot be read leaves nothing to show.
  ///
  /// One read at a time: directories asked for while one runs are read together once it finishes,
  /// so a burst of watch events costs one more read, not one each (#812 perf, F6).
  ///
  /// The read runs under the timeout, joining one of the same directories still blocked (a wedged
  /// mount), so a burst of watch events blocks one thread, not one each. A read that outruns it
  /// keeps whatever the tree shows; with nothing listed yet, the folder is unavailable.
  private func listPlain(_ directories: [String], at location: RepositoryLocation) {
    if plainTask != nil {
      plainPending = (plainPending ?? []).union(directories)
      return
    }
    readPlainDirectories(Set(directories), at: location)
  }

  private func readPlainDirectories(_ directories: Set<String>, at location: RepositoryLocation) {
    // Sorted, so the same directories make the same key.
    let wanted = directories.sorted()
    let key = (["plain", location.path] + wanted).joined(separator: "\u{0}")
    let id = UUID()
    readsStarted += 1
    let number = readsStarted
    plainTaskID = id
    let ignored = readsIgnoredSubfolder
    let base = diskBase ?? ""
    plainTask = Task { [weak self, readDirectories, diskReadTimeout] in
      let read = await GitRepositoryProbe.blockingRead(
        key + (ignored ? "\u{0}ignored" : ""), timeout: diskReadTimeout,
        {
          ignored
            ? (
              Self.readPlain(wanted, under: location.path, ignored: true),
              Self.realSubpath(base, under: location.path)
            )
            : (readDirectories(wanted, location.path), nil)
        })
      guard let self, self.plainTaskID == id else { return }
      self.plainTask = nil
      self.plainTaskID = nil
      let pending = self.plainPending
      self.plainPending = nil
      guard !Task.isCancelled, self.currentLocation == location, let base = self.diskBase
      else { return }
      defer { if let pending { self.readPlainDirectories(pending, at: location) } }
      let listed = read?.0
      if let read, self.diskBaseTarget != read.1 {
        self.diskBaseTarget = read.1
        self.updateWatchScope()
      }
      guard let listed else {
        if self.plainListings[base] == nil {
          self.setRoots([])
          self.state = .unavailable
        }
        return
      }
      for directory in wanted { self.plainListings[directory] = listed[directory] }
      guard self.plainListings[base] != nil else {
        self.setRoots([])
        self.state = .unavailable
        return
      }
      self.setRoots(self.plainTree(base))
      if self.state != .loaded { self.state = .loaded }
      self.readsLanded = max(self.readsLanded, number)
      self.plainReadsLanded = max(self.plainReadsLanded, number)
      self.applyPendingReveal()
      // A folder left open in an ignored one reads now it shows again.
      if ignored { self.readOpenIgnoredFolders(unreadOnly: true) }
    }
  }

  /// The plain folder's tree below `directory`, from what has been listed: an unlisted directory
  /// has no children yet.
  private func plainTree(_ directory: String) -> [FileNode] {
    (plainListings[directory] ?? []).map { node in
      guard node.isDirectory else { return node }
      return FileNode(
        name: node.name, path: node.path, isDirectory: true, children: plainTree(node.path),
        isIgnored: node.isIgnored, link: node.link)
    }
  }

  /// How many entries an ignored folder read here lists: all of them, as a plain folder is (a Rust
  /// `target/debug/deps` passes 20,000). The File service's cap keeps a host's reply small.
  nonisolated static let ignoredReadLimit = Int.max

  /// Read each of `directories` under `root`; a directory that cannot be read is missing from the
  /// result. Hidden entries are left out, as `ls` and Finder leave them. A folder in an ignored
  /// one (`ignored`, repository-relative) is read as the tree reads an opened ignored folder
  /// (#901): hidden entries too, every entry ignored, links leading inside followed.
  nonisolated static func readPlain(
    _ directories: [String], under root: String, ignored: Bool = false
  )
    -> [String: [FileNode]]
  {
    var result: [String: [FileNode]] = [:]
    if ignored {
      for directory in directories {
        guard
          let entries = try? NativeFileProvider.readDirectory(
            root: root, relative: directory, limit: ignoredReadLimit)
        else { continue }
        result[directory] = FileTreeBuilder.ignoredNodes(entries, in: directory)
      }
      return result
    }
    let manager = FileManager.default
    for directory in directories {
      let url =
        directory.isEmpty
        ? URL(fileURLWithPath: root, isDirectory: true)
        : URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(directory)
      guard
        let entries = try? manager.contentsOfDirectory(
          at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
      else { continue }
      let nodes = entries.map { entry -> FileNode in
        let name = entry.lastPathComponent
        let path = directory.isEmpty ? name : directory + "/" + name
        let isDirectory =
          (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        return FileNode(
          name: name, path: path, isDirectory: isDirectory, children: isDirectory ? [] : nil)
      }
      result[directory] = FileTreeBuilder.sorted(nodes)
    }
    return result
  }

  /// Where `relative` under `root` really is, root-relative, when a link on its way leads
  /// elsewhere inside the root: a terminal `cd`'d through a pnpm link (#901). Nil when it is where
  /// it says, or leads outside.
  nonisolated static func realSubpath(_ relative: String, under root: String) -> String? {
    guard !relative.isEmpty,
      let realRoot = realpath(root, nil).map({
        defer { free($0) }
        return String(cString: $0)
      }),
      let real = realpath((root as NSString).appendingPathComponent(relative), nil)
        .map({
          defer { free($0) }
          return String(cString: $0)
        }),
      real.hasPrefix(realRoot + "/")
    else { return nil }
    let inside = String(real.dropFirst(realRoot.count + 1))
    return inside == relative ? nil : inside
  }

  // MARK: Watching

  /// Watch `path`. The watch's filter runs off the main actor against `interest`, so a change
  /// the tree doesn't show (a `~/Library` write under a plain `~`, a save in a collapsed folder)
  /// never reaches the main actor (#812 perf, F3).
  private func startWatching(_ path: String) {
    updateWatchScope()
    let interest = interest
    let listings = listings
    let location = currentLocation
    // A change the tree doesn't show still changes the listing Go to File searches.
    interest.onStale = { [weak listings] in
      guard let location else { return }
      Task { @MainActor in listings?.noteChange(location) }
    }
    let watcher = HostFileWatcher(
      admit: { changed, overflow in interest.admit(changed, overflow: overflow) },
      onChange: { [weak self] _, _ in
        if let self, let location = self.currentLocation { self.listings.noteChange(location) }
        self?.reload()
      })
    watcher.start(path: path)
    self.watcher = watcher
    if let location, !isPlain { listings.beginWatching(location, by: self, alias: currentPath) }
  }

  /// `result`, a listing of the shared store, as the tree whose output `previous` signs sees it:
  /// unchanged when the store's tree is the one it already shows.
  private static func relative(
    _ result: TreeListing, to previous: ListingSignature?, in listings: FileListingStore,
    _ location: RepositoryLocation
  ) -> TreeListing {
    switch result {
    case .other: return result
    case .tree, .unchanged:
      guard let tree = listings.tree(for: location) else {
        if case .tree(let built) = result {
          return built.signature == previous ? .unchanged : result
        }
        return previous == nil ? .other(.interrupted) : .unchanged
      }
      return tree.signature == previous ? .unchanged : .tree(tree)
    }
  }

  /// Hand the watch's filter what the tree shows now.
  private func updateWatchScope() {
    guard let location = currentLocation, location.host == .local else {
      return interest.set(nil)
    }
    interest.set(
      WatchScope(
        root: location.path, plain: isPlain, base: isPlain ? "" : subfolder,
        visible: Set(visibleDirectories), known: listedDirectories.union(readFolderDirectories),
        home: home,
        awaitsRepository: state == .unavailable, links: openLinkedFolders))
  }

  /// Each shown folder that is a link leading inside the workroom (#901), by where it leads: an
  /// open one in the tree, and the folder a terminal `cd`'d into through one. pnpm can lead
  /// several links to one package.
  private var openLinkedFolders: [String: [String]] {
    var links: [String: [String]] = [:]
    for row in rows where row.note == nil && row.node.isDirectory {
      if let link = row.node.link, link.kind == .inside, expanded.contains(row.node.path) {
        links[link.target, default: []].append(row.node.path)
      }
    }
    if readsSubfolderFromDisk, let target = diskBaseTarget {
      links[target, default: []].append(subfolder)
    }
    return links
  }

  /// What the watch compares a change against: the tree's folder, how it lists, the folder it
  /// shows (`base`, repository-relative), the directories shown, and every directory the listing
  /// holds.
  struct WatchScope: Sendable {
    var root: String
    var plain: Bool
    var base: String
    var visible: Set<String>
    var known: Set<String>
    var home: String
    /// The folder lists as no repository: a `.git` appearing at its root (a `git init`) re-lists.
    var awaitsRepository = false
    /// Open folders that are links (#901): the repository path each leads to → the links' paths.
    /// The watch names a change by where it is, so one there counts as one in each link too.
    var links: [String: [String]] = [:]
  }

  /// What a batch of changes means for the tree: nothing, something it doesn't show (re-listed
  /// when the tree next shows more), or something it shows.
  enum WatchVerdict: Equatable, Sendable {
    case ignore
    case stale
    case reload
  }

  /// What `changed` (absolute paths, as the watch reports them) means for the tree in `scope`.
  ///
  /// A plain folder, or a repository too broad to watch whole (`~`, `/`), re-reads only for an
  /// entry of a shown directory (`touchesListed`). Any other repository walks each change down
  /// from the shown folder through what is expanded: an entry of a shown directory, a folder git
  /// doesn't list (a new one, or an ignored `node_modules`), or a removal all re-list; a change
  /// inside a collapsed folder, or outside the followed one, only marks the tree stale. git's own
  /// directories never count.
  nonisolated static func watchVerdict(
    _ changed: [String], overflow: Bool, scope: WatchScope, exists: (String) -> Bool
  ) -> WatchVerdict {
    if overflow { return .reload }
    // git's own directory never counts, except while the folder waits to become a repository.
    if scope.awaitsRepository, !scope.plain,
      changed.contains(where: {
        relativePath($0, root: scope.root).map { $0 == ".git" || $0.hasPrefix(".git/") } ?? false
      })
    {
      return .reload
    }
    if scope.plain || HostFileWatcher.isTooBroadToWatch(scope.root, home: scope.home) {
      return touchesListed(changed, root: scope.root, listed: scope.visible) ? .reload : .ignore
    }
    let baseParts = scope.base.split(separator: "/").map(String.init)
    var verdict = WatchVerdict.ignore
    for path in changed {
      guard let relative = relativePath(path, root: scope.root) else { continue }
      for shown in [relative] + linkedPaths(relative, links: scope.links) {
        let parts = shown.split(separator: "/").map(String.init)
        if parts.contains(".git") || parts.contains(".jj") { continue }
        switch repositoryVerdict(
          parts, baseParts: baseParts, path: path, scope: scope, exists: exists)
        {
        case .reload: return .reload
        case .stale: verdict = .stale
        case .ignore: break
        }
      }
    }
    return verdict
  }

  private nonisolated static func repositoryVerdict(
    _ parts: [String], baseParts: [String], path: String, scope: WatchScope,
    exists: (String) -> Bool
  ) -> WatchVerdict {
    guard parts.starts(with: baseParts) else { return .stale }
    var directory = scope.base
    for index in baseParts.count..<parts.count {
      if index == parts.count - 1 { return .reload }
      let candidate = directory.isEmpty ? parts[index] : directory + "/" + parts[index]
      if scope.visible.contains(candidate) {
        directory = candidate
        continue
      }
      if !scope.known.contains(candidate) { return .reload }
      return exists(path) ? .stale : .reload
    }
    // The shown folder itself.
    return .reload
  }

  /// `relative` as each open link folder that leads to it, or above it, shows it.
  private nonisolated static func linkedPaths(_ relative: String, links: [String: [String]])
    -> [String]
  {
    links.flatMap { target, paths -> [String] in
      if relative == target { return paths }
      guard relative.hasPrefix(target + "/") else { return [] }
      return paths.map { $0 + relative.dropFirst(target.count) }
    }
  }

  /// `path` relative to `root`, which the watch may name with a `/private` prefix; nil outside it.
  private nonisolated static func relativePath(_ path: String, root: String) -> String? {
    let trimmed = root == "/" ? "" : root
    for base in [trimmed, "/private" + trimmed] {
      if path == base { return "" }
      if path.hasPrefix(base + "/") { return String(path.dropFirst(base.count + 1)) }
    }
    return nil
  }

  /// Whether any of `changed` (absolute paths, as the watch reports them) is an entry of a listed
  /// directory of the plain folder at `root`. The watch may name `/private/var` for `/var`.
  nonisolated static func touchesListed(_ changed: [String], root: String, listed: Set<String>)
    -> Bool
  {
    let trimmed = root == "/" ? "" : root
    let bases = [trimmed, "/private" + trimmed]
    return changed.contains { path in
      for base in bases where path == base || path.hasPrefix(base + "/") {
        let relative = String(path.dropFirst(min(path.count, base.count + 1)))
        // Hidden entries are never listed, so a `.zsh_history` write in `~` re-reads nothing.
        if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
        let parent = (relative as NSString).deletingLastPathComponent
        if listed.contains(parent) || listed.contains(relative) { return true }
      }
      return false
    }
  }

  /// Ignore pure VCS-internal churn (git writing `.git/`) so the tree doesn't self-trigger an endless
  /// reload; any real working-tree edit still refreshes it. `.jj/` too: a colocated repo left from jj
  /// can still have `jj` run in it, and Workroom never writes `.jj`. The paths are ABSOLUTE host
  /// paths, so the tests need the leading slash. An `overflow` batch says some changes are unlisted,
  /// so it is relevant whatever the listed paths are.
  nonisolated static func isRelevantChange(_ changed: [String], overflow: Bool) -> Bool {
    overflow || changed.contains { !$0.contains("/.git/") && !$0.contains("/.jj/") }
  }

  // MARK: Listing

  /// The outcome of listing a working tree — richer than a bare optional so a killed probe can be
  /// told apart from a genuine "not a repo" or "tool missing".
  enum ListResult: Equatable, Sendable {
    case listing([String])
    /// git yielded no listing for an ordinary reason (not a repo, tool missing).
    case unavailable
    /// The listing exceeded the capture cap. Distinct from `.unavailable` because the repo is fine and
    /// the answer is "too many files to list", and never shown as a shortened tree.
    case tooLarge
    /// The probe was killed by a signal — our own cancellation is caught earlier by the caller
    /// checking `Task.isCancelled`, so reaching this means an EXTERNAL kill (OS memory pressure, a
    /// crash). Distinct from `.unavailable`: this says nothing about whether `path` is a repo, so
    /// the caller must not blank an existing tree over it — the sensible read is "try again", not
    /// "this isn't a repo any more".
    case interrupted
    /// The file service refused or failed this once (daemon lock contention, a full request budget,
    /// an I/O error). Like `.interrupted`, it says nothing about the tree, so an existing one stays.
    case transient(String)
    case failed(RepositoryRoutingError)
  }

  /// A listing's output, by length and digest: what tells a re-list that changed nothing.
  struct ListingSignature: Equatable, Sendable {
    let length: Int
    let digest: Data

    nonisolated init(_ output: String) {
      let bytes = Data(output.utf8)
      length = bytes.count
      digest = Data(SHA256.hash(data: bytes))
    }
  }

  /// A built listing: its tree, every directory in it, and the output it was built from.
  struct BuiltTree: Sendable {
    let roots: [FileNode]
    let directories: Set<String>
    let signature: ListingSignature
    /// The ignored listing it was built from, kept for a re-list whose ignored listing fails.
    var ignored = ""
    /// The repositories inside the working tree that the listing names, which git lists once,
    /// with a trailing `/`, and never walks. The tree shows each as a row; Go to File skips them.
    var nestedRepositories: Set<String> = []
    /// The submodules `.gitmodules` names, which git lists like files: the store reads them
    /// after listing (`FileListingStore`). Go to File skips them.
    var submodules: Set<String> = []
  }

  /// What `listTree` hands the main actor: a finished tree, word that the output is the one the
  /// tree was built from, or why there is no listing.
  enum TreeListing: Sendable {
    case unchanged
    case tree(BuiltTree)
    case other(ListResult)
  }

  /// The cache key of `location`'s tree.
  nonisolated static func treeKey(_ location: RepositoryLocation) -> String {
    "\(location.host)\u{0}\(location.path)"
  }

  /// The key of the folder at `path` on this Mac, spelled as given, unresolved: what a watcher
  /// names before the path is canonicalized.
  nonisolated static func treeKey(localPath path: String) -> String {
    "\(HostID.local)\u{0}\(path)"
  }

  /// List `location` and build its tree, all off the main actor. Output whose signature is
  /// `previous` builds nothing. An ignored listing that fails this time keeps `previousIgnored`,
  /// the one the tree shown was built from, so one timeout doesn't drop every ignored file.
  nonisolated static func listTree(
    location: RepositoryLocation, runner: StatusCommandRunning,
    router: RepositoryRouter = .shared, unless previous: ListingSignature?,
    previousIgnored: String = ""
  ) async -> TreeListing {
    switch await fetch(location: location, runner: runner, router: router, ignored: true) {
    case .result(let result):
      return .other(result)
    case .output(let output, let ignored):
      let ignored = ignored ?? previousIgnored
      return (try? await runBlocking { build(output, ignored: ignored, unless: previous) })
        ?? .other(.interrupted)
    }
  }

  /// The tree `output` and the ignored listing's `ignored` list, or `.unchanged` when they are the
  /// outputs `previous` signs.
  nonisolated static func build(
    _ output: String, ignored: String = "", unless previous: ListingSignature?
  ) -> TreeListing {
    // Length-prefixed, so no split of the same bytes between the two signs the same.
    let signature = ListingSignature("\(output.utf8.count)\u{0}" + output + ignored)
    if signature == previous { return .unchanged }
    let paths = FileListing.parse(output)
    let roots = FileTreeBuilder.build(from: paths, ignored: FileListing.parseIgnored(ignored))
    let nested = Set(paths.lazy.filter { $0.hasSuffix("/") }.map { String($0.dropLast()) })
    var directories = Set<String>()
    func collect(_ nodes: [FileNode]) {
      for node in nodes where node.isDirectory {
        directories.insert(node.path)
        collect(node.children ?? [])
      }
    }
    collect(roots)
    return .tree(
      BuiltTree(
        roots: roots, directories: directories, signature: signature, ignored: ignored,
        nestedRepositories: nested))
  }

  /// A listing error that's neither truncation nor a routing verdict. The daemon reports a vanished
  /// working directory and an I/O hiccup as the same `Io` failure, so the disk decides, for every
  /// error: a folder that is confirmed gone (or no longer a directory) is `.unavailable` and blanks
  /// the tree; anything else, including a check that itself failed, keeps it.
  /// `onThisMac` false for a path on a remote host, which says nothing about this Mac's disk.
  nonisolated static func listFailure(_ error: Error, path: String, onThisMac: Bool = true) async
    -> ListResult
  {
    var gone = false
    if onThisMac {
      gone =
        (try? await runBlocking { () -> Bool in
          // Not `fileExists`, which is also false when existence cannot be determined (a parent
          // directory that became unreadable), and would blank a tree that is still there.
          do {
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey])
            return values.isDirectory == false
          } catch CocoaError.fileReadNoSuchFile {
            return true
          } catch {
            return false
          }
        }) ?? false
    }
    if gone { return .unavailable }
    if case VCSError.lockContention = error {
      return .transient("The repository is busy.")
    }
    return .transient(error.localizedDescription)
  }

  /// git listing is allowed without registration. WHERE the listing runs — this process, or
  /// workroomd — is `router.files`'s decision.
  nonisolated static func list(
    location: RepositoryLocation, runner: StatusCommandRunning,
    router: RepositoryRouter = .shared
  ) async -> ListResult {
    switch await fetch(location: location, runner: runner, router: router, ignored: false) {
    case .output(let output, _): return .listing(FileListing.parse(output))
    case .result(let result): return result
    }
  }

  /// A listing's raw output and, when asked for, the ignored listing's ("" without it), or why
  /// there is none.
  private enum Fetched: Sendable {
    /// `ignored` is `nil` when the ignored listing failed this time.
    case output(String, ignored: String?)
    case result(ListResult)
  }

  /// The ignored listing's output: "" when there is none to have (not asked for, or a host whose
  /// daemon predates it, #901), `nil` when this attempt failed (a timeout, a dropped connection, a
  /// listing too large to answer). Ignored files are extra to the tree, so either way every other
  /// file still shows; a failed attempt keeps the ignored files the tree last showed.
  private nonisolated static func ignoredOutput(_ files: FileProviding, wanted: Bool) async
    -> String?
  {
    guard wanted else { return "" }
    do {
      let result = try await files.listIgnored()
      return result.ok ? result.stdout : nil
    } catch FileServiceError.failed(DaemonFileProvider.unknownMethod) {
      return ""
    } catch {
      return nil
    }
  }

  private nonisolated static func fetch(
    location: RepositoryLocation, runner: StatusCommandRunning, router: RepositoryRouter,
    ignored: Bool
  ) async -> Fetched {
    let onThisMac = location.host == .local
    if onThisMac {
      // A folder without its own `.git` (e.g. a workspace Jujutsu made before #266) is no
      // repository: git run there would discover an ANCESTOR repository and list that tree instead.
      let root = URL(fileURLWithPath: location.path)
      guard (try? await runBlocking({ isGitRepo(at: root) })) == true else {
        return .result(.unavailable)
      }
    }
    let files: FileProviding
    do {
      files = try await router.files(for: location, runner: runner)
    } catch {
      return .result(.failed(error as? RepositoryRoutingError ?? .unavailable(location.host)))
    }
    // Beside the listing, not after it, so a re-list takes as long as the slower of the two.
    async let ignoredListing = ignoredOutput(files, wanted: ignored)
    let result: CommandResult
    do {
      result = try await files.list()
    } catch FileServiceError.listingTruncated {
      return .result(.tooLarge)
    } catch let error as RepositoryRoutingError {
      return .result(.failed(error))
    } catch {
      return .result(await listFailure(error, path: location.path, onThisMac: onThisMac))
    }
    if result.ok { return .output(result.stdout, ignored: await ignoredListing) }
    // A killed probe is not evidence `path` isn't a repo. `timedOut` implies `signaled` (the
    // timeout SIGTERMs the child), and a timeout says nothing about an EXTERNAL kill —
    // `CommandResult.signaled`'s own doc says to test it first. Left as `.interrupted` it would also
    // leave a first load spinning forever.
    return .result(result.signaled && !result.timedOut ? .interrupted : .unavailable)
  }
}

/// What the Files watch compares changes against, off the main actor: the latest `WatchScope`
/// the model handed it, and whether a change it doesn't show has arrived since the last listing.
/// `@unchecked Sendable`: every field is read and written under `lock`.
private final class WatchInterest: @unchecked Sendable {
  private let lock = NSLock()
  private var scope: FileTreeModel.WatchScope?
  private var stale = false
  private var storedOnStale: (@Sendable () -> Void)?
  /// Told when a change the tree doesn't show arrives: the shared listing is stale all the same.
  var onStale: (@Sendable () -> Void)? {
    get { lock.withLock { storedOnStale } }
    set { lock.withLock { storedOnStale = newValue } }
  }

  func set(_ scope: FileTreeModel.WatchScope?) { lock.withLock { self.scope = scope } }

  /// Whether a change the tree doesn't show arrived since the last listing; clears it.
  func takeStale() -> Bool {
    lock.withLock {
      defer { stale = false }
      return stale
    }
  }

  func clearStale() { lock.withLock { stale = false } }

  /// Whether `changed` re-lists the tree. Runs on the watch's own thread, never the main actor.
  func admit(_ changed: [String], overflow: Bool) -> Bool {
    guard let scope = lock.withLock({ self.scope }) else { return overflow }
    let verdict = FileTreeModel.watchVerdict(
      changed, overflow: overflow, scope: scope,
      exists: { FileManager.default.fileExists(atPath: $0) })
    switch verdict {
    case .reload: return true
    case .stale:
      lock.withLock { stale = true }
      onStale?()
      return false
    case .ignore: return false
    }
  }
}
