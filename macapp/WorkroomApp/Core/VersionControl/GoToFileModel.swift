import Combine
import Foundation
import FuzzyMatch
import WorkroomSystem
import WorkroomVCS

/// What Go to File (⌘P, #903) searches, and where the file it finds opens: from the focused
/// window's target. A workroom's or project's working tree; for a standalone terminal, a terminal
/// group or the Quick Terminal, the repository containing the terminal's folder (ADR 0089).
struct GoToFileScope: Hashable {
  enum Repository: Hashable {
    /// A remote workroom's tree, by its location on its host.
    case location(RepositoryLocation)
    /// A repository's root on this Mac.
    case folder(String)
    /// A terminal's folder on this Mac: the repository containing it is found when the box opens.
    case containing(String)
    /// Not a git repository: the box says so, and the menu item is off.
    case none
  }

  var repository: Repository
  /// The target the file opens in.
  var target: TerminalTarget
  /// The folder the listing's paths are relative to when it isn't `target`'s own
  /// (`FileDescriptor.root`). Nil for a workroom's or project's own tree. Set for
  /// `.containing` once the repository is found.
  var root: String?

  /// Whether there is a repository to search, as far as is known before the box opens.
  var isRepository: Bool { repository != .none }

  /// The scope of `target`, given the terminal folder it follows and, when it is known, the
  /// repository that folder is in. A workroom or project is its own tree; anything else follows a
  /// terminal.
  static func make(
    target: TerminalTarget, followsTerminal: Bool, folder: String?,
    followed: FollowedFolder?
  ) -> GoToFileScope {
    guard followsTerminal else {
      if target.isRemoteWorkroom {
        return GoToFileScope(
          repository: target.remoteLocation.map(Repository.location) ?? .none, target: target)
      }
      return GoToFileScope(repository: .folder(target.path), target: target)
    }
    if let followed, followed.folder == folder || folder == nil {
      if let repository = followed.repository {
        return GoToFileScope(
          repository: .folder(repository.root), target: target, root: repository.root)
      }
      if followed.isOutsideRepository {
        return GoToFileScope(repository: .none, target: target)
      }
    }
    guard let folder = folder ?? followed?.folder else {
      return GoToFileScope(repository: .none, target: target)
    }
    return GoToFileScope(repository: .containing(folder), target: target)
  }
}

extension GoToFileScope {
  /// The repository this scope searches, and the folder on this Mac its paths are relative to
  /// (`root`): the repository's root for `.containing`, else the scope's own `root`. Nil outside a
  /// repository. Tells `listings` which folders on this Mac are the repository.
  @MainActor
  func resolveRepository(
    listings: FileListingStore,
    resolveContaining: @Sendable (String) async -> GitRepositoryProbe.Discovery
  ) async -> (location: RepositoryLocation, root: String?)? {
    switch repository {
    case .none:
      return nil
    case .location(let location):
      return (location, root)
    case .folder(let path):
      guard let location = await GitRepositoryProbe.localLocation(path) else { return nil }
      listings.remember(alias: path, for: location)
      return (location, root)
    case .containing(let folder):
      guard case .repository(let repository) = await resolveContaining(folder) else { return nil }
      guard let location = await GitRepositoryProbe.localLocation(repository.root) else {
        return nil
      }
      listings.remember(alias: repository.root, for: location)
      return (location, repository.root)
    }
  }
}

/// One row of Go to File's results: a file, its name and folder, and which of their characters the
/// query matched.
struct GoToFileRow: Identifiable, Equatable {
  /// Repository-relative.
  let path: String
  var id: String { path }
  /// The file's name.
  var name: String { (path as NSString).lastPathComponent }
  /// The folder it is in, with a trailing `/`; "" at the repository's root.
  var folder: String {
    let folder = (path as NSString).deletingLastPathComponent
    return folder.isEmpty ? "" : folder + "/"
  }
  /// The matched characters, as offsets into `path.unicodeScalars`.
  let matched: [Int]

  /// The matched offsets that fall in the name, as offsets into `name.unicodeScalars`.
  var nameMatches: [Int] {
    let start = path.unicodeScalars.count - name.unicodeScalars.count
    return matched.filter { $0 >= start }.map { $0 - start }
  }

  /// The matched offsets that fall in the folder, as offsets into `folder.unicodeScalars`.
  var folderMatches: [Int] {
    let end = folder.unicodeScalars.count
    return matched.filter { $0 < end }
  }
}

/// Go to File's state while its box is open (#903): the repository it searches, its listing, the
/// query and the results. One per box; the listing behind it is the app's shared one
/// (`FileListingStore`), so opening the box again finds it at once.
@MainActor
final class GoToFileModel: ObservableObject {
  enum Phase: Equatable {
    /// Finding the repository, before anything is known of it.
    case resolving
    /// Not a git repository.
    case notARepository
    /// The repository has never been listed: "Listing files…".
    case listing
    /// The listing failed, and nothing was listed before. `retryable` offers Try Again.
    case failed(String, retryable: Bool)
    /// Results show.
    case ready
  }

  /// How many results show at most.
  static let limit = 50

  @Published private(set) var phase: Phase = .resolving
  /// The listing shown is an earlier one: the host isn't answering.
  @Published private(set) var showsEarlierListing = false
  @Published var query = "" {
    didSet { if query != oldValue { search() } }
  }
  @Published private(set) var rows: [GoToFileRow] = []
  /// How many more files match than show.
  @Published private(set) var more = 0
  /// Whether the rows are the recent files: nothing is typed.
  @Published private(set) var showsRecents = false
  @Published var selection = 0

  let scope: GoToFileScope
  private let listings: FileListingStore
  private let recents: RecentFiles
  private let resolveContaining: @Sendable (String) async -> GitRepositoryProbe.Discovery
  /// The repository being searched, once found.
  private(set) var location: RepositoryLocation?
  /// The folder `location` is on this Mac, for a file's `root` and the recent files' key.
  private var root: String?
  private var corpus: GoToFileCorpus?
  private var searcher: FuzzySearcher?
  private var refreshing: Task<Void, Never>?
  /// A change arrived while `refreshing` ran: list again once it ends.
  private var refreshAgain = false
  private var staleWatch: AnyCancellable?
  private var task: Task<Void, Never>?

  /// Go to Line (#900): moves the caret in the file tab the box opened over, when it opened over
  /// one showing its text. Nil elsewhere: a bare `:42` then asks for a file first.
  let goToLine: ((FileReveal) -> Void)?

  init(
    scope: GoToFileScope, query: String = "", goToLine: ((FileReveal) -> Void)? = nil,
    listings: FileListingStore = .shared, recents: RecentFiles = .shared,
    resolveContaining: @escaping @Sendable (String) async -> GitRepositoryProbe.Discovery = {
      await ShellEnvironment.settled()
      return await GitRepositoryProbe().discoverRepository(containing: $0)
    }
  ) {
    self.query = query
    self.goToLine = goToLine
    self.scope = scope
    self.listings = listings
    self.recents = recents
    self.resolveContaining = resolveContaining
    root = scope.root
  }

  deinit {
    task?.cancel()
    refreshing?.cancel()
  }

  /// Find the repository and show its listing: at once when one is held, listed again in the
  /// background unless it is fresh.
  func start() {
    task?.cancel()
    task = Task { [weak self] in
      guard let self else { return }
      guard let location = await self.resolve() else {
        self.phase = .notARepository
        return
      }
      self.location = location
      let key = FileTreeModel.treeKey(location)
      // A change while the box is open lists again, and the results update in place.
      self.staleWatch = self.listings.didGoStale
        .filter { $0 == key }
        .sink { [weak self] _ in self?.refresh() }
      if let tree = self.listings.tree(for: location) {
        await self.show(tree)
        if !self.listings.isFresh(location) { self.refresh() }
      } else {
        self.phase = .listing
        self.refresh()
      }
    }
  }

  /// The repository's location, nil outside one.
  private func resolve() async -> RepositoryLocation? {
    guard
      let resolved = await scope.resolveRepository(
        listings: listings, resolveContaining: resolveContaining)
    else { return nil }
    root = resolved.root
    return resolved.location
  }

  /// List the repository again, and show what it lists.
  func refresh() {
    guard let location else { return }
    // A change during a listing may be missing from it: list once more when it ends.
    guard refreshing == nil else {
      refreshAgain = true
      return
    }
    refreshing = Task { [weak self, listings] in
      let result = await listings.list(location)
      guard let self, !Task.isCancelled else { return }
      self.refreshing = nil
      defer {
        if self.refreshAgain {
          self.refreshAgain = false
          self.refresh()
        }
      }
      if let tree = listings.tree(for: location) {
        await self.show(tree)
        self.showsEarlierListing = Self.isFailure(result) && location.host != .local
        if self.phase != .ready { self.phase = .ready }
        return
      }
      switch result {
      case .other(let failure):
        self.phase = Self.phase(for: failure)
      case .tree, .unchanged:
        self.phase = .failed("The file listing was interrupted.", retryable: true)
      }
    }
  }

  /// Try Again, after a failure that may not recur.
  func retry() {
    guard case .failed(_, retryable: true) = phase else { return }
    phase = .listing
    refresh()
  }

  private static func isFailure(_ result: FileTreeModel.TreeListing) -> Bool {
    if case .other = result { return true }
    return false
  }

  /// What a listing that left nothing to show says, in the words Files uses.
  static func phase(for failure: FileTreeModel.ListResult) -> Phase {
    switch failure {
    case .unavailable: .notARepository
    case .tooLarge:
      .failed(FileServiceError.listingTruncated.localizedDescription, retryable: false)
    case .failed(let error):
      .failed(
        error.localizedDescription,
        retryable: { if case .unavailable = error { true } else { false } }())
    case .interrupted: .failed("The file listing was interrupted.", retryable: true)
    case .transient(let message): .failed(message, retryable: true)
    case .listing: .failed("The file listing was interrupted.", retryable: true)
    }
  }

  /// Search `tree` from now on, keeping the query and selection.
  private func show(_ tree: FileTreeModel.BuiltTree) async {
    guard corpus?.signature != tree.signature else {
      if phase != .ready { phase = .ready }
      return
    }
    let corpus = await GoToFileCorpus.make(tree, key: location.map(FileTreeModel.treeKey) ?? "")
    guard !Task.isCancelled else { return }
    self.corpus = corpus
    searcher = FuzzySearcher(corpus: corpus.corpus)
    recents.prune(recentKey) { corpus.index[$0] != nil }
    phase = .ready
    search()
  }

  /// The key the recent files of this repository are kept under.
  var recentKey: String { RecentFiles.key(target: scope.target.id, root: root) }

  /// The folder a found file's path is relative to (`FileDescriptor.root`).
  var fileRoot: String? { root }

  /// Run the query over the listing, or list the recent files when it is empty.
  private func search() {
    guard let corpus, let searcher else { return }
    let parsed = FuzzyQuery(query)
    let previous = rows.indices.contains(selection) ? rows[selection].path : nil
    if parsed.isEmpty {
      showsRecents = parsed.line == nil
      rows =
        showsRecents
        ? recents.files(for: recentKey).filter { corpus.index[$0] != nil }
          .map { GoToFileRow(path: $0, matched: []) } : []
      more = 0
    } else {
      showsRecents = false
      var recency: [Int: Int] = [:]
      for (rank, path) in recents.files(for: recentKey).enumerated() {
        if let index = corpus.index[path] { recency[index] = rank }
      }
      let results = searcher.search(parsed, limit: Self.limit, recency: recency)
      rows = results.matches.map {
        GoToFileRow(path: corpus.corpus[$0.index], matched: $0.positions)
      }
      more = max(0, results.total - rows.count)
    }
    // The selection stays on the file it was on while it still shows, else goes to the top.
    selection = previous.flatMap { path in rows.firstIndex { $0.path == path } } ?? 0
  }

  /// The line and column the query asks for, if any.
  var reveal: FileReveal? {
    let parsed = FuzzyQuery(query)
    return parsed.line.map { FileReveal(line: $0, column: parsed.column) }
  }

  /// Whether `query` is a line number alone (`:42`): Go to Line's (#900), not Go to File's.
  static func isBareLine(_ query: String) -> Bool {
    let parsed = FuzzyQuery(query)
    return parsed.isEmpty && parsed.line != nil
  }

  /// Whether the box is Go to Line's (#900): it opened over a file tab, and the query starts with
  /// `:`. It then lists no files, whatever the repository's state.
  var isGoToLine: Bool {
    goToLine != nil && query.trimmingCharacters(in: .whitespaces).hasPrefix(":")
  }

  /// Where Return puts the caret in Go to Line: the query's line and column, once it has a line.
  var lineReveal: FileReveal? {
    isGoToLine && Self.isBareLine(query) ? reveal : nil
  }

  /// Move the selection by `step`, stopping at either end.
  func move(_ step: Int) {
    guard !rows.isEmpty else { return }
    selection = min(max(selection + step, 0), rows.count - 1)
  }

  /// The file Return opens.
  var selectedPath: String? { rows.indices.contains(selection) ? rows[selection].path : nil }

  /// What VoiceOver hears as the results change: how many files match.
  var countAnnouncement: String {
    let count = rows.count + more
    return count == 1 ? "1 file" : "\(count.formatted()) files"
  }
}

/// A listing prepared for searching: its files, the matcher's corpus over them, and each file's
/// index. Prepared off the main actor, and kept for the few repositories searched last, so opening
/// the box again costs nothing.
final class GoToFileCorpus: @unchecked Sendable {
  let signature: FileTreeModel.ListingSignature
  /// The submodules left out, read apart from the listing: a change to them alone re-prepares.
  let submodules: Set<String>
  let corpus: FuzzyCorpus
  let index: [String: Int]

  private init(
    signature: FileTreeModel.ListingSignature, submodules: Set<String>, files: [String]
  ) {
    self.signature = signature
    self.submodules = submodules
    corpus = FuzzyCorpus(files)
    var index: [String: Int] = [:]
    index.reserveCapacity(files.count)
    for (offset, path) in files.enumerated() { index[path] = offset }
    self.index = index
  }

  @MainActor private static var recent = RecentCache<String, GoToFileCorpus>(capacity: 4)

  /// `tree` prepared, from the cache when it was prepared before.
  @MainActor static func make(_ tree: FileTreeModel.BuiltTree, key: String) async
    -> GoToFileCorpus
  {
    if let cached = recent.value(for: key), cached.signature == tree.signature,
      cached.submodules == tree.submodules
    {
      return cached
    }
    let made = await Task.detached(priority: .userInitiated) {
      GoToFileCorpus(signature: tree.signature, submodules: tree.submodules, files: tree.files)
    }.value
    recent.store(made, for: key)
    return made
  }
}
