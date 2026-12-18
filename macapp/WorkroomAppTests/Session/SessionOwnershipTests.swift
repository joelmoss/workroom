import Foundation
import XCTest

@testable import Workroom

final class PersistentSessionRoutingTests: XCTestCase {
  @MainActor
  func testStartupWindowsShareBackendPreparation() async {
    let probeCount = Counter()
    let started = expectation(description: "first background probe")
    let service = PersistentSessionService(
      probe: {
        probeCount.add()
        if probeCount.count == 1 { started.fulfill() }
        Thread.sleep(forTimeInterval: 0.2)
        return .ready(version: "protocol 1")
      })
    let first = Task { await service.prepareBackend() }
    await fulfillment(of: [started], timeout: 2)
    let second = Task { await service.prepareBackend() }
    await first.value
    await second.value
    XCTAssertTrue(service.isDaemonReady)
    XCTAssertEqual(probeCount.count, 1, "restoring another window must share the initial probe")
  }

  @MainActor
  func testFailedStartupPreparationIsCachedForTheCooldown() async {
    let probeCount = Counter()
    let service = PersistentSessionService(
      probe: {
        probeCount.add()
        return .unhealthy(reason: "fixture failure")
      }, now: { 1000 })
    await service.prepareBackend()
    await service.prepareBackend()
    for _ in 0..<5 {
      XCTAssertFalse(service.isDaemonReady)
      XCTAssertFalse(service.isAvailable)
    }
    XCTAssertEqual(probeCount.count, 1, "failed preparation must not repeat once per pane")
  }

  /// A failed protocol check must not block the main actor again for every pane.
  @MainActor
  func testTheDaemonProbeRunsOnceEvenWhenItAnswersNothing() {
    let probeCount = Counter()
    let service = PersistentSessionService(
      probe: {
        probeCount.add()
        return .unhealthy(reason: "hung")
      })

    for _ in 0..<5 {
      _ = service.isDaemonReady
      _ = service.isAvailable
    }

    XCTAssertEqual(
      probeCount.count, 1,
      "a failed probe must cache; re-probing costs 2s of frozen main actor per access")
  }

  /// A transient failure must not disable persistence for the rest of this launch.
  @MainActor
  func testAFailedProbeIsRetriedAfterTheCooldown() async {
    let probeCount = Counter()
    var clock = 1000.0
    let service = PersistentSessionService(
      probe: {
        probeCount.add()
        if probeCount.count == 1 { return .unhealthy(reason: "transient") }
        return .ready(version: "protocol 1")
      },
      now: { clock })

    XCTAssertFalse(service.isDaemonReady)
    XCTAssertEqual(probeCount.count, 1)

    clock += PersistentSessionService.probeRetryInterval - 1
    XCTAssertFalse(service.isDaemonReady, "still inside the cooldown")
    XCTAssertEqual(probeCount.count, 1, "the cooldown is what keeps the main actor free")

    // The read that starts the retry must not block on the subprocess.
    clock += 2
    XCTAssertFalse(service.isDaemonReady, "the retry is dispatched, not awaited")

    let deadline = Date().addingTimeInterval(5)
    while !service.isDaemonReady && Date() < deadline {
      await Task.yield()
    }

    XCTAssertTrue(service.isDaemonReady, "the background answer lands and is cached from then on")
    XCTAssertEqual(probeCount.count, 2)
  }

  /// One retry in flight at a time.
  ///
  /// A same-turn burst of panes is already handled by the cooldown — they all read the same
  /// `lastProbeAt`. What this covers is the case the cooldown cannot: a probe that is SLOW. The
  /// watchdog gives it 2 seconds, the cooldown lapses at 30, so a helper wedged long enough would
  /// otherwise accumulate one live `Process()` per retry with nothing to stop them piling up.
  @MainActor
  func testARetryStillInFlightIsNotJoinedByAnother() async {
    let probeCount = Counter()
    let released = DispatchSemaphore(value: 0)
    var clock = 1000.0
    let service = PersistentSessionService(
      probe: {
        probeCount.add()
        // Only the retries block. The first probe is synchronous, so waiting there would freeze
        // the main actor this whole change exists to keep free.
        if probeCount.count == 1 { return .unhealthy(reason: "transient") }
        released.wait()
        return .ready(version: "protocol 1")
      },
      now: { clock })

    XCTAssertFalse(service.isDaemonReady)
    XCTAssertEqual(probeCount.count, 1)

    clock += PersistentSessionService.probeRetryInterval + 1
    XCTAssertFalse(service.isDaemonReady, "arms a retry, which has not answered yet")

    // Wait for that retry to actually be running: if the next read arrived first it would be
    // arming the only background probe, and the guard would never come into it.
    let startedAt = Date()
    while probeCount.count < 2 && Date().timeIntervalSince(startedAt) < 5 {
      await Task.yield()
    }
    XCTAssertEqual(probeCount.count, 2, "the retry reached the probe")

    clock += PersistentSessionService.probeRetryInterval + 1
    XCTAssertFalse(
      service.isDaemonReady, "the cooldown has lapsed again while the probe is still out")

    released.signal()
    let deadline = Date().addingTimeInterval(5)
    while !service.isDaemonReady && Date() < deadline {
      await Task.yield()
    }

    XCTAssertTrue(service.isDaemonReady)
    XCTAssertEqual(
      probeCount.count, 2, "a second read past the cooldown must not start a second probe")
  }

  @MainActor
  func testAStalledDaemonIsAskedOncePerCooldownDuringRestore() {
    let probes = Counter()
    var clock = 1000.0
    let service = PersistentSessionService(
      probe: { .ready(version: "protocol 1") },
      ownership: { _ in
        probes.add()
        return probes.count == 1 ? .unreachable : .owned
      },
      now: { clock })

    for _ in 0..<5 {
      XCTAssertTrue(service.willReplaceRestoredSession(UUID(), wasRestored: true))
    }
    XCTAssertEqual(probes.count, 1, "one timeout per window, not per pane")
    clock += PersistentSessionService.probeRetryInterval + 1
    XCTAssertFalse(service.willReplaceRestoredSession(UUID(), wasRestored: true))
    XCTAssertEqual(probes.count, 2, "the recovered daemon can report a live session")
  }

  /// A successful answer is cached for good — no cooldown, no re-probe. A daemon that has answered
  /// does not stop existing, and re-running it would reintroduce the cost the cache exists to avoid.
  @MainActor
  func testAHealthyAnswerIsNeverReprobed() {
    let probeCount = Counter()
    var clock = 1000.0
    let service = PersistentSessionService(
      probe: {
        probeCount.add()
        return .ready(version: "protocol 1")
      },
      now: { clock })

    XCTAssertTrue(service.isDaemonReady)
    clock += PersistentSessionService.probeRetryInterval * 10
    XCTAssertTrue(service.isDaemonReady)
    XCTAssertEqual(probeCount.count, 1)
  }
}

/// A local pane needs both the relay command and its environment.
final class PersistentSessionPairTests: XCTestCase {
  @MainActor
  func testADaemonOwnedSessionGetsTheDaemonsBinaryAndTheDaemonsSocket() throws {
    let service = PersistentSessionService(
      probe: { .ready(version: "protocol 1") })
    let sessionID = UUID()

    let command = service.attachCommand(forSession: sessionID)
    let environment = Dictionary(
      uniqueKeysWithValues: service.launchEnvironment(
        sessionID: sessionID, workingDirectory: NSTemporaryDirectory()))

    XCTAssertEqual(environment["WORKROOM_SESSION_ID"], sessionID.uuidString)
    XCTAssertEqual(
      command?.contains("/Contents/Resources/workroom attach"), true, "got \(command ?? "nil")")
    XCTAssertEqual(
      environment["WORKROOM_SESSION_SOCKET"], try PersistentSessionPaths.resolveSocketPath(),
      "the daemon was handed a socket that is not the daemon's")
  }

  /// Value: protects=a local pane is never probed for keepalive (#593): its attach ends with the
  /// app, so a probe would only add traffic; fails_when=the keepalive variable reaches a local
  /// pane's environment; why_new=only the remote command carried it before; seam=none
  @MainActor
  func testALocalPaneNeverAsksToBeProbed() {
    let service = PersistentSessionService(
      probe: { .ready(version: "protocol 1") })
    let environment = service.launchEnvironment(
      sessionID: UUID(), workingDirectory: NSTemporaryDirectory())

    XCTAssertFalse(environment.isEmpty, "no local launch to check")
    XCTAssertFalse(
      environment.contains { $0.key == "WORKROOM_SESSION_KEEPALIVE" }, "\(environment)")
  }

  /// Value: protects=a run tab's pane asks the daemon for a run session (#522): its command and
  /// WORKROOM_SESSION_RUN=1, which a shell's pane never carries; fails_when=either variable is
  /// dropped, so the run becomes a bare shell or a shell becomes a run; seam=none;
  /// no_claim=the daemon's side (run_session.rs)
  @MainActor
  func testARunPaneAsksTheDaemonForARunSessionAndAShellPaneDoesNot() {
    let service = PersistentSessionService(
      probe: { .ready(version: "protocol 9") })
    func environment(_ runCommand: String?) -> [String: String] {
      Dictionary(
        uniqueKeysWithValues: service.launchEnvironment(
          sessionID: UUID(), workingDirectory: NSTemporaryDirectory(), runCommand: runCommand))
    }

    let run = environment("bin/dev")
    XCTAssertEqual(run["WORKROOM_SESSION_COMMAND"], "bin/dev")
    XCTAssertEqual(run["WORKROOM_SESSION_RUN"], "1")
    let shell = environment(nil)
    XCTAssertEqual(shell["WORKROOM_SESSION_COMMAND"], "")
    XCTAssertNil(shell["WORKROOM_SESSION_RUN"])
  }

  @MainActor
  func testAnUnresolvableSessionRefusesOnBothSidesAtOnce() {
    let service = PersistentSessionService(
      probe: { .unhealthy(reason: "exited 127") })
    let sessionID = UUID()

    XCTAssertNil(service.attachCommand(forSession: sessionID))
    XCTAssertTrue(
      service.launchEnvironment(sessionID: sessionID, workingDirectory: NSTemporaryDirectory())
        .isEmpty,
      "a nil command beside a populated environment is a pane that dies rather than degrades")
  }

  @MainActor
  func testADaemonOwnedSessionIsRefusedInTheAttachItself() {
    let service = PersistentSessionService(
      probe: { .ready(version: "protocol 1") },
      ownership: { _ in
        XCTFail("the attach itself checks for a missing session")
        return .notOwned
      })
    let sessionID = UUID()
    XCTAssertEqual(
      service.attachCommand(forSession: sessionID, restored: true)?.hasSuffix(
        " attach --no-create"),
      true,
      "a restored id the daemon lost would be CREATED as a new session on attach")
    XCTAssertEqual(
      service.attachCommand(forSession: sessionID)?.hasSuffix(" attach"), true,
      "a new pane's id has never existed, so its attach must create it")
  }

  @MainActor
  func testARestoredSessionTheDaemonLostIsToldItWasReplaced() {
    func replaced(_ daemon: SessionOwnership, restored: Bool = true) -> Bool {
      let service = PersistentSessionService(
        probe: { .ready(version: "protocol 1") }, ownership: { _ in daemon })
      return service.willReplaceRestoredSession(UUID(), wasRestored: restored)
    }
    XCTAssertFalse(replaced(.owned), "a live session is reattached, not replaced")
    XCTAssertTrue(replaced(.notOwned), "after a reboot no daemon holds it")
    XCTAssertTrue(replaced(.unreachable), "a daemon that cannot answer most likely died with it")
    XCTAssertFalse(replaced(.notOwned, restored: false), "a new pane's id has never existed")
  }
}
