import HostDrivers
import WorkroomDomain
import WorkroomWire
import XCTest

@testable import Workroom

final class TerminalPersistentSessionPolicyTests: XCTestCase {
  func testOnWhenAvailable() {
    XCTAssertTrue(
      TerminalPersistentSessionPolicy.usesPersistentSession(
        isAvailable: true,
        inProcessCommand: false,
        hasExistingSession: false,
        isFixture: false))
  }

  /// An Investigate tab's agent runs in its pane's own process, so it gets no session; a run tab's
  /// command is a run session (#522), which reaches the policy as no in-process command.
  func testAnInProcessCommandAndFixtureAreExcluded() {
    XCTAssertFalse(
      TerminalPersistentSessionPolicy.usesPersistentSession(
        isAvailable: true, inProcessCommand: true,
        hasExistingSession: false, isFixture: false))
    XCTAssertFalse(
      TerminalPersistentSessionPolicy.usesPersistentSession(
        isAvailable: true, inProcessCommand: false,
        hasExistingSession: false, isFixture: true))
  }

  /// No backend can take a NEW session, so a fresh pane gets none.
  func testUnavailableHelperGivesANewPaneNoSession() {
    XCTAssertFalse(
      TerminalPersistentSessionPolicy.usesPersistentSession(
        isAvailable: false,
        inProcessCommand: false,
        hasExistingSession: false,
        isFixture: false))
  }

  /// Keep the restored id through a failed probe so the pane can reattach later.
  func testARestoredSessionSurvivesAnUnavailableHelper() {
    XCTAssertTrue(
      TerminalPersistentSessionPolicy.usesPersistentSession(
        isAvailable: false,
        inProcessCommand: false,
        hasExistingSession: true,
        isFixture: false),
      "a pane restoring a session it already had must keep its id so the owner can be resolved")
  }

  /// An in-process command is still excluded even when restoring, so the bypass cannot widen past
  /// its case.
  func testARestoredInProcessCommandIsStillExcluded() {
    XCTAssertFalse(
      TerminalPersistentSessionPolicy.usesPersistentSession(
        isAvailable: false,
        inProcessCommand: true,
        hasExistingSession: true,
        isFixture: false))
  }

}

final class TerminalPayloadSessionIDTests: XCTestCase {
  func testAbsentSessionIDStillDecodes() throws {
    let json = """
      {"defaultTitle":"Terminal 1","cwd":"/tmp"}
      """.data(using: .utf8)!
    let payload = try JSONDecoder().decode(TerminalPayload.self, from: json)
    XCTAssertEqual(payload.defaultTitle, "Terminal 1")
    XCTAssertNil(payload.sessionID)
  }

  func testSessionIDRoundTrips() throws {
    let payload = TerminalPayload(
      defaultTitle: "Terminal 1", cwd: "/tmp", sessionID: UUID().uuidString)
    let data = try JSONEncoder().encode(payload)
    let decoded = try JSONDecoder().decode(TerminalPayload.self, from: data)
    XCTAssertEqual(decoded.sessionID, payload.sessionID)
  }
}

final class OrphanedSessionTests: XCTestCase {
  /// "Stop Detached Terminals" spares every session a window will reattach to, not just open tabs:
  /// a remote target held back until its host is reachable keeps its saved session ids, and those
  /// shells look detached until it comes back.
  @MainActor
  func testHeldSessionsIncludeADeferredTarget() {
    let store = AppStore()
    let held = UUID()
    store.deferredTargetSessions[.workroom(project: "/p", name: "remote")] = TargetSession(
      targetID: "wr|/p|remote",
      tabs: [
        TabSession(
          key: "t1", kind: TabSession.terminalKind,
          terminal: TerminalPayload(
            defaultTitle: "Terminal 1", cwd: nil, sessionID: held.uuidString))
      ])
    XCTAssertTrue(store.heldSessionIDs.contains(held))
  }

  private func session(workroom: String?, attached: Bool = false) -> SessionDescriptor {
    SessionDescriptor(
      identifier: SessionIdentifier(UUID()), shellProcessID: 1,
      ttyDevice: 0, workingDirectory: "/tmp", isAttached: attached,
      metadata: workroom.map {
        [SessionEnvironmentEntry(key: SessionMetadataKey.workroom, value: $0)]
      }
        ?? [])
  }

  @MainActor
  func testLocalSweepsNeverRouteADaemonListingToAHostWithTheSameID() async throws {
    let listed = session(workroom: "gone")
    let id = try XCTUnwrap(listed.identifier.uuid)
    var localKills: [UUID] = []
    let service = PersistentSessionService(
      probe: { .notBundled },
      endRemote: { _, _ in
        XCTFail("the listing came from this Mac")
        return false
      },
      endLocal: {
        localKills.append($0)
        return true
      }, listing: [listed])
    let driver = ContainerHostDriver(hosts: [:], directory: FileManager.default.temporaryDirectory)
    service.registerRemoteSession(id, on: .remote(UUID()), via: driver, workingDirectory: "/w")

    await service.endOrphanedSessions { _ in false }
    XCTAssertEqual(localKills, [id])
    await service.endSessions(matchingWorkroom: "gone")
    XCTAssertEqual(localKills, [id, id])
    XCTAssertTrue(service.isRemote(id))
  }

  /// Only a session tagged with a workroom that no longer resolves is orphaned. An untagged one
  /// proves nothing about where it belonged, so it is kept.
  func testOnlyUnresolvedWorkroomsAreOrphaned() {
    let live = session(workroom: "wr|/p|live")
    let gone = session(workroom: "wr|/p|gone")
    let untagged = session(workroom: nil)
    let orphans = LocalSessionControl.orphanedSessionIDs(
      [live, gone, untagged], resolves: { $0 == "wr|/p|live" })
    XCTAssertEqual(orphans, [gone.identifier.uuid!])
  }

  /// The whole sweep over a listing: ends the orphan and nothing else. A live workroom's session,
  /// an untagged one, and an orphan that a client is attached to all survive.
  func testTheSweepEndsOnlyDetachedOrphans() async {
    let live = session(workroom: "wr|/p|live")
    let gone = session(workroom: "wr|/p|gone")
    let goneButAttached = session(workroom: "wr|/p|gone", attached: true)
    let untagged = session(workroom: nil)
    var ended: [UUID] = []
    let returned = await LocalSessionControl.endOrphans(
      in: [live, gone, goneButAttached, untagged], resolves: { $0 == "wr|/p|live" },
      end: { ended.append($0) })
    XCTAssertEqual(ended, [gone.identifier.uuid!])
    XCTAssertEqual(returned, ended)
  }

  /// Value: protects=the launch sweep ending a session an older build's Quick Terminal left
  /// running, and only that, while today's Quick Terminal sessions (the built-in group's) survive
  /// to reattach (ADR 0077); fails_when=the legacy tag resolves, the built-in group's tag is ended,
  /// an attached (live) one is ended, or a workroom's is touched; why_new=the Quick Terminal's
  /// sessions survive a quit now (#661); seam=none; no_claim=a real crash.
  func testTheQuickTerminalSweepEndsOnlyLegacyDetachedSessions() async {
    let orphan = session(workroom: TargetID.legacyQuickTerminalTag)
    let live = session(workroom: TargetID.legacyQuickTerminalTag, attached: true)
    let builtIn = session(workroom: TargetID.quickTerminal.encoded)
    let workroom = session(workroom: "wr|/p|gone")
    var ended: [UUID] = []
    _ = await LocalSessionControl.endOrphans(
      in: [orphan, live, builtIn, workroom], resolves: QuickTerminalController.sweepResolves,
      end: { ended.append($0) })
    XCTAssertEqual(ended, [orphan.identifier.uuid!])
  }

  /// "Stop Detached Terminals" offers only sessions no window holds and no client is attached to.
  func testDetachedExcludesHeldAndAttached() {
    let free = session(workroom: "wr|/p|a")
    let held = session(workroom: "wr|/p|a")
    let attached = session(workroom: "wr|/p|a", attached: true)
    let ids = PersistentSessionService.detachedSessionIDs(
      [free, held, attached], held: [held.identifier.uuid!])
    XCTAssertEqual(ids, [free.identifier.uuid!])
  }

  /// REGRESSION GUARD. A test launch lists only fixture projects while the helpers it would ask
  /// belong to the developer's own Workroom Dev, so the sweep must never run from one, and must
  /// not use up the once-per-process flag either.
  @MainActor
  func testATestLaunchNeverSweeps() {
    let projects = UITestFixture.projects()
    XCTAssertFalse(projects.isEmpty, "the empty-listing guard would make this pass vacuously")
    let store = AppStore()
    let before = store.lifecycle.sweptOrphanedSessions
    store.endOrphanedSessionsOnce(in: projects, isTestProcess: true)
    XCTAssertEqual(store.lifecycle.sweptOrphanedSessions, before)
  }
}
