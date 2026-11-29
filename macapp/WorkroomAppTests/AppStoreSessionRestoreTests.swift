import AppKit
import WorkroomDomain
import XCTest

@testable import Workroom

/// Store-level restore behaviour (issue #46): claiming, one-shot application, self-healing against a
/// changed project list, and the `ensureInitialTerminal` race.
///
/// Every test injects a coordinator over a temp file, so none of this reads or writes the developer's
/// real session, and none of it touches a shared `Defaults` key.
@MainActor
final class AppStoreSessionRestoreTests: XCTestCase {
  private var directory: URL!
  private var url: URL!

  override func setUp() async throws {
    try await super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("session-store-restore-\(UUID().uuidString)", isDirectory: true)
    url = directory.appendingPathComponent("session.json")
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
    try await super.tearDown()
  }

  private func project(_ path: String, workrooms: [String] = []) -> Project {
    Project(
      path: path, vcs: "git",
      workrooms: workrooms.map {
        Workroom(name: $0, path: "\(path)/\($0)", vcsName: "git", warnings: [])
      })
  }

  private func terminal(_ key: String, title: String) -> TabSession {
    TabSession(
      key: key, kind: TabSession.terminalKind,
      terminal: TerminalPayload(defaultTitle: title, cwd: nil))
  }

  private func windowSession(targetID: String, titles: [String]) -> WindowSession {
    WindowSession(
      windowKey: UUID().uuidString, isKey: true, selectedTargetID: targetID,
      targets: [
        TargetSession(
          targetID: targetID,
          tabs: titles.enumerated().map { terminal("t\($0.offset)", title: $0.element) },
          terminalCounter: titles.count)
      ])
  }

  private func makeStore(
    projects: [Project], session: WindowSession?, isLaunchWindow: Bool = true
  ) -> AppStore {
    let projectStore = ProjectStore()
    projectStore.sessionCoordinator = SavedLayoutCoordinator(
      store: SavedLayoutStore(url: url), debounce: 0.05, ceiling: 0.2, capture: { [] })
    if let session {
      SavedLayoutStore(url: url).writeSynchronously(
        SessionFile(savedAt: Date(timeIntervalSince1970: 0), windows: [session]))
    }
    projectStore.projects = projects
    let store = AppStore(projectStore: projectStore)
    store.isRestoreWindow = isLaunchWindow
    // A ⌘N window carries neither flag; the launch window and any restored sibling carry the claim.
    store.claimsSavedSession = isLaunchWindow
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command)
    }
    return store
  }

  // MARK: Claiming

  func testBootstrapPreparesBackendOffMainBeforeRestoringPersistentPanes() async throws {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"]))
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.terminals.sessionService = PersistentSessionService(
      probe: { _ in
        XCTAssertFalse(
          Thread.isMainThread, "the first backend probe must not freeze session restore")
        Thread.sleep(forTimeInterval: 0.2)
        return .ready(version: "delayed fixture")
      }, ownership: { _ in .notOwned })
    defer { Task { await store.terminals.reapAll() } }
    store.claimSessionIfNeeded()
    await store.bootstrap(restore: true)
    let target = try XCTUnwrap(store.selectedTarget)
    let tab = try XCTUnwrap(store.terminals.tabs(for: target).first)
    XCTAssertNotNil(
      store.terminals.sessionID(forTab: tab.id, inTarget: target.id),
      "waiting asynchronously must preserve persistence for the first restored pane")
  }

  func testLaunchWindowClaimsTheSavedSessionOnce() {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"]))

    store.claimSessionIfNeeded()
    XCTAssertNotNil(store.pendingSessionRestore)
    XCTAssertEqual(
      store.pendingRestoreSelection?.encoded, "wr|/p|calm-otter", "the session owns selection")

    // Idempotent: `WindowAccessor` can resolve the same window more than once.
    let claimed = store.pendingSessionRestore
    store.claimSessionIfNeeded()
    XCTAssertEqual(store.pendingSessionRestore?.windowKey, claimed?.windowKey)
  }

  /// Every ⌘N window opens blank, matching how the persisted selection already behaves.
  func testNonLaunchWindowClaimsNothing() {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"]),
      isLaunchWindow: false)

    store.claimSessionIfNeeded()
    XCTAssertNil(store.pendingSessionRestore)
  }

  /// The first launch after updating from a build that let macOS restore windows: macOS brings one
  /// window back with its old ⌘N seed and no `.launch` window opens. That window must still restore
  /// the session (and so reopen the rest), or windows go missing and the watchdog stops saving.
  func testFirstAttachedWindowTakesTheLaunchRoleWhateverItsSeed() {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let saved = windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"])
    let store = makeStore(projects: projects, session: saved, isLaunchWindow: false)

    store.attachWindow(offscreenWindow())
    XCTAssertTrue(store.isRestoreWindow)
    XCTAssertNotNil(store.pendingSessionRestore)

    let later = AppStore(projectStore: store.projectStore)
    later.attachWindow(offscreenWindow())
    XCTAssertFalse(later.isRestoreWindow, "only the first window of the launch takes the role")
  }

  private func offscreenWindow() -> NSWindow {
    NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 900, height: 560), styleMask: [.titled],
      backing: .buffered, defer: true)
  }

  /// **CRITICAL REGRESSION.** A restored sibling window keeps the selection its own session recorded.
  ///
  /// `bootstrap` gates on `consumeInitialRestore()`, which is app-wide and one-shot: the launch window
  /// consumes it, so every sibling reaches the clear with `shouldRestore == false`. Clearing there
  /// wiped what `claimSessionIfNeeded` had just written from the window's own session — so window 2
  /// came back with its panes restored into `TerminalPanes` but nothing selected, i.e. visibly
  /// empty. Only the window COUNT was asserted end to end, so nothing caught it.
  func testRestoredSiblingKeepsItsOwnSelectionThroughBootstrap() async throws {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let saved = windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"])
    let store = makeStore(projects: projects, session: saved, isLaunchWindow: false)
    // A sibling is opened FOR a key: it claims, but it is not the launch window.
    store.claimsSavedSession = true
    store.sessionKey = try XCTUnwrap(UUID(uuidString: saved.windowKey))
    // The launch window has already taken the app-wide one-shot.
    XCTAssertTrue(store.projectStore.consumeInitialRestore())

    store.claimSessionIfNeeded()
    XCTAssertEqual(store.pendingRestoreSelection?.encoded, "wr|/p|calm-otter")

    await store.bootstrap(restore: true)

    XCTAssertEqual(
      store.selectedTargetID?.targetID?.encoded, "wr|/p|calm-otter",
      "a sibling restored from the session must not open blank")
  }

  /// A ⌘N window still opens blank — the fix above must not hand it the saved selection.
  func testCommandNWindowStillOpensBlank() async {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"]),
      isLaunchWindow: false)
    XCTAssertTrue(store.projectStore.consumeInitialRestore())

    store.claimSessionIfNeeded()
    await store.bootstrap(restore: false)

    XCTAssertNil(store.selectedTargetID, "a ⌘N window opens with nothing selected")
  }

  /// A saved window that had NOTHING selected must come back with nothing selected — the single-slot
  /// `Defaults` key, last written by whichever other window was active, must not decide for it.
  func testASessionWithNoSelectionOverridesTheDefaultsFallback() {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    var saved = windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"])
    saved.selectedTargetID = nil
    let store = makeStore(projects: projects, session: saved)
    // As `AppStore.init` seeds it from `Defaults[.sidebarSelection]`.
    store.pendingRestoreSelection = TargetID(encoded: "wr|/p|calm-otter")

    store.claimSessionIfNeeded()

    XCTAssertNil(
      store.pendingRestoreSelection, "the session owns selection, including when it recorded none")
  }

  func testWindowKeyIsAdoptedSoTheSlotIsStableAcrossLaunches() throws {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let saved = windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"])
    let store = makeStore(projects: projects, session: saved)

    store.claimSessionIfNeeded()
    XCTAssertEqual(store.sessionKey.uuidString, saved.windowKey)
  }

  // MARK: Applying

  /// `apply` runs twice per bootstrap and again on every reload — restoring more than once would
  /// duplicate panes.
  func testRestoreIsOneShot() throws {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"]))

    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)
    store.restorePersistedSessionIfPending(in: projects)

    let target = try XCTUnwrap(
      store.target(for: .workroom(project: "/p", name: "calm-otter")))
    XCTAssertEqual(store.terminals.tabs(for: target).count, 1)
    XCTAssertNil(store.pendingSessionRestore)
  }

  /// A workroom deleted between launches drops out, exactly as `validatedSelection` and
  /// `pruneWorkroomSplitToLiveLeaves` already self-heal.
  func testEntryForADeletedWorkroomIsDropped() {
    let projects = [project("/p", workrooms: ["still-here"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|since-deleted", titles: ["Terminal 1"]))

    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)
    XCTAssertTrue(store.terminals.activeTargetIDs.isEmpty)
  }

  // MARK: The ensureInitialTerminal race

  /// **CRITICAL REGRESSION.**
  ///
  /// `WorkroomTerminalsView`'s `.task` calls `ensureInitialTerminal`, which adds a shell when the
  /// target has no tabs. Restoring at the END of `apply` — before any pane can mount — is what makes
  /// that a no-op instead of a stray "Terminal 1" beside the restored panes.
  func testEnsureInitialTerminalAddsNothingAfterRestore() throws {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(
        targetID: "wr|/p|calm-otter", titles: ["Terminal 1", "Terminal 2"]))

    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)

    let target = try XCTUnwrap(
      store.target(for: .workroom(project: "/p", name: "calm-otter")))
    store.ensureInitialTerminal(for: target)

    XCTAssertEqual(
      store.terminals.tabs(for: target).map(\.content.accessibilityKey),
      ["Terminal 1", "Terminal 2"],
      "no stray terminal may appear beside the restored panes")
  }

  /// With no saved session the old behaviour is untouched: the target opens exactly one shell.
  func testEnsureInitialTerminalStillOpensAShellWithoutASession() throws {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(projects: projects, session: nil)

    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)

    let target = try XCTUnwrap(
      store.target(for: .workroom(project: "/p", name: "calm-otter")))
    store.ensureInitialTerminal(for: target)
    XCTAssertEqual(store.terminals.tabs(for: target).count, 1)
  }

  // MARK: Save gate

  /// Saves stay suspended for the whole restore and resume once it finishes — the gate that stops a
  /// half-restored document being written over a full one.
  func testSavesAreSuspendedAcrossTheRestoreAndResumeAfterIt() {
    let projects = [project("/p", workrooms: ["calm-otter"])]
    let store = makeStore(
      projects: projects,
      session: windowSession(targetID: "wr|/p|calm-otter", titles: ["Terminal 1"]))
    let coordinator = store.projectStore.sessionCoordinator

    store.claimSessionIfNeeded()
    XCTAssertTrue(coordinator.isSuspended, "loading the session suspends saving")

    store.restorePersistedSessionIfPending(in: projects)
    XCTAssertFalse(coordinator.isSuspended, "finishing the restore resumes it")
  }

  /// Nothing to restore must still leave saving enabled — otherwise a fresh install never saves.
  func testNoSessionLeavesSavingEnabled() {
    let store = makeStore(projects: [project("/p")], session: nil)
    store.claimSessionIfNeeded()
    XCTAssertFalse(store.projectStore.sessionCoordinator.isSuspended)
  }

  // MARK: Workroom splits + sidebar expansion

  func testWorkroomSplitAndExpansionAreRestored() throws {
    let projects = [project("/p", workrooms: ["one", "two"])]
    var session = WindowSession(
      windowKey: UUID().uuidString, isKey: true, selectedTargetID: "wr|/p|one",
      targets: [
        TargetSession(targetID: "wr|/p|one", tabs: [terminal("a", title: "Terminal 1")]),
        TargetSession(targetID: "wr|/p|two", tabs: [terminal("b", title: "Terminal 1")]),
      ],
      workroomSplits: [
        .split(
          orientation: LayoutNode<String>.horizontal, ratio: 0.5,
          first: .leaf("wr|/p|one"), second: .leaf("wr|/p|two"))
      ],
      expandedTargets: ["wr|/p|one"])
    session.isKey = true

    let store = makeStore(projects: projects, session: session)
    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)

    XCTAssertEqual(store.workroomSplits.count, 1)
    XCTAssertEqual(
      store.workroomSplits.first?.tabIDs,
      [.workroom(project: "/p", name: "one"), .workroom(project: "/p", name: "two")])
    XCTAssertEqual(store.expandedTerminalTargets, [.workroom(project: "/p", name: "one")])
  }

  /// The Open Tabs view's hand-unfolded rows come back for the targets that do (#819).
  func testOpenTabsFoldsAreRestoredForTargetsThatCameBack() {
    let projects = [project("/p", workrooms: ["one", "two"])]
    let session = WindowSession(
      windowKey: UUID().uuidString, isKey: true, selectedTargetID: "wr|/p|two",
      targets: [
        TargetSession(targetID: "wr|/p|one", tabs: [terminal("a", title: "Terminal 1")]),
        TargetSession(targetID: "wr|/p|two", tabs: [terminal("b", title: "Terminal 1")]),
      ],
      unfoldedOpenTargets: ["wr|/p|one", "wr|/p|since-deleted"])

    let store = makeStore(projects: projects, session: session)
    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)

    XCTAssertEqual(store.unfoldedOpenTargets, [.workroom(project: "/p", name: "one")])
    XCTAssertEqual(
      store.openTabsRows().first { $0.sid == .workroom(project: "/p", name: "one") }?.isFolded,
      false)
  }

  /// Value: protects=the selected row, folded by hand, comes back folded (#819 story 70);
  /// fails_when=the restore drops it, or folds a row the restored selection isn't;
  /// seam=AppStore.restorePersistedSessionIfPending
  func testTheSelectedOpenRowsFoldIsRestoredWithItsSelection() {
    let projects = [project("/p", workrooms: ["one", "two"])]
    let two = SidebarID.workroom(project: "/p", name: "two")
    func restored(folded: String) -> AppStore {
      let session = WindowSession(
        windowKey: UUID().uuidString, isKey: true, selectedTargetID: "wr|/p|two",
        targets: [
          TargetSession(targetID: "wr|/p|one", tabs: [terminal("a", title: "Terminal 1")]),
          TargetSession(
            targetID: "wr|/p|two",
            tabs: [terminal("b", title: "Terminal 1"), terminal("c", title: "Terminal 2")]),
        ],
        foldedSelectedTarget: folded)
      let store = makeStore(projects: projects, session: session)
      store.claimSessionIfNeeded()
      // As `reconcileWindow` does: the selection first, then the session.
      store.selectedTargetID = two
      store.restorePersistedSessionIfPending(in: projects)
      return store
    }

    XCTAssertEqual(
      restored(folded: "wr|/p|two").openTabsRows().first { $0.sid == two }?.isFolded, true)
    XCTAssertNil(
      restored(folded: "wr|/p|one").foldedSelectedOpenTarget, "not the selection, so not folded")
  }

  /// Value: protects=the sidebar's view is the window's own and comes back with it, Open for a new
  /// window and for a value this build doesn't know (ADR 0083); fails_when=the capture drops the
  /// view, the claim doesn't restore it, or an unknown value fails the window's restore;
  /// seam=AppStore.captureWindowSession / claimSessionIfNeeded
  func testTheSidebarsViewRoundTripsWithTheWindow() throws {
    let projects = [project("/p", workrooms: ["one"])]
    let window = makeStore(projects: projects, session: nil, isLaunchWindow: false)
    XCTAssertEqual(window.sidebarView, .open, "a new window shows Open")
    XCTAssertNil(window.captureWindowSession().sidebarView, "the default isn't written")

    window.selectSidebarView(.projects)
    let saved = window.captureWindowSession()
    XCTAssertEqual(saved.sidebarView, "projects")
    let decoded = try JSONDecoder().decode(
      WindowSession.self, from: JSONEncoder().encode(saved))
    XCTAssertEqual(decoded.sidebarView, "projects", "it survives the file")

    let relaunched = makeStore(projects: projects, session: decoded)
    relaunched.claimSessionIfNeeded()
    XCTAssertEqual(relaunched.sidebarView, .projects, "it comes back with the window's claim")

    var unknown = decoded
    unknown.sidebarView = "inbox"
    let older = makeStore(projects: projects, session: unknown)
    older.claimSessionIfNeeded()
    XCTAssertEqual(older.sidebarView, .open, "a view this build doesn't know shows Open")
  }

  /// Value: protects=a window on the Agents tab and view (#754) comes back on them, and with the
  /// lab off comes back on the place before the tab and on Open Tabs; fails_when=the capture loses
  /// the tab or saves it as the selection, or a restore with the lab off shows it;
  /// seam=AppStore.captureWindowSession / claimSessionIfNeeded / restorePersistedSessionIfPending
  func testTheAgentsTabAndViewRoundTripWithTheWindowWhileTheLabIsOn() throws {
    let suiteName = "AgentsTabRestore.\(UUID().uuidString)"
    let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { suite.removePersistentDomain(forName: suiteName) }
    let lab = AgentsLab(key: .init("agentsLab", default: false, suite: suite))
    lab.set(true)
    let projects = [project("/p", workrooms: ["one"])]
    let one = SidebarID.workroom(project: "/p", name: "one")

    let window = makeStore(projects: projects, session: nil, isLaunchWindow: false)
    window.agentsLab = lab
    window.selectedTargetID = one
    window.newTerminalInSelectedTarget()
    window.showAgentsTab()
    let saved = window.captureWindowSession()
    XCTAssertEqual(saved.agentsTab, true)
    XCTAssertEqual(saved.sidebarView, "agents")
    XCTAssertEqual(saved.selectedTargetID, "wr|/p|one", "the place before the tab")
    let decoded = try JSONDecoder().decode(WindowSession.self, from: JSONEncoder().encode(saved))

    func relaunch() -> AppStore {
      let store = makeStore(projects: projects, session: decoded)
      store.agentsLab = lab
      store.claimSessionIfNeeded()
      // As `reconcileWindow` does: the selection first, then the session.
      store.selectedTargetID = one
      store.restorePersistedSessionIfPending(in: projects)
      return store
    }

    let on = relaunch()
    XCTAssertTrue(on.showsAgentsTab)
    XCTAssertEqual(on.sidebarView, .agents)

    lab.set(false)
    let off = relaunch()
    XCTAssertEqual(off.selectedTargetID, one)
    XCTAssertEqual(off.sidebarView, .open, "no Agents view with the lab off")
  }

  /// A group whose second workroom was deleted is not a group any more.
  func testWorkroomSplitDissolvesWhenALeafIsGone() {
    let projects = [project("/p", workrooms: ["one"])]
    let session = WindowSession(
      windowKey: UUID().uuidString, isKey: true,
      targets: [TargetSession(targetID: "wr|/p|one", tabs: [terminal("a", title: "Terminal 1")])],
      workroomSplits: [
        .split(
          orientation: LayoutNode<String>.horizontal, ratio: 0.5,
          first: .leaf("wr|/p|one"), second: .leaf("wr|/p|since-deleted"))
      ],
      expandedTargets: ["wr|/p|since-deleted"])

    let store = makeStore(projects: projects, session: session)
    store.claimSessionIfNeeded()
    store.restorePersistedSessionIfPending(in: projects)

    XCTAssertTrue(store.workroomSplits.isEmpty)
    XCTAssertTrue(
      store.expandedTerminalTargets.isEmpty,
      "an expand flag pointing at nothing would render an empty disclosure")
  }

  // MARK: Frame clamping

  /// Unplug the display a window was on and a raw restored frame reopens it out of reach.
  func testFrameOffEveryScreenIsRecentredOnThePrimary() throws {
    let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let offscreen = NSRect(x: 4000, y: 2200, width: 1200, height: 780)

    let clamped = try XCTUnwrap(
      AppStore.frameOnAVisibleScreen(offscreen, screens: [primary]))
    XCTAssertTrue(primary.intersects(clamped))
    XCTAssertEqual(clamped.width, 1200)
    XCTAssertEqual(clamped.height, 780)
    XCTAssertEqual(clamped.midX, primary.midX, accuracy: 0.5)
  }

  func testFrameStillOnAScreenIsLeftExactlyAsItWas() throws {
    let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let secondary = NSRect(x: 1440, y: 0, width: 1920, height: 1080)
    let onSecondary = NSRect(x: 1600, y: 100, width: 1200, height: 780)

    XCTAssertEqual(
      AppStore.frameOnAVisibleScreen(onSecondary, screens: [primary, secondary]), onSecondary)
  }

  /// A window barely overlapping a screen edge is not reachable in practice.
  func testBarelyOverlappingFrameIsRecentred() throws {
    let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let slither = NSRect(x: 1430, y: 880, width: 1200, height: 780)

    let clamped = try XCTUnwrap(AppStore.frameOnAVisibleScreen(slither, screens: [primary]))
    XCTAssertNotEqual(clamped, slither)
    XCTAssertEqual(clamped.midX, primary.midX, accuracy: 0.5)
  }

  func testDegenerateFrameIsRejected() {
    let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
    XCTAssertNil(
      AppStore.frameOnAVisibleScreen(NSRect(x: 0, y: 0, width: 10, height: 10), screens: [primary]))
  }

  /// A frame bigger than the only screen is shrunk to fit rather than restored oversized.
  func testOversizedFrameIsShrunkToThePrimaryScreen() throws {
    let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let huge = NSRect(x: 9000, y: 9000, width: 5000, height: 4000)

    let clamped = try XCTUnwrap(AppStore.frameOnAVisibleScreen(huge, screens: [primary]))
    XCTAssertEqual(clamped.width, primary.width)
    XCTAssertEqual(clamped.height, primary.height)
  }
}
