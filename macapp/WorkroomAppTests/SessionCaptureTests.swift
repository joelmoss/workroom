import WorkroomVCS
import XCTest

@testable import Workroom

/// What a target contributes to a saved session (issue #46).
///
/// Uses the same factory seam as `TerminalPanesTests`, with inert surfaces: a backgrounded run tab
/// (`addRunTab(focus: false)`) creates its surface off-window, so a spawning one ran the run
/// command for real.
@MainActor
final class SessionCaptureTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "foo"), title: "foo", path: "/tmp", isMissing: false)

  private func makeSessions() -> TerminalPanes {
    let sessions = TerminalPanes()
    sessions.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    sessions.recency = SwitcherRecency()  // never write this suite's tabs into the shared MRU
    return sessions
  }

  /// Mirrors what `AppStore.captureWindowSession` does, without needing a window or a store.
  private func capture(_ sessions: TerminalPanes) -> TargetSession? {
    guard let captured = sessions.sessionCapture(forTargetID: target.id) else { return nil }
    var keys: [TerminalTab.ID: String] = [:]
    var tabs: [TabSession] = []
    for tab in captured.tabs {
      let key = tab.id.uuidString
      guard let session = TabSession(key: key, tab: tab) else { continue }
      keys[tab.id] = key
      tabs.append(session)
    }
    guard !tabs.isEmpty else { return nil }
    return TargetSession(
      targetID: target.id.encoded, tabs: tabs,
      splits: captured.splits.compactMap { LayoutNode<String>.capture($0) { keys[$0] } },
      focusedKey: captured.focused.flatMap { keys[$0] },
      terminalCounter: captured.counter)
  }

  // MARK: Shape

  /// The saved cwd is the shell's last report, which reaches the tab in the same call that tells
  /// the surface: a pane that never reported saves none, and its restore opens at the target.
  /// Value: protects=a restored terminal reopens where its shell last was; fails_when=the report
  /// stops reaching the tab (`updateCwd`), now that the capture reads only the tab; why_new=no test
  /// saved a reported cwd; seam=none; no_claim=libghostty's OSC 7 parsing.
  func testCapturesTheCwdTheShellLastReported() throws {
    let sessions = makeSessions()
    let quiet = sessions.addTab(for: target)
    let moved = sessions.addTab(for: target)
    let surface = try XCTUnwrap(sessions.surface(moved))
    surface.handlePwd("/work/one")
    surface.handlePwd("/work/two")

    let captured = try XCTUnwrap(capture(sessions))
    let cwds = Dictionary(
      uniqueKeysWithValues: captured.tabs.map { ($0.key, $0.terminal?.cwd) })
    XCTAssertEqual(cwds[moved.id.uuidString], "/work/two")
    XCTAssertEqual(cwds[quiet.id.uuidString], .some(nil), "no report, no saved directory")
  }

  func testCapturesTabsInStripOrderWithTheCounter() throws {
    let sessions = makeSessions()
    sessions.addTab(for: target)
    sessions.addTab(for: target)
    sessions.addTab(for: target)

    let captured = try XCTUnwrap(capture(sessions))
    XCTAssertEqual(captured.tabs.count, 3)
    XCTAssertEqual(captured.tabs.map(\.kind), Array(repeating: TabSession.terminalKind, count: 3))
    XCTAssertEqual(
      captured.tabs.compactMap { $0.terminal?.defaultTitle },
      ["Terminal 1", "Terminal 2", "Terminal 3"])
    XCTAssertEqual(captured.terminalCounter, 3, "so the next ⌘T is Terminal 4, not Terminal 1")
    XCTAssertEqual(captured.tabs.map(\.key), sessions.tabs(for: target).map(\.id.uuidString))
  }

  /// Two windows showing one workroom (#444 Q12) each save their own tabs, split, focus and counter,
  /// and nothing of the other's: the tabs are app-wide (ADR 0069), but a window's capture reads
  /// through its own layout. One window's saved layout is byte for byte what it was before the
  /// other opened tabs there.
  /// Value: protects=session.json for a two-window, one-workroom state; fails_when=a capture reads
  /// the app's tabs rather than its window's layout; why_new=no capture test had two windows on one
  /// target; seam=none; no_claim=the window list `SavedLayoutCoordinator` writes.
  func testTwoWindowsOnOneWorkroomEachSaveOnlyTheirOwnTabs() throws {
    let one = makeSessions()
    one.addTab(for: target)
    one.splitFocusedPane(for: target, orientation: .horizontal)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let alone = try encoder.encode(XCTUnwrap(capture(one)))

    let two = makeSessions()
    let theirs = two.addTab(for: target)
    two.addTab(for: target)
    two.addTab(for: target)

    let oneCaptured = try XCTUnwrap(capture(one))
    XCTAssertEqual(try encoder.encode(oneCaptured), alone, "the other window changed this one's")
    let twoCaptured = try XCTUnwrap(capture(two))
    XCTAssertEqual(
      Set(oneCaptured.tabs.map(\.key)).intersection(twoCaptured.tabs.map(\.key)), [],
      "no tab saved by both windows")
    XCTAssertEqual(oneCaptured.tabs.count, 2)
    XCTAssertEqual(oneCaptured.splits.count, 1)
    XCTAssertEqual(twoCaptured.tabs.map(\.key), two.tabs(for: target).map(\.id.uuidString))
    XCTAssertTrue(twoCaptured.splits.isEmpty)
    XCTAssertEqual(twoCaptured.terminalCounter, 3, "each window numbers its own terminals")
    XCTAssertNotEqual(twoCaptured.focusedKey, theirs.id.uuidString, "its own focus, the last tab")
  }

  func testCapturedSplitAddressesTheCapturedTabs() throws {
    let sessions = makeSessions()
    sessions.addTab(for: target)
    sessions.splitFocusedPane(for: target, orientation: .horizontal)

    let captured = try XCTUnwrap(capture(sessions))
    let split = try XCTUnwrap(captured.splits.first)
    let keys = Set(captured.tabs.map(\.key))
    XCTAssertEqual(split.leaves.count, 2)
    XCTAssertTrue(
      split.leaves.allSatisfy { keys.contains($0) },
      "every split leaf must address a tab that was actually written")
    XCTAssertEqual(captured.focusedKey.map { keys.contains($0) }, true)
  }

  func testCapturesContentTabsWithTheirOverrides() throws {
    let sessions = makeSessions()
    let diff = sessions.openContentPersistent(
      DiffDescriptor(
        path: "a/b.swift", change: .modified, source: .commit("abc123"), isPreview: false),
      for: target)
    sessions.setDiffViewMode(.sideBySide, forTab: diff, in: target)
    let file = sessions.openContentPersistent(
      FileDescriptor(path: "README.md", isPreview: false), for: target)
    sessions.setMarkdownPreview(false, forTab: file, in: target)
    sessions.setFileZoom(-2, forTab: file, in: target)
    sessions.setSoftWrap(false, forTab: file, in: target)
    _ = sessions.openContentPersistent(
      ChangesetDescriptor(commitID: "def456", title: "Fix it", isPreview: false), for: target)

    let captured = try XCTUnwrap(capture(sessions))
    let diffPayload = try XCTUnwrap(captured.tabs.compactMap(\.diff).first)
    XCTAssertEqual(diffPayload.path, "a/b.swift")
    XCTAssertEqual(diffPayload.change, ChangedFile.Change.modified.rawValue)
    XCTAssertEqual(diffPayload.source.source, .commit("abc123"))
    XCTAssertEqual(diffPayload.viewMode, DiffViewMode.sideBySide.rawValue)

    let filePayload = try XCTUnwrap(captured.tabs.compactMap(\.file).first)
    XCTAssertEqual(filePayload.path, "README.md")
    XCTAssertEqual(filePayload.markdownPreview, false)
    XCTAssertEqual(filePayload.zoom, -2)
    XCTAssertEqual(filePayload.softWrap, false)

    let changeset = try XCTUnwrap(captured.tabs.compactMap(\.changeset).first)
    XCTAssertEqual(changeset.commitID, "def456")
    XCTAssertEqual(changeset.title, "Fix it")
  }

  func testCapturesThePreviewFlag() throws {
    let sessions = makeSessions()
    _ = sessions.openContentPreview(
      FileDescriptor(path: "preview.txt", isPreview: true), for: target)

    let captured = try XCTUnwrap(capture(sessions))
    XCTAssertEqual(captured.tabs.compactMap(\.file).first?.isPreview, true)
  }

  // MARK: Run tabs

  /// A restored run tab would resurrect a dev server with no `RunState` behind it — an untracked
  /// process orphaned on its port. It must never reach the file.
  ///
  /// `splitTab` spawns a fresh shell beside the anchor, so this leaves three tabs — a plain terminal,
  /// the run tab, and the new pane — of which exactly one is unpersistable.
  func testRunTabIsExcludedAndItsSplitLeafCollapses() throws {
    let sessions = makeSessions()
    sessions.addTab(for: target)
    let runTab = sessions.addRunTab(
      for: target, command: "npm run dev", cwd: target.path, focus: false)
    sessions.splitTab(runTab.id, on: .right, for: target)
    XCTAssertEqual(sessions.tabs(for: target).count, 3)
    XCTAssertEqual(sessions.split(for: target)?.tabIDs.count, 2, "the run tab is in the split")

    let captured = try XCTUnwrap(capture(sessions))
    XCTAssertEqual(captured.tabs.count, 2, "the run tab is not persisted")
    XCTAssertFalse(
      captured.tabs.contains { $0.terminal?.defaultTitle == "Run" },
      "no run tab reaches the file")
    XCTAssertTrue(
      captured.splits.isEmpty,
      "the split had two leaves and one was the run tab — a lone leaf is not a split")
  }

  /// A target whose only tab was a run tab contributes nothing rather than an empty entry — an empty
  /// entry would make `ensureTab`'s "has this target been seeded?" check lie on restore.
  func testTargetWithOnlyARunTabIsDropped() {
    let sessions = makeSessions()
    _ = sessions.addRunTab(for: target, command: "npm run dev", cwd: target.path, focus: false)
    XCTAssertNil(capture(sessions))
  }

  /// **REGRESSION.** The caps have to bind at CAPTURE, not only at read. `sanitized()` drops anything
  /// over them on restore, so a capture that ignored them would let the app author a file it then
  /// truncates on every single launch — the user losing the same panes forever, silently.
  func testCaptureStopsAtTheTabCapSoTheFileIsNeverTruncatedOnRead() {
    let store = AppStore(projectStore: ProjectStore())
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command)
    }
    for _ in 0..<(SessionLimits.maxTabsPerTarget + 4) { store.terminals.addTab(for: target) }

    let captured = store.captureWindowSession()
    let tabs = captured.targets.first?.tabs.count ?? 0
    XCTAssertEqual(tabs, SessionLimits.maxTabsPerTarget)

    // What was written must survive a round trip with nothing dropped.
    let (sanitized, report) = SessionFile(savedAt: Date(), windows: [captured]).sanitized()
    XCTAssertEqual(sanitized.windows.first?.targets.first?.tabs.count, tabs)
    XCTAssertEqual(report.droppedTabs, 0)
  }

  /// **REGRESSION.** Through the REAL store, not this suite's `capture` helper — the helper
  /// reimplements `AppStore.captureTargetSessions`' `captured.splits.compactMap`, so nothing else
  /// exercises that line, and a target may now hold several groups. Two groups in, two disjoint
  /// groups out, each addressing keys that were actually written.
  func testCaptureWritesEveryGroupThroughTheStore() throws {
    let store = AppStore(projectStore: ProjectStore())
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command)
    }
    store.terminals.recency = SwitcherRecency()
    let sessions = store.terminals
    sessions.addTab(for: target)
    sessions.splitFocusedPane(for: target, orientation: .horizontal)  // group 1
    let c = sessions.addTab(for: target).id
    let d = sessions.addTab(for: target).id
    sessions.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 2

    let captured = try XCTUnwrap(store.captureWindowSession().targets.first)
    XCTAssertEqual(captured.splits.count, 2, "both groups reach the file, not just the first")
    let keys = Set(captured.tabs.map(\.key))
    for group in captured.splits {
      XCTAssertEqual(group.leaves.count, 2)
      XCTAssertTrue(Set(group.leaves).isSubset(of: keys), "every leaf addresses a written tab")
    }
    // Indexed through `first`/`last`, not `[0]`/`[1]`: a regression that writes ONE group would trap
    // on the subscript and take the whole test host down with it instead of failing this assertion.
    if let a = captured.splits.first, let b = captured.splits.last, captured.splits.count == 2 {
      XCTAssertTrue(Set(a.leaves).isDisjoint(with: Set(b.leaves)))
    }
    XCTAssertNil(captured.split, "the legacy single-split key is never written again")
  }

  func testNoTabsCapturesNothing() {
    XCTAssertNil(capture(makeSessions()))
  }
}
