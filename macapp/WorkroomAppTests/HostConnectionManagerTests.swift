import DaemonConnection
import Foundation
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

final class HostConnectionManagerTests: XCTestCase {
  func testDisconnectDuringStatusIsUnavailableNotMissingRepository() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    try router.register(.init(location: root, sharedLocation: root))
    let connection = ConnectionFixture(delayStatus: true)
    let lease = try await manager.connect(host: root.host) { connection }
    let pending = Task { await WorkingStatusResolver(router: router).resolve(location: root) }
    try await connection.statusStarted.arrived()
    await manager.disconnect(lease)
    let status = try await withTimeout(seconds: 2) { await pending.value }
    XCTAssertNil(status.dirty)
    XCTAssertEqual(status.failure, .unavailable)
    XCTAssertEqual(
      String(describing: HostConnectionError.connectionLost),
      HostConnectionError.connectionLost.localizedDescription)
    await connection.statusRelease.open()
  }

  func testAlreadyCancelledCallerCannotReplaceConnectionOrStartOperation() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    let lease = try await manager.connect(host: host) { ConnectionFixture() }
    let release = ConnectionSignal()
    let cancelled = Task {
      await release.wait()
      do {
        _ = try await manager.connect(host: host) {
          XCTFail("cancelled caller started handshake")
          return ConnectionFixture()
        }
        XCTFail("cancelled connect succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      do {
        _ = try await manager.perform(on: lease) {
          XCTFail("cancelled caller invoked provider")
          return 1
        }
        XCTFail("cancelled operation succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
    cancelled.cancel()
    await release.open()
    await cancelled.value
    let state = await manager.snapshot(for: host)
    XCTAssertEqual(state.lease, lease)
    XCTAssertEqual(state.status, .connected)
    await manager.disconnect(lease)
  }

  func testServiceWithWrongContextCannotCrossHostBoundary() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    let wrong = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    for location in [root, wrong] {
      try router.register(.init(location: location, sharedLocation: location))
    }
    let wrongContext = try router.registeredContext(for: wrong)
    let connection = ConnectionFixture(readerContext: wrongContext)
    let lease = try await manager.connect(host: root.host) { connection }
    do {
      _ = try await router.reader(for: root)
      XCTFail("accepted another host's reader")
    } catch { XCTAssertEqual(error as? HostConnectionError, .mismatchedContext) }
    do {
      _ = try await router.writer(for: root)
      XCTFail("accepted another host's supporting reader")
    } catch { XCTAssertEqual(error as? HostConnectionError, .mismatchedContext) }
    await manager.disconnect(lease)
  }

  func testCancelledWriteReportsUnknownOutcomeAndDoesNotDisconnectOtherCallers() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    try router.register(.init(location: root, sharedLocation: root))
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: root.host) { connection }
    let writer = try await router.writer(for: root)
    let write = Task {
      await writer.commit(request: .init(message: "test", files: [], mode: .commit))
    }
    try await connection.writeStarted.arrived()
    write.cancel()
    let result = try await withTimeout(seconds: 2) { await write.value }
    guard case .failed(.other(let detail)) = result else {
      return XCTFail("cancelled write succeeded")
    }
    XCTAssertTrue(detail.contains("may have completed"))
    let content = try await writer.reader.fileContent(rev: "HEAD", path: "file")
    XCTAssertEqual(content, "fixture")
    await connection.writeRelease.open()
    try await connection.writeFinished.arrived()
    let count = await connection.commits.value
    XCTAssertEqual(count, 1)
    await manager.disconnect(lease)
  }

  func testDisconnectFailsPendingWorkBeforeItCompletesAndNeverReplays() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: host) { connection }
    let started = ConnectionSignal()
    let release = ConnectionSignal()
    let finished = ConnectionSignal()
    let pending = Task {
      try await manager.perform(on: lease) {
        await started.open()
        await release.wait()  // Intentionally ignores cancellation, like an accepted remote write.
        await finished.open()
        return "old result"
      }
    }
    try await started.arrived()
    await manager.disconnect(lease)
    do {
      _ = try await withTimeout(seconds: 2) { try await pending.value }
      XCTFail("disconnected operation succeeded")
    } catch { XCTAssertEqual(error as? HostConnectionError, .connectionLost) }
    let replacement = ConnectionFixture()
    let next = try await manager.connect(host: host) { replacement }
    XCTAssertNotEqual(lease, next)
    await release.open()
    try await finished.arrived()
    await manager.disconnect(lease)  // Late transport loss from the old generation.
    let state = await manager.snapshot(for: host)
    XCTAssertEqual(state.lease, next)
    XCTAssertEqual(state.status, .connected)
    do {
      _ = try await manager.perform(on: lease) {
        XCTFail("replayed old work")
        return 0
      }
      XCTFail("accepted stale lease")
    } catch { XCTAssertEqual(error as? HostConnectionError, .staleGeneration) }
    try await connection.closed.arrived()
    await manager.disconnect(next)
  }

  func testCancellationOnlyCancelsItsWaiterAndConnectionRemainsUsable() async throws {
    let manager = HostConnectionManager()
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: .local) { connection }
    let started = ConnectionSignal()
    let release = ConnectionSignal()
    let pending = Task {
      try await manager.perform(on: lease) {
        await started.open()
        await release.wait()
        return 1
      }
    }
    try await started.arrived()
    pending.cancel()
    do {
      _ = try await withTimeout(seconds: 2) { try await pending.value }
      XCTFail("cancelled waiter succeeded")
    } catch { XCTAssertTrue(error is CancellationError) }
    let result = try await manager.perform(on: lease) { 2 }
    XCTAssertEqual(result, 2)
    await release.open()
    await manager.disconnect(lease)
  }

  /// Value: protects=a remote pane's close reaches its host's daemon over the open connection and never opens one (#283); fails_when=endSession connects or drops the session id; why_new=no manager test covers endSession; seam=none
  func testEndSessionRidesTheOpenConnectionAndNeverConnects() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    let session = UUID()
    do {
      _ = try await manager.endSession(session, on: host)
      XCTFail("ended a session on a host nothing connected to")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(host)) }
    let idle = await manager.snapshot(for: host)
    XCTAssertEqual(idle.status, .disconnected, "ending a session never connects")

    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: host) { connection }
    let ended = try await manager.endSession(session, on: host)
    XCTAssertTrue(ended)
    let sessions = await connection.ended.ids
    XCTAssertEqual(sessions, [session])
    await manager.disconnect(lease)
  }

  // Value: protects=after a wake, a host whose link still answers keeps it and its panes, and one
  // that went silent is dropped within the 2 s rather than ssh's minute; fails_when=a silent link
  // is kept, an answering one dropped, or a host with no link reads as answering; why_new=new
  // behaviour; seam=none
  func testOnlyALinkThatDoesNotAnswerIsDropped() async throws {
    let manager = HostConnectionManager()
    let unconnected = HostID.remote(UUID())
    let answered = await manager.dropUnlessAnswering(unconnected, within: 0.2)
    XCTAssertFalse(answered, "a host with no link read as answering")

    let host = HostID.remote(UUID())
    let lease = try await manager.connect(host: host) { ConnectionFixture() }
    let kept = await manager.dropUnlessAnswering(host, within: 0.2)
    XCTAssertTrue(kept)
    let up = await manager.snapshot(for: host)
    XCTAssertEqual(up.lease, lease, "an answering link was replaced")
    XCTAssertEqual(up.status, .connected)

    let silent = ConnectionFixture(silent: true)
    _ = try await manager.connect(host: host) { silent }
    let dropped = await manager.dropUnlessAnswering(host, within: 0.2)
    XCTAssertFalse(dropped)
    let down = await manager.snapshot(for: host)
    XCTAssertEqual(down.status, .disconnected, "a silent link was kept")
    try await silent.closed.arrived()

    // A ping that fails got no answer: the link failed under it, or it was never sent.
    let failing = ConnectionFixture(pingFails: true)
    _ = try await manager.connect(host: host) { failing }
    let answeredByFailing = await manager.dropUnlessAnswering(host, within: 0.2)
    XCTAssertFalse(answeredByFailing, "a ping that failed read as an answer")
    let failed = await manager.snapshot(for: host)
    XCTAssertEqual(failed.status, .disconnected, "a link whose ping failed was kept")
    try await failing.closed.arrived()
  }

  // Value: protects=panes a wake check just reattached are not reattached again by a second check
  // while their attach is reconnecting the host; fails_when=a connecting host reads as silent, or
  // the check cancels the connect under way; why_new=new behaviour; seam=none
  func testAConnectingHostCountsAsAnsweringAndKeepsItsConnect() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    let started = ConnectionSignal()
    let release = ConnectionSignal()
    let pending = Task {
      try await manager.connect(host: host) {
        await started.open()
        await release.wait()
        return ConnectionFixture()
      }
    }
    try await started.arrived()
    let answered = await manager.dropUnlessAnswering(host, within: 0.2)
    XCTAssertTrue(answered, "a host that is connecting read as silent")
    await release.open()
    let lease = try await withTimeout(seconds: 2) { try await pending.value }
    let state = await manager.snapshot(for: host)
    XCTAssertEqual(state.lease, lease, "the check cancelled the connect under way")
    XCTAssertEqual(state.status, .connected)
    await manager.disconnect(lease)
  }

  // Value: protects=a remote host's daemon closing the app's service stream only once the Mac
  // has really gone (ADR 0075): the app says it pings and then pings well inside the daemon's 60 s
  // deadline; fails_when=a remote stream is never announced or pinged, or pinging goes on after
  // the link is dropped; why_new=new behaviour; seam=none
  func testARemoteServiceStreamIsAnnouncedAndPingedUntilItIsDropped() async throws {
    XCTAssertEqual(HostConnectionManager.pingInterval, .seconds(15), "ADR 0075's interval")
    let manager = HostConnectionManager(pingInterval: .milliseconds(40))
    let host = HostID.remote(UUID())
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: host) { connection }
    try await connection.pinged(atLeast: 3)
    let announced = await connection.announcements.value
    XCTAssertEqual(announced, 1, "a remote stream was not announced exactly once")

    await manager.disconnect(lease)
    try await Task.sleep(for: .milliseconds(80))
    let before = await connection.pings.value
    try await Task.sleep(for: .milliseconds(200))
    let after = await connection.pings.value
    XCTAssertEqual(after, before, "a dropped link was still pinged")
  }

  // Value: protects=App Nap never delays a remote stream's 15 s ping past its daemon's 60 s
  // deadline (review #10): an activity that allows idle system sleep is held while any remote
  // stream pings, once however many do, and let go when the last is dropped; fails_when=a remote
  // stream pings with no activity held, a second stream begins another, a local one begins one,
  // or the activity outlives the last remote stream; why_new=new behaviour; seam=the manager's
  // activity seam
  func testAnActivityIsHeldWhileAnyRemoteStreamPings() async throws {
    final class Activities: @unchecked Sendable {
      private let lock = NSLock()
      private var began = 0
      private var ended: [ObjectIdentifier] = []
      private var tokens: [ObjectIdentifier] = []
      var counts: (began: Int, ended: Int, matched: Bool) {
        lock.withLock { (began, ended.count, Set(ended).isSubset(of: Set(tokens))) }
      }
      func begin() -> any NSObjectProtocol {
        let token = NSObject()
        lock.withLock {
          began += 1
          tokens.append(ObjectIdentifier(token))
        }
        return token
      }
      func end(_ token: any NSObjectProtocol) {
        lock.withLock { ended.append(ObjectIdentifier(token as AnyObject)) }
      }
    }
    let activities = Activities()
    let manager = HostConnectionManager(
      pingInterval: .milliseconds(40),
      pingActivity: .init(begin: { activities.begin() }, end: { activities.end($0) }))
    let local = try await manager.connect(host: .local) { ConnectionFixture() }
    XCTAssertEqual(activities.counts.began, 0, "a local stream began an activity")

    let first = try await manager.connect(host: .remote(UUID())) { ConnectionFixture() }
    let second = try await manager.connect(host: .remote(UUID())) { ConnectionFixture() }
    XCTAssertEqual(activities.counts.began, 1)
    XCTAssertEqual(activities.counts.ended, 0)

    await manager.disconnect(first)
    XCTAssertEqual(activities.counts.ended, 0, "let go while a remote stream still pings")
    await manager.disconnect(second)
    XCTAssertEqual(activities.counts.ended, 1)
    XCTAssertTrue(activities.counts.matched)
    await manager.disconnect(local)
    XCTAssertEqual(activities.counts.began, 1)
    XCTAssertEqual(
      HostConnectionManager.PingActivity.options,
      [.userInitiatedAllowingIdleSystemSleep, .latencyCritical])
  }

  // Value: protects=ADR 0075's rule that no local connection gets the daemon's deadline, so this
  // Mac's own daemon never closes the app's stream; fails_when=a local stream is announced or
  // pinged; why_new=new behaviour; seam=none
  func testALocalServiceStreamIsNeverAnnouncedOrPinged() async throws {
    let manager = HostConnectionManager(pingInterval: .milliseconds(40))
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: .local) { connection }
    try await Task.sleep(for: .milliseconds(300))
    let pinged = await connection.pings.value
    let announced = await connection.announcements.value
    XCTAssertEqual(pinged, 0, "a local stream was pinged")
    XCTAssertEqual(announced, 0, "a local stream was announced")
    await manager.disconnect(lease)
  }

  // Value: protects=pinging keeping on through a link that stopped answering, so one lost ping
  // never leaves the stream unpinged until the daemon closes it; fails_when=an unanswered ping
  // stalls the pings after it; why_new=new behaviour; seam=none
  func testAnUnansweredPingDoesNotStopThePingsAfterIt() async throws {
    let manager = HostConnectionManager(pingInterval: .milliseconds(40))
    let host = HostID.remote(UUID())
    let connection = ConnectionFixture(silent: true)
    let lease = try await manager.connect(host: host) { connection }
    try await connection.pinged(atLeast: 3)
    await manager.disconnect(lease)
  }

  func testSupersededHandshakeClosesLateConnection() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    let started = ConnectionSignal()
    let release = ConnectionSignal()
    let stale = ConnectionFixture()
    let pending = Task {
      try await manager.connect(host: host) {
        await started.open()
        await release.wait()
        return stale
      }
    }
    try await started.arrived()
    let connection = ConnectionFixture()
    let next = try await manager.connect(host: host) { connection }
    do {
      _ = try await withTimeout(seconds: 2) { try await pending.value }
      XCTFail("superseded handshake succeeded")
    } catch { XCTAssertEqual(error as? HostConnectionError, .staleGeneration) }
    await release.open()
    try await stale.closed.arrived()
    let state = await manager.snapshot(for: host)
    XCTAssertEqual(state.lease, next)
    XCTAssertEqual(state.status, .connected)
    await manager.disconnect(next)
  }

  func testCancelledHandshakeClosesLateConnectionAndFailureCanReconnect() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    let started = ConnectionSignal()
    let release = ConnectionSignal()
    let connection = ConnectionFixture()
    let pending = Task {
      try await manager.connect(host: host) {
        await started.open()
        await release.wait()
        return connection
      }
    }
    try await started.arrived()
    pending.cancel()
    do {
      _ = try await withTimeout(seconds: 2) { try await pending.value }
      XCTFail("cancelled handshake succeeded")
    } catch { XCTAssertTrue(error is CancellationError) }
    await release.open()
    try await connection.closed.arrived()
    do {
      _ = try await manager.connect(host: host) { throw VCSError.io("handshake failed") }
      XCTFail("failed handshake succeeded")
    } catch { XCTAssertTrue(error is VCSError) }
    let failed = await manager.snapshot(for: host)
    XCTAssertEqual(failed.status, .disconnected)
    let lease = try await manager.connect(host: host) { ConnectionFixture() }
    await manager.disconnect(lease)
  }

  func testConnectionEventsLetEveryWindowRefreshAndTransportEndFailsPendingReads() async throws {
    let manager = HostConnectionManager()
    let host = HostID.remote(UUID())
    var first = await manager.updates(for: host).makeAsyncIterator()
    var second = await manager.updates(for: host).makeAsyncIterator()
    let initial = await first.next()
    XCTAssertEqual(initial?.status, .disconnected)
    _ = await second.next()
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: host) { connection }
    let one = await first.next()
    let two = await second.next()
    XCTAssertEqual(one, two)
    XCTAssertEqual(one?.lease, lease)
    XCTAssertEqual(one?.status, .connected)
    let started = ConnectionSignal()
    let release = ConnectionSignal()
    let read = Task {
      try await manager.perform(on: lease) {
        await started.open()
        await release.wait()
        return "late read"
      }
    }
    try await started.arrived()
    connection.loss.finish()
    do {
      _ = try await withTimeout(seconds: 2) { try await read.value }
      XCTFail("transport EOF did not fail read")
    } catch { XCTAssertEqual(error as? HostConnectionError, .connectionLost) }
    let disconnected = await first.next()
    XCTAssertEqual(disconnected?.status, .disconnected)
    let next = try await manager.connect(host: host) { ConnectionFixture() }
    let refreshed = await first.next()
    let slowWindow = await second.next()
    XCTAssertEqual(refreshed?.lease, next)
    XCTAssertEqual(slowWindow, refreshed)
    XCTAssertNotEqual(refreshed?.lease, one?.lease)
    await release.open()
    await manager.disconnect(next)
  }

  func testRoutersShareHostConnectionButSamePathOnOtherHostIsIsolated() async throws {
    let manager = HostConnectionManager()
    let first = RepositoryRouter(connections: manager)
    let second = RepositoryRouter(connections: manager)
    let location = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    let other = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    for router in [first, second] {
      for root in [location, other] {
        try router.register(.init(location: root, sharedLocation: root))
      }
    }
    let connection = ConnectionFixture(marker: "one")
    let lease = try await manager.connect(host: location.host) { connection }
    let separate = try await manager.connect(host: other.host) { ConnectionFixture(marker: "two") }
    let reader = try await first.reader(for: location)
    let writer = try await second.writer(for: location)
    XCTAssertEqual(reader.context, writer.context)
    let firstValue = try await reader.fileContent(rev: "HEAD", path: "file")
    let secondValue = try await writer.reader.fileContent(rev: "HEAD", path: "file")
    XCTAssertEqual(firstValue, "one")
    XCTAssertEqual(secondValue, "one")
    let independent = try await first.reader(for: other)
    await manager.disconnect(lease)
    let otherValue = try await independent.fileContent(rev: "HEAD", path: "file")
    XCTAssertEqual(otherValue, "two")
    do {
      _ = try await second.reader(for: location)
      XCTFail("disconnected router returned service")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(location.host)) }
    let next = try await manager.connect(host: location.host) { ConnectionFixture(marker: "new") }
    do {
      _ = try await reader.log(limit: 1)
      XCTFail("old reader followed reconnect")
    } catch { XCTAssertEqual(error as? HostConnectionError, .staleGeneration) }
    do {
      _ = try await writer.commitPreflight()
      XCTFail("stale preflight became success")
    } catch { XCTAssertEqual(error as? HostConnectionError, .staleGeneration) }
    let oldWrite = await writer.fetch(remote: "origin")
    guard case .failed = oldWrite else { return XCTFail("old writer followed reconnect") }
    let fresh = try await second.reader(for: location)
    let newValue = try await fresh.fileContent(rev: "HEAD", path: "file")
    XCTAssertEqual(newValue, "new")
    await manager.disconnect(next)
    await manager.disconnect(separate)
  }

  func testAcceptedWriteFailsOnLossWithoutRetryingOnReplacement() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let location = try RepositoryLocation.remote(host: UUID(), path: "/repo")
    try router.register(.init(location: location, sharedLocation: location))
    let connection = ConnectionFixture()
    let lease = try await manager.connect(host: location.host) { connection }
    let writer = try await router.writer(for: location)
    let write = Task {
      await writer.commit(request: .init(message: "test", files: [], mode: .commit))
    }
    try await connection.writeStarted.arrived()
    await manager.disconnect(lease)
    let result = try await withTimeout(seconds: 2) { await write.value }
    guard case .failed(.other(let detail)) = result else { return XCTFail("lost write succeeded") }
    XCTAssertTrue(detail.contains("may have completed"))
    let replacement = ConnectionFixture()
    let next = try await manager.connect(host: location.host) { replacement }
    await connection.writeRelease.open()
    try await connection.writeFinished.arrived()
    let oldCount = await connection.commits.value
    let newCount = await replacement.commits.value
    XCTAssertEqual(oldCount, 1)
    XCTAssertEqual(newCount, 0)
    await manager.disconnect(next)
  }
}

private actor ConnectionSignal {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }
  func open() {
    isOpen = true
    let pending = waiters
    waiters = []
    for waiter in pending { waiter.resume() }
  }
  func arrived() async throws {
    try await withTimeout(seconds: 3) { await self.wait() }
  }
}

private actor ConnectionCount {
  private(set) var value = 0
  func increment() { value += 1 }
}

// MARK: - Find in Workroom routing (#904)

// Value: protects=a search is handed out only on the host and context that hold the files, and
// only by a daemon that can search, never natively; fails_when=fileSearcher skips the context
// check, maps another error, or the lease binding goes; why_new=DaemonFileIntegrationTests drives
// one real daemon and can't pose a wrong context, a lease replaced mid-call or a cancelled caller;
// seam=none
extension HostConnectionManagerTests {
  private func remote() throws -> RepositoryLocation {
    try RepositoryLocation.remote(host: UUID(), path: "/repo")
  }

  func testASearchOnAServiceForAnotherContextIsRefused() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try remote()
    let other = try remote()
    try router.register(.init(location: root, sharedLocation: root))
    let stub = SearchStub()
    let lease = try await manager.connect(host: root.host) {
      ConnectionFixture(fileService: { _ in
        stub.provider(context: FileContext(location: other, sharedLocation: nil))
      })
    }
    do {
      _ = try await router.fileSearcher(for: root)
      XCTFail("accepted another host's file service")
    } catch { XCTAssertEqual(error as? HostConnectionError, .mismatchedContext) }
    await manager.disconnect(lease)
  }

  func testADaemonThatCannotSearchIsSearchUnsupportedNotAnotherFailure() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try remote()
    try router.register(.init(location: root, sharedLocation: root))
    let stub = SearchStub()
    // A File service with no `search` (version below 9), then a peer with no File service at all.
    let versions: [@Sendable (FileContext) throws -> FileProviding] = [
      { stub.provider(context: $0, searchable: false) },
      { _ in throw VCSError.backendVersion("Daemon does not support the file service.") },
    ]
    for fileService in versions {
      let lease = try await manager.connect(host: root.host) {
        ConnectionFixture(fileService: fileService)
      }
      do {
        _ = try await router.fileSearcher(for: root)
        XCTFail("handed out a searcher the daemon can't serve")
      } catch { XCTAssertEqual(error as? FileServiceError, .searchUnsupported) }
      await manager.disconnect(lease)
    }
    XCTAssertEqual(stub.searches.count, 0)
  }

  func testAnUnconnectedRemoteHostHasNoSearcher() async throws {
    let router = RepositoryRouter(connections: HostConnectionManager())
    let root = try remote()
    try router.register(.init(location: root, sharedLocation: root))
    do {
      _ = try await router.fileSearcher(for: root)
      XCTFail("searched a host with no connection")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(root.host)) }
  }

  func testALocalSearchNeedsItsDaemonAndAnOldOneIsSearchUnsupported() async throws {
    let local = try await RepositoryLocation.local("/tmp")
    let bare = RepositoryRouter()
    do {
      _ = try await bare.fileSearcher(for: local)
      XCTFail("a router without a local daemon searched natively")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(.local)) }
    let old = RepositoryRouter(localFileSearcher: { _ in
      throw VCSError.backendVersion("Daemon does not support the file service.")
    })
    do {
      _ = try await old.fileSearcher(for: local)
      XCTFail("an old local daemon searched")
    } catch { XCTAssertEqual(error as? FileServiceError, .searchUnsupported) }
    let stub = SearchStub()
    let current = RepositoryRouter(localFileSearcher: { context in
      stub.provider(context: context) as! FileSearching
    })
    let searcher = try await current.fileSearcher(for: local)
    XCTAssertEqual(searcher.context.location, local)
  }

  func testASearchOnAReplacedLeaseFailsWithoutReachingTheDaemon() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try remote()
    try router.register(.init(location: root, sharedLocation: root))
    let stub = SearchStub()
    let lease = try await manager.connect(host: root.host) {
      ConnectionFixture(fileService: { stub.provider(context: $0) })
    }
    let searcher = try await router.fileSearcher(for: root)
    await manager.disconnect(lease)
    do {
      _ = try await searcher.search(FileSearchQuery(text: "x"), onEvent: { _ in })
      XCTFail("searched on a lease that ended")
    } catch { XCTAssertFalse(error is FileServiceError) }
    XCTAssertEqual(stub.searches.count, 0)
  }

  func testASearchStartedByACancelledCallerIsCancelledOnTheDaemon() async throws {
    let manager = HostConnectionManager()
    let router = RepositoryRouter(connections: manager)
    let root = try remote()
    try router.register(.init(location: root, sharedLocation: root))
    let stub = SearchStub(holdsStart: true)
    let lease = try await manager.connect(host: root.host) {
      ConnectionFixture(fileService: { stub.provider(context: $0) })
    }
    let searcher = try await router.fileSearcher(for: root)
    let search = Task { try await searcher.search(FileSearchQuery(text: "x"), onEvent: { _ in }) }
    try await stub.started.arrived()
    search.cancel()
    await stub.release.open()
    do {
      _ = try await withTimeout(seconds: 2) { try await search.value }
      XCTFail("a cancelled search handed its handle to nobody")
    } catch { XCTAssertTrue(error is CancellationError) }
    try await stub.didCancel.arrived()
    XCTAssertEqual(stub.cancelled, 1)

    // The same lease can still deliver a handle. Only its owner should cancel it.
    let next = try await searcher.search(FileSearchQuery(text: "next"), onEvent: { _ in })
    XCTAssertEqual(stub.cancelled, 1)
    await next.cancel()
    XCTAssertEqual(stub.cancelled, 2)
    await manager.disconnect(lease)
  }

  func testWatchReturningAfterDisconnectIsUnsubscribed() async throws {
    let manager = HostConnectionManager()
    let root = try remote()
    let stub = SearchStub(holdsStart: true)
    let lease = try await manager.connect(host: root.host) {
      ConnectionFixture(fileService: { stub.provider(context: $0) })
    }
    let files = try await manager.files(context: FileContext(location: root, sharedLocation: nil))
    let watch = Task { try await files.watch(root: root.path, onEvent: { _ in }) }
    try await stub.started.arrived()
    await manager.disconnect(lease)
    await stub.release.open()
    do {
      _ = try await watch.value
      XCTFail("returned a watch on a disconnected lease")
    } catch { XCTAssertEqual(error as? HostConnectionError, .connectionLost) }
    try await stub.didCancel.arrived()
    XCTAssertEqual(stub.cancelled, 1)
  }
}

/// A File service for the routing tests above that records what reaches it. Not a daemon: the real
/// one is driven by `DaemonFileIntegrationTests`.
private final class SearchStub: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [FileSearchQuery] = []
  private var cancels = 0
  let holdsStart: Bool
  let started = ConnectionSignal()
  let didCancel = ConnectionSignal()
  let release = ConnectionSignal()

  init(holdsStart: Bool = false) { self.holdsStart = holdsStart }

  var searches: [FileSearchQuery] { lock.withLock { recorded } }
  var cancelled: Int { lock.withLock { cancels } }

  func record(_ query: FileSearchQuery) { lock.withLock { recorded.append(query) } }
  func holdIfRequested() async {
    guard holdsStart else { return }
    await started.open()
    await release.wait()
  }

  func countCancel() async {
    lock.withLock { cancels += 1 }
    await didCancel.open()
  }

  func provider(context: FileContext, searchable: Bool = true) -> FileProviding {
    searchable
      ? SearchableFiles(context: context, stub: self)
      : PlainFiles(context: context)
  }
}

private struct PlainFiles: FileProviding {
  let context: FileContext
  func list() async throws -> CommandResult { throw VCSError.io("unused") }
  func listIgnored() async throws -> CommandResult { throw VCSError.io("unused") }
  func listDirectory(path: String) async throws -> [FileDirectoryEntry] { [] }
  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    throw VCSError.io("unused")
  }
  func readConfigs(paths: [String]) async throws -> [Data?] { [] }
  func resolve(path: String) async throws -> String { path }
  func stat(path: String) async throws -> FileStat { .missing }
  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  { nil }
}

private struct SearchableFiles: FileProviding, FileSearching {
  let context: FileContext
  let stub: SearchStub
  private var plain: PlainFiles { PlainFiles(context: context) }
  func list() async throws -> CommandResult { try await plain.list() }
  func listIgnored() async throws -> CommandResult { try await plain.listIgnored() }
  func listDirectory(path: String) async throws -> [FileDirectoryEntry] { [] }
  func read(path: String, symlinks: FileSymlinkPolicy, maxBytes: Int) async throws -> Data {
    try await plain.read(path: path, symlinks: symlinks, maxBytes: maxBytes)
  }
  func readConfigs(paths: [String]) async throws -> [Data?] { [] }
  func resolve(path: String) async throws -> String { path }
  func stat(path: String) async throws -> FileStat { .missing }
  func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void) async throws
    -> FileWatchHandle?
  {
    await stub.holdIfRequested()
    return FileWatchHandle { await stub.countCancel() }
  }

  func search(
    _ query: FileSearchQuery, onEvent: @escaping @Sendable (FileSearchEvent) -> Void
  ) async throws -> FileSearchHandle {
    stub.record(query)
    await stub.holdIfRequested()
    return FileSearchHandle { await stub.countCancel() }
  }
}

private actor EndedSessions {
  private(set) var ids: [UUID] = []
  func record(_ id: UUID) { ids.append(id) }
}

private final class ConnectionFixture: HostServiceConnection, Sendable {
  let disconnection: AsyncStream<Void>
  let loss: AsyncStream<Void>.Continuation
  let closed = ConnectionSignal()
  let writeStarted = ConnectionSignal()
  let writeRelease = ConnectionSignal()
  let writeFinished = ConnectionSignal()
  let statusStarted = ConnectionSignal()
  let statusRelease = ConnectionSignal()
  let commits = ConnectionCount()
  let ended = EndedSessions()
  let marker: String
  let readerContext: RepositoryContext?
  /// What `files(context:)` answers; nil keeps the protocol's "no file service".
  let fileService: (@Sendable (FileContext) throws -> FileProviding)?
  let delayStatus: Bool
  /// A link that went dead without the transport noticing: a ping is never answered.
  let silent: Bool
  /// A link that fails under a ping, as one that ends mid-ping does.
  let pingFails: Bool
  let silence = ConnectionSignal()
  /// Pings asked, answered or not, and announcements that this connection pings.
  let pings = ConnectionCount()
  let announcements = ConnectionCount()

  init(
    marker: String = "fixture", readerContext: RepositoryContext? = nil, delayStatus: Bool = false,
    silent: Bool = false, pingFails: Bool = false,
    fileService: (@Sendable (FileContext) throws -> FileProviding)? = nil
  ) {
    self.fileService = fileService
    self.pingFails = pingFails
    self.marker = marker
    self.readerContext = readerContext
    self.delayStatus = delayStatus
    self.silent = silent
    (disconnection, loss) = AsyncStream<Void>.makeStream()
  }
  func ping() async throws {
    await pings.increment()
    if silent { await silence.wait() }
    if pingFails { throw HostConnectionError.connectionLost }
  }
  func reader(context: RepositoryContext) throws -> VCSProviding {
    ConnectionReader(context: readerContext ?? context, marker: marker, connection: self)
  }
  func files(context: FileContext) throws -> FileProviding {
    guard let fileService else {
      throw HostConnectionError.serviceUnavailable("Host has no file service.")
    }
    return try fileService(context)
  }
  func writer(context: RepositoryContext, reader: VCSProviding) throws -> VCSWriting {
    ConnectionWriter(context: context, reader: reader, connection: self)
  }
  func endSession(_ session: UUID) async throws -> Bool {
    await ended.record(session)
    return true
  }
  func announcePinging() async throws { await announcements.increment() }
  func close() async { await closed.open() }

  /// Waits, up to 3 s, for `count` pings to have been asked.
  func pinged(atLeast count: Int) async throws {
    let deadline = Date().addingTimeInterval(3)
    while true {
      let pinged = await pings.value
      if pinged >= count { return }
      guard Date() < deadline else { return XCTFail("only \(pinged) of \(count) pings") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}

private struct ConnectionReader: VCSProviding {
  let context: RepositoryContext
  let marker: String
  let connection: ConnectionFixture
  func log(limit: Int) async throws -> VCSHistoryPage { .init(commits: [], reachedEnd: true) }
  func changeset(commitID: String) async throws -> VCSChangeset { throw VCSError.io("unused") }
  func fileDiff(commitID: String, path: String) async throws -> String { marker }
  func workingFileDiff(path: String) async throws -> String { marker }
  func fileContent(rev: String, path: String) async throws -> String? { marker }
  func commitParentFileContent(commitID: String, path: String) async throws -> String? { marker }
  func workingBaseFileContent(path: String) async throws -> String? {
    marker
  }
  func workingStatus() async throws -> WorkroomStatus {
    if connection.delayStatus {
      await connection.statusStarted.open()
      await connection.statusRelease.wait()
    }
    return .init(dirty: false)
  }
  func currentRef() async throws -> VCSRef { .none }
}

private struct ConnectionWriter: VCSWriting {
  let context: RepositoryContext
  let reader: VCSProviding
  let connection: ConnectionFixture
  func remoteState() async -> VCSRemoteResolution { .absent }
  func fetch(remote: String) async -> VCSRemoteActionResult { .ok(summary: "fetched") }
  func push(current: VCSRef, remote: String, setUpstream: Bool) async -> VCSRemoteActionResult {
    .ok(summary: "pushed")
  }
  func pullRebase(current: VCSRef, remote: String, tracking: VCSTracking?) async
    -> VCSRemoteActionResult
  { .ok(summary: "pulled") }
  func abortRebase() async -> VCSRemoteActionResult { .ok(summary: "aborted") }
  func commit(request: VCSCommitRequest) async -> VCSCommitResult {
    await connection.commits.increment()
    await connection.writeStarted.open()
    await connection.writeRelease.wait()
    await connection.writeFinished.open()
    return .ok(summary: "committed", revision: "new")
  }
  func stagedContentAtRisk(files: [ChangedFile]) async throws -> [String] { [] }
  func commitPreflight() async throws -> VCSCommitPreflight { throw VCSError.io("unused") }
}
