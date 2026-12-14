import AppKit
import XCTest

@testable import Workroom

/// Which window adopts which saved session (issue #46, multi-window restore).
///
/// This is the part of the feature with no visible symptom when it goes subtly wrong: a window
/// silently adopts the wrong session's panels, two windows race for one, or a key is handed out twice
/// and the same window opens again. The claim logic is pure and main-actor, so the whole matrix is
/// cheap unit tests — which is exactly why it should be covered here rather than left to an
/// end-to-end test that can only see the happy path.
@MainActor
final class SessionClaimTests: XCTestCase {
  private var directory: URL!
  private var url: URL!

  override func setUp() async throws {
    try await super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("session-claim-\(UUID().uuidString)", isDirectory: true)
    url = directory.appendingPathComponent("session.json")
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
    try await super.tearDown()
  }

  private func window(key: UUID, isKey: Bool = false, selected: String? = nil) -> WindowSession {
    WindowSession(
      windowKey: key.uuidString, isKey: isKey, selectedTargetID: selected,
      targets: [
        TargetSession(
          targetID: selected ?? "wr|/p|foo",
          tabs: [
            TabSession(
              key: "t0", kind: TabSession.terminalKind,
              terminal: TerminalPayload(defaultTitle: "Terminal 1", cwd: nil))
          ])
      ])
  }

  /// A store whose session file holds `windows`, with saving driven by an injected coordinator.
  private func makeProjectStore(
    windows: [WindowSession], capture: @escaping () -> [WindowSession] = { [] }
  ) -> ProjectStore {
    if !windows.isEmpty {
      SavedLayoutStore(url: url).writeSynchronously(
        SessionFile(savedAt: Date(timeIntervalSince1970: 0), windows: windows))
    }
    let store = ProjectStore()
    store.sessionCoordinator = SavedLayoutCoordinator(
      store: SavedLayoutStore(url: url), debounce: 0.05, ceiling: 0.2, capture: capture)
    return store
  }

  /// Spin the main run loop so scheduled work items fire, without blocking the main actor.
  private func pump(_ seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
  }

  private func savedWindows() -> [WindowSession]? {
    guard case .restored(let file, _) = SavedLayoutStore(url: url).read() else { return nil }
    return file.windows
  }

  // MARK: The matrix

  /// The launch window's seed id is freshly minted every launch, so it cannot match anything on disk
  /// — it adopts the first saved window and takes that window's key as its own.
  func testLaunchWindowAdoptsTheFirstSavedWindow() throws {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])

    let claimed = try XCTUnwrap(store.claimSession(for: UUID(), isLaunchWindow: true))
    XCTAssertEqual(claimed.windowKey, first.uuidString)
  }

  /// A sibling was opened FOR a key and must claim exactly that one — never another window's panels.
  func testSiblingClaimsItsOwnKey() throws {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])

    _ = store.claimSession(for: UUID(), isLaunchWindow: true)
    let claimed = try XCTUnwrap(store.claimSession(for: second, isLaunchWindow: false))
    XCTAssertEqual(claimed.windowKey, second.uuidString)
  }

  /// macOS restored the launch window with a sibling's seed (the first launch after updating from a
  /// build that let it): the window must take its own saved session, not the first. Taking the first
  /// leaves its own key unclaimed, and the fan-out's window for that key is the same scene value as
  /// this one, so SwiftUI only focuses it and the key never opens.
  func testLaunchWindowWithASavedKeyClaimsThatSession() throws {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])

    let claimed = try XCTUnwrap(store.claimSession(for: second, isLaunchWindow: true))
    XCTAssertEqual(claimed.windowKey, second.uuidString)
    XCTAssertEqual(store.pendingSessionKeys(), [first])
  }

  func testSiblingWithAnUnknownKeyClaimsNothing() {
    let store = makeProjectStore(windows: [window(key: UUID())])
    XCTAssertNil(store.claimSession(for: UUID(), isLaunchWindow: false))
  }

  /// `WindowAccessor` can resolve the same window more than once, and a repeat claim must return the
  /// SAME session rather than consume a second one.
  func testRepeatClaimIsIdempotent() throws {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])

    let once = try XCTUnwrap(store.claimSession(for: UUID(), isLaunchWindow: true))
    let twice = try XCTUnwrap(store.claimSession(for: first, isLaunchWindow: true))
    XCTAssertEqual(once.windowKey, twice.windowKey)
    // The second window is still up for grabs — the repeat claim consumed nothing.
    XCTAssertEqual(store.pendingSessionKeys(), [second])
  }

  /// A `.task` re-fire must not open a second copy of the same window.
  func testPendingKeysAreHandedOutOnlyOnce() {
    let first = UUID()
    let second = UUID()
    let third = UUID()
    let store = makeProjectStore(
      windows: [window(key: first), window(key: second), window(key: third)])

    _ = store.claimSession(for: UUID(), isLaunchWindow: true)
    XCTAssertEqual(Set(store.pendingSessionKeys()), [second, third])
    XCTAssertTrue(store.pendingSessionKeys().isEmpty, "a second call hands out nothing")
  }

  func testNoSessionMeansNothingToClaimOrDispatch() {
    let store = makeProjectStore(windows: [])
    XCTAssertNil(store.claimSession(for: UUID(), isLaunchWindow: true))
    XCTAssertTrue(store.pendingSessionKeys().isEmpty)
    XCTAssertFalse(store.sessionCoordinator.isSuspended)
  }

  /// Corrupt input on the launch path must never cost more than the restore itself: the launch window
  /// claims nothing (so it opens its one ordinary pane), nothing is left to dispatch, saving is not
  /// suspended, and the unreadable file is quarantined rather than silently deleted. Each hop has its
  /// own test (`SavedLayoutStoreTests.testCorruptFileIsQuarantinedOnce`, the no-session test above); this
  /// is the glue between them, which used to need an app launch.
  func testACorruptSessionFileClaimsNothingAndIsQuarantined() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("this is not json".utf8).write(to: url)
    let store = makeProjectStore(windows: [])

    XCTAssertNil(store.claimSession(for: UUID(), isLaunchWindow: true))
    XCTAssertTrue(store.pendingSessionKeys().isEmpty)
    XCTAssertFalse(store.sessionCoordinator.isSuspended, "a failed restore must not stop saving")
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("session.corrupt.json").path),
      "the unreadable file should be quarantined, not silently deleted")
  }

  // MARK: The save gate across several windows

  /// Saving stays suspended until EVERY window has finished — the whole point of the gate. Resuming
  /// after the first would let it write a document rebuilt from the windows that exist so far.
  func testSavingResumesOnlyWhenEveryWindowHasFinished() {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])
    let coordinator = store.sessionCoordinator

    _ = store.claimSession(for: UUID(), isLaunchWindow: true)
    XCTAssertTrue(coordinator.isSuspended)
    _ = store.pendingSessionKeys()
    _ = store.claimSession(for: second, isLaunchWindow: false)

    store.finishSessionRestore()
    XCTAssertTrue(coordinator.isSuspended, "one window is still restoring")

    store.finishSessionRestore()
    XCTAssertFalse(coordinator.isSuspended)
  }

  /// A dispatched window that never opens must not leave saving suspended for the rest of the run —
  /// the app would silently stop persisting anything.
  func testSavingStaysSuspendedWhileAWindowIsStillAwaited() {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])

    _ = store.claimSession(for: UUID(), isLaunchWindow: true)
    _ = store.pendingSessionKeys()

    // The launch window finishes, but window two was dispatched and has not claimed.
    store.finishSessionRestore()
    XCTAssertTrue(
      store.sessionCoordinator.isSuspended,
      "still awaiting a dispatched window — the watchdog is what releases this")
  }

  /// **REGRESSION.** The launch window finishes its own restore inside `bootstrap`, which returns
  /// BEFORE `pendingSessionKeys` has handed anything out. Ending the restore at that moment cleared
  /// the windows still on disk, so the fan-out found nothing to open and only one window came back —
  /// the bug the two-window XCUITest caught.
  func testLaunchWindowFinishingDoesNotDiscardUnclaimedWindows() throws {
    let first = UUID()
    let second = UUID()
    let store = makeProjectStore(windows: [window(key: first), window(key: second)])

    _ = store.claimSession(for: UUID(), isLaunchWindow: true)
    // Exactly the real order: the launch window finishes before anything is dispatched.
    store.finishSessionRestore()

    XCTAssertEqual(
      store.pendingSessionKeys(), [second],
      "the second window must still be there to open")
    XCTAssertTrue(
      store.sessionCoordinator.isSuspended, "and saving must stay suspended until it lands")

    let claimed = try XCTUnwrap(store.claimSession(for: second, isLaunchWindow: false))
    XCTAssertEqual(claimed.windowKey, second.uuidString)
    store.finishSessionRestore()
    XCTAssertFalse(store.sessionCoordinator.isSuspended)
  }

  /// Every window claimed, so nothing is awaited and saving resumes immediately.
  func testSingleWindowSessionResumesAfterItsOwnRestore() {
    let store = makeProjectStore(windows: [window(key: UUID())])
    _ = store.claimSession(for: UUID(), isLaunchWindow: true)
    XCTAssertTrue(store.pendingSessionKeys().isEmpty)
    store.finishSessionRestore()
    XCTAssertFalse(store.sessionCoordinator.isSuspended)
  }

  // MARK: What's New

  /// Sibling windows carry `restore: true` so they can claim, so gating the What's-New auto-check on
  /// that would pop the dialog once per restored window. `isLaunch` is what separates them.
  func testOnlyTheLaunchSeedIsMarkedAsTheLaunchWindow() {
    XCTAssertTrue(WindowSeed.launch.isLaunch)
    XCTAssertTrue(WindowSeed.launch.restore)

    // A sibling is opened keyed on the session it will claim, so the two cannot drift apart.
    let key = UUID()
    let sibling = WindowSeed.restoring(key: key)
    XCTAssertEqual(sibling.id, key)
    XCTAssertFalse(sibling.isLaunch, "a restored sibling must not run the What's-New check")
    XCTAssertTrue(sibling.restore, "but it must still be allowed to claim its session")

    let newWindow = WindowSeed(id: UUID(), restore: false)
    XCTAssertFalse(newWindow.isLaunch)
    XCTAssertFalse(newWindow.restore, "⌘N always opens blank")
  }

  // MARK: The abandoned restore

  /// **CRITICAL REGRESSION.** A restore that never completes must FREEZE saving, not resume it.
  ///
  /// `AppStore.load` swallows a CLI failure and returns without calling `apply`, so
  /// `restorePersistedSessionIfPending` never runs and the claim stays outstanding forever. The
  /// watchdog exists so saving can't wedge — but resuming here rebuilds the document from a window
  /// holding nothing and overwrites the file. One `workroom list` timing out on a cold machine would
  /// silently destroy the user's entire saved session seconds into the launch meant to restore it.
  func testWatchdogPreservesTheFileWhenARestoreNeverFinished() throws {
    let key = UUID()
    // What the live (unrestored) window would contribute — the wreckage that must NOT be written.
    let store = makeProjectStore(
      windows: [window(key: key, isKey: true, selected: "wr|/p|foo")],
      capture: { [WindowSession(windowKey: UUID().uuidString)] })
    store.sessionRestoreTimeout = 0.1

    XCTAssertNotNil(store.claimSession(for: key, isLaunchWindow: true))
    XCTAssertTrue(store.sessionCoordinator.isSuspended)
    // The window registers and moves, marking dirty — but its restore never lands.
    store.sessionCoordinator.markDirty()

    pump(0.6)

    XCTAssertTrue(
      store.sessionCoordinator.isFrozen,
      "an abandoned restore must stop writing, not resume it")
    XCTAssertEqual(
      savedWindows()?.first?.targets.first?.tabs.count, 1,
      "the saved session must survive a launch that failed to restore it")
  }

  /// A restore the watchdog gave up on still ends for what waits on it ending (#949: files from
  /// other apps), while `whenSessionRestored`'s observers stay unrun, as #899's backups need.
  func testARestoreThatTimesOutStillEnds() {
    let key = UUID()
    let store = makeProjectStore(windows: [window(key: key)])
    store.sessionRestoreTimeout = 0.1
    XCTAssertNotNil(store.claimSession(for: key, isLaunchWindow: true))
    var ended = false
    var restored = false
    store.whenSessionRestoreEnded { ended = true }
    store.whenSessionRestored { restored = true }
    XCTAssertFalse(ended)

    pump(0.6)

    XCTAssertTrue(ended, "a timed-out restore never ended for files from other apps")
    XCTAssertFalse(restored, "a timed-out restore ran #899's observers")
    var later = false
    store.whenSessionRestoreEnded { later = true }
    XCTAssertTrue(later, "once ended, it runs at once")
  }

  /// A completed restore ends for files from other apps last, once the restore is done with the
  /// windows (the key one brought back to the front first), so a file is adopted by the window the
  /// user left in front (#949).
  func testARestoreEndsForWaitersLast() {
    let key = UUID()
    let store = makeProjectStore(windows: [window(key: key)])
    _ = store.claimSession(for: key, isLaunchWindow: true)
    var order: [String] = []
    store.whenSessionRestoreEnded { order.append("ended") }
    store.whenSessionRestored { order.append("restored") }
    store.finishSessionRestore()
    XCTAssertEqual(order, ["restored", "ended"])
  }

  /// The watchdog firing AFTER a clean restore is a no-op — it must not freeze a healthy session.
  func testWatchdogAfterACompletedRestoreLeavesSavingEnabled() {
    let key = UUID()
    let store = makeProjectStore(windows: [window(key: key)])
    store.sessionRestoreTimeout = 0.1

    _ = store.claimSession(for: key, isLaunchWindow: true)
    store.finishSessionRestore()
    XCTAssertFalse(store.sessionCoordinator.isSuspended)

    pump(0.4)
    XCTAssertFalse(
      store.sessionCoordinator.isFrozen, "a completed restore must leave saving working")
  }
}
