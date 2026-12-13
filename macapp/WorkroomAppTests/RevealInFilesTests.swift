import Synchronization
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Reveal in Files (#906): which folders open for a path, a reveal waiting for its tree to list,
/// and what drops it or clears the selection. The Files panel and the store only wire these up.
@MainActor
final class RevealInFilesTests: XCTestCase {
  private var dirs: [String] = []
  private var models: [FileTreeModel] = []

  override func tearDown() async throws {
    for model in models { model.activate(path: nil) }
    for dir in dirs { try? FileManager.default.removeItem(atPath: dir) }
  }

  private func checkout() throws -> String {
    let dir = NSTemporaryDirectory() + "reveal-\(UUID().uuidString)"
    try makeGitCheckout(atPath: dir)
    dirs.append(dir)
    return dir
  }

  private func model(_ service: RevealFileService) -> FileTreeModel {
    let router = RepositoryRouter(localFiles: { RevealFiles(context: $0, service: service) })
    let model = FileTreeModel(router: router)
    models.append(model)
    return model
  }

  private func waitUntil(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("condition not reached", file: file, line: line)
  }

  // MARK: Pure parts

  func testTheFoldersThatOpenAreThePathsAncestorsNeverThePathItself() {
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "src/app/main.swift"), ["src", "src/app"])
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "src/app"), ["src"], "a folder stays shut")
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "README.md"), [])
    XCTAssertEqual(FileTreeModel.revealAncestors(of: ""), [])
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "./src//app/main.swift"), ["src", "src/app"])
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "src/app/"), ["src"])
    XCTAssertEqual(
      FileTreeModel.revealAncestors(of: "src/app/main.swift", below: "src"), ["src/app"],
      "the folder the tree shows, and those above it, are not rows")
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "lib/a.swift", below: "src"), [])
    XCTAssertEqual(FileTreeModel.revealAncestors(of: "src", below: "src"), [])
  }

  func testALookUpWalksIntoWhatWasReadOfIgnoredFolders() {
    let roots = FileTreeBuilder.build(
      from: ["src/a.swift"], ignored: FileListing.parseIgnored("node_modules/\0"))
    XCTAssertEqual(FileTreeModel.lookUp("src/a.swift", in: roots, folders: [:]), .found)
    XCTAssertEqual(FileTreeModel.lookUp("src", in: roots, folders: [:]), .found)
    XCTAssertEqual(FileTreeModel.lookUp("src/b.swift", in: roots, folders: [:]), .missing)
    XCTAssertEqual(FileTreeModel.lookUp("src/a.swift/x", in: roots, folders: [:]), .missing)
    XCTAssertEqual(
      FileTreeModel.lookUp("node_modules/left-pad/index.js", in: roots, folders: [:]), .waiting,
      "an ignored folder not read yet may hold it")
    let read = FileTreeBuilder.ignoredNodes(
      [FileDirectoryEntry(name: "left-pad", directory: true)], in: "node_modules")
    XCTAssertEqual(
      FileTreeModel.lookUp(
        "node_modules/left-pad/index.js", in: roots, folders: ["node_modules": .loaded(read)]),
      .waiting)
    XCTAssertEqual(
      FileTreeModel.lookUp(
        "node_modules/gone.js", in: roots, folders: ["node_modules": .loaded(read)]),
      .missing)
  }

  // MARK: The model

  /// The store asks for a reveal as it points the tree at the target, before the tree has listed
  /// it: the reveal waits, then opens the path's folders and selects its row.
  func testARevealWaitsForTheTreeToListThenOpensItsFoldersAndSelectsIt() async throws {
    let dir = try checkout()
    let service = RevealFileService(gated: true)
    let model = model(service)
    model.activate(path: dir)
    model.reveal("src/app/main.swift", root: .path(dir))
    try await waitUntil { service.listings == 1 }
    XCTAssertNil(model.selectedPath, "nothing is selected before the tree lists")
    XCTAssertEqual(model.expanded, [])

    service.release()
    try await waitUntil { model.selectedPath == "src/app/main.swift" }
    XCTAssertEqual(model.expanded, ["src", "src/app"])
    XCTAssertEqual(model.revealScroll?.path, "src/app/main.swift")
    XCTAssertTrue(model.rows.contains { $0.node.path == "src/app/main.swift" })
    XCTAssertFalse(model.expanded.contains("src/app/main.swift"))
  }

  /// A reveal made while the tree shows another workroom waits for the store's activation of its
  /// own, rather than opening folders in the tree shown.
  func testARevealForAnotherTreeAppliesOnlyOnceTheTreeShowsIt() async throws {
    let first = try checkout()
    let second = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: first)
    try await waitUntil { model.state == .loaded }

    model.reveal("src/app/main.swift", root: .path(second))
    XCTAssertNil(model.selectedPath)
    XCTAssertEqual(model.expanded, [], "the tree shown is left as it was")

    model.activate(path: second)
    try await waitUntil { model.selectedPath == "src/app/main.swift" }
    XCTAssertEqual(model.expanded, ["src", "src/app"])
  }

  /// A reveal still waiting when the tree moves to a folder it isn't for is dropped: coming back
  /// later reveals nothing.
  func testAWaitingRevealIsDroppedWhenTheTreeMovesElsewhere() async throws {
    let first = try checkout()
    let second = try checkout()
    let service = RevealFileService(gated: true)
    let model = model(service)
    model.activate(path: first)
    model.reveal("src/app/main.swift", root: .path(first))
    try await waitUntil { service.listings == 1 }

    model.activate(path: second)
    service.release()
    service.gated = false
    service.release()
    try await waitUntil { model.state == .loaded }
    model.activate(path: first)
    try await waitUntil { model.state == .loaded && service.listings >= 3 }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(model.selectedPath)
    XCTAssertFalse(model.expanded.contains("src"))
  }

  /// The selection belongs to the tree it was made in: another tree clears it. A click on another
  /// row moves it there, so ⌘⌫ and the arrow keys act on the row clicked (#902).
  func testTheSelectionClearsOnAnotherTreeAndOnAClickOnAnotherRow() async throws {
    let first = try checkout()
    let second = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: first)
    model.reveal("src/lib.swift", root: .path(first))
    try await waitUntil { model.selectedPath == "src/lib.swift" }

    model.userSelected("src/lib.swift")
    XCTAssertEqual(model.selectedPath, "src/lib.swift", "a click on the row itself keeps it")
    model.userSelected("README.md")
    XCTAssertEqual(model.selectedPath, "README.md", "a click on another row selects it")

    model.reveal("src/lib.swift", root: .path(first))
    XCTAssertEqual(model.selectedPath, "src/lib.swift", "a listed tree reveals at once")
    model.activate(path: second)
    XCTAssertNil(model.selectedPath)
    XCTAssertNil(model.revealScroll)
    model.activate(path: first)
    try await waitUntil { model.state == .loaded }
    XCTAssertNil(model.selectedPath, "returning to the tree doesn't bring the selection back")
  }

  /// An item a Files tree operation made (#902) is selected once a listing shows it, though a
  /// listing that started before the operation, and lacks it, lands first.
  func testAnOperationsItemWaitsForAListingStartedAfterIt() async throws {
    let first = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: first)
    try await waitUntil { model.state == .loaded }
    service.gated = true
    model.reload()
    try await waitUntil { service.listings == 2 }

    // The operation: the file is made, then the tree is asked to show it.
    service.extra = ["src/new.swift"]
    model.selectAfterListing("src/new.swift")
    model.reload()
    service.release()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(model.selectedPath, "the stale listing lacks it")
    try await waitUntil { service.listings == 3 }
    service.release()
    try await waitUntil { model.selectedPath == "src/new.swift" }
    XCTAssertEqual(model.focusedAfterReveal, "src/new.swift", "the row takes the focus")
  }

  /// A folder the tree made shows until a listing has it, then the listing shows it, gone too.
  func testAMadeFolderShowsEmptyUntilTheListingHasIt() async throws {
    let first = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: first)
    try await waitUntil { model.state == .loaded }
    model.expanded = ["src", "lib"]
    model.noteCreated("lib/new.swift", isFolder: false)
    XCTAssertTrue(model.rows.contains { $0.node.path == "lib" }, "the empty folder on its way")
    XCTAssertFalse(
      model.rows.contains { $0.node.path == "src" && $0.node.children?.isEmpty == true },
      "a folder the listing has is never added again")
    service.extra = ["lib/new.swift"]
    model.reload()
    try await waitUntil { model.rows.contains { $0.node.path == "lib/new.swift" } }
    service.extra = []
    model.reload()
    try await waitUntil { !model.rows.contains { $0.node.path == "lib" } }
  }

  /// An empty folder the tree made moves and goes with a rename or a delete at once: git never
  /// lists it, so no listing would take the old row away.
  func testAMadeFolderFollowsItsRenameAndDelete() async throws {
    let dir = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: dir)
    try await waitUntil { model.state == .loaded }
    model.noteCreated("made", isFolder: true)
    XCTAssertTrue(model.rows.contains { $0.node.path == "made" })
    model.noteRenamed(from: "made", to: "named")
    XCTAssertFalse(model.rows.contains { $0.node.path == "made" }, "the old row goes")
    XCTAssertTrue(model.rows.contains { $0.node.path == "named" }, "the new one shows")
    model.noteDeleted("named")
    XCTAssertFalse(model.rows.contains { $0.node.path == "named" })
  }

  /// The row after a deleted item takes the selection, and the keyboard, even when a listing
  /// without the item lands while the delete runs: the neighbour is read before it starts.
  func testADeleteSelectsTheNextRowThoughAListingLandsFirst() async throws {
    let dir = try checkout()
    let service = RevealFileService()
    service.extra = ["a1.txt", "a2.txt"]
    let model = model(service)
    model.activate(path: dir)
    try await waitUntil { model.rows.contains { $0.node.path == "a2.txt" } }
    model.userSelected("a1.txt")
    let neighbour = model.neighbourIfDeleted("a1.txt")
    XCTAssertEqual(neighbour, "a2.txt")
    service.extra = ["a2.txt"]
    model.reload()
    try await waitUntil { !model.rows.contains { $0.node.path == "a1.txt" } }
    model.noteDeleted("a1.txt", neighbour: neighbour)
    try await waitUntil { model.selectedPath == "a2.txt" }
    XCTAssertEqual(model.focusedAfterReveal, "a2.txt")
  }

  /// A path the tree doesn't have selects nothing, with its folders open as far as they go.
  func testAPathTheTreeLacksSelectsNothing() async throws {
    let dir = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: dir)
    try await waitUntil { model.state == .loaded }
    model.reveal("src/app/gone.swift", root: .path(dir))
    XCTAssertNil(model.selectedPath)
    XCTAssertNil(model.revealScroll)
    XCTAssertTrue(model.rows.contains { $0.node.path == "src/app/main.swift" })
  }

  /// Inside ignored folders the path shows one read at a time: the reveal waits for each read and
  /// selects the row once the last lands.
  func testARevealInsideIgnoredFoldersWaitsForTheirReads() async throws {
    let dir = try checkout()
    let service = RevealFileService()
    let model = model(service)
    model.activate(path: dir)
    try await waitUntil { model.state == .loaded }
    model.reveal("node_modules/left-pad/index.js", root: .path(dir))
    try await waitUntil { model.selectedPath == "node_modules/left-pad/index.js" }
    XCTAssertEqual(model.expanded, ["node_modules", "node_modules/left-pad"])
    XCTAssertEqual(
      Array(service.folderReads.prefix(2)), ["node_modules", "node_modules/left-pad"])
    XCTAssertTrue(model.rows.contains { $0.node.path == "node_modules/left-pad/index.js" })
  }

  // MARK: The file tab's menu

  func testRevealInFilesIsDisabledForAFileOpenedByPathAndHiddenWithoutATree() {
    let inTree = FileDescriptor(path: "src/a.swift", isPreview: false)
    let byPath = FileDescriptor.byPath("/etc/hosts")
    let followed = FileDescriptor(path: "a.swift", isPreview: false, root: "/repo/sub")
    XCTAssertEqual(FileTabReveal.filesItem(for: inTree, hasFilesTree: true), .enabled)
    XCTAssertEqual(FileTabReveal.filesItem(for: byPath, hasFilesTree: true), .disabled)
    XCTAssertEqual(FileTabReveal.filesItem(for: followed, hasFilesTree: true), .hidden)
    XCTAssertEqual(FileTabReveal.filesItem(for: inTree, hasFilesTree: false), .hidden)
  }

  func testRevealInFinderNamesTheFileOnThisMacOnly() {
    let inTree = FileDescriptor(path: "src/a.swift", isPreview: false)
    let byPath = FileDescriptor.byPath("/etc/hosts")
    let followed = FileDescriptor(path: "a.swift", isPreview: false, root: "/repo/sub")
    XCTAssertEqual(
      FileTabReveal.finderPath(for: inTree, targetPath: "/w/one", isLocal: true),
      "/w/one/src/a.swift")
    XCTAssertEqual(
      FileTabReveal.finderPath(for: byPath, targetPath: "/w/one", isLocal: true), "/etc/hosts")
    XCTAssertEqual(
      FileTabReveal.finderPath(for: followed, targetPath: "/w/one", isLocal: true),
      "/repo/sub/a.swift")
    XCTAssertNil(FileTabReveal.finderPath(for: inTree, targetPath: "/w/one", isLocal: false))
  }
}

/// What `RevealFiles` was asked, and the gate its listings wait at.
private final class RevealFileService: Sendable {
  private struct State {
    var listings = 0
    var folderReads: [String] = []
    var gated: Bool
    var waiters: [CheckedContinuation<Void, Never>] = []
    /// Files on disk besides the fixed ones, as a listing STARTED now sees them.
    var extra: [String] = []
  }
  private let state: Mutex<State>

  init(gated: Bool = false) { state = Mutex(State(gated: gated)) }

  var listings: Int { state.withLock { $0.listings } }
  var folderReads: [String] { state.withLock { $0.folderReads } }
  var gated: Bool {
    get { state.withLock { $0.gated } }
    set { state.withLock { $0.gated = newValue } }
  }

  var extra: [String] {
    get { state.withLock { $0.extra } }
    set { state.withLock { $0.extra = newValue } }
  }

  /// The extra files a listing started now lists, once it is let finish.
  func list() async -> [String] {
    let (gated, extra) = state.withLock {
      $0.listings += 1
      return ($0.gated, $0.extra)
    }
    guard gated else { return extra }
    await withCheckedContinuation { continuation in
      state.withLock { $0.waiters.append(continuation) }
    }
    return extra
  }

  /// Let the oldest waiting listing finish.
  func release() {
    let next = state.withLock { $0.waiters.isEmpty ? nil : $0.waiters.removeFirst() }
    next?.resume()
  }

  func read(_ path: String) { state.withLock { $0.folderReads.append(path) } }
}

/// A working tree holding `README.md`, `src/lib.swift` and `src/app/main.swift`, and an ignored
/// `node_modules` holding `left-pad/index.js`.
private struct RevealFiles: FileProviding {
  let context: FileContext
  let service: RevealFileService

  private func output(_ stdout: String) -> CommandResult {
    CommandResult(stdout: stdout, stderr: "", exitCode: 0, timedOut: false)
  }
  func list() async throws -> CommandResult {
    let extra = await service.list()
    return output(
      "README.md\0src/lib.swift\0src/app/main.swift\0" + extra.map { $0 + "\0" }.joined())
  }
  func listIgnored() async throws -> CommandResult { output("node_modules/\0") }
  func listDirectory(path: String) async throws -> [FileDirectoryEntry] {
    service.read(path)
    switch path {
    case "node_modules": return [FileDirectoryEntry(name: "left-pad", directory: true)]
    case "node_modules/left-pad": return [FileDirectoryEntry(name: "index.js", directory: false)]
    default: throw FileServiceError.notFound(path)
    }
  }
  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    throw FileServiceError.notFound(path)
  }
  func resolve(path: String) async throws -> String { path }
  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  { nil }
}
