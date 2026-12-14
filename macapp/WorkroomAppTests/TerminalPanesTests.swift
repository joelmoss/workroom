import Combine
import HostDrivers
import Synchronization
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// Lifecycle tests for the rewritten `TerminalPanes` (plan T1). The factory seam lets us exercise
/// add/close/select/move/reap without spawning real shells: a `GhosttySurfaceView` only creates its
/// PTY when it enters a window, so constructing one here is inert.
@MainActor
final class TerminalPanesTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "foo"), title: "foo", path: "/tmp", isMissing: false)

  private func makeSessions() -> TerminalPanes {
    let sessions = TerminalPanes()
    sessions.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    // Defaults to a no-op so a future test setting `foregroundProcessNameForTesting` to an
    // unrecognized name doesn't silently write to the developer's real `Application Support` file
    // (review finding) — the same reasoning `makeView` above already applies to spawning real shells.
    sessions.recordUnrecognizedTool = { _ in }
    // A fresh recency list per test, so close-successor order never depends on (or pollutes) the
    // app-wide singleton the quick switcher uses.
    sessions.recency = SwitcherRecency()
    return sessions
  }

  // MARK: Remote panes (#253)

  /// A remote workroom's pane always attaches to a session on its host, whatever the background-
  /// sessions setting, and its process on this Mac starts in a directory that exists here.
  func testARemotePaneIsRegisteredWithItsHostAndStartsHomeHere() {
    let s = TerminalPanes()
    var started: String?
    s.makeView = { _, cwd, _ in
      started = cwd
      return GhosttySurfaceView(workingDirectory: cwd)
    }
    s.recordUnrecognizedTool = { _ in }
    s.recency = SwitcherRecency()
    let host = UUID()
    let remote = TerminalTarget(
      id: .workroom(project: "/p", name: "far"), title: "far", path: "/home/workroom/r",
      unavailability: .remote,
      remoteHost: host)

    let tab = s.addTab(for: remote)

    guard case .terminal(let state) = tab.content, let session = state.sessionID else {
      return XCTFail("a remote pane has no session")
    }
    XCTAssertEqual(PersistentSessionService.shared.remoteHost(of: session), .remote(host))
    XCTAssertEqual(started, NSHomeDirectory())
    let attach = PersistentSessionService.shared.attachCommand(forSession: session) ?? ""
    XCTAssertTrue(attach.contains("/home/workroom/r") || attach.contains("Could not reach"), attach)
  }

  // MARK: .tabContentChanged — the navigation-history seam

  /// Retargeting the shared preview tab mutates content without moving focus, so `.focusChanged` never
  /// fires. This seam is the only way history can see it — the whole cause of "Back skips the files you
  /// browsed".
  func testContentSeamFiresOnPreviewRetarget() {
    let s = makeSessions()
    var fired: [TerminalTab.ID] = []
    s.onEvent = { if case .tabContentChanged(_, let tabID) = $0 { fired.append(tabID) } }
    let first = s.openDiffPreview(
      DiffDescriptor(path: "A.swift", change: .modified, source: .gitWorktree, isPreview: true),
      for: target)
    XCTAssertTrue(fired.isEmpty, "a NEW preview tab changes focus, so .focusChanged covers it")

    let second = s.openDiffPreview(
      DiffDescriptor(path: "B.swift", change: .modified, source: .gitWorktree, isPreview: true),
      for: target)

    XCTAssertEqual(second, first, "the preview slot is retargeted in place")
    XCTAssertEqual(fired, [first], "the retarget must report itself")
  }

  /// Selecting a file inside a commit is its own location and moves no focus.
  func testContentSeamFiresOnChangesetFileSelection() {
    let s = makeSessions()
    let tab = s.openContentPreview(
      ChangesetDescriptor(commitID: "abc", title: "t", isPreview: true), for: target)
    var fired: [TerminalTab.ID] = []
    s.onEvent = { if case .tabContentChanged(_, let tabID) = $0 { fired.append(tabID) } }

    s.setChangesetSelectedPath("one.swift", forTab: tab, in: target)
    s.setChangesetSelectedPath("one.swift", forTab: tab, in: target)  // unchanged → no event

    XCTAssertEqual(fired, [tab])
  }

  /// Pinning a tab and changing how a pane is rendered are not locations, so they must stay silent —
  /// otherwise Keep Open and the view-mode toggle would litter back/forward with phantom steps.
  ///
  /// The file preview is opened BEFORE the pin so it is a genuine retarget of the one preview slot: that
  /// is the only fire this body is allowed, and asserting the count around it proves the overrides are
  /// silent rather than proving a counter that was already zero.
  func testContentSeamStaysSilentForPinAndViewMode() {
    let s = makeSessions()
    let tab = s.openDiffPreview(
      DiffDescriptor(path: "A.swift", change: .modified, source: .gitWorktree, isPreview: true),
      for: target)
    var fired = 0
    s.onEvent = { if case .tabContentChanged = $0 { fired += 1 } }

    let file = s.openFilePreview(FileDescriptor(path: "R.md", isPreview: true), for: target)
    XCTAssertEqual(tab, file, "the file preview retargets the one preview slot")
    XCTAssertEqual(fired, 1, "a retarget is a location change")

    s.persist(file, for: target)
    s.setMarkdownPreview(true, forTab: file, in: target)
    s.setDiffViewMode(.sideBySide, forTab: file, in: target)

    XCTAssertEqual(fired, 1, "pin and view-mode overrides add no locations")
  }

  func testAddTabAppendsAndActivates() {
    let s = makeSessions()
    s.addTab(for: target)
    XCTAssertEqual(s.tabs(for: target).count, 1)
    XCTAssertEqual(s.activeTab(for: target)?.id, s.tabs(for: target).first?.id)
    XCTAssertEqual(s.tabs(for: target).first?.content.accessibilityKey, "Terminal 1")
  }

  func testEnsureTabIsIdempotent() {
    let s = makeSessions()
    s.ensureTab(for: target)
    s.ensureTab(for: target)
    XCTAssertEqual(s.tabs(for: target).count, 1)
  }

  func testTitlesIncrementAndDoNotRenumber() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    s.addTab(for: target)
    XCTAssertEqual(
      s.tabs(for: target).map(\.content.accessibilityKey),
      ["Terminal 1", "Terminal 2", "Terminal 3"])
    let second = s.tabs(for: target)[1].id
    s.closeTab(second, for: target)
    s.addTab(for: target)
    // Counter keeps climbing; titles stay stable rather than renumbering.
    XCTAssertEqual(
      s.tabs(for: target).map(\.content.accessibilityKey),
      ["Terminal 1", "Terminal 3", "Terminal 4"])
  }

  /// Issue #160: closing the active tab lands you back on the tab you were last in, not on whichever
  /// tab happens to slide into the closed one's slot.
  func testCloseActiveSelectsLastFocusedTab() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    s.addTab(for: target)  // focus order so far: 1 → 2 → 3
    let first = s.tabs(for: target)[0].id
    s.select(first, for: target)
    s.closeTab(first, for: target)
    // "Terminal 2" slid into slot 0, but "Terminal 3" is where the user was before this tab.
    XCTAssertEqual(s.activeTab(for: target)?.content.accessibilityKey, "Terminal 3")
    XCTAssertEqual(s.tabs(for: target).count, 2)
  }

  /// Tabs recency has never seen (a restored session) keep the old rule: the neighbour that slides
  /// into the closed tab's slot.
  func testCloseActiveFallsBackToNeighbourWithoutRecency() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    s.addTab(for: target)
    let first = s.tabs(for: target)[0].id
    s.select(first, for: target)
    s.recency = SwitcherRecency()  // as if none of these tabs had ever been focused
    s.closeTab(first, for: target)
    XCTAssertEqual(s.activeTab(for: target)?.content.accessibilityKey, "Terminal 2")
  }

  /// A split that survives the close keeps focus inside itself — `split(for:)` follows focus, so a
  /// most-recent tab from outside would take the whole split off screen.
  func testCloseSplitMemberStaysInsideASurvivingSplit() {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.splitFocusedPane(for: target, orientation: .vertical)
    let members = s.split(for: target)!.tabIDs
    XCTAssertEqual(members.count, 3)
    let outsider = s.addTab(for: target).id  // solo, and now the most recent tab
    let closing = members[2]
    s.select(closing, for: target)  // a split member is focused again
    s.closeTab(closing, for: target)

    let successor = s.activeTab(for: target)?.id
    XCTAssertNotEqual(successor, outsider, "focusing the outsider would hide the surviving split")
    XCTAssertTrue(s.split(for: target)!.contains(successor!))
    XCTAssertNotNil(s.split(for: target))
  }

  /// A two-member split dissolves when one member closes, but its lone survivor was on screen beside
  /// the closed pane — so it wins over a more-recently-focused tab from outside the split.
  func testCloseTwoMemberSplitPrefersTheSurvivingSibling() {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    let members = s.split(for: target)!.tabIDs
    XCTAssertEqual(members.count, 2)
    let outsider = s.addTab(for: target).id  // solo, and more recent than the sibling
    s.select(members[1], for: target)
    s.closeTab(members[1], for: target)

    XCTAssertNil(s.split(for: target), "a 2-member split dissolves when one member closes")
    XCTAssertEqual(s.activeTab(for: target)?.id, members[0], "the sibling that was on screen")
    XCTAssertNotEqual(s.activeTab(for: target)?.id, outsider)
  }

  /// `recency.panes` is app-wide, so the successor must be filtered to this target: a more-recent
  /// pane in another workroom is not somewhere this close can land.
  func testCloseSuccessorIgnoresMoreRecentPaneFromAnotherTarget() {
    let s = makeSessions()
    let other = TerminalTarget(
      id: .workroom(project: "/p", name: "other"), title: "other", path: "/tmp", isMissing: false)
    s.addTab(for: target)
    s.addTab(for: target)
    s.addTab(for: target)  // focus order: 1 → 2 → 3
    let first = s.tabs(for: target)[0].id
    s.select(first, for: target)
    let elsewhere = s.addTab(for: other).id  // the most recent pane app-wide
    s.closeTab(first, for: target)

    let successor = s.activeTab(for: target)?.id
    XCTAssertNotEqual(successor, elsewhere)
    XCTAssertEqual(
      s.activeTab(for: target)?.content.accessibilityKey, "Terminal 3",
      "the last tab focused in THIS target")
  }

  func testCloseLastLeavesNoActive() {
    let s = makeSessions()
    s.addTab(for: target)
    let only = s.tabs(for: target)[0].id
    s.closeTab(only, for: target)
    XCTAssertTrue(s.tabs(for: target).isEmpty)
    XCTAssertNil(s.activeTab(for: target))
  }

  func testMoveTabClampsToBounds() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    s.addTab(for: target)
    let first = s.tabs(for: target)[0].id  // "Terminal 1"
    s.moveTab(first, toIndex: 99, for: target)
    XCTAssertEqual(
      s.tabs(for: target).map(\.content.accessibilityKey),
      ["Terminal 2", "Terminal 3", "Terminal 1"])
  }

  func testReapClearsTabsActiveAndCounter() async {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    await s.reap(target.id)
    XCTAssertTrue(s.tabs(for: target).isEmpty)
    XCTAssertNil(s.activeTab(for: target))
    // Counter reset: the next tab is "Terminal 1" again.
    s.addTab(for: target)
    XCTAssertEqual(s.tabs(for: target).first?.content.accessibilityKey, "Terminal 1")
  }

  // MARK: Running state (issue #28)

  /// The spinner is driven solely by OSC 9;4 progress, never the command title (matching Ghostty/Muxy).
  /// A long-lived foreground program (claude, codex) keeps a command title set the whole session, so
  /// tying "busy" to the title would spin forever — the regression this fixes.
  func testIsRunningDrivenByProgressNotTitle() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    // A fresh tab sits at the prompt — nothing running.
    XCTAssertFalse(s.isRunning(forTargetID: target.id))

    // Claude is identified from the PTY foreground process even when its first visible OSC title is
    // already provider-owned rather than the shell's command line.
    view.foregroundProcessNameForTesting = "claude"
    view.handleTitleChange("✳ Claude Code")
    XCTAssertFalse(s.isRunning(forTargetID: target.id))
    XCTAssertEqual(s.tabs(for: target).first?.title, "✳ Claude Code")
    XCTAssertEqual(activeCodingAgent(in: s), .claude)

    // Later title repaints while waiting or working must not hide quota.
    view.handleTitleChange("✻ Planning…")
    XCTAssertEqual(s.tabs(for: target).first?.title, "✻ Planning…")
    XCTAssertEqual(activeCodingAgent(in: s), .claude)

    // Only an OSC 9;4 progress report drives the spinner: working → running…
    view.handleProgressReport(true)
    XCTAssertTrue(s.isRunning(forTargetID: target.id))
    // …and the busy state doesn't change the title text.
    XCTAssertEqual(s.tabs(for: target).first?.title, "✻ Planning…")

    // …and idle (REMOVE) → not running, even though "claude" is still the title.
    view.handleProgressReport(false)
    XCTAssertFalse(s.isRunning(forTargetID: target.id))
    XCTAssertEqual(activeCodingAgent(in: s), .claude, "OSC progress does not end the agent command")
  }

  func testCommandFinishedClearsProgress() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.handleProgressReport(true)
    XCTAssertTrue(s.isRunning(forTargetID: target.id))

    // The shell returning to the prompt stops the indicator even if the program never sent REMOVE.
    view.handleCommandFinished(rawExitCode: 0)
    XCTAssertFalse(s.isRunning(forTargetID: target.id))
  }

  /// OSC 9;4 ERROR is still working (Ghostty's bar only turns red), so it keeps `isRunning` and adds
  /// `isProgressFailed`. A later SET, a REMOVE, or the prompt coming back each clear the failure.
  func testProgressErrorIsRunningAndFailed() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target)[1])!

    view.handleProgressReport(true, failed: true)
    XCTAssertTrue(s.isRunning(forTargetID: target.id))
    XCTAssertTrue(s.isProgressFailed(forTargetID: target.id))
    XCTAssertTrue(s.tabs(for: target)[1].isProgressFailed)
    XCTAssertFalse(s.tabs(for: target)[0].isProgressFailed)

    view.handleProgressReport(true)
    XCTAssertTrue(s.isRunning(forTargetID: target.id))
    XCTAssertFalse(s.isProgressFailed(forTargetID: target.id), "a SET after ERROR is working again")

    view.handleProgressReport(true, failed: true)
    view.handleProgressReport(false)
    XCTAssertFalse(s.isProgressFailed(forTargetID: target.id), "REMOVE clears the failure")

    view.handleProgressReport(true, failed: true)
    view.handleCommandFinished(rawExitCode: 1)
    XCTAssertFalse(s.isRunning(forTargetID: target.id))
    XCTAssertFalse(s.isProgressFailed(forTargetID: target.id), "the prompt clears the failure")
  }

  /// The shipped zsh integration abbreviates a deep cwd to "…/dir/dir/dir" (`%(4~|…/%3~|%~)`). That
  /// truncated prompt title must still be recognised as a directory so it names the tab "Terminal N"
  /// rather than replacing it (issue #2 / the deep-cwd fix) — and it must never mark the tab busy.
  func testTruncatedDirectoryTitleIsTreatedAsDirectory() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    view.handlePwd("/var/data/dev/workroom/macapp/WorkroomApp")  // ≥4 deep → zsh truncates

    view.handleTitleChange("…/workroom/macapp/WorkroomApp")
    // Not shown as the tab name: the default, its program and folder, is.
    XCTAssertEqual(
      s.tabs(for: target).first?.title,
      "\(TerminalState.shellName) /var/data/dev/workroom/macapp/WorkroomApp")
    XCTAssertFalse(s.isRunning(forTargetID: target.id))  // and never marks the tab busy
  }

  func testIsRunningAggregatesAcrossTabs() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)

    // Progress reported in the second tab makes the whole target "running".
    s.surface(s.tabs(for: target)[1])!.handleProgressReport(true)
    XCTAssertTrue(s.isRunning(forTargetID: target.id))

    // It clears once that tab goes idle (the first never reported progress).
    s.surface(s.tabs(for: target)[1])!.handleProgressReport(false)
    XCTAssertFalse(s.isRunning(forTargetID: target.id))
  }

  func testUnknownTargetIsNotRunning() {
    let s = makeSessions()
    XCTAssertFalse(s.isRunning(forTargetID: .workroom(project: "/p", name: "never-opened")))
  }

  // MARK: Live titles (issue #2)

  func testRunningCommandShowsThenClearsWhenFinished() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    // A running command takes over from the default…
    view.handleTitleChange("npm run dev")
    XCTAssertEqual(s.tabs(for: target).first?.title, "npm run dev")

    // …a later command wins…
    view.handleTitleChange("vim README.md")
    XCTAssertEqual(s.tabs(for: target).first?.title, "vim README.md")

    // …and finishing the command falls back to the default, its program and folder.
    view.handleCommandFinished(rawExitCode: 0)
    XCTAssertNotEqual(s.tabs(for: target).first?.title, "vim README.md")
    XCTAssertEqual(s.tabs(for: target).first?.title.contains(" /tmp"), true)
    XCTAssertNil(activeCodingAgent(in: s), "command_finished removes quota immediately")
  }

  /// A title repaint reaches the views showing it through the title's own observable, not by
  /// republishing the tab map: a spinner's ten titles a second used to re-run every view that
  /// reads any terminal state (24% of a core on the main thread, 2026-10-23).
  func testTitleChangeDoesNotRepublishTheTabMap() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    var publishes = 0
    let watching = s.paneWillChange.sink { _ in publishes += 1 }
    // Titles no registry recognises: a newly recognised tool or agent republishes, by design.
    view.handleTitleChange("⠋ thinking")
    view.handleTitleChange("⠙ thinking")
    XCTAssertEqual(s.tabs(for: target).first?.title, "⠙ thinking", "the title still shows")
    XCTAssertEqual(publishes, 0, "a title alone republished the tab map")
    watching.cancel()
  }

  /// A closed pane's surface outlives the close call: a pane closed from its own callback (a key at
  /// a run's exit prompt) must not be freed under that callback's stack. The tab value used to keep
  /// it alive in the close's session-end task; with the surface in the registry, that task does.
  /// Value: protects=no free under a surface's own callback; fails_when=closeTab stops holding the
  /// view across its session-end task; why_new=the tab value held it implicitly; seam=none;
  /// no_claim=libghostty's own free timing.
  func testAClosedSurfaceLivesUntilItsSessionEndIsAnswered() async throws {
    // A remote pane always has a session, and its end waits here until the test answers it.
    let (answer, answered) = AsyncStream.makeStream(of: Void.self)
    let s = makeSessions()
    s.sessionService = PersistentSessionService(
      probe: { _ in .unhealthy(reason: "isolated") }, ownership: { _ in .notOwned },
      endRemote: { _, _ in
        for await _ in answer { break }
        return true
      })
    s.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd, spawnsSurface: false) }
    var remote = target
    remote.remoteHost = UUID()
    s.addTab(for: remote)
    let closing = s.addTab(for: remote)
    weak var surface: GhosttySurfaceView?
    autoreleasepool {
      surface = s.surface(closing)
      s.closeTab(closing.id, for: remote)
    }
    XCTAssertNil(s.surface(of: closing.id), "the window no longer holds it")
    // Long enough for anything else the close scheduled to have let go of it.
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNotNil(surface, "still held while its session's end is pending")
    XCTAssertTrue(surface?.isTornDown == true, "and torn down, so it can never spawn again")

    answered.yield()
    try await waitFor(tries: 200) { surface == nil }
    XCTAssertNil(surface, "freed once the session's end is answered")
  }

  /// The tabs are the app's (ADR 0069), but a window that goes still takes its own with it, as its
  /// store did when it owned them: its surfaces are freed, not kept by the registry. The negative
  /// control: a tab on its way to another window is no window's, so its leaving one does not free
  /// it, and the window adopting it holds it.
  /// Value: protects=a closed window frees its terminals (no shell kept alive by the registry);
  /// fails_when=the registry outlives the windows that hold its tabs, or frees a tab in transit;
  /// why_new=tabs moved to an app-wide registry in step 3.9; seam=none; no_claim=the process's own
  /// hang-up, which is libghostty's on free.
  func testAWindowThatGoesFreesItsTabsButNotOnesOnTheirWay() async throws {
    weak var kept: GhosttySurfaceView?
    weak var moving: GhosttySurfaceView?
    let adopter = makeSessions()
    var handOff: TerminalPanes.TargetHandOff?
    let other = TerminalTarget(
      id: .workroom(project: "/p", name: "moving"), title: "moving", path: "/tmp", isMissing: false)
    autoreleasepool {
      let window = makeSessions()
      kept = window.surface(window.addTab(for: target))
      moving = window.surface(window.addTab(for: other))
      handOff = window.handOff(other)
      XCTAssertNil(handOff.flatMap { window.surface(of: $0.tabIDs[0]) }, "it let the tab go")
    }
    try await waitFor(tries: 100) { kept == nil }
    XCTAssertNil(kept, "the window's own tab went with it")
    XCTAssertNotNil(moving, "a tab between windows survives the one it left")

    adopter.adopt(try XCTUnwrap(handOff))
    let id = try XCTUnwrap(handOff?.tabIDs.first)
    XCTAssertTrue(adopter.surface(of: id) === moving, "the adopting window holds it now")
    XCTAssertNotNil(adopter.tab(id, for: other))
  }

  /// What is known of a run is its tab's: it stays put when the tab moves to another window, and goes
  /// when the tab closes, or with the window holding it. Negative control for both halves: a close
  /// frees it, a hand-off does not.
  /// Value: protects=a moved run keeps its outcome and toast state, and a closed run tab leaves
  /// nothing behind in the app-wide registry; fails_when=the bookkeeping is dropped on a hand-off,
  /// or kept after its tab is gone (TerminalTabs.remove / removeAll forget it); why_new=run
  /// bookkeeping moved from each window to the tab in C1; seam=none; no_claim=the run itself.
  func testARunTabsBookkeepingMovesWithItAndGoesWithIt() async throws {
    let origin = makeSessions()
    let destination = makeSessions()
    let run = origin.addTab(for: target)
    let bookkeeping = try XCTUnwrap(origin.makeRun(of: run.id).map(ObjectIdentifier.init))
    origin.run(of: run.id)?.outcome = .exited(code: 1)
    XCTAssertNil(destination.run(of: run.id), "another window's run is not this one's")

    destination.adopt(try XCTUnwrap(origin.handOff(target)))

    XCTAssertNil(origin.run(of: run.id), "the window it left no longer reads it")
    XCTAssertEqual(
      destination.run(of: run.id).map(ObjectIdentifier.init), bookkeeping,
      "the same run, not a copy")
    XCTAssertEqual(destination.run(of: run.id)?.outcome, .exited(code: 1))

    weak var closed = destination.run(of: run.id)
    destination.closeTab(run.id, for: target)
    XCTAssertNil(closed, "a closed run tab's bookkeeping goes with it")

    weak var windowsOwn: RunCommands.TabRun?
    autoreleasepool {
      let window = makeSessions()
      windowsOwn = window.makeRun(of: window.addTab(for: target).id)
      XCTAssertNotNil(windowsOwn)
    }
    try await waitFor(tries: 100) { windowsOwn == nil }
    XCTAssertNil(windowsOwn, "a window that goes takes its tabs' runs with it")
  }

  /// One layout at a time: a window holds only the tabs its layout has, and another window's tab
  /// is invisible to it even for the same workroom (#444 Q12).
  /// Value: protects=two windows on one workroom see only their own tabs; fails_when=a window
  /// reads the app's tabs rather than its own layout's; why_new=step 3.9's registry;
  /// seam=none; no_claim=the views.
  func testTwoWindowsOnOneWorkroomSeeOnlyTheirOwnTabs() {
    let one = makeSessions()
    let two = makeSessions()
    let mine = one.addTab(for: target)
    let theirs = two.addTab(for: target)

    XCTAssertEqual(one.allTabs(for: target).map(\.id), [mine.id])
    XCTAssertNil(one.tab(theirs.id, for: target))
    XCTAssertNil(one.surface(of: theirs.id), "another window's surface is not this one's")
    XCTAssertFalse(one.containsTab(theirs.id))
    XCTAssertNotNil(two.surface(of: theirs.id))
  }

  /// A target's panes live in their own object, but every change to them still sends the
  /// sessions' `paneWillChange` BEFORE it lands: the saved-layout dirty mark depends on both
  /// halves, as it schedules its capture rather than taking one inline.
  func testEveryPaneChangePublishesBeforeItLands() {
    let s = makeSessions()
    let first = s.addTab(for: target)
    let second = s.addTab(for: target)
    var seen: [TerminalTab.ID?] = []
    let watching = s.paneWillChange.sink { _ in seen.append(s.focusedTab(for: self.target)?.id) }

    s.focus(first.id, for: target)
    XCTAssertEqual(seen.first, second.id, "published while the old focus was still in place")

    seen = []
    s.moveTab(first.id, toIndex: 1, for: target)
    XCTAssertFalse(seen.isEmpty, "a reorder publishes")
    XCTAssertEqual(s.displayedTabIDs(for: target), [second.id, first.id])

    seen = []
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertFalse(seen.isEmpty, "a split publishes")

    seen = []
    s.closeTab(second.id, for: target)
    XCTAssertFalse(seen.isEmpty, "a close publishes")
    watching.cancel()
  }

  /// The window-level pane writes (a target opened or reaped, an activity pulse, a detach) send
  /// the same signal before they land, as their `@Published` writes did. A missing one would let a
  /// detach go unsaved until something else marked the layout dirty.
  func testWindowLevelPaneChangesSendTheSignalBeforeTheyLand() async {
    let s = makeSessions()
    let first = s.addTab(for: target)
    let second = s.addTab(for: target)
    var seen: [(pulse: Int?, detached: Bool, held: Bool)] = []
    let watching = s.paneWillChange.sink { _ in
      seen.append(
        (s.activityPulses[first.id], s.detachedTabIDs.contains(second.id), s.containsTab(first.id))
      )
    }

    s.pulsePaneActivity(first.id)
    XCTAssertEqual(seen.count, 1, "a pulse sends it once")
    XCTAssertNil(seen.first?.pulse, "sent before the pulse landed")
    XCTAssertEqual(s.activityPulses[first.id], 1)

    seen = []
    s.detachPane(second.id, for: target, at: .zero)
    XCTAssertFalse(seen.isEmpty, "a detach sends it")
    XCTAssertEqual(seen.first?.detached, false, "sent before the detach landed")
    XCTAssertTrue(s.detachedTabIDs.contains(second.id))

    seen = []
    await s.reap(target.id)
    XCTAssertFalse(seen.isEmpty, "a reap sends it")
    XCTAssertEqual(seen.last?.held, true, "the last one is sent before the target goes")
    XCTAssertFalse(s.containsTab(first.id))
    watching.cancel()
  }

  func testActiveAgentsIncludeBackgroundTargetsAndDeduplicateProviders() {
    let sessions = makeSessions()
    let other = TerminalTarget(
      id: .workroom(project: "/p", name: "other"), title: "other", path: "/tmp", isMissing: false)
    sessions.addTab(for: target)
    let first = sessions.surface(sessions.tabs(for: target)[0])!
    first.foregroundProcessNameForTesting = "codex"
    first.handleTitleChange("Codex")
    sessions.addTab(for: target)
    let second = sessions.surface(sessions.tabs(for: target)[1])!
    second.foregroundProcessNameForTesting = "codex"
    second.handleTitleChange("Codex")
    sessions.addTab(for: other)
    let claude = sessions.surface(sessions.tabs(for: other)[0])!
    claude.foregroundProcessNameForTesting = "claude"
    claude.handleTitleChange("Claude")
    sessions.addTab(for: other)  // The focused tab is an ordinary shell.
    XCTAssertEqual(sessions.activeCodingAgentBackends, [.codex, .claude])

    first.handleCommandFinished(rawExitCode: 0)
    XCTAssertEqual(sessions.activeCodingAgentBackends, [.codex, .claude])
    second.handleCommandFinished(rawExitCode: 0)
    XCTAssertEqual(sessions.activeCodingAgentBackends, [.claude])
    claude.handleCommandFinished(rawExitCode: 0)
    XCTAssertTrue(sessions.activeCodingAgentBackends.isEmpty)
  }

  func testCodexAgentSurvivesProviderTitleRepaint() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.foregroundProcessNameForTesting = "codex"
    view.handleTitleChange("Implement the requested changes")
    XCTAssertEqual(activeCodingAgent(in: s), .codex)

    view.handleTitleChange("Reviewing files")
    XCTAssertEqual(activeCodingAgent(in: s), .codex)

    view.handleCommandFinished(rawExitCode: 0)
    XCTAssertNil(activeCodingAgent(in: s))
  }

  /// The curated tool favicon (issue #141) is a broader, data-driven sibling of `activeCodingAgentBackend`
  /// — same latch-until-`command_finished` lifecycle, same first-wins semantics. Modeled directly on
  /// `testCodexAgentSurvivesProviderTitleRepaint` above.
  func testRecognizedToolLatchesSurvivesRepaintAndClears() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.foregroundProcessNameForTesting = "git"
    view.handleTitleChange("git status")
    XCTAssertEqual(s.tabs(for: target).first?.recognizedTool?.id, "git")

    // A later, unrelated title repaint must not clear or re-derive the latch (first-wins).
    view.handleTitleChange("vim README.md")
    XCTAssertEqual(
      s.tabs(for: target).first?.recognizedTool?.id, "git",
      "the icon swaps between commands, not mid-repaint")

    view.handleCommandFinished(rawExitCode: 0)
    XCTAssertNil(s.tabs(for: target).first?.recognizedTool, "command_finished clears the icon")
  }

  /// A coding agent shipped as a node script (gemini, pi) has `proc_name` "node": its tab shows the
  /// script's logo, not Node's, even under a title of its own that names neither.
  func testToolRunByAnInterpreterIsKnownByItsScript() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.foregroundProcessNameForTesting = "node"
    view.foregroundScriptForTesting = "gemini"
    view.handleTitleChange("◇  Ready (workroom)")
    XCTAssertEqual(s.tabs(for: target).first?.recognizedTool?.id, "gemini")
  }

  /// The script is read (a sysctl) only while the tab has no tool: a TUI that animates its title
  /// sends one per frame, and a recognised tool is latched until its command finishes.
  func testTheScriptIsReadOnlyWhileTheTabHasNoTool() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.foregroundProcessNameForTesting = "node"
    view.foregroundScriptForTesting = "gemini"
    view.handleTitleChange("◇  Ready (workroom)")
    XCTAssertEqual(view.scriptReadsForTesting, 1)
    view.handleTitleChange("✦  Working (workroom)")
    view.handleTitleChange("◇  Ready again (workroom)")
    XCTAssertEqual(view.scriptReadsForTesting, 1, "not once the tab has its tool")
    XCTAssertEqual(s.tabs(for: target).first?.recognizedTool?.id, "gemini")
  }

  /// Negative control: a script that is no curated tool leaves the interpreter's own logo.
  func testInterpreterRunningAnUnknownScriptKeepsItsOwnLogo() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.foregroundProcessNameForTesting = "node"
    view.foregroundScriptForTesting = "server.js"
    view.handleTitleChange("node server.js")
    XCTAssertEqual(s.tabs(for: target).first?.recognizedTool?.id, "node")
  }

  /// A daemon-backed pane (every ordinary terminal) sees only the attach helper in its own pty:
  /// its tool and coding agent are known when its daemon names the program, which it reads
  /// through an interpreter to the script: gemini, or the npm-installed codex, under a title that
  /// names neither.
  func testADaemonBackedPanesToolAndAgentAreKnownFromItsDaemonsProgram() async throws {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    view.foregroundProcessNameForTesting = "workroom"  // the attach helper
    view.foregroundProgramForTesting = "gemini"
    view.handleTitleChange("◇  Ready (workroom)")
    try await waitUntil { s.tabs(for: target).first?.recognizedTool?.id == "gemini" }

    view.handleCommandFinished(rawExitCode: 0)
    view.foregroundProgramForTesting = "codex"
    view.handleTitleChange("cx")
    try await waitUntil { self.activeCodingAgent(in: s) == .codex }
  }

  /// Negative control: at the prompt the program read names the shell, or a program that has
  /// just ended: it gives the tab no tool, since no command runs.
  func testTheProgramReadAtThePromptGivesNoTool() async throws {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    view.foregroundProcessNameForTesting = "workroom"
    view.foregroundProgramForTesting = "gemini"
    view.handleCommandFinished(rawExitCode: 0)
    try await waitUntil { self.foregroundProgram(in: s) == "gemini" }
    XCTAssertNil(s.tabs(for: target).first?.recognizedTool)
  }

  /// A foreground command not in the curated `ToolLogoRegistry` (issue #141 follow-up) is tallied
  /// exactly once per new title — not per repaint of the same still-unrecognized command — and a
  /// recognized command (e.g. "git") is never tallied at all.
  func testUnrecognizedForegroundCommandIsRecordedOncePerNewTitleNotRecognizedOnes() {
    let s = makeSessions()
    var recorded: [String] = []
    s.recordUnrecognizedTool = { recorded.append($0) }
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!

    view.foregroundProcessNameForTesting = "some-random-tool"
    view.handleTitleChange("some-random-tool --flag")
    view.handleTitleChange("some-random-tool --flag")  // repaint of the same command: no re-count
    XCTAssertEqual(recorded, ["some-random-tool"])

    view.foregroundProcessNameForTesting = "git"
    view.handleTitleChange("git status")
    XCTAssertEqual(recorded, ["some-random-tool"], "a recognized command is never tallied")
  }

  func testDirectoryTitlesAreIgnoredSoTheCommandSurvives() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    view.handlePwd("/var/data/proj")  // cwd outside $HOME, so its `~` form is itself

    // The directory title the shell sets at the prompt is ignored → default stays.
    view.handleTitleChange("/var/data/proj")
    XCTAssertEqual(
      s.tabs(for: target).first?.title, "\(TerminalState.shellName) /var/data/proj")

    // The command shows…
    view.handleTitleChange("sleep 5")
    XCTAssertEqual(s.tabs(for: target).first?.title, "sleep 5")

    // …and a directory title fired *during* the command doesn't clobber it.
    view.handleTitleChange("/var/data/proj")
    XCTAssertEqual(s.tabs(for: target).first?.title, "sleep 5")
  }

  func testSurfaceTitleIsScopedToItsOwnTab() {
    let s = makeSessions()
    s.addTab(for: target)
    s.addTab(for: target)
    s.surface(s.tabs(for: target)[1])!.handleTitleChange("vim")
    XCTAssertEqual(s.tabs(for: target).map(\.title), ["\(TerminalState.shellName) /tmp", "vim"])
  }

  /// The `home` default must be the cached value, not a fresh `NSHomeDirectory()` per call: this is
  /// on the terminal title-change path (`handleTitleChange` on every `ghostty_app_tick`), and
  /// WORKROOM-3P sampled the main thread inside `NSHomeDirectoryForUser` → `CFURLCopyFileSystemPath`
  /// → malloc reached from exactly here.
  ///
  /// Read at the SOURCE level, the same way `DefaultsIsolationTests` enforces `suite: .app`. A
  /// behavioural assertion cannot see this: both spellings of the default return the identical
  /// string, so `isDirectoryTitle` gives byte-identical answers either way and a test built on its
  /// return value passes against the un-fixed code (measured — it did). The declaration is the only
  /// place the regression is observable.
  func testIsDirectoryTitleDefaultsToTheCachedHomeDirectory() throws {
    let source = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // WorkroomAppTests
        .deletingLastPathComponent()  // macapp
        .appendingPathComponent("WorkroomApp/Core/Terminal/PaneLiveState.swift"), encoding: .utf8
    )

    guard
      let declaration = source.components(separatedBy: "func isDirectoryTitle").dropFirst().first
    else { return XCTFail("parse looks wrong — `isDirectoryTitle` not found") }
    // Collapse whitespace before matching. The declaration sits a few characters under
    // swift-format's 100-column limit, so a slightly longer parameter name would wrap the default
    // onto its own line and fail this against correct code.
    let signature = declaration.prefix { $0 != "{" }
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")

    XCTAssertTrue(
      signature.contains("home: String = cachedHomeDirectory"),
      "`isDirectoryTitle` must default `home:` to the cached value; resolving NSHomeDirectory() per "
        + "call allocates through CFURLCopyFileSystemPath on every terminal title change")
  }

  func testIsDirectoryTitleRecognizesPromptTitlesButNotCommands() {
    let home = "/Users/me"
    let cwd = "/Users/me/dev/codaset"
    // Directory / prompt titles in every form the shell emits:
    XCTAssertTrue(PaneLiveState.isDirectoryTitle(cwd, cwd: cwd, home: home))
    XCTAssertTrue(PaneLiveState.isDirectoryTitle("~/dev/codaset", cwd: cwd, home: home))
    XCTAssertTrue(
      PaneLiveState.isDirectoryTitle("me@MacBookPro:~/dev/codaset", cwd: cwd, home: home))
    // Real commands are not directory titles:
    XCTAssertFalse(PaneLiveState.isDirectoryTitle("sleep 5", cwd: cwd, home: home))
    XCTAssertFalse(PaneLiveState.isDirectoryTitle("vim README.md", cwd: cwd, home: home))
    XCTAssertFalse(PaneLiveState.isDirectoryTitle("make: build failed", cwd: cwd, home: home))
    // No cwd yet → can't classify, so nothing is treated as a directory.
    XCTAssertFalse(PaneLiveState.isDirectoryTitle("~/dev/codaset", cwd: nil, home: home))
  }

  func testIsDirectoryTitleRecognizesTruncatedPromptTitles() {
    let home = "/Users/me"
    // zsh `%(4~|…/%3~|%~)` truncates a deep path under $HOME to "…/" + the trailing 3 components.
    let deep = "/Users/me/dev/workroom/macapp/WorkroomApp"
    XCTAssertTrue(
      PaneLiveState.isDirectoryTitle("…/workroom/macapp/WorkroomApp", cwd: deep, home: home))
    // A path outside $HOME truncates the same way (absolute trailing components).
    let abs = "/var/data/dev/workroom/macapp"
    XCTAssertTrue(PaneLiveState.isDirectoryTitle("…/dev/workroom/macapp", cwd: abs, home: home))
    // bash's PROMPT_DIRTRIM uses a "..." marker — also a directory title.
    XCTAssertTrue(
      PaneLiveState.isDirectoryTitle(".../dev/workroom/macapp", cwd: abs, home: home))
    // A dot-prefixed first kept component is preserved (only the marker is stripped, not real dots).
    let hidden = "/Users/me/dev/.worktrees/bar/baz"
    XCTAssertTrue(
      PaneLiveState.isDirectoryTitle("…/.worktrees/bar/baz", cwd: hidden, home: home))
    // A command that merely starts with "…/" but isn't a suffix of the cwd is still a command.
    XCTAssertFalse(PaneLiveState.isDirectoryTitle("…/other/path", cwd: deep, home: home))
  }

  // MARK: Splits (issue #3)

  func testSplitFocusedPaneFormsSplitAndFocusesNew() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)

    let tabs = s.tabs(for: target)
    XCTAssertEqual(tabs.count, 2)
    XCTAssertEqual(tabs.first?.id, a)  // existing pane stays first
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
    XCTAssertEqual(s.activeTab(for: target)?.id, tabs.last?.id)  // the new pane is focused
    XCTAssertNotNil(s.split(for: target))
  }

  func testSplitInheritsFocusedPaneCwd() {
    var cwds: [String] = []
    let s = TerminalPanes()
    s.makeView = { _, cwd, _ in
      cwds.append(cwd)
      return GhosttySurfaceView(workingDirectory: cwd)
    }
    s.addTab(for: target)  // first surface spawns at the target path
    s.surface(s.tabs(for: target).first)!.handlePwd("/work/here")
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(cwds.count, 2)
    XCTAssertEqual(cwds.last, "/work/here")  // the split inherits the focused pane's cwd
  }

  func testSplitRefusedWhenPaneTooSmall() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    view.frame = CGRect(x: 0, y: 0, width: 100, height: 100)  // < 2 × either axis floor
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(s.tabs(for: target).count, 1)  // refused — no sliver
    XCTAssertNil(s.split(for: target))
  }

  /// The laid-out pane rect wins over the surface's own bounds when both are available — the
  /// measurement `fits(splitting:)` was normalized to in issue #150.
  ///
  /// This is the case nothing covered before: a TERMINAL tab has a surface, so it used to be measured
  /// by `surface.bounds` while a diff tab (no surface) was measured by `paneRects`. Those are two
  /// different rectangles — a surface excludes the pane's chrome, a pane rect includes it — and the
  /// gap is now 56pt (title bar + status bar), so two identically-sized panes disagreed about whether
  /// the same split fit. Seeding the two deliberately in conflict is the only way to prove which one
  /// the guard reads; with both agreeing, either order passes.
  func testPaneRectBeatsSurfaceBoundsOnceLaidOut() {
    let s = makeSessions()
    s.addTab(for: target)
    let tab = s.tabs(for: target).first!
    // The surface alone would REFUSE: (200-4)/2 = 98 < 300.
    s.surface(tab)!.frame = CGRect(x: 0, y: 0, width: 200, height: 600)
    // The pane the renderer actually laid out PERMITS: (1000-4)/2 = 498 ≥ 300.
    s.paneRects[target.id] = [tab.id: CGRect(x: 0, y: 0, width: 1000, height: 600)]
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(
      s.tabs(for: target).count, 2,
      "the laid-out pane rect is authoritative once layout has run, not the surface's bounds")
    XCTAssertNotNil(s.split(for: target))
  }

  /// The surface remains the PRE-LAYOUT fallback: before the renderer has laid the tree out once,
  /// `paneRects` is empty and a live surface is the only thing that knows its size. Without this, the
  /// normalization above would have made every first split unguarded.
  func testSurfaceBoundsStillGuardBeforeFirstLayout() {
    let s = makeSessions()
    s.addTab(for: target)
    s.surface(s.tabs(for: target).first)!.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
    XCTAssertNil(s.paneRects[target.id], "no layout has run yet")
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(s.tabs(for: target).count, 1, "refused on the surface's bounds alone")
  }

  /// The guard reads the floor for the axis it is dividing, so the same pane can refuse one split and
  /// permit the other. A tall, narrow pane (400 × 600) can't seat two 300pt-wide halves but seats two
  /// 120pt-tall ones — before the floors were split per axis, 400pt wide was "fine" and produced a pane
  /// too narrow to render its own tab strip.
  func testSplitRefusalFollowsTheAxisBeingDivided() {
    let s = makeSessions()
    s.addTab(for: target)
    let view = s.surface(s.tabs(for: target).first)!
    view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
    s.splitFocusedPane(for: target, orientation: .horizontal)  // (400-4)/2 = 198 < 300
    XCTAssertEqual(
      s.tabs(for: target).count, 1, "a 400pt-wide pane must refuse a side-by-side split")
    XCTAssertNil(s.split(for: target))
    s.splitFocusedPane(for: target, orientation: .vertical)  // (600-4)/2 = 298 ≥ 120
    XCTAssertEqual(s.tabs(for: target).count, 2, "the same pane must still stack")
    XCTAssertNotNil(s.split(for: target))
  }

  func testClosePaneCollapsesSplitToSibling() {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    let ids = s.tabs(for: target).map(\.id)  // [A, B], B focused
    s.closeTab(ids[1], for: target)
    XCTAssertEqual(s.tabs(for: target).count, 1)
    XCTAssertNil(s.split(for: target))  // dropped to a lone tab → no split
    XCTAssertEqual(s.activeTab(for: target)?.id, ids[0])  // sibling focused
    // The survivor is the only on-screen surface — occlusion must keep it visible (issue #3: closing
    // a split pane left the survivor blank when the view layer mishandled the re-home).
    XCTAssertEqual(s.visibleTabIDs(for: target), [ids[0]])
  }

  /// The ⌘D seed path's half of the reported bug (the drag path is covered above): splitting a solo
  /// tab while another group exists must leave that group alone. Asserted through `splits(for:)` and
  /// `split(containing:for:)` — `split(for:)` alone cannot tell "dissolved" from "alive off screen",
  /// which is why the old version of this test passed under BOTH models.
  func testNewSplitFromSoloLeavesThePreviousGroupIntact() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // split [A, B]
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id  // C solo, focused — not in the split
    XCTAssertNil(s.split(for: target))
    s.splitFocusedPane(for: target, orientation: .vertical)  // new split from C
    let split = s.split(for: target)!
    XCTAssertEqual(split.tabIDs.count, 2)
    XCTAssertTrue(split.contains(c))
    XCTAssertFalse(split.contains(a))
    XCTAssertFalse(split.contains(b))  // the new group holds c + its new pane, not a/b
    // …and the first group is still there, off screen, intact.
    XCTAssertEqual(s.splits(for: target).count, 2)
    XCTAssertEqual(s.split(containing: a, for: target)?.tabIDs, [a, b])
  }

  /// `setRatio` is addressed by the split NODE's id, so it has to find the right group among several.
  /// Both halves are asserted: the targeted group actually moves, and its sibling does not \u2014 asserting
  /// only "the sibling is still 0.5" would pass against a `setRatio` that did nothing at all.
  func testSetRatioOnlyTouchesItsOwnGroup() throws {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 1
    let c = s.addTab(for: target).id
    let d = s.addTab(for: target).id
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 2

    let groupOne = try XCTUnwrap(s.split(containing: a, for: target))
    let groupTwo = try XCTUnwrap(s.split(containing: c, for: target))
    guard case .split(let twoID, _, _, _, _) = groupTwo,
      case .split(let oneID, _, _, _, _) = groupOne
    else { return XCTFail("both groups are split nodes") }

    s.setRatio(0.8, forSplit: twoID, for: target)
    XCTAssertEqual(
      s.split(containing: c, for: target)?.ratio(forSplit: twoID) ?? -1, 0.8, accuracy: 0.0001,
      "the addressed group moved")
    XCTAssertEqual(
      s.split(containing: a, for: target)?.ratio(forSplit: oneID) ?? -1, 0.5, accuracy: 0.0001,
      "its sibling group did not")
  }

  func testVisibleTabIDsTracksSplitVsSolo() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    XCTAssertEqual(s.visibleTabIDs(for: target), [a])
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(Set(s.visibleTabIDs(for: target)), Set(s.split(for: target)!.tabIDs))
    let c = s.addTab(for: target).id  // focusing a fresh solo tab hides the split
    XCTAssertEqual(s.visibleTabIDs(for: target), [c])
    XCTAssertNil(s.split(for: target))
  }

  func testSplitMembersStayContiguousInStrip() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    _ = s.addTab(for: target)  // a second solo tab after A in the loose order
    s.focus(a, for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)  // split A | new
    let order = s.tabs(for: target).map(\.id)
    let memberIdxs = s.split(for: target)!.tabIDs.compactMap { order.firstIndex(of: $0) }.sorted()
    XCTAssertEqual(memberIdxs.count, 2)
    XCTAssertEqual(memberIdxs[1] - memberIdxs[0], 1)  // the two members render adjacent
  }

  // MARK: Drag-and-drop (issue #3, Phase 2)

  func testDraggingCurrentTabSplitsWithMostRecentTab() {
    for edge in [PaneEdge.left, .right, .top, .bottom] {
      let s = makeSessions()
      let previous = s.addTab(for: target).id
      let current = s.addTab(for: target).id
      let surface = s.surface(s.tab(current, for: target))
      s.dropTabFromStrip(current, ontoEdge: edge, of: current, for: target)
      XCTAssertEqual(
        s.split(for: target)?.tabIDs,
        edge.placesDroppedFirst ? [current, previous] : [previous, current])
      XCTAssertEqual(s.activeTab(for: target)?.id, current)
      XCTAssertEqual(s.tabs(for: target).count, 2)
      XCTAssertTrue(s.surface(s.tab(current, for: target)) === surface)
    }
  }

  func testDraggingOnlyTabOntoItselfDoesNothing() {
    let s = makeSessions()
    let current = s.addTab(for: target).id
    XCTAssertNil(s.tabStripSplitDestination(moving: current, over: current, for: target))
    s.dropTabFromStrip(current, ontoEdge: .right, of: current, for: target)
    XCTAssertNil(s.split(for: target))
    XCTAssertEqual(s.tabs(for: target).count, 1)
  }

  func testDraggingCurrentTabRespectsVisiblePaneSize() {
    let s = makeSessions()
    let previous = s.addTab(for: target).id
    let current = s.addTab(for: target).id
    s.paneRects[target.id] = [current: CGRect(x: 0, y: 0, width: 200, height: 600)]
    s.dropTabFromStrip(current, ontoEdge: .right, of: current, for: target)
    XCTAssertNil(s.split(for: target))
    XCTAssertEqual(s.activeTab(for: target)?.id, current)
    XCTAssertEqual(s.tabs(for: target).map(\.id), [previous, current])
  }

  func testDraggingSplitMemberOntoItselfDoesNotRearrangeGroup() {
    let s = makeSessions()
    let first = s.addTab(for: target).id
    s.splitFocusedPane(for: target, edge: .right)
    let current = s.activeTab(for: target)!.id
    XCTAssertNil(s.tabStripSplitDestination(moving: current, over: current, for: target))
    s.dropTabFromStrip(current, ontoEdge: .left, of: current, for: target)
    XCTAssertEqual(s.split(for: target)?.tabIDs, [first, current])
  }

  func testMoveTabOntoRightEdgeFormsSplit() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id  // solo
    s.moveTabIntoSplit(c, ontoEdge: .right, of: a, for: target)
    XCTAssertEqual(s.split(for: target)?.tabIDs, [a, c])  // dropped on the right → second
    XCTAssertEqual(s.activeTab(for: target)?.id, c)  // the moved tab is focused
    XCTAssertNotNil(s.split(for: target))
  }

  func testMoveTabOntoLeftEdgePlacesDroppedFirst() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id
    s.moveTabIntoSplit(c, ontoEdge: .left, of: a, for: target)
    XCTAssertEqual(s.split(for: target)?.tabIDs, [c, a])  // left drop → leading
  }

  func testMoveTabJoinsExistingSplit() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // [a, b]
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id  // solo
    s.moveTabIntoSplit(c, ontoEdge: .bottom, of: b, for: target)
    XCTAssertEqual(Set(s.split(for: target)!.tabIDs), Set([a, b, c]))
    XCTAssertEqual(s.split(for: target)!.tabIDs.count, 3)
  }

  /// The reported bug, exactly: four terminals, split two together, then split the OTHER two — which
  /// worked, but also unsplit the first pair. Groups are disjoint and additive now, so both survive.
  func testStartingSplitFromTwoSolosKeepsTheExistingGroup() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 1: [a, b]
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id  // solo
    let d = s.addTab(for: target).id  // solo
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 2: [c, d]

    XCTAssertEqual(s.splits(for: target).count, 2, "grouping c+d must not dissolve a+b")
    XCTAssertEqual(s.split(containing: a, for: target)?.tabIDs, [a, b])
    XCTAssertEqual(s.split(containing: c, for: target)?.tabIDs, [c, d])
    // Only the group holding the focused tab is on screen; the other persists off screen.
    XCTAssertEqual(s.split(for: target)?.tabIDs, [c, d])
    XCTAssertEqual(s.visibleTabIDs(for: target), [c, d])
    // Each group is one contiguous run in the strip, so each gets its own bracket. Reorder FIRST so
    // the loose order interleaves the groups — asserting against [a, b, c, d] straight after the
    // split would pass even if `normalizedTabIDs` returned the raw order untouched.
    // loose order becomes [c, a, b, d] — group 2 now straddles group 1.
    s.moveTab(c, toIndex: 0, for: target)
    XCTAssertEqual(
      s.displayedTabIDs(for: target), [c, d, a, b],
      "each group is pulled contiguous at its earliest member's slot")
    // Selecting back into the first group brings it back — nothing was destroyed.
    s.focus(a, for: target)
    XCTAssertEqual(s.split(for: target)?.tabIDs, [a, b])
    XCTAssertEqual(s.splits(for: target).count, 2)
  }

  /// The groups stay disjoint when a member is dragged from one into the other: it LEAVES the first.
  func testMovingAMemberBetweenGroupsLeavesTheFirst() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 1: [a, b, c]
    let c = s.activeTab(for: target)!.id
    let d = s.addTab(for: target).id
    let e = s.addTab(for: target).id
    s.moveTabIntoSplit(e, ontoEdge: .right, of: d, for: target)  // group 2: [d, e]

    s.moveTabIntoSplit(c, ontoEdge: .right, of: d, for: target)
    XCTAssertEqual(s.splits(for: target).count, 2)
    XCTAssertFalse(s.split(containing: a, for: target)!.contains(c), "c left the first group")
    XCTAssertEqual(s.split(containing: a, for: target)!.tabIDs.count, 2)
    XCTAssertEqual(Set(s.split(containing: d, for: target)!.tabIDs), Set([c, d, e]))
  }

  /// A group whose last-but-one member leaves is deleted, and the OTHER groups keep their indices
  /// usable — the array shifts under a stale index, which is why every mutation re-resolves by id.
  func testDissolvingOneGroupLeavesTheOthersIntact() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 1: [a, b]
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id
    let d = s.addTab(for: target).id
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 2: [c, d]
    XCTAssertEqual(s.splits(for: target).count, 2, "precondition: both groups exist")

    s.closeTab(b, for: target)  // group 1 falls to one leaf → gone
    XCTAssertEqual(s.splits(for: target).count, 1)
    XCTAssertNil(s.split(containing: a, for: target), "a is solo again")
    XCTAssertEqual(s.split(containing: c, for: target)?.tabIDs, [c, d])
  }

  /// **REGRESSION.** `moveTabIntoSplit` re-resolves the destination group AFTER the detach
  /// (`PaneSplitGroups.inserting`), because removing the last-but-one member DELETES that group and
  /// shifts every later index down. Nothing else reaches the shift: the cross-group drag above
  /// leaves a three-pane group, which survives. Holding the pre-detach index here would address
  /// nothing, and appending there seeds a SECOND group over leaves the first already owns.
  func testMovingOutOfATwoPaneGroupReindexesTheDestination() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 0: [a, b]
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id
    let d = s.addTab(for: target).id
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 1: [c, d]

    s.moveTabIntoSplit(a, ontoEdge: .right, of: c, for: target)  // group 0 dies → group 1 becomes 0

    XCTAssertEqual(s.splits(for: target).count, 1, "one group, not a second at a stale index")
    XCTAssertNil(s.split(containing: b, for: target), "b is solo — its group fell below two")
    XCTAssertEqual(Set(s.split(containing: c, for: target)?.tabIDs ?? []), Set([a, c, d]))
  }

  /// ⌘D on a member of a group that is NOT the first one. `splitFocusedPane` grows the FOCUSED pane's
  /// own group, addressed by index; every other growth test in this file owns exactly one group, where
  /// "grow group 0" and "grow the focused pane's group" are the same answer and so prove nothing.
  func testSplittingAMemberOfALaterGroupGrowsOnlyThatGroup() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 0: [a, b]
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id
    let d = s.addTab(for: target).id
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 1: [c, d], d focused

    s.splitFocusedPane(for: target, orientation: .vertical)

    XCTAssertEqual(s.splits(for: target).count, 2)
    XCTAssertEqual(s.split(containing: c, for: target)?.tabIDs.count, 3, "the focused group grew")
    XCTAssertEqual(s.split(containing: a, for: target)?.tabIDs, [a, b], "the first group did not")
  }

  /// Closing a split member lands focus on a survivor of THAT group — `closeSuccessor` narrows its
  /// candidates through `splitRemoving`, now an index-addressed lookup among several groups. Recency
  /// is seeded to prefer a tab in the OTHER group, so a successor that skipped the narrowing would
  /// land there and sweep the pane beside the closed one off screen.
  func testCloseSuccessorStaysInsideTheClosedTabsOwnGroup() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // group 0: [a, b]
    let c = s.addTab(for: target).id
    let d = s.addTab(for: target).id
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)  // group 1: [c, d]
    s.focus(a, for: target)  // a is the most recent…
    s.focus(d, for: target)  // …behind d, so recency's next pick is a

    s.closeTab(d, for: target)
    XCTAssertEqual(s.activeTab(for: target)?.id, c, "d's own survivor, not recency's a")
    XCTAssertNil(s.split(containing: c, for: target), "and that group is gone — c is solo")
  }

  /// The tab strip's only view of the split model: `member → group index`, which is what lets it draw
  /// one bracket per group and tell a group boundary from an interior one. Asserted as two DISTINCT
  /// indices addressing `splits(for:)`'s own positions — "both tabs are grouped" would pass against a
  /// map that put every member in group 0 and so drew one bracket across both groups.
  func testSplitGroupIndicesMapsEachMemberToItsOwnGroup() throws {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)
    let b = s.activeTab(for: target)!.id
    let c = s.addTab(for: target).id
    let d = s.addTab(for: target).id
    s.moveTabIntoSplit(d, ontoEdge: .right, of: c, for: target)
    let solo = s.addTab(for: target).id

    let groupOf = s.splitGroupIndices(for: target)
    let first = try XCTUnwrap(groupOf[a])
    let second = try XCTUnwrap(groupOf[c])
    XCTAssertEqual(groupOf[b], first)
    XCTAssertEqual(groupOf[d], second)
    XCTAssertNotEqual(first, second, "two groups, two brackets — not one drawn over both")
    XCTAssertNil(groupOf[solo], "an ungrouped chip gets no bracket")
    let groups = s.splits(for: target)
    XCTAssertEqual(groups[first].tabIDs, [a, b])
    XCTAssertEqual(Set(groups[second].tabIDs), Set([c, d]))
  }

  func testExtractFromSplitMakesItSolo() throws {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)  // [a, b]
    s.splitFocusedPane(for: target, orientation: .vertical)  // [a, b, c], c focused
    let c = s.activeTab(for: target)!.id
    let a = s.tabs(for: target).first!.id
    s.extractFromSplit(c, for: target)
    // `split(for:)` is the VISIBLE group and focus followed the extracted tab, so ask by membership.
    let remaining = try XCTUnwrap(s.split(containing: a, for: target))
    XCTAssertFalse(remaining.contains(c))
    XCTAssertEqual(remaining.tabIDs.count, 2)
    XCTAssertEqual(s.activeTab(for: target)?.id, c)  // extracted tab is solo + focused
    XCTAssertNil(s.split(for: target))
  }

  func testExtractSecondToLastDissolvesSplit() {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)  // [a, b]
    let b = s.activeTab(for: target)!.id
    s.extractFromSplit(b, for: target)
    XCTAssertNil(s.split(for: target))  // only one would remain → no split
    XCTAssertEqual(s.activeTab(for: target)?.id, b)
  }

  func testFocusAdjacentPaneMovesWithinSplit() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, orientation: .horizontal)  // [a, b], b focused
    let b = s.activeTab(for: target)!.id
    XCTAssertTrue(s.focusAdjacentPane(.left, for: target))
    XCTAssertEqual(s.activeTab(for: target)?.id, a)
    XCTAssertTrue(s.focusAdjacentPane(.right, for: target))
    XCTAssertEqual(s.activeTab(for: target)?.id, b)
    // Nothing to the right of b: it wraps to the far side, a.
    XCTAssertTrue(s.focusAdjacentPane(.right, for: target))
    XCTAssertEqual(s.activeTab(for: target)?.id, a)
    XCTAssertFalse(s.focusAdjacentPane(.up, for: target))  // nothing above or below either
  }

  func testFocusAdjacentPaneNoSplitIsNoOp() {
    let s = makeSessions()
    s.addTab(for: target)
    XCTAssertFalse(s.focusAdjacentPane(.right, for: target))
  }

  func testSplitFocusedPaneLeftPlacesNewPaneFirst() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    s.splitFocusedPane(for: target, edge: .left)
    let split = s.split(for: target)!
    XCTAssertEqual(split.tabIDs.count, 2)
    XCTAssertEqual(split.tabIDs.last, a)  // original is now on the right
    XCTAssertEqual(split.tabIDs.first, s.activeTab(for: target)?.id)  // new pane: leading + focused
  }

  // MARK: The event sink (one synchronous channel to AppStore)

  /// `select` promotes the tab's workroom before it moves focus, so navigation history records the
  /// focus change against the workroom that now owns it. Both events reach the sink in that order and
  /// before `select` returns: history suppression (`AppStore.withHistorySuppressed`) only covers what
  /// is delivered inside its scope, so a deferred event would record a replayed location.
  ///
  /// Value: protects=focus history recorded against the promoted workroom, and replay staying
  /// unrecorded; fails_when=the sink reorders or defers delivery; why_new=the sink replaces ten
  /// separate closures, so nothing pinned their relative order; seam=none
  func testSelectDeliversSurfaceFocusedThenFocusChangeSynchronously() {
    let s = makeSessions()
    s.addTab(for: target)
    let first = s.tabs(for: target)[0].id
    s.addTab(for: target)
    let second = s.tabs(for: target)[1].id
    s.focus(first, for: target)
    var events: [TerminalPanes.Event] = []
    s.onEvent = { events.append($0) }

    s.select(second, for: target)
    XCTAssertEqual(events, [.surfaceFocused(target.id), .focusChanged(target.id, second)])

    // Re-selecting the focused tab still promotes its workroom, though `focus` has nothing to do:
    // the reason `select` reports the surface first.
    events.removeAll()
    s.select(second, for: target)
    XCTAssertEqual(events, [.surfaceFocused(target.id)])
  }

  // MARK: .focusChanged seam (issue #26)

  /// The seam fires for add and the close-successor (D6) but not for `reap` (notify: false).
  func testOnFocusChangeFiresForAddAndCloseSuccessorButNotReap() async {
    let s = makeSessions()
    var events: [TerminalTab.ID?] = []
    s.onEvent = { if case .focusChanged(_, let tabID) = $0 { events.append(tabID) } }

    s.addTab(for: target)
    let t1 = s.tabs(for: target)[0].id
    s.addTab(for: target)
    let t2 = s.tabs(for: target)[1].id
    XCTAssertEqual(events, [t1, t2])

    events.removeAll()
    s.closeTab(t2, for: target)  // successor t1 becomes focused → fires (D6)
    XCTAssertEqual(events, [t1])

    events.removeAll()
    await s.reap(target.id)  // teardown → notify: false → must NOT fire
    XCTAssertTrue(events.isEmpty)
  }

  /// Splitting the focused pane fires the seam for the new pane.
  func testOnFocusChangeFiresForSplit() {
    let s = makeSessions()
    s.addTab(for: target)
    var events: [TerminalTab.ID?] = []
    s.onEvent = { if case .focusChanged(_, let tabID) = $0 { events.append(tabID) } }
    s.splitFocusedPane(for: target, edge: .right)
    XCTAssertEqual(events, [s.activeTab(for: target)?.id])
  }

  /// Re-focusing the already-focused tab is a no-op and does not fire the seam.
  func testOnFocusChangeDoesNotFireWhenUnchanged() {
    let s = makeSessions()
    s.addTab(for: target)
    let only = s.activeTab(for: target)!.id
    var fired = 0
    s.onEvent = { if case .focusChanged = $0 { fired += 1 } }
    s.focus(only, for: target)  // already focused → guarded no-op
    XCTAssertEqual(fired, 0)
  }

  /// .tabsRemoved fires for closeTab and reap, so history can prune dead entries (issue #26).
  func testOnTabsRemovedFiresForCloseAndReap() async {
    let s = makeSessions()
    var removed: [TerminalTab.ID] = []
    s.onEvent = { if case .tabsRemoved(_, let ids) = $0 { removed.append(contentsOf: ids) } }
    s.addTab(for: target)
    let t1 = s.tabs(for: target)[0].id
    s.addTab(for: target)
    let t2 = s.tabs(for: target)[1].id

    s.closeTab(t2, for: target)
    XCTAssertEqual(removed, [t2])

    removed.removeAll()
    await s.reap(target.id)  // remaining tab reaped
    XCTAssertEqual(removed, [t1])
  }

  // MARK: Content (diff) tabs (issue #66)

  private func diffDesc(_ path: String, _ source: DiffSource = .gitWorktree) -> DiffDescriptor {
    DiffDescriptor(path: path, change: .modified, source: source, isPreview: true)
  }

  func testOpenDiffPreviewCreatesAndFocusesPreviewTab() {
    let s = makeSessions()
    let id = s.openDiffPreview(diffDesc("dir/a.swift"), for: target)
    let tabs = s.tabs(for: target)
    XCTAssertEqual(tabs.count, 1)
    XCTAssertEqual(s.activeTab(for: target)?.id, id)
    XCTAssertTrue(tabs.first!.isPreview)
    XCTAssertEqual(tabs.first?.title, "a.swift")  // basename only
    XCTAssertNil(s.surface(tabs.first))  // a content tab owns no surface
  }

  // MARK: File preview/persist tabs (mirror the diff mechanics; share the preview slot)

  func testOpenFilePreviewCreatesAndFocusesPreviewTab() {
    let s = makeSessions()
    let id = s.openFilePreview(FileDescriptor(path: "dir/notes.md", isPreview: false), for: target)
    let tabs = s.tabs(for: target)
    XCTAssertEqual(tabs.count, 1)
    XCTAssertEqual(s.activeTab(for: target)?.id, id)
    XCTAssertTrue(tabs.first!.isPreview)
    XCTAssertEqual(tabs.first?.title, "notes.md")  // basename only
    XCTAssertNil(s.surface(tabs.first))  // a content tab owns no surface
  }

  func testSecondFilePreviewRetargetsInPlaceKeepingID() {
    let s = makeSessions()
    let first = s.openFilePreview(FileDescriptor(path: "a.txt", isPreview: false), for: target)
    let second = s.openFilePreview(FileDescriptor(path: "b.txt", isPreview: false), for: target)
    XCTAssertEqual(first, second)
    XCTAssertEqual(s.tabs(for: target).count, 1)
    XCTAssertEqual(s.tabs(for: target).first?.title, "b.txt")
  }

  func testOpenFilePersistentCreatesNonPreview() {
    let s = makeSessions()
    let id = s.openFilePersistent(FileDescriptor(path: "a.txt", isPreview: false), for: target)
    XCTAssertFalse(s.tabs(for: target).first!.isPreview)
    XCTAssertEqual(s.activeTab(for: target)?.id, id)
  }

  func testReopeningAlreadyOpenFileReselectsItsTab() {
    let s = makeSessions()
    let persisted = s.openFilePersistent(
      FileDescriptor(path: "a.txt", isPreview: false), for: target)
    s.addTab(for: target)  // focus elsewhere
    let again = s.openFilePreview(FileDescriptor(path: "a.txt", isPreview: false), for: target)
    XCTAssertEqual(persisted, again, "reopening the same file reselects its tab, not a new one")
    XCTAssertFalse(s.tabs(for: target).first { $0.id == again }!.isPreview, "stays persisted")
  }

  func testPersistPromotesFilePreviewSoItIsNoLongerRetargeted() {
    let s = makeSessions()
    let id = s.openFilePreview(FileDescriptor(path: "a.txt", isPreview: false), for: target)
    s.persist(id, for: target)
    XCTAssertFalse(s.tabs(for: target).first!.isPreview)
    let next = s.openFilePreview(FileDescriptor(path: "b.txt", isPreview: false), for: target)
    XCTAssertNotEqual(id, next, "a promoted file tab is no longer the retargetable preview slot")
    XCTAssertEqual(s.tabs(for: target).count, 2)
  }

  // MARK: Markdown source/preview override (tab-toolbar switch)

  func testMarkdownPreviewOverrideDefaultsNil() {
    let s = makeSessions()
    let id = s.openFilePreview(FileDescriptor(path: "notes.md", isPreview: false), for: target)
    // nil ⇒ the view falls back to its default (Markdown opens rendered).
    XCTAssertNil(s.tab(id, for: target)?.markdownPreviewOverride)
  }

  func testSetMarkdownPreviewStoresOverrideOnTab() {
    let s = makeSessions()
    let id = s.openFilePreview(FileDescriptor(path: "notes.md", isPreview: false), for: target)
    s.setMarkdownPreview(false, forTab: id, in: target)
    XCTAssertEqual(s.tab(id, for: target)?.markdownPreviewOverride, false)
    s.setMarkdownPreview(true, forTab: id, in: target)
    XCTAssertEqual(s.tab(id, for: target)?.markdownPreviewOverride, true)
  }

  func testSetMarkdownPreviewIsNoOpForNonFileTab() {
    let s = makeSessions()
    s.addTab(for: target)  // a terminal tab
    let termID = s.activeTab(for: target)!.id
    s.setMarkdownPreview(false, forTab: termID, in: target)
    XCTAssertNil(s.tab(termID, for: target)?.markdownPreviewOverride)

    let diffID = s.openDiffPreview(diffDesc("a.swift"), for: target)
    s.setMarkdownPreview(false, forTab: diffID, in: target)
    XCTAssertNil(s.tab(diffID, for: target)?.markdownPreviewOverride)
  }

  // MARK: File tab zoom and soft wrap (⌘+ / ⌘- / ⌘0, View ▸ Soft Wrap, #895)

  func testAFileTabStartsUnzoomedAndFollowingTheDefaultWrap() {
    let s = makeSessions()
    let id = s.openFilePreview(FileDescriptor(path: "a.swift", isPreview: false), for: target)
    XCTAssertEqual(s.tab(id, for: target)?.fileZoom, 0)
    XCTAssertNil(s.tab(id, for: target)?.softWrapOverride)
  }

  func testZoomAndWrapAreKeptOnTheirTab() {
    let s = makeSessions()
    let id = s.openFilePreview(FileDescriptor(path: "a.swift", isPreview: false), for: target)
    s.setFileZoom(3, forTab: id, in: target)
    s.setSoftWrap(false, forTab: id, in: target)
    XCTAssertEqual(s.tab(id, for: target)?.fileZoom, 3)
    XCTAssertEqual(s.tab(id, for: target)?.softWrapOverride, false)
  }

  func testZoomAndWrapAreNoOpsForOtherTabs() {
    let s = makeSessions()
    s.addTab(for: target)
    let termID = s.activeTab(for: target)!.id
    s.setFileZoom(2, forTab: termID, in: target)
    s.setSoftWrap(false, forTab: termID, in: target)
    XCTAssertEqual(s.tab(termID, for: target)?.fileZoom, 0)
    XCTAssertNil(s.tab(termID, for: target)?.softWrapOverride)
  }

  /// The key cross-type invariant: files and diffs SHARE the single preview slot. Opening a file
  /// preview retargets the lone diff preview in place (same id/slot), and vice-versa — never two
  /// preview tabs.
  func testFileAndDiffSharePreviewSlot() {
    let s = makeSessions()
    let diff = s.openDiffPreview(diffDesc("a.swift"), for: target)
    let file = s.openFilePreview(FileDescriptor(path: "b.txt", isPreview: false), for: target)
    XCTAssertEqual(diff, file, "a file preview retargets the diff preview in place")
    XCTAssertEqual(s.tabs(for: target).count, 1)
    if case .file(let f) = s.tabs(for: target).first?.content {
      XCTAssertEqual(f.path, "b.txt")
    } else {
      XCTFail("the shared preview slot should now hold the file")
    }
    // …and back the other way: a diff preview retargets the file preview.
    let diff2 = s.openDiffPreview(diffDesc("c.swift"), for: target)
    XCTAssertEqual(file, diff2)
    XCTAssertEqual(s.tabs(for: target).count, 1)
  }

  /// A second preview retargets the lone preview tab IN PLACE — same id (keeps slot), still ≤1
  /// preview (Inv A + Inv B).
  func testSecondPreviewRetargetsInPlaceKeepingID() {
    let s = makeSessions()
    let first = s.openDiffPreview(diffDesc("a.swift"), for: target)
    let second = s.openDiffPreview(diffDesc("b.swift"), for: target)
    XCTAssertEqual(first, second)
    XCTAssertEqual(s.tabs(for: target).count, 1)
    XCTAssertEqual(s.tabs(for: target).first?.title, "b.swift")
    XCTAssertTrue(s.tabs(for: target).first!.isPreview)
  }

  func testPreviewTabCoexistsWithTerminalAndStaysSingle() {
    let s = makeSessions()
    s.addTab(for: target)  // a terminal
    let diff = s.openDiffPreview(diffDesc("a.swift"), for: target)
    XCTAssertEqual(s.tabs(for: target).count, 2)
    XCTAssertEqual(s.activeTab(for: target)?.id, diff)
    // Select the terminal, then preview another file → still the SAME single preview tab.
    let term = s.tabs(for: target).first { s.surface($0) != nil }!.id
    s.select(term, for: target)
    let diff2 = s.openDiffPreview(diffDesc("c.swift"), for: target)
    XCTAssertEqual(diff, diff2)
    XCTAssertEqual(s.tabs(for: target).count, 2)
  }

  func testOpenDiffPersistentCreatesNonPreview() {
    let s = makeSessions()
    let id = s.openDiffPersistent(
      DiffDescriptor(path: "a.swift", change: .added, source: .gitWorktree, isPreview: false),
      for: target)
    XCTAssertFalse(s.tabs(for: target).first!.isPreview)
    XCTAssertEqual(s.activeTab(for: target)?.id, id)
  }

  func testPersistPromotesPreviewSoItIsNoLongerRetargeted() {
    let s = makeSessions()
    let id = s.openDiffPreview(diffDesc("a.swift"), for: target)
    s.persist(id, for: target)
    XCTAssertFalse(s.tabs(for: target).first!.isPreview)
    // No preview tab remains, so a new file opens a NEW tab instead of retargeting.
    let id2 = s.openDiffPreview(diffDesc("b.swift"), for: target)
    XCTAssertNotEqual(id, id2)
    XCTAssertEqual(s.tabs(for: target).count, 2)
  }

  /// Opening a file that already has a tab re-selects it rather than duplicating (Inv C).
  func testOpeningAlreadyOpenFileReselectsIt() {
    let s = makeSessions()
    let persisted = s.openDiffPersistent(
      DiffDescriptor(path: "a.swift", change: .modified, source: .gitWorktree, isPreview: false),
      for: target)
    s.addTab(for: target)  // focus moves to a terminal
    let again = s.openDiffPreview(diffDesc("a.swift"), for: target)
    XCTAssertEqual(persisted, again)
    XCTAssertFalse(s.tabs(for: target).first { $0.id == persisted }!.isPreview)  // stays persisted
  }

  /// The same path from different revisions are distinct tabs (worktree vs a commit).
  func testSameFileDifferentSourceAreDistinctTabs() {
    let s = makeSessions()
    let wc = s.openDiffPersistent(
      DiffDescriptor(path: "a.swift", change: .modified, source: .gitWorktree, isPreview: false),
      for: target)
    let parent = s.openDiffPersistent(
      DiffDescriptor(path: "a.swift", change: .modified, source: .commit("c1"), isPreview: false),
      for: target)
    XCTAssertNotEqual(wc, parent)
    XCTAssertEqual(s.tabs(for: target).count, 2)
  }

  func testCloseContentTabFallsBackToTerminal() {
    let s = makeSessions()
    s.addTab(for: target)
    let diff = s.openDiffPreview(diffDesc("a.swift"), for: target)  // focused
    s.closeTab(diff, for: target)
    XCTAssertEqual(s.tabs(for: target).count, 1)
    XCTAssertNotNil(s.surface(s.activeTab(for: target)))  // revealed the terminal
  }

  func testReapClearsContentTabs() async {
    let s = makeSessions()
    s.openDiffPreview(diffDesc("a.swift"), for: target)
    await s.reap(target.id)
    XCTAssertTrue(s.tabs(for: target).isEmpty)
  }

  /// Splitting a diff pane opens a second view of the SAME diff as a fresh PREVIEW pane (#72) — not a
  /// terminal. The original is pinned (persisted); the new pane is the focused, un-persisted preview.
  func testSplitDiffOpensSameDiffAsPreviewPane() {
    let s = makeSessions()
    let diff = s.openDiffPreview(diffDesc("a.swift"), for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    let tabs = s.tabs(for: target)
    XCTAssertEqual(tabs.count, 2)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
    XCTAssertTrue(s.split(for: target)!.contains(diff))
    // The new pane is a diff (no surface) of the SAME file, focused and un-persisted…
    let new = s.activeTab(for: target)!
    XCTAssertNotEqual(new.id, diff)
    XCTAssertNil(s.surface(new))
    XCTAssertEqual(new.title, "a.swift")
    XCTAssertTrue(new.isPreview)
    // …and the original anchor is now pinned (persisted) so it can't be retargeted out from under us.
    XCTAssertFalse(tabs.first { $0.id == diff }!.isPreview)
  }

  func testContentTabIsNeverRunning() {
    let s = makeSessions()
    s.openDiffPreview(diffDesc("a.swift"), for: target)
    XCTAssertFalse(s.isRunning(forTargetID: target.id))
  }

  // MARK: splitTab — split a *specific* tab (issue #72)

  /// `splitTab` acts on the given tab even when another is focused: it selects the anchor first, then
  /// splits it (the toolbar/context-menu entry point, vs `splitFocusedPane` which uses the focus).
  func testSplitTabSplitsTheGivenTabNotTheFocusedOne() {
    let s = makeSessions()
    s.addTab(for: target)
    let a = s.activeTab(for: target)!.id
    _ = s.addTab(for: target)  // B, now focused
    s.splitTab(a, on: .right, for: target)
    XCTAssertTrue(s.split(for: target)?.contains(a) ?? false)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
    // The new pane (last in the split) is focused.
    XCTAssertEqual(s.activeTab(for: target)?.id, s.split(for: target)?.tabIDs.last)
  }

  /// Splitting a *preview* diff pins the original (review D6) and makes the NEW split pane the preview
  /// slot: a later Changes-panel single-click retargets that new pane, leaving the pinned original and
  /// adding no extra tab.
  func testSplitTabPinsOriginalAndNewPaneBecomesPreviewSlot() {
    let s = makeSessions()
    let diff = s.openDiffPreview(diffDesc("a.swift"), for: target)
    XCTAssertTrue(s.tabs(for: target).first!.isPreview)
    s.splitTab(diff, on: .right, for: target)
    // The original is pinned (persisted)…
    XCTAssertFalse(s.tabs(for: target).first { $0.id == diff }!.isPreview)
    // …and the new split pane is the preview slot: a later preview retargets IT (not the original).
    let new = s.activeTab(for: target)!.id
    XCTAssertNotEqual(new, diff)
    let retargeted = s.openDiffPreview(diffDesc("b.swift"), for: target)
    XCTAssertEqual(retargeted, new)
    XCTAssertEqual(s.tabs(for: target).count, 2)  // retargeted in place, no new tab
    XCTAssertEqual(s.tabs(for: target).first { $0.id == new }?.title, "b.swift")
  }

  /// `splitTab` no-ops for an unknown tab id.
  func testSplitTabUnknownTabIsNoOp() {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitTab(UUID(), on: .right, for: target)
    XCTAssertEqual(s.tabs(for: target).count, 1)
    XCTAssertNil(s.split(for: target))
  }

  private func activeCodingAgent(in sessions: TerminalPanes) -> CodingAgent? {
    guard case .terminal(let state)? = sessions.tabs(for: target).first?.content else { return nil }
    return state.activeCodingAgentBackend
  }

  /// Waits up to 5 s for `condition`: the foreground program read lands a turn or more later.
  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
      guard ContinuousClock.now < deadline else { return XCTFail("timed out") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private func foregroundProgram(in sessions: TerminalPanes) -> String? {
    guard case .terminal(let state)? = sessions.tabs(for: target).first?.content else { return nil }
    return state.foregroundProgram
  }
}

/// The pane floor as it applies to a CONTENT pane (diff / file / changeset). These own no
/// `GhosttySurfaceView`, so `fits` used to exempt them outright (`guard let surface else { return
/// true }`) — which meant ⌘D on a diff pane in a 400pt split produced two ~198pt panes, in the one
/// place the floor exists *for*: a diff pane's own toolbar is ~190pt of the 300pt `minPaneWidth`
/// (issue #150 moved it out of the tab strip and into the pane's title bar).
///
/// The measurement now comes from `paneRects`, the rects the renderer last laid out and hands to the
/// store through a preference. Seeding it directly here is exactly what `PaneTreeView` does after
/// layout.
@MainActor
final class ContentPaneFloorTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "foo"), title: "foo", path: "/tmp", isMissing: false)

  private func makeSessions() -> TerminalPanes {
    let sessions = TerminalPanes()
    sessions.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    sessions.recordUnrecognizedTool = { _ in }
    // A fresh recency list per test, so close-successor order never depends on (or pollutes) the
    // app-wide singleton the quick switcher uses.
    sessions.recency = SwitcherRecency()
    return sessions
  }

  /// A diff pane, focused, with `rect` reported as its laid-out size (nil ⇒ never measured).
  private func sessionsWithFocusedDiff(rect: CGRect?) -> (TerminalPanes, TerminalTab.ID) {
    let s = makeSessions()
    let tab = s.openDiffPreview(
      DiffDescriptor(path: "A.swift", change: .modified, source: .gitWorktree, isPreview: true),
      for: target)
    if let rect { s.paneRects[target.id] = [tab: rect] }
    return (s, tab)
  }

  private let tooNarrow = CGRect(x: 0, y: 0, width: 400, height: 900)
  private let roomy = CGRect(x: 0, y: 0, width: 1200, height: 900)

  func testSplittingATooNarrowDiffPaneIsRefused() {
    let (s, _) = sessionsWithFocusedDiff(rect: tooNarrow)
    s.splitFocusedPane(for: target, edge: .right)
    XCTAssertEqual(s.tabs(for: target).count, 1, "no second pane may be created")
    XCTAssertNil(s.split(for: target), "and no split layout")
  }

  func testSplittingAWideEnoughDiffPaneIsAllowed() {
    let (s, _) = sessionsWithFocusedDiff(rect: roomy)
    s.splitFocusedPane(for: target, edge: .right)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
  }

  /// The floor is per-axis: the same pane too narrow to split side-by-side is plenty tall to stack.
  func testTheOtherAxisIsStillAllowed() {
    let (s, _) = sessionsWithFocusedDiff(rect: tooNarrow)
    s.splitFocusedPane(for: target, edge: .bottom)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
  }

  /// Before first layout there is nothing to measure, so the split proceeds and the renderer's own
  /// points-based clamp sizes it — the pre-existing behaviour, deliberately preserved.
  func testAnUnmeasuredContentPaneStillSplits() {
    let (s, _) = sessionsWithFocusedDiff(rect: nil)
    s.splitFocusedPane(for: target, edge: .right)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
  }

  /// `splitTab` checks the fit BEFORE `select`, so a refused split must not have moved focus either.
  func testARefusedSplitTabLeavesSelectionAlone() {
    let s = makeSessions()
    s.addTab(for: target)
    let terminal = s.activeTab(for: target)!.id
    let diff = s.openDiffPreview(
      DiffDescriptor(path: "A.swift", change: .modified, source: .gitWorktree, isPreview: true),
      for: target)
    s.select(terminal, for: target)
    s.paneRects[target.id] = [diff: tooNarrow]

    s.splitTab(diff, on: .right, for: target)

    XCTAssertEqual(s.tabs(for: target).count, 2, "the refused split created nothing")
    XCTAssertEqual(
      s.activeTab(for: target)?.id, terminal, "and must not have stolen the selection")
  }
}

/// Auto-even for the in-workroom pane split (issue #126). Same intent gate as the workroom side:
/// `splitFocusedPane`, `closeTab` and `extractFromSplit` always change the pane count, while
/// `moveTabIntoSplit` consults the `addsMember` predicate it already used for the pane floor. These
/// test that wiring and the policy passed (the setting, the measured space); the axis rules, shared
/// with the workroom split, are `PaneSplitGroupsTests`' in the WorkroomDomain package.
///
/// `autoEvenSplits` is set directly, never through `Defaults` — a parallel worker wipes that domain
/// cross-process.
@MainActor
final class TerminalSplitAutoEvenTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "foo"), title: "foo", path: "/tmp", isMissing: false)

  private func makeSessions(space: CGRect = CGRect(x: 0, y: 0, width: 1800, height: 1000))
    -> TerminalPanes
  {
    let sessions = TerminalPanes()
    sessions.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    sessions.recordUnrecognizedTool = { _ in }
    sessions.recency = SwitcherRecency()
    // Roomy by default so evening is always honourable; the clamp case gets its own container.
    sessions.paneSpace[target.id] = space
    return sessions
  }

  // `splits(for:).first`, not `split(for:)`: this class builds exactly one group, but two of its
  // cases move focus OUT of it (an extract, and adding a solo tab), and `split(for:)` answers the
  // narrower "which group is on screen".
  private func rootRatio(_ s: TerminalPanes) -> CGFloat? {
    guard case .split(_, _, let ratio, _, _) = s.splits(for: target).first else { return nil }
    return ratio
  }

  private func rootSplitID(_ s: TerminalPanes) -> UUID? {
    guard case .split(let id, _, _, _, _) = s.splits(for: target).first else { return nil }
    return id
  }

  func testAThirdPaneOnTheSameAxisSplitsIntoThirds() {
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(
      rootRatio(s) ?? -1, 1.0 / 3.0, accuracy: 0.0001, "three columns in one chain are thirds")
  }

  /// `a | b | c`, three columns: closing one frees width, so the left/right dividers even out.
  private func threeColumns(_ s: TerminalPanes) {
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.splitFocusedPane(for: target, orientation: .horizontal)
  }

  func testClosingAPaneEvensTheSurvivors() {
    let s = makeSessions()
    threeColumns(s)
    s.setRatio(0.8, forSplit: rootSplitID(s)!, for: target)  // or 0.5 would hold either way
    let closed = s.focusedTab(for: target)!.id
    s.closeTab(closed, for: target)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 2)
    XCTAssertEqual(
      rootRatio(s) ?? -1, 0.5, accuracy: 0.0001,
      "the survivors must not keep the 0.8 dragged for three panes")
  }

  func testExtractingAPaneEvensTheSurvivors() {
    let s = makeSessions()
    threeColumns(s)
    s.setRatio(0.8, forSplit: rootSplitID(s)!, for: target)  // or 0.5 would hold either way
    let extracted = s.focusedTab(for: target)!.id
    s.extractFromSplit(extracted, for: target)
    XCTAssertEqual(s.splits(for: target).first?.tabIDs.count, 2)
    XCTAssertEqual(rootRatio(s) ?? -1, 0.5, accuracy: 0.0001)
  }

  func testARearrangeWithinTheSplitEvensIt() {
    // `a | b | c` with c dragged to the left of a rebuilds the tree as `(c | a) | b`; left alone
    // that is ¼, ¼, ½.
    let s = makeSessions()
    threeColumns(s)
    let ids = s.splits(for: target).first!.tabIDs
    s.moveTabIntoSplit(ids[2], ontoEdge: .left, of: ids[0], for: target)
    let panes = PaneTreeLayout.plan(
      s.splits(for: target).first!, in: CGRect(x: 0, y: 0, width: 1200, height: 900)
    ).panes
    XCTAssertEqual(panes.count, 3)
    let widths = panes.values.map(\.width)
    XCTAssertLessThanOrEqual(widths.max()! - widths.min()!, 1, "three even columns: \(widths)")
  }

  func testPrefOffKeepsARearrangeAsBuilt() {
    let s = makeSessions()
    s.autoEvenSplits = { false }
    threeColumns(s)  // a | (b | c) at halves: ½, ¼, ¼
    let ids = s.splits(for: target).first!.tabIDs
    s.moveTabIntoSplit(ids[2], ontoEdge: .left, of: ids[0], for: target)
    let panes = PaneTreeLayout.plan(
      s.splits(for: target).first!, in: CGRect(x: 0, y: 0, width: 1200, height: 900)
    ).panes
    let widths = panes.values.map(\.width)
    XCTAssertGreaterThan(widths.max()! - widths.min()!, 100, "left as rebuilt: \(widths)")
  }

  func testACrampedRearrangeDeclinesToEven() {
    // Three columns built roomy, then the window shrank: thirds of 800pt fall under the 300pt
    // floor, so the rebuilt `(c | a) | b` keeps its dividers.
    let s = makeSessions()
    threeColumns(s)
    let ids = s.splits(for: target).first!.tabIDs
    s.paneSpace[target.id] = CGRect(x: 0, y: 0, width: 800, height: 900)
    s.moveTabIntoSplit(ids[2], ontoEdge: .left, of: ids[0], for: target)
    XCTAssertEqual(s.splits(for: target).first?.tabIDs.count, 3, "the move was made")
    let panes = PaneTreeLayout.plan(
      s.splits(for: target).first!, in: CGRect(x: 0, y: 0, width: 1800, height: 900)
    ).panes
    let widths = panes.values.map(\.width)
    XCTAssertGreaterThan(widths.max()! - widths.min()!, 100, "not evened: \(widths)")
  }

  func testDraggingASoloTabInEvensTheSplit() {
    // The other half of `moveTabIntoSplit`: a tab from outside the split IS an addition.
    let s = makeSessions()
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.setRatio(0.8, forSplit: rootSplitID(s)!, for: target)
    let solo = s.addTab(for: target).id
    let member = s.splits(for: target).first!.tabIDs[0]
    s.moveTabIntoSplit(solo, ontoEdge: .right, of: member, for: target)
    XCTAssertEqual(s.splits(for: target).first?.tabIDs.count, 3)
    // The drop put the solo tab beside the FIRST member: `(a | solo) | b`, three columns, so the
    // outer divider moves to two thirds.
    XCTAssertEqual(rootRatio(s) ?? -1, 2.0 / 3.0, accuracy: 0.0001)
  }

  func testPrefOffKeepsEveryDivider() {
    let s = makeSessions()
    s.autoEvenSplits = { false }
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.setRatio(0.8, forSplit: rootSplitID(s)!, for: target)
    // Split the wide left pane on the same axis, or neither half would even with the pref on.
    s.focus(s.split(for: target)!.tabIDs[0], for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 3, "precondition: the split was made")
    XCTAssertEqual(rootRatio(s) ?? -1, 0.8, accuracy: 0.0001, "the split left it alone")
    s.closeTab(s.focusedTab(for: target)!.id, for: target)
    XCTAssertEqual(rootRatio(s) ?? -1, 0.8, accuracy: 0.0001, "and so did the close")
  }

  /// Evening must decline when the container cannot render the result evenly — and the path that
  /// actually REACHES that decision is a removal, not an insert. Asserting it through an insert was
  /// vacuous: the floor refuses the insert outright, so the ratio never moves for an entirely
  /// different reason and the test passes whether the honourability check exists or not.
  func testACrampedContainerKeepsTheDividersInstead() {
    let s = makeSessions(space: CGRect(x: 0, y: 0, width: 800, height: 500))
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .vertical)
    s.splitFocusedPane(for: target, orientation: .vertical)  // a / b / c, all three admitted
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 3, "precondition: three panes exist")
    s.setRatio(0.62, forSplit: rootSplitID(s)!, for: target)

    // Close one row. The survivors are `a / b` — two rows of 500pt, which evening would split
    // 50/50 at 249 each, above the 150pt floor… so this one IS honourable and evens.
    let closed = s.focusedTab(for: target)!.id
    s.closeTab(closed, for: target)
    XCTAssertEqual(
      rootRatio(s) ?? -1, 0.5, accuracy: 0.0001,
      "500pt holds two 249pt rows, so the even-out is honoured")
  }

  /// The other half, where the container genuinely cannot honour it. Reaching it takes a window that
  /// SHRANK after the tree was built — the floor would refuse creating a third column in 800pt, but
  /// it cannot un-create one that was made when there was room. Four columns built roomy, then
  /// shrunk, then one closed: evening the three survivors wants thirds (≈266pt) against a 300pt
  /// floor, so the stored dividers must survive untouched.
  func testACrampedRemovalDeclinesToEven() {
    let s = makeSessions()  // roomy: 1800pt
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.splitFocusedPane(for: target, orientation: .horizontal)  // four columns
    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 4, "precondition: four columns")
    s.setRatio(0.62, forSplit: rootSplitID(s)!, for: target)

    s.paneSpace[target.id] = CGRect(x: 0, y: 0, width: 800, height: 900)  // the window shrank
    s.closeTab(s.focusedTab(for: target)!.id, for: target)

    XCTAssertEqual(s.split(for: target)?.tabIDs.count, 3, "three columns survive")
    XCTAssertEqual(
      rootRatio(s) ?? -1, 0.62, accuracy: 0.0001,
      "thirds of 800pt would clamp against the 300pt floor, so the dividers stay as they are")
  }

  func testAnUnmeasuredContainerStillEvens() {
    // No layout pass yet (no `paneSpace` entry): nothing to judge, so even optimistically rather
    // than withhold the behaviour on the very first split of a session.
    let s = makeSessions()
    s.paneSpace[target.id] = nil
    s.addTab(for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    s.setRatio(0.8, forSplit: rootSplitID(s)!, for: target)
    s.splitFocusedPane(for: target, orientation: .horizontal)
    XCTAssertEqual(rootRatio(s) ?? -1, 1.0 / 3.0, accuracy: 0.0001, "three columns are thirds")
  }

  // MARK: Theme sweep (WORKROOM-3R)

  /// Forward guard: `applyThemeToAll` must never touch APP-GLOBAL ghostty state (the config
  /// rebuild + color-scheme push). That half moved to `ThemeService.applyActiveTheme`, which now
  /// runs it exactly once regardless of how many windows are registered — doing it here again,
  /// inside the per-window loop, is the N-windows-N-config-writes stall this signature change
  /// (dropping `force:`, adding `isDark:`) exists to prevent. Also exercises the content-tab
  /// `continue` branch (a diff-preview tab has no surface) mixed with a real terminal tab, so the
  /// sweep must not crash on the mix.
  func testApplyThemeToAllTouchesNoAppGlobalGhosttyState() throws {
    try XCTSkipUnless(
      GhosttyApp.shared.isReady, "libghostty must be up to observe its config pointer")
    let s = makeSessions()
    s.addTab(for: target)
    _ = s.openDiffPreview(
      DiffDescriptor(path: "A.swift", change: .modified, source: .gitWorktree, isPreview: true),
      for: target)
    XCTAssertEqual(s.tabs(for: target).count, 2, "one terminal tab + one content tab")

    let configBefore = GhosttyApp.shared.config
    s.applyThemeToAll(isDark: true)

    XCTAssertEqual(
      GhosttyApp.shared.config, configBefore,
      "applyThemeToAll rebuilt the app-global config — that now happens once in applyActiveTheme")
  }
}

/// A remote pane's footer follows its shell (#239). libghostty drops an OSC 7 whose host is not this
/// Mac, so the host's daemon is asked where the shell is instead: at first prompt, and each time
/// a command finishes. What it answers is the footer's alone (`hostCwd`), never `cwd`, which
/// ⌘-click, a new split and the saved snapshot all resolve against this Mac's disk.
@MainActor
final class RemotePaneFooterTests: XCTestCase {
  private let target = TerminalTarget(
    id: .workroom(project: "/p", name: "remote"), title: "r", path: "/tmp", isMissing: false)

  private func makeSessions(_ connection: HostCwdConnection, on host: HostID) async throws
    -> TerminalPanes
  {
    let sessions = TerminalPanes()
    sessions.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    sessions.recordUnrecognizedTool = { _ in }
    sessions.recency = SwitcherRecency()
    let manager = HostConnectionManager()
    _ = try await manager.connect(host: host) { connection }
    sessions.hostConnections = manager
    return sessions
  }

  /// Registers `session` as a pane on `host`, through a driver that is never asked to attach.
  private func registerRemote(_ session: UUID, on host: UUID) {
    let driver = ContainerHostDriver(
      hosts: [
        host: .init(
          address: "127.0.0.1", port: 1, user: "workroom", identityFile: "/keys/id",
          hostKey: "ssh-ed25519 AAAA", daemonSocket: "/s")
      ], directory: FileManager.default.temporaryDirectory)
    PersistentSessionService.shared.registerRemoteSession(
      session, on: .remote(host), via: driver, workingDirectory: "/home/w")
  }

  private func state(in sessions: TerminalPanes) -> TerminalState? {
    guard case .terminal(let state)? = sessions.tabs(for: target).first?.content else { return nil }
    return state
  }

  /// Give `tab` the session `addTab` keeps only where persistent sessions are available, which a CI
  /// runner's are not: on the tab, which its surface attaches with, as a pane made with one has it.
  private func give(
    _ session: UUID, to tab: TerminalTab?, in sessions: TerminalPanes,
    target: TerminalTarget
  ) throws {
    sessions.giveSession(session, toTab: try XCTUnwrap(tab).id, in: target)
  }

  func testTheFooterFollowsTheHostAtTheFirstPromptAndAfterEachCommand() async throws {
    let hostID = UUID()
    let session = UUID()
    registerRemote(session, on: hostID)
    let connection = HostCwdConnection(directory: "/home/w")
    let s = try await makeSessions(connection, on: .remote(hostID))
    s.addTab(for: target, sessionID: session)
    let view = try XCTUnwrap(s.surface(s.tabs(for: target).first))
    // A remote pane always has one.
    try give(session, to: s.tabs(for: target).first, in: s, target: target)

    view.handleTitleChange("~")
    try await waitFor { state(in: s)?.hostCwd == "/home/w" }
    XCTAssertEqual(state(in: s)?.hostCwd, "/home/w", "the first prompt asks")
    XCTAssertEqual(connection.asked, [session])

    connection.directory = "/tmp/it's here"
    view.handleCommandFinished(rawExitCode: 0)
    try await waitFor { state(in: s)?.hostCwd == "/tmp/it's here" }
    XCTAssertEqual(state(in: s)?.hostCwd, "/tmp/it's here", "a finished command asks again")
    XCTAssertNil(state(in: s)?.cwd, "a host path never becomes the pane's local cwd")
    XCTAssertNil(view.lastKnownCwd, "nor ⌘-click's")

    // A TUI repainting its title, such as an agent's spinner, does not ask per frame.
    let asked = connection.asked.count
    view.handleTitleChange("✻ Working")
    view.handleTitleChange("✳ Working")
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(connection.asked.count, asked)

    // The host no longer names a directory (the session is gone, or its cwd is unreadable): the
    // footer drops the one it had rather than keep a place the shell may have left.
    connection.directory = nil
    view.handleCommandFinished(rawExitCode: 0)
    try await waitFor { state(in: s)?.hostCwd == nil }
    XCTAssertNil(state(in: s)?.hostCwd)
  }

  /// A restored pane's first prompt can come before its host's service connection is up. The
  /// query waits for the connection rather than giving up until the next command.
  func testTheFirstPromptIsAnsweredOnceTheHostConnects() async throws {
    let hostID = UUID()
    let session = UUID()
    registerRemote(session, on: hostID)
    let s = TerminalPanes()
    s.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    s.recordUnrecognizedTool = { _ in }
    s.recency = SwitcherRecency()
    let manager = HostConnectionManager()
    s.hostConnections = manager
    s.addTab(for: target, sessionID: session)
    let view = try XCTUnwrap(s.surface(s.tabs(for: target).first))
    // A remote pane always has one.
    try give(session, to: s.tabs(for: target).first, in: s, target: target)

    view.handleTitleChange("~")
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(state(in: s)?.hostCwd, "nothing to ask before the host connects")

    let connection = HostCwdConnection(directory: "/home/w")
    _ = try await manager.connect(host: .remote(hostID)) { connection }
    try await waitFor { state(in: s)?.hostCwd == "/home/w" }
    XCTAssertEqual(state(in: s)?.hostCwd, "/home/w")
    XCTAssertEqual(connection.asked, [session], "asked once, when the host connected")
  }

  /// ⌘-click in a remote pane resolves a relative path against the directory the host's daemon
  /// reports for the shell (`hostCwd`), not the workroom's root and not this Mac's directory for
  /// the pane (#254, C7).
  // Value: protects=a remote ⌘-click resolves against the shell's directory on the host;
  //   fails_when=the pane's hostCwd stops reaching the click, so it resolves from the root;
  //   why_new=other C7 tests pass the cwd to remoteFile directly, never via the pane; seam=none
  func testACmdClickInARemotePaneResolvesAgainstTheHostsDirectory() async throws {
    let hostID = UUID()
    let session = UUID()
    registerRemote(session, on: hostID)
    let connection = HostCwdConnection(directory: "/home/w/lib")
    let s = try await makeSessions(connection, on: .remote(hostID))
    s.remoteFiles = { location in
      HostFiles(
        context: FileContext(location: location, sharedLocation: nil),
        files: ["lib/user.rb": Data("class User; end\n".utf8)])
    }
    let remote = TerminalTarget(
      id: target.id, title: "r", path: "/home/w", unavailability: .remote, remoteHost: hostID)
    s.addTab(for: remote, sessionID: session)
    let view = try XCTUnwrap(s.surface(s.tabs(for: remote).first))
    try give(session, to: s.tabs(for: remote).first, in: s, target: remote)
    view.handleTitleChange("~")
    func hostCwd() -> String? {
      guard case .terminal(let state)? = s.tabs(for: remote).first?.content else { return nil }
      return state.hostCwd
    }
    try await waitFor { hostCwd() == "/home/w/lib" }
    XCTAssertEqual(hostCwd(), "/home/w/lib")

    view.onEvent?(.cmdClickFile(["user.rb"], cwd: nil))
    func opened() -> String? {
      for tab in s.tabs(for: remote) {
        if case .file(let file) = tab.content { return file.path }
      }
      return nil
    }
    try await waitFor { opened() != nil }
    XCTAssertEqual(opened(), "lib/user.rb")
  }

  func testALocalPaneAndAHostWithNoConnectionAskNothing() async throws {
    let connection = HostCwdConnection(directory: "/home/w")
    let s = try await makeSessions(connection, on: .remote(UUID()))
    // A local pane.
    s.addTab(for: target, sessionID: UUID())
    // A remote pane on a host nothing has connected to.
    let unconnected = UUID()
    let session = UUID()
    registerRemote(session, on: unconnected)
    s.addTab(for: target, sessionID: session)
    // Set by hand for the reason given in the test above.
    let tabs = s.tabs(for: target)
    try give(UUID(), to: tabs.first, in: s, target: target)
    try give(session, to: tabs.last, in: s, target: target)
    for tab in tabs {
      let view = try XCTUnwrap(s.surface(tab))
      view.handleTitleChange("~")
      view.handleCommandFinished(rawExitCode: 0)
    }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(connection.asked, [])
    for tab in s.tabs(for: target) {
      guard case .terminal(let state) = tab.content else { return XCTFail("not a terminal") }
      XCTAssertNil(state.hostCwd)
    }
  }
}

/// A host connection that answers only the session list, with `directory` for every session.
private final class HostCwdConnection: HostServiceConnection, Sendable {
  let disconnection = AsyncStream<Void> { _ in }
  private let state: Mutex<(directory: String?, asked: [UUID])>

  init(directory: String?) { state = Mutex((directory, [])) }

  var directory: String? {
    get { state.withLock { $0.directory } }
    set { state.withLock { $0.directory = newValue } }
  }
  var asked: [UUID] { state.withLock { $0.asked } }

  func reader(context: RepositoryContext) throws -> VCSProviding { throw VCSError.io("unused") }
  func writer(context: RepositoryContext, reader: VCSProviding) throws -> VCSWriting {
    throw VCSError.io("unused")
  }
  func workingDirectory(of session: UUID) async throws -> String? {
    state.withLock {
      $0.asked.append(session)
      return $0.directory
    }
  }
  func close() async {}
}

/// Closing a remote pane ends its session on its host (#283), which can take as long as an ssh
/// connect. A quit stops waiting for it at its deadline, and a close whose kill fails says so.
@MainActor
final class RemotePaneCloseTests: XCTestCase {
  private func remoteTarget() -> TerminalTarget {
    var target = TerminalTarget(
      id: .workroom(project: "/p", name: "remote"), title: "remote", path: "/w", isMissing: false)
    target.remoteHost = UUID()
    return target
  }

  private func makeSessions(
    hostUpdates: AsyncStream<HostConnectionManager.Snapshot>? = nil,
    endRemote: @escaping (UUID, HostID) async throws -> Bool
  ) -> TerminalPanes {
    let sessions = TerminalPanes()
    sessions.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    sessions.recordUnrecognizedTool = { _ in }
    sessions.recency = SwitcherRecency()
    sessions.sessionService = PersistentSessionService(
      probe: { _ in .unhealthy(reason: "none here") }, ownership: { _ in .notOwned },
      endRemote: endRemote,
      hostUpdates: { _ in hostUpdates ?? AsyncStream { $0.finish() } })
    return sessions
  }

  private func connected(_ target: TerminalTarget, _ generation: UUID)
    -> HostConnectionManager.Snapshot
  {
    .init(
      lease: .init(host: .remote(target.remoteHost!), generation: generation), status: .connected)
  }

  /// Value: protects=a closed remote pane whose host did not end its session is ended once its host's connection comes up, once per connection; fails_when=nothing retries the kill (#293), or a refusing host is asked in a loop on one connection; why_new=the close tests above stop at the first kill; seam=hostUpdates
  func testAClosedPanesUnendedSessionIsEndedOncePerReconnect() async throws {
    let target = remoteTarget()
    let (updates, connection) = AsyncStream<HostConnectionManager.Snapshot>.makeStream()
    // Offline at the close, then a host that refuses once and then acknowledges.
    var answers: [Bool?] = [nil, false, true]
    var asked = 0
    let s = makeSessions(hostUpdates: updates) { _, host in
      asked += 1
      guard let answer = answers.removeFirst() else {
        throw RepositoryRoutingError.unavailable(host)
      }
      return answer
    }
    let tab = s.addTab(for: target)
    guard case .terminal(let state) = tab.content, let session = state.sessionID else {
      return XCTFail("a remote pane always has a session")
    }
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(asked, 1)
    XCTAssertTrue(s.sessionService.isRemote(session), "an unended session lost its registration")

    let first = UUID()
    connection.yield(.init(lease: nil, status: .connecting))
    connection.yield(connected(target, first))
    try await waitUntil { asked == 2 }
    // The same connection again: the host refused on it, so it is not asked again.
    connection.yield(connected(target, first))
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(asked, 2)
    XCTAssertTrue(s.sessionService.isRemote(session))

    connection.yield(connected(target, UUID()))
    try await waitUntil { !s.sessionService.isRemote(session) }
    XCTAssertEqual(asked, 3)
    // Ended: a later connection asks nothing.
    connection.yield(connected(target, UUID()))
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(asked, 3)
  }

  /// Value: protects=every pane closed while its host was away is ended on reconnect, and one ending does not stop the host's retries for the rest; fails_when=dropUnended stops the host's watch while another unended session remains; why_new=the other retry tests close one pane; seam=hostUpdates
  func testEveryPaneClosedOfflineIsEndedOnReconnect() async throws {
    let target = remoteTarget()
    let (updates, connection) = AsyncStream<HostConnectionManager.Snapshot>.makeStream()
    var reachable = false
    var refusals = 1
    var ended: Set<UUID> = []
    var asked = 0
    let s = makeSessions(hostUpdates: updates) { session, host in
      asked += 1
      guard reachable else { throw RepositoryRoutingError.unavailable(host) }
      // The first kill on the first connection is refused; every other is acknowledged.
      if refusals > 0 {
        refusals -= 1
        return false
      }
      ended.insert(session)
      return true
    }
    let tabs = [s.addTab(for: target), s.addTab(for: target)]
    let sessions = tabs.compactMap { tab -> UUID? in
      guard case .terminal(let state) = tab.content else { return nil }
      return state.sessionID
    }
    XCTAssertEqual(sessions.count, 2, "a remote pane always has a session")
    for tab in tabs { s.closeTab(tab.id, for: target) }
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(asked, 2)

    reachable = true
    connection.yield(connected(target, UUID()))
    try await waitUntil { asked == 4 }
    XCTAssertEqual(ended.count, 1)
    connection.yield(connected(target, UUID()))
    try await waitUntil { ended == Set(sessions) }
    XCTAssertFalse(sessions.contains { s.sessionService.isRemote($0) })
  }

  /// Value: protects=one host reconnecting retries only its own closed panes, never waking another host; fails_when=the retry loop drops its per-host filter; why_new=the other retry tests use one host; seam=hostUpdates
  func testAReconnectRetriesOnlyItsOwnHostsSessions() async throws {
    let near = remoteTarget()
    var far = TerminalTarget(
      id: .workroom(project: "/p", name: "far"), title: "far", path: "/w", isMissing: false)
    far.remoteHost = UUID()
    let (nearUpdates, nearConnection) = AsyncStream<HostConnectionManager.Snapshot>.makeStream()
    let (farUpdates, _) = AsyncStream<HostConnectionManager.Snapshot>.makeStream()
    var asked: [HostID] = []
    let s = makeSessions { _, _ in true }
    s.sessionService = PersistentSessionService(
      probe: { _ in .unhealthy(reason: "none here") }, ownership: { _ in .notOwned },
      endRemote: { _, host in
        asked.append(host)
        throw RepositoryRoutingError.unavailable(host)
      },
      hostUpdates: { $0 == .remote(near.remoteHost!) ? nearUpdates : farUpdates })
    for target in [near, far] { s.closeTab(s.addTab(for: target).id, for: target) }
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(asked.count, 2)

    nearConnection.yield(connected(near, UUID()))
    try await waitUntil { asked.count == 3 }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(asked.last, .remote(near.remoteHost!))
    XCTAssertEqual(asked.count, 3, "the other host's closed pane was retried")
  }

  /// Value: protects=an unended session a delete forgets is not ended later; fails_when=a reconnect retries a session with no registration; why_new=the retry test above ends the session itself; seam=hostUpdates
  func testAForgottenUnendedSessionIsNotRetried() async throws {
    let target = remoteTarget()
    let (updates, connection) = AsyncStream<HostConnectionManager.Snapshot>.makeStream()
    var asked = 0
    let s = makeSessions(hostUpdates: updates) { _, host in
      asked += 1
      throw RepositoryRoutingError.unavailable(host)
    }
    let tab = s.addTab(for: target)
    guard case .terminal(let state) = tab.content, let session = state.sessionID else {
      return XCTFail("a remote pane always has a session")
    }
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    s.sessionService.forgetRemoteSession(session)
    connection.yield(connected(target, UUID()))
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(asked, 1)
  }

  /// Value: protects=an unended session a pane registers again is not killed under that pane; fails_when=registerRemoteSession leaves the retry in place; why_new=the forget case drops the registration, this one keeps it; seam=hostUpdates
  func testAnUnendedSessionAPaneHoldsAgainIsNotRetried() async throws {
    let target = remoteTarget()
    let (updates, connection) = AsyncStream<HostConnectionManager.Snapshot>.makeStream()
    var asked = 0
    let s = makeSessions(hostUpdates: updates) { _, host in
      asked += 1
      throw RepositoryRoutingError.unavailable(host)
    }
    let tab = s.addTab(for: target)
    guard case .terminal(let state) = tab.content, let session = state.sessionID else {
      return XCTFail("a remote pane always has a session")
    }
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    s.sessionService.registerRemoteSession(
      session, on: .remote(target.remoteHost!),
      via: ContainerHostDriver(hosts: [:], directory: FileManager.default.temporaryDirectory),
      workingDirectory: "/w")
    connection.yield(connected(target, UUID()))
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(asked, 1)
    XCTAssertTrue(s.sessionService.isRemote(session))
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
      guard ContinuousClock.now < deadline else { return XCTFail("timed out") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testAQuitStopsWaitingForACloseItsHostNeverAnswers() async throws {
    let target = remoteTarget()
    // Past the test's 2-second bound, and short enough that no kill outlives the test for long.
    let s = makeSessions { _, _ in
      try await Task.sleep(for: .seconds(3))
      return true
    }
    let tab = s.addTab(for: target)
    s.closeTab(tab.id, for: target)

    let started = ContinuousClock.now
    await s.sessionService.awaitPendingCloseKills(until: started + .milliseconds(200))
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
  }

  func testAQuitWaitsForACloseThatFinishes() async throws {
    let target = remoteTarget()
    var ended = false
    let s = makeSessions { _, _ in
      try await Task.sleep(for: .milliseconds(100))
      ended = true
      return true
    }
    let tab = s.addTab(for: target)
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertTrue(ended)
  }

  func testAFailedRemoteCloseIsReportedWithTheWorkroomsTitle() async throws {
    let target = remoteTarget()
    var asked = 0
    let s = makeSessions { _, host in
      asked += 1
      throw RepositoryRoutingError.unavailable(host)
    }
    var reported: [String] = []
    s.onEvent = { if case .remoteCloseFailed(let a, title: let b) = $0 { reported.append(b) } }
    let tab = s.addTab(for: target)
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(reported, ["remote"])
    XCTAssertEqual(asked, 1)

    // A delete's reap neither asks the host nor reports: the host goes next, with the session.
    // Its registration goes too, rather than living as long as the app.
    let reaped = s.addTab(for: target)
    guard case .terminal(let state) = reaped.content, let session = state.sessionID else {
      return XCTFail("a remote pane always has a session")
    }
    XCTAssertTrue(s.sessionService.isRemote(session))
    await s.reap(target.id)
    XCTAssertEqual(asked, 1)
    XCTAssertEqual(reported, ["remote"])
    XCTAssertFalse(s.sessionService.isRemote(session), "the reaped pane's registration leaked")
  }

  /// Value: protects=a closed LOCAL pane's kill is counted as local, so a quit waits for it even past its deadline; fails_when=closeTab counts a local close as remote (or not at all); why_new=quitKeepsWaiting's test pins the rule, not which count a close lands in; seam=none
  func testAQuitWaitsForALocalCloseEvenPastItsDeadline() async throws {
    let target = TerminalTarget(
      id: .workroom(project: "/p", name: "local"), title: "local", path: "/w", isMissing: false)
    let s = makeSessions { _, _ in true }
    var asked = 0
    s.sessionService = PersistentSessionService(
      probe: { _ in .ready(version: "test") },
      ownership: { _ in
        asked += 1
        return .unreachable
      })
    let tab = s.addTab(for: target, sessionID: UUID())
    s.closeTab(tab.id, for: target)
    // A deadline already gone: a quit gives up on remote kills at once, never on a local one.
    await s.sessionService.awaitPendingCloseKills(until: .now - .seconds(1))
    XCTAssertGreaterThan(asked, 0, "the quit did not wait for the local kill")
  }

  /// Value: protects=a quit waits out every local close kill and only gives up on remote ones at its deadline; fails_when=one budget caps local kills too, or remote kills hold the quit past it; why_new=the quit tests above drive remote kills only; seam=none
  func testAQuitWaitsForLocalKillsAndGivesUpOnlyOnRemoteOnes() {
    let service = PersistentSessionService.self
    XCTAssertTrue(service.quitKeepsWaiting(local: 1, remote: 0, pastDeadline: true))
    XCTAssertTrue(service.quitKeepsWaiting(local: 1, remote: 3, pastDeadline: true))
    XCTAssertTrue(service.quitKeepsWaiting(local: 0, remote: 1, pastDeadline: false))
    XCTAssertFalse(service.quitKeepsWaiting(local: 0, remote: 1, pastDeadline: true))
    XCTAssertFalse(service.quitKeepsWaiting(local: 0, remote: 0, pastDeadline: false))
  }

  /// Value: protects=a close kill is counted on the session service, which the quit reads without any window's sessions in hand; fails_when=closeTab stops counting its kill on the service; why_new=the quit tests above ask the window's own sessions; seam=none
  ///
  /// The close's own task keeps `s` alive until the kill ends, so dropping it here does not model
  /// the window going away; what it shows is that the quit needs no reference to it.
  func testAQuitWaitsForACloseWhoseWindowHasClosed() async throws {
    let target = remoteTarget()
    var ended = false
    var s: TerminalPanes? = makeSessions { _, _ in
      try await Task.sleep(for: .milliseconds(100))
      ended = true
      return true
    }
    let service = try XCTUnwrap(s?.sessionService)
    let tab = try XCTUnwrap(s?.addTab(for: target))
    s?.closeTab(tab.id, for: target)
    s = nil
    await service.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertTrue(ended, "the quit did not wait for the closed window's kill")
  }

  /// Value: protects=every window's panes count their close kills where the quit looks for them; fails_when=TerminalPanes defaults to a service other than PersistentSessionService.shared; why_new=the quit sites in WorkroomApp.swift have no test seam; seam=none
  func testPanesCountCloseKillsOnTheSharedService() {
    XCTAssertTrue(TerminalPanes().sessionService === PersistentSessionService.shared)
  }

  func testASuccessfulRemoteCloseReportsNothing() async throws {
    let target = remoteTarget()
    let s = makeSessions { _, _ in true }
    var reported: [String] = []
    s.onEvent = { if case .remoteCloseFailed(let a, title: let b) = $0 { reported.append(b) } }
    let tab = s.addTab(for: target)
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(reported, [])
  }

  /// Value: protects=a local pane whose kill fails closes without the remote-only "still running on its host" alert; fails_when=endPersistentSession returns a local kill's result; why_new=the other cases here are all remote panes; seam=none
  func testAFailedLocalCloseReportsNothing() async throws {
    let target = TerminalTarget(
      id: .workroom(project: "/p", name: "local"), title: "local", path: "/w", isMissing: false)
    let s = makeSessions { _, _ in true }
    // An unreachable owner makes a local kill report failure, which stays in the log.
    s.sessionService = PersistentSessionService(
      probe: { _ in .ready(version: "test") }, ownership: { _ in .unreachable })
    var reported: [String] = []
    s.onEvent = { if case .remoteCloseFailed(let a, title: let b) = $0 { reported.append(b) } }
    let tab = s.addTab(for: target, sessionID: UUID())
    guard case .terminal(let state) = tab.content else { return XCTFail("not a terminal") }
    XCTAssertNotNil(state.sessionID, "the pane has a session to fail to kill")
    s.closeTab(tab.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(reported, [])
  }

  /// Value: protects=deleting a workroom still asks to end its LOCAL panes' persistent sessions; only remote ones are left to the host's teardown; fails_when=reap's isRemoteSession guard is inverted or skips every session; why_new=the reap test above only proves a remote pane is skipped; seam=none
  func testReapStillAsksToEndALocalPanesSession() async throws {
    let target = TerminalTarget(
      id: .workroom(project: "/p", name: "local"), title: "local", path: "/w", isMissing: false)
    let s = makeSessions { _, _ in true }
    var asked = 0
    s.sessionService = PersistentSessionService(
      probe: { _ in .ready(version: "test") },
      ownership: { _ in
        asked += 1
        return .unreachable
      })
    let tab = s.addTab(for: target, sessionID: UUID())
    guard case .terminal(let state) = tab.content else { return XCTFail("not a terminal") }
    XCTAssertNotNil(state.sessionID, "the pane has a session to end")
    await s.reap(target.id)
    XCTAssertGreaterThan(asked, 0, "the reap never asked to end the local session")
  }

  /// Value: protects=a quit waits for every close kill in flight, not just the first to finish; fails_when=the close-kill counts stop being counts (a flag, or reset by one finish); why_new=the other quit tests close a single tab; seam=none
  func testAQuitWaitsForEveryCloseInFlight() async throws {
    let target = remoteTarget()
    var ended = 0
    var delays: [Duration] = [.milliseconds(50), .milliseconds(400)]
    let s = makeSessions { _, _ in
      let delay = delays.removeFirst()
      try await Task.sleep(for: delay)
      ended += 1
      return true
    }
    let first = s.addTab(for: target)
    let second = s.addTab(for: target)
    s.closeTab(first.id, for: target)
    s.closeTab(second.id, for: target)
    await s.sessionService.awaitPendingCloseKills(until: .now + .seconds(5))
    XCTAssertEqual(ended, 2)
  }
}
