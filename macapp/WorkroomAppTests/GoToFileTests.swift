import SwiftUI
import Synchronization
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// Go to File's wiring in the app (#903): the one listing it shares with Files, the scope a
/// window searches, the recent files and the caret request. How paths match and rank is the
/// `FuzzyMatch` package's, tested there; one test here proves the box uses it.
@MainActor
final class GoToFileTests: XCTestCase {
  private var scratch: String!

  override func setUp() async throws {
    scratch = NSTemporaryDirectory() + "go-to-file-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(atPath: scratch)
  }

  private func checkout(_ name: String) throws -> String {
    let dir = scratch + "/" + name
    try makeGitCheckout(atPath: dir)
    return dir
  }

  private func waitUntil(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("condition not reached", file: file, line: line)
  }

  private func target(_ path: String) -> TerminalTarget {
    TerminalTarget(
      id: .workroom(project: scratch, name: (path as NSString).lastPathComponent),
      title: "room", path: path, unavailability: nil)
  }

  private func model(
    _ dir: String, listings: FileListingStore, recents: RecentFiles? = nil
  ) -> GoToFileModel {
    GoToFileModel(
      scope: GoToFileScope(repository: .folder(dir), target: target(dir)), listings: listings,
      recents: recents ?? RecentFiles(load: { nil }, didChange: {}))
  }

  // MARK: One listing per workroom (ADR 0089)

  /// Value: protects=Files and Go to File sharing one listing; fails_when=⌘P lists a workroom
  /// again while the Files tree already has its watched listing; why_new=#903; seam=FileListingStore
  /// with FileTreeModel and GoToFileModel; no_claim=FSEvents delivery
  func testGoToFileUsesTheListingFilesHasWithoutListingAgain() async throws {
    let dir = try checkout("shared")
    let runner = GoToFileListingRunner(["shared": "a.swift\0src/b.swift\0"])
    let listings = FileListingStore(runner: runner)
    let files = FileTreeModel(runner: runner, listings: listings)
    let location = try await RepositoryLocation.local(dir)
    files.activate(location: location)
    defer { files.activate(location: nil) }
    await waitUntil { files.state == .loaded && files.isWatching }
    // The checkout's own writes reach the watch late, and would list again on their own.
    try await Task.sleep(for: .seconds(1.5))
    await waitUntil { !listings.isListing(location) && listings.isFresh(location) }
    let listed = runner.calls

    let goToFile = model(dir, listings: listings)
    goToFile.start()
    goToFile.query = "b"
    await waitUntil { goToFile.rows.map(\.path) == ["src/b.swift"] }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(runner.calls, listed, "a watched, current listing is not listed again")
  }

  /// Value: protects=a stale listing showing at once and refreshing in place; fails_when=⌘P on a
  /// workroom nobody watches waits for a listing, or never lists it again; why_new=#903;
  /// seam=FileListingStore + GoToFileModel; no_claim=—
  func testAStaleListingShowsAtOnceAndUpdatesInPlace() async throws {
    let dir = try checkout("stale")
    let runner = GoToFileListingRunner(["stale": "old.txt\0"])
    let listings = FileListingStore(runner: runner)
    let location = try await RepositoryLocation.local(dir)
    await listings.list(location)
    XCTAssertFalse(listings.isFresh(location), "nothing watches it")

    runner.set("stale", "old.txt\0new.txt\0")
    let goToFile = model(dir, listings: listings)
    goToFile.query = "txt"
    goToFile.start()
    await waitUntil { goToFile.phase == .ready }
    await waitUntil { goToFile.rows.count == 2 }
    XCTAssertEqual(runner.calls, 2, "listed once more, in the background")
  }

  /// Value: protects=a change reaching the shared listing marks it stale; fails_when=a file made
  /// while the workroom is selected never reaches Go to File; why_new=#903; seam=FileListingStore;
  /// no_claim=the window's watch itself
  func testAChangeOrTheLastWatcherLeavingMakesTheListingStale() async throws {
    let dir = try checkout("watch")
    let runner = GoToFileListingRunner(["watch": "a.txt\0"])
    let listings = FileListingStore(runner: runner)
    let location = try await RepositoryLocation.local(dir)
    let watcher = NSObject()
    listings.watch(path: dir, by: watcher)
    listings.remember(alias: dir, for: location)
    await listings.list(location)
    XCTAssertTrue(listings.isFresh(location))

    listings.noteChange(atPath: dir)
    XCTAssertFalse(listings.isFresh(location), "a change since the listing")
    await listings.list(location)
    XCTAssertTrue(listings.isFresh(location))

    listings.watch(path: nil, by: watcher)
    XCTAssertFalse(listings.isFresh(location), "nothing watches it any more")
  }

  /// Value: protects=one listing at a time per repository; fails_when=Files and Go to File asking
  /// together run two listings; why_new=#903; seam=FileListingStore; no_claim=—
  func testTwoAsksAtOnceShareOneListing() async throws {
    let dir = try checkout("once")
    let runner = GoToFileListingRunner(["once": "a.txt\0"], delay: .milliseconds(100))
    let listings = FileListingStore(runner: runner)
    let location = try await RepositoryLocation.local(dir)
    async let first = listings.list(location)
    async let second = listings.list(location)
    _ = await (first, second)
    XCTAssertEqual(runner.calls, 1)
  }

  /// Value: protects=Go to File finding files only; fails_when=a folder, an ignored folder or a
  /// submodule's folder shows as a result; why_new=#903 (files only); seam=BuiltTree.files;
  /// no_claim=git's listing
  func testTheListingSearchedHoldsFilesOnly() async throws {
    // `vendor/lib` is a submodule (a gitlink, listed like a file), `clone/` a repository inside
    // the working tree, which git lists once with a trailing slash. The store reads
    // `.gitmodules` through the repository's file provider, as it would on a host.
    let dir = try checkout("only")
    try "[submodule \"lib\"]\n\tpath = vendor/lib\n\turl = https://example.com/lib.git\n"
      .write(toFile: dir + "/.gitmodules", atomically: true, encoding: .utf8)
    let runner = GoToFileListingRunner([
      "only": "src/a.swift\0README.md\0.gitmodules\0vendor/lib\0clone/\0"
    ])
    let listings = FileListingStore(runner: runner)
    let location = try await RepositoryLocation.local(dir)
    await listings.list(location)
    let tree = try XCTUnwrap(listings.tree(for: location))
    XCTAssertEqual(tree.submodules, ["vendor/lib"])
    XCTAssertEqual(Set(tree.files), ["src/a.swift", "README.md", ".gitmodules"])
  }

  /// Value: protects=a listing being stored before its waiters resume; fails_when=Go to File,
  /// joining a listing Files started, reads no tree and says the listing was interrupted;
  /// why_new=#903 review; seam=FileListingStore.list; no_claim=—
  func testEveryoneWaitingOnAListingFindsItStored() async throws {
    let dir = try checkout("joined")
    let runner = GoToFileListingRunner(["joined": "a.txt\0"], delay: .milliseconds(100))
    let listings = FileListingStore(runner: runner)
    let location = try await RepositoryLocation.local(dir)
    let first = Task { await listings.list(location) }
    await waitUntil { runner.calls == 1 }
    for _ in 0..<5 {
      _ = await listings.list(location)
      XCTAssertNotNil(listings.tree(for: location), "a joiner resumed before the tree was stored")
    }
    _ = await first.value
  }

  /// Value: protects=a line or column past the end landing at the end; fails_when=`path:99999`
  /// on a short file puts the caret nowhere; why_new=#903; seam=FileTextView.clamped;
  /// no_claim=the scroll
  func testALineOrColumnPastTheEndGoesToTheEnd() {
    let lengths: [Int] = [10, 0, 4]
    func caret(_ line: Int, _ column: Int?, lines: Int = 3) -> [Int]? {
      FileTextView.clamped(
        FileReveal(line: line, column: column), lineCount: lines, lineLength: { lengths[$0] }
      ).map { [$0.line, $0.column] }
    }
    XCTAssertEqual(caret(99, nil), [3, 1], "past the end: the last line")
    XCTAssertEqual(caret(1, 50), [1, 11], "past a line's end: its end")
    XCTAssertEqual(caret(2, 3), [2, 1], "an empty line")
    XCTAssertEqual(caret(0, 0), [1, 1])
    XCTAssertNil(caret(1, nil, lines: 0), "an empty file")
  }

  /// Value: protects=Find in Workroom's result opening with its match selected; fails_when=a
  /// reveal's length is ignored, or a selection runs off its line; why_new=#904;
  /// seam=FileTextView.selection; no_claim=the scroll
  func testARevealWithALengthSelectsTheMatchOnItsLine() {
    func range(_ column: Int, _ length: Int?, lineStart: Int = 0) -> NSRange {
      let reveal = FileReveal(line: 1, column: column, length: length)
      let caret = FileTextView.clamped(reveal, lineCount: 1, lineLength: { _ in 10 })!
      return FileTextView.selection(reveal, caret: caret, lineStart: lineStart, lineLength: 10)
    }
    XCTAssertEqual(range(3, 3), NSRange(location: 2, length: 3), "the match")
    XCTAssertEqual(range(3, 3, lineStart: 20), NSRange(location: 22, length: 3), "a later line")
    XCTAssertEqual(range(3, nil), NSRange(location: 2, length: 0), "no length: a caret")
    XCTAssertEqual(range(9, 5), NSRange(location: 8, length: 2), "kept on its line")
  }

  /// Value: protects=Find in Workroom opening the match git found when the file has line breaks
  /// git doesn't count; fails_when=a CR, U+2028, U+2029 or NEL before the match, on an earlier
  /// line or the same git line, shifts the selection; why_new=#904;
  /// seam=FileTextView.lineFeedSelection; no_claim=the scroll, the caret probe
  func testALineFeedRevealCountsLinesAsGitDoes() {
    func range(_ text: String, _ line: Int, _ column: Int?, _ length: Int?) -> NSRange {
      FileTextView.lineFeedSelection(
        FileReveal(line: line, column: column, length: length, lineFeedsOnly: true),
        in: text as NSString)
    }
    let text = "a\rb\u{2028}c\nd\u{2029}e\u{85}needle\r\nf\n"
    XCTAssertEqual(range(text, 2, 5, 6), NSRange(location: 10, length: 6), "same git line")
    XCTAssertEqual(range(text, 3, 1, 1), NSRange(location: 18, length: 1), "after a CRLF")
    XCTAssertEqual(range(text, 1, 5, 1), NSRange(location: 4, length: 1), "after CR and U+2028")
    XCTAssertEqual(range(text, 2, 5, 99), NSRange(location: 10, length: 6), "kept before CRLF")
    XCTAssertEqual(range(text, 2, 50, 3), NSRange(location: 16, length: 0), "column clamped")
    XCTAssertEqual(range(text, 99, nil, nil), NSRange(location: 20, length: 0), "the last line")
    XCTAssertEqual(range("", 1, 3, 3), NSRange(location: 0, length: 0), "an empty file")
    let long = String(repeating: "x\r", count: 5_000) + "\nab needle"
    XCTAssertEqual(
      range(long, 2, 4, 6), NSRange(location: 10_004, length: 6), "a break past one chunk")
  }

  /// Value: protects=a host that stops answering still being searched; fails_when=a re-list
  /// that fails for a reason of the moment drops the listing Go to File shows; why_new=#903;
  /// seam=FileListingStore; no_claim=the banner's drawing, a folder git can't read (blanks)
  func testAFailedListingKeepsTheEarlierOne() async throws {
    let dir = try checkout("fails")
    let runner = GoToFileListingRunner(["fails": "a.txt\0"])
    let listings = FileListingStore(runner: runner)
    let location = try await RepositoryLocation.local(dir)
    await listings.list(location)
    runner.failNext()
    await listings.list(location)
    XCTAssertEqual(listings.tree(for: location)?.files, ["a.txt"])
    XCTAssertFalse(listings.isFresh(location), "a failed listing is not a current one")
  }

  /// Value: protects=the box using the matcher package and `path:line`; fails_when=typing doesn't
  /// search, or the line is lost; why_new=#903; seam=GoToFileModel; no_claim=ranking (FuzzyMatch)
  func testTypingSearchesAndAPathLineQueryAsksForTheLine() async throws {
    let listings = FileListingStore()
    let location = try await RepositoryLocation.local(scratch + "/fixture")
    guard
      case .tree(let tree) = FileTreeModel.build(
        "Gemfile\0app/models/user.rb\0", unless: nil)
    else { return XCTFail("no tree") }
    listings.seed(tree, for: location, pinned: true)
    let goToFile = GoToFileModel(
      scope: GoToFileScope(repository: .location(location), target: target(location.path)),
      listings: listings, recents: RecentFiles(load: { nil }, didChange: {}))
    goToFile.start()
    goToFile.query = "usr:12:3"
    await waitUntil { goToFile.rows.first?.path == "app/models/user.rb" }
    XCTAssertEqual(goToFile.reveal?.line, 12)
    XCTAssertEqual(goToFile.reveal?.column, 3)
  }

  /// Value: protects=a folder outside any repository saying so; fails_when=⌘P on a terminal
  /// outside a repository spins or shows nothing; why_new=#903; seam=GoToFileModel's resolver;
  /// no_claim=git's discovery
  func testAFolderOutsideARepositoryIsNotARepository() async {
    let goToFile = GoToFileModel(
      scope: GoToFileScope(repository: .containing("/tmp"), target: target("/tmp")),
      listings: FileListingStore(), recents: RecentFiles(load: { nil }, didChange: {}),
      resolveContaining: { _ in .notARepository })
    goToFile.start()
    await waitUntil { goToFile.phase == .notARepository }
  }

  /// Value: protects=⌘L's Go to Line in a file tab outside any repository; fails_when=`:42`
  /// lists files, asks for a path, or Return doesn't move the caret; why_new=#900;
  /// seam=GoToFileModel and GoToFilePresenter; no_claim=where the view puts the caret
  func testGoToLineMovesTheCaretWithoutARepository() throws {
    var went: [FileReveal] = []
    let presenter = GoToFilePresenter()
    let window = NSWindow()
    presenter.toggle(
      in: window, scope: GoToFileScope(repository: .none, target: target("/tmp")), query: ":",
      goToLine: { went.append($0) }, open: { _, _, _ in XCTFail("no file opens") })
    let model = try XCTUnwrap(presenter.model)
    XCTAssertTrue(model.isGoToLine)
    XCTAssertNil(model.lineReveal, "no line typed yet")
    model.query = ":42:7"
    XCTAssertEqual(model.lineReveal?.line, 42)
    XCTAssertEqual(model.lineReveal?.column, 7)
    presenter.goToLine()
    XCTAssertEqual(went.map(\.line), [42])
    XCTAssertNil(presenter.shown, "the box closes")

    // Without a file tab, a bare line is Go to File's, which asks for a path first.
    let goToFile = GoToFileModel(scope: GoToFileScope(repository: .none, target: target("/tmp")))
    goToFile.query = ":42"
    XCTAssertFalse(goToFile.isGoToLine)
  }

  /// Value: protects=⌘L over an open ⌘P box; fails_when=⌘L closes Go to File instead of turning
  /// it into Go to Line, or a second ⌘L leaves Go to Line open; why_new=#900;
  /// seam=GoToFilePresenter; no_claim=the key monitor's routing
  func testGoToLineOverGoToFileSwitchesTheBoxAndAgainClosesIt() throws {
    let presenter = GoToFilePresenter()
    let window = NSWindow()
    let scope = GoToFileScope(repository: .none, target: target("/tmp"))
    presenter.toggle(in: window, scope: scope, goToLine: { _ in }, open: { _, _, _ in })
    XCTAssertFalse(try XCTUnwrap(presenter.model).isGoToLine)
    presenter.toggleGoToLine(in: window, scope: scope, goToLine: { _ in }, open: { _, _, _ in })
    let model = try XCTUnwrap(presenter.model)
    XCTAssertTrue(model.isGoToLine)
    XCTAssertEqual(model.query, ":")
    presenter.toggleGoToLine(in: window, scope: scope, goToLine: { _ in }, open: { _, _, _ in })
    XCTAssertNil(presenter.shown, "⌘L again closes it")
  }

  /// Value: protects=typing after ⌘L over ⌘P's box; fails_when=the switched box shows `:` but
  /// the keyboard stays with the tab the close gave it back to; why_new=#900;
  /// seam=GoToFileSlot in a window; no_claim=the key monitor's routing
  func testTheSwitchedBoxsFieldHasTheKeyboard() throws {
    let presenter = GoToFilePresenter.shared
    defer { presenter.close(restoringFocus: false) }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let tab = NSTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    let host = NSHostingView(rootView: GoToFileSlot())
    host.frame = tab.frame
    let content = NSView(frame: tab.frame)
    content.addSubview(tab)
    content.addSubview(host)
    window.contentView = content
    window.makeFirstResponder(tab)
    func settle() {
      for _ in 0..<5 {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      }
    }
    func fieldHasKeyboard() -> Bool {
      ((window.firstResponder as? NSTextView)?.delegate as? NSTextField) is FocusingTextField
    }
    let scope = GoToFileScope(repository: .none, target: target("/tmp"))
    presenter.toggle(in: window, scope: scope, goToLine: { _ in }, open: { _, _, _ in })
    settle()
    XCTAssertTrue(fieldHasKeyboard())

    presenter.toggleGoToLine(in: window, scope: scope, goToLine: { _ in }, open: { _, _, _ in })
    settle()
    XCTAssertTrue(fieldHasKeyboard(), "the Go to Line box's field, not the tab")
    XCTAssertEqual((window.firstResponder as? NSTextView)?.string, ":")
  }

  // MARK: Scope

  /// Value: protects=which repository a window searches; fails_when=a standalone terminal
  /// searches its own folder rather than its repository, or a workroom its terminal's;
  /// why_new=#903; seam=GoToFileScope.make; no_claim=—
  func testScopeIsTheWorkroomOrTheTerminalsRepository() {
    let room = target("/w/room")
    XCTAssertEqual(
      GoToFileScope.make(target: room, followsTerminal: false, folder: "/w/room/x", followed: nil)
        .repository, .folder("/w/room"))
    let terminal = TerminalTarget(
      id: .standalone(UUID()), title: "zsh", path: "/home", unavailability: nil)
    let inRepo = FollowedFolder(
      folder: "/r/app/src",
      repository: .init(root: "/r/app", branch: "main", isWritable: true, subfolder: "src"))
    let scope = GoToFileScope.make(
      target: terminal, followsTerminal: true, folder: "/r/app/src", followed: inRepo)
    XCTAssertEqual(scope.repository, .folder("/r/app"))
    XCTAssertEqual(scope.root, "/r/app")
    let outside = FollowedFolder(folder: "/tmp", repository: nil)
    XCTAssertFalse(
      GoToFileScope.make(target: terminal, followsTerminal: true, folder: "/tmp", followed: outside)
        .isRepository)
    // The terminal moved on while git looks up its new folder: the inspector's answer is for
    // the old one, so the box searches the repository containing the new folder.
    XCTAssertEqual(
      GoToFileScope.make(target: terminal, followsTerminal: true, folder: "/s/b", followed: inRepo)
        .repository, .containing("/s/b"))
  }

  /// Value: protects=⌘P with a file tab focused in a terminal target; fails_when=a Quick Terminal
  /// whose file tab has focus can't open the box a second time; why_new=#903 review;
  /// seam=GoToFile.terminalFolder; no_claim=the window routing
  func testAFocusedFileTabSearchesFromTheTerminalBesideIt() throws {
    let panes = TerminalPanes()
    panes.recentFiles = RecentFiles(load: { nil }, didChange: {})
    let terminal = TerminalTarget(
      id: .standalone(UUID()), title: "zsh", path: scratch, unavailability: nil)
    panes.addTab(for: terminal)
    let shell = try XCTUnwrap(panes.tabs(for: terminal).first)
    let expected = try XCTUnwrap(GoToFile.folder(shell))
    panes.openFilePersistent(FileDescriptor(path: "a.txt", isPreview: false), for: terminal)
    XCTAssertNil(panes.focusedTab(for: terminal).flatMap(GoToFile.folder), "a file tab has focus")
    XCTAssertEqual(
      GoToFile.terminalFolder(in: panes, target: terminal, lastFocused: nil), expected)
  }

  // MARK: Recent files

  /// Value: protects=every file tab counting as recent, newest first, capped; fails_when=a file
  /// opened from Files or Changes is missing from the empty box; why_new=#903; seam=TerminalPanes'
  /// openers; no_claim=the session write
  func testFilesOpenedInTabsAreRecentNewestFirst() {
    let recents = RecentFiles(load: { nil }, didChange: {})
    let panes = TerminalPanes()
    panes.recentFiles = recents
    let room = target(scratch + "/room")
    panes.openFilePreview(FileDescriptor(path: "a.txt", isPreview: true), for: room)
    panes.openFilePersistent(FileDescriptor(path: "b.txt", isPreview: false), for: room)
    panes.openFilePreview(FileDescriptor(path: "a.txt", isPreview: true), for: room)
    let key = RecentFiles.key(target: room.id, root: nil)
    XCTAssertEqual(recents.files(for: key), ["a.txt", "b.txt"])

    for index in 0..<30 { recents.record("f\(index)", for: key) }
    XCTAssertEqual(recents.files(for: key).count, RecentFiles.limit)
    XCTAssertEqual(recents.files(for: key).first, "f29")
  }

  /// Value: protects=recent files surviving a relaunch with the session; fails_when=they are not
  /// written to, or not read back from, session.json; why_new=#903; seam=SessionFile coding;
  /// no_claim=the coordinator's write timing
  func testRecentFilesRoundTripThroughTheSessionFile() throws {
    let file = SessionFile(
      savedAt: Date(), windows: [],
      recentFiles: [RecentFilesEntry(key: "target|wr|p|r", files: ["a.txt", "b/c.txt"])])
    let data = try JSONEncoder().encode(file)
    let decoded = try JSONDecoder().decode(SessionFile.self, from: data)
    XCTAssertEqual(decoded.recentFiles, file.recentFiles)
  }

  /// Value: protects=recent files kept by a session saved with every window closed;
  /// fails_when=a session with no windows reads as none and the next save drops every list;
  /// why_new=#903 review; seam=SavedLayoutStore.readRecentFiles; no_claim=window restore
  func testRecentFilesSurviveASessionWithNoWindows() {
    let url = URL(fileURLWithPath: scratch + "/session.json")
    let entries = [RecentFilesEntry(key: "target|wr|p|r", files: ["a.txt"])]
    XCTAssertTrue(
      SavedLayoutStore(url: url).writeSynchronously(
        SessionFile(savedAt: Date(), windows: [], recentFiles: entries)))
    let store = SavedLayoutStore(url: url)
    XCTAssertEqual(store.read(), .none, "no windows: nothing to restore")
    XCTAssertEqual(store.readRecentFiles(), entries)
  }

  /// Value: protects=new workrooms' recent files once 200 workrooms have some, and the cap
  /// keeping the lists used last; fails_when=the list just recorded is the one evicted, or a
  /// save keeps lists by name; why_new=#903 review; seam=RecentFiles; no_claim=—
  func testTheWorkroomCapDropsTheListsUsedLeastRecently() {
    let limit = RecentFiles.workroomLimit
    // Saved newest first: `k0` was used last, `k<limit-1>` first.
    let saved = (0..<limit).map { RecentFilesEntry(key: "k\($0)", files: ["f"]) }
    let recents = RecentFiles(load: { saved }, didChange: {})
    recents.record("new.txt", for: "new")
    XCTAssertEqual(recents.files(for: "new"), ["new.txt"], "the new list stays")
    XCTAssertEqual(recents.files(for: "k\(limit - 1)"), [], "the oldest went")
    XCTAssertEqual(recents.files(for: "k0"), ["f"])

    recents.record("g", for: "k5")
    let order = recents.capture()?.map(\.key) ?? []
    XCTAssertEqual(Array(order.prefix(3)), ["k5", "new", "k0"], "saved by recency")
    XCTAssertEqual(order.count, limit)
  }

  // MARK: Opening at a line

  /// Value: protects=`path:line` reaching a new or an already-open tab, and a Markdown file
  /// showing its source for it; fails_when=the caret request is lost on an open tab;
  /// why_new=#903; seam=TerminalPanes.setFileReveal; no_claim=the caret's drawing (UI test)
  func testALineRequestReachesTheTabAndShowsMarkdownSource() {
    let panes = TerminalPanes()
    panes.recentFiles = RecentFiles(load: { nil }, didChange: {})
    let room = target(scratch + "/room")
    let id = panes.openFilePersistent(
      FileDescriptor(path: "NOTES.md", isPreview: false), for: room)
    let reveal = FileReveal(line: 40, column: nil)
    panes.setFileReveal(reveal, forTab: id, in: room)
    let tab = panes.tab(id, for: room)
    XCTAssertEqual(tab?.fileReveal, reveal)
    XCTAssertEqual(tab?.markdownPreviewOverride, false, "a line is in the source, not the preview")

    panes.fileRevealPlaced(reveal, forTab: id, in: room)
    XCTAssertNil(panes.tab(id, for: room)?.fileReveal, "placed once")
  }
}

/// Serves a canned listing per checkout folder, counting listings (not the ignored listing).
private final class GoToFileListingRunner: StatusCommandRunning, Sendable {
  private let outputs: Mutex<[String: String]>
  private let started = Mutex(0)
  private let delay: Duration
  var calls: Int { started.withLock { $0 } }

  init(_ outputs: [String: String], delay: Duration = .zero) {
    self.outputs = Mutex(outputs)
    self.delay = delay
  }

  func set(_ name: String, _ output: String) { outputs.withLock { $0[name] = output } }

  private let fail = Mutex(false)
  /// The next listing is killed by a signal: a failure of the moment, which keeps the listing
  /// as a host that isn't answering does (`FileListingStore.finish`).
  func failNext() { fail.withLock { $0 = true } }

  func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
    async -> CommandResult
  {
    // The ignored listing (#901) and the listing's deleted files (#902): none, not counted.
    if args.contains("--ignored") || args.contains("--deleted") {
      return CommandResult(stdout: "", stderr: "", exitCode: 0, timedOut: false)
    }
    started.withLock { $0 += 1 }
    if delay > .zero { try? await Task.sleep(for: delay) }
    if fail.withLock({
      defer { $0 = false }
      return $0
    }) {
      return CommandResult(stdout: "", stderr: "", exitCode: 9, timedOut: false, signaled: true)
    }
    let output = outputs.withLock { $0[(directory as NSString).lastPathComponent] } ?? ""
    return CommandResult(stdout: output, stderr: "", exitCode: 0, timedOut: false)
  }
}
