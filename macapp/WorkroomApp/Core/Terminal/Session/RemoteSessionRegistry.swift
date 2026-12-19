import DaemonConnection
import Foundation
import HostDrivers
import WorkroomDomain
import WorkroomVCS
import WorkroomWire
import os

/// A registered session belongs to its host until forgotten or acknowledged as ended.
@MainActor
final class RemoteSessionRegistry {
  private let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  private var remoteSessions: [UUID: RemoteSession] = [:]
  /// Remote sessions a pane has attached to, which its ssh holds open (#356), by the pane that
  /// attached: each pane clears only its own mark, so one freed late cannot clear a live pane's of
  /// the same session. A pane registers its session when it is made, but a restored one spawns
  /// nothing until it enters a window, so a registration alone says nothing about the host.
  private var attachedRemote: [UUID: Set<UUID>] = [:]
  /// Remote sessions a pane here let go of for another (an Active tab swap), and no pane has
  /// attached to since (#584): their host can go on counting the old ssh as attached until it
  /// notices it gone, and only these are offered as detached meanwhile (`DetachedSessionList`),
  /// for `releaseDrain` from when (`now`) they were let go.
  private var releasedRemote: [UUID: Double] = [:]
  /// Remote sessions whose pane closed but whose host did not end them (#293). Each is tried again
  /// once per connection to its host (`retryWhenReconnected`), so a host that refuses for good is
  /// not asked in a loop.
  private var unendedRemote: Set<UUID> = []
  /// The connection (`Lease.generation`) each unended session was last tried on.
  private var unendedTriedOn: [UUID: UUID] = [:]
  /// One watch per host with unended sessions, on its service connection's updates.
  private var unendedWatches: [HostID: Task<Void, Never>] = [:]

  private struct RemoteSession {
    let host: HostID
    let driver: any HostTerminalDriver
    let workingDirectory: String
    /// What its attach tells the host's daemon about it (#255).
    var metadata: [(key: String, value: String)] = []
    /// A run session's command (#522), which its host's daemon runs under the run supervisor.
    var runCommand: String? = nil
  }

  private let now: () -> Double
  /// Ends a session on its host (#283), connecting to the host first if need be. Throws when the
  /// host cannot be reached; false when its daemon did not acknowledge the kill.
  private let endRemote: (UUID, HostID) async throws -> Bool
  /// A host's service connection as it changes (`HostConnectionManager.updates(for:)`), which a
  /// closed pane's unended session waits on to be ended again (#293).
  private let hostUpdates: (HostID) async -> AsyncStream<HostConnectionManager.Snapshot>
  /// What a remote pane says while it waits on its host (`HostReachability.waitingNotice`); a
  /// test's own answer in place of it.
  var waitingNotice: (HostID) -> String? = {
    RemoteHosts.shared.reachability.waitingNotice(for: $0)
  }

  init() {
    self.now = { ProcessInfo.processInfo.systemUptime }
    self.endRemote = { session, host in
      // The container runtime the host is on, Docker's or Apple's, isn't on this Mac (#253, #309),
      // so there is no host for the session to be running on, and nothing to stop.
      // Reported as ended, rather than as a close that left something running. "No runtime" is no
      // runtime CLI where the app looks for one, which a helper still running behind a moved CLI
      // would defeat. Off the main actor: it looks at the file system.
      let noRuntime = await Task.detached {
        RemoteHosts.shared.registry.runtimeIsMissing(for: host)
      }.value
      if noRuntime { return true }
      // A click: a box asleep is woken to end the session (#356).
      try await RemoteHosts.shared.reachability.ensureConnected(host, wake: true)
      return try await HostConnectionManager.shared.endSession(session, on: host)
    }
    self.hostUpdates = { await HostConnectionManager.shared.updates(for: $0) }
  }

  /// Tests can substitute the clock, host connection and kill reply.
  init(
    now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
    endRemote: @escaping (UUID, HostID) async throws -> Bool = { _, _ in false },
    hostUpdates: @escaping (HostID) async -> AsyncStream<HostConnectionManager.Snapshot> = {
      _ in AsyncStream { $0.finish() }
    }
  ) {
    self.now = now
    self.endRemote = endRemote
    self.hostUpdates = hostUpdates
  }

  /// Points `sessionID` at `host`: its pane attaches there, through `driver`, starting in
  /// `workingDirectory` (a path on that host) if the session is new.
  func registerRemoteSession(
    _ sessionID: UUID, on host: HostID, via driver: any HostTerminalDriver,
    workingDirectory: String, metadata: [(key: String, value: String)] = [],
    runCommand: String? = nil
  ) {
    // A pane holds it again, so it is no longer a closed pane's to end.
    dropUnended(sessionID)
    remoteSessions[sessionID] = RemoteSession(
      host: host, driver: driver, workingDirectory: workingDirectory, metadata: metadata,
      runCommand: runCommand)
  }

  func isRemote(_ sessionID: UUID) -> Bool { remoteSessions[sessionID] != nil }
  /// Whether a remote session's ssh leaves this Mac, so a network change can break it: not a
  /// container's, which is loopback.
  func remoteLinkCrossesNetwork(_ sessionID: UUID) -> Bool {
    remoteSessions[sessionID]?.driver.linkCrossesNetwork ?? false
  }

  /// Drops a remote session's registration without asking its host anything: for a pane whose
  /// workroom is being deleted, whose host goes with it (#283).
  func forgetRemoteSession(_ sessionID: UUID) {
    dropUnended(sessionID)
    remoteSessions.removeValue(forKey: sessionID)
    attachedRemote.removeValue(forKey: sessionID)
    releasedRemote.removeValue(forKey: sessionID)
  }

  /// The host a remote session's pane attaches to, or nil for a local session.
  func remoteHost(of sessionID: UUID) -> HostID? { remoteSessions[sessionID]?.host }

  /// The folder on its host a remote session's pane was registered to start in.
  func remoteWorkingDirectory(of sessionID: UUID) -> String? {
    remoteSessions[sessionID]?.workingDirectory
  }

  /// `pane`'s ssh to `sessionID` ended: its surface was freed or its process exited (#356). A
  /// window closing does both without ending the session, so this, not `endSession`, is what
  /// stops a pane counting as attached to its host. A reconnect attaches it again (`attachCommand`).
  func paneDetached(_ sessionID: UUID, by pane: UUID) {
    attachedRemote[sessionID]?.remove(pane)
    if attachedRemote[sessionID]?.isEmpty == true { attachedRemote[sessionID] = nil }
  }

  /// `pane`'s ssh ended, whichever session it attached to: a pane attaches to one at a time.
  func paneDetached(by pane: UUID) {
    for sessionID in attachedRemote.keys { paneDetached(sessionID, by: pane) }
  }

  /// Whether a pane has attached to a session on `host` (#356).
  func hasAttachedPane(on host: HostID) -> Bool {
    attachedRemote.keys.contains { remoteSessions[$0]?.host == host }
  }

  /// Whether a pane on this Mac, in any window, has attached to remote `sessionID` and not let it
  /// go since (#356, #584).
  func hasAttachedPane(to sessionID: UUID) -> Bool { attachedRemote[sessionID] != nil }

  /// A pane here let remote `sessionID` go for another session (an Active tab swap). Nothing for a
  /// local session, whose old attach this Mac ends itself.
  func sessionReleased(_ sessionID: UUID) {
    guard remoteSessions[sessionID] != nil else { return }
    releasedRemote[sessionID] = now()
  }

  /// How long, in seconds, a session let go here is taken to be draining its old ssh: the pane's
  /// ssh is killed with its surface, and over a live link its host's channel closes within a
  /// second or two. Longer than the list's re-reads after a swap (`refreshAfterReleasing`, 3 s),
  /// so a slow drain still lists; short enough that another Mac attaching later is not taken for
  /// this Mac's leftover for long, and never at Stop, which ends nothing attached.
  static let releaseDrain: Double = 5

  /// Whether a pane here let remote `sessionID` go within `releaseDrain` and none has attached to
  /// it since. One whose window has passed is forgotten.
  func wasReleasedHere(_ sessionID: UUID) -> Bool {
    guard let at = releasedRemote[sessionID] else { return false }
    guard now() - at < Self.releaseDrain else {
      releasedRemote.removeValue(forKey: sessionID)
      return false
    }
    return true
  }

  /// Whether a remote session's last attach was refused by its host for good (#241).
  func remoteHostRefusedLastAttach(_ sessionID: UUID) -> Bool {
    guard let remote = remoteSessions[sessionID] else { return false }
    return remote.driver.hostRefusedLastAttach(of: sessionID, on: remote.host)
  }

  /// Whether a remote session's host is one its provider says is gone (`GoneHosts`, #629).
  func remoteHostIsGone(_ sessionID: UUID) -> Bool {
    guard let remote = remoteSessions[sessionID], case .remote(let id) = remote.host else {
      return false
    }
    return GoneHosts.shared.contains(id)
  }

  /// How a remote session's last attach ended: a lost link (ssh's 255) is what a pane answers by
  /// attaching again (#241, #392). `.finished` for a session that is not remote.
  func remoteLastAttach(_ sessionID: UUID) -> LastAttach {
    guard let remote = remoteSessions[sessionID] else { return .finished }
    return remote.driver.lastAttach(of: sessionID, on: remote.host)
  }

  /// Nil means unregistered. Driver failures return a remote notice, never a local shell.
  func attach(
    forSession sessionID: UUID, restored: Bool, by pane: UUID?, resume: @autoclosure () -> Bool
  ) -> PersistentSessionService.PaneAttach? {
    guard let remote = remoteSessions[sessionID] else { return nil }
    // A pane here holds it again, however its attach goes: no longer one this Mac let go.
    if pane != nil { releasedRemote.removeValue(forKey: sessionID) }
    do {
      let command = try remote.driver.attachCommand(
        to: remote.host, session: sessionID, workingDirectory: remote.workingDirectory,
        restored: restored,
        metadata: remote.metadata + ProgramResume.sessionMetadata(isOn: resume()),
        runCommand: remote.runCommand)
      guard let pane else { return .init(command: command, reachesSession: true) }
      attachedRemote[sessionID, default: []].insert(pane)
      // A pane attaching connects a host with no service connection, so its badge is heard and a
      // container workroom's git credential relay, which rides that connection, is there for the
      // pane's `git push`. It is an ordinary attempt, which keeps the retry window, so a pane
      // retrying its ssh against a host that is down does not retry the service too.
      let host = remote.host
      Task {
        // Only while a pane is still attached: one that exited or closed meanwhile is not.
        guard self.hasAttachedPane(on: host) else { return }
        try? await RemoteHosts.shared.reachability.ensureConnected(host)
      }
      // A host whose daemon is too old for this attach, which the app couldn't update yet: the
      // pane says so when its attach drops, rather than that the host can't be reached.
      if let notice = waitingNotice(host) {
        return .init(
          command: SSHTransport.withRetryNotice(notice, command), reachesSession: true)
      }
      return .init(command: command, reachesSession: true)
    } catch {
      logger.error(
        "no attach command for remote session \(sessionID.uuidString, privacy: .public): \(error)"
      )
      // Not nil: nil opens a plain shell, which for this pane would run on the Mac while it
      // reads as the remote workroom's. A pane that says why it could not reach the host is
      // honest; one on the wrong machine is not.
      let notice = "Could not reach this terminal's host: \(error.localizedDescription)"
      return .init(
        command: "/bin/sh -c "
          + SSHTransport.shellQuoted(
            "printf '%s\\n' " + SSHTransport.shellQuoted(notice)),
        reachesSession: false)
    }
  }

  /// At most this many remote kills in flight per host (#283). Closing a workroom closes every pane
  /// at once, and that many kills together would fill the host connection's 32 request slots and
  /// be refused unsent. Bounded rather than one at a time: the host's daemon ends each on a thread
  /// of its own, and one kill whose reply never comes must not hold up every close behind it.
  static let remoteKillsPerHost = 8
  private var remoteKillsInFlight: [HostID: Int] = [:]
  /// Kills waiting for one of their host's slots, in the order they asked.
  private var remoteKillWaiters: [HostID: [CheckedContinuation<Void, Never>]] = [:]

  private func endOnItsHostInTurn(_ sessionID: UUID, on host: HostID) async throws -> Bool {
    if remoteKillsInFlight[host, default: 0] < Self.remoteKillsPerHost {
      remoteKillsInFlight[host, default: 0] += 1
    } else {
      // The slot is handed over by `releaseRemoteKillSlot`, so the count is already ours.
      await withCheckedContinuation { remoteKillWaiters[host, default: []].append($0) }
    }
    defer { releaseRemoteKillSlot(on: host) }
    return try await endRemote(sessionID, host)
  }

  private func releaseRemoteKillSlot(on host: HostID) {
    if var waiting = remoteKillWaiters[host], !waiting.isEmpty {
      let next = waiting.removeFirst()
      remoteKillWaiters[host] = waiting.isEmpty ? nil : waiting
      next.resume()
      return
    }
    remoteKillsInFlight[host, default: 1] -= 1
    if remoteKillsInFlight[host] == 0 { remoteKillsInFlight.removeValue(forKey: host) }
  }

  func signalRun(sessionID: UUID, _ signal: RunSignal, on host: HostID) async
    -> PersistentSessionService.RunSignalOutcome
  {
    // A restart is the user asking for the run to go, so a stopped container is started for it
    // (`docs/remote-host-states.md`). A stop or a quit's stop never starts one just to stop a run
    // that isn't going.
    if signal == .restart { RemoteHosts.shared.reachability.activate(host) }
    do {
      try await RemoteHosts.shared.reachability.ensureConnected(host, wake: true)
      let reply = try await HostConnectionManager.shared.signalSession(
        sessionID, signal, on: host)
      return .init(reply)
    } catch {
      return .unknown(error.localizedDescription)
    }
  }

  @discardableResult
  func endSession(sessionID: UUID) async -> Bool {
    guard let remote = remoteSessions[sessionID] else { return false }
    // Its pane is closing, so nothing here holds the host any more, whatever the kill finds.
    attachedRemote.removeValue(forKey: sessionID)
    let id = sessionID.uuidString
    logger.notice("ending remote session \(id, privacy: .public)")
    let killed: Bool
    do { killed = try await endOnItsHostInTurn(sessionID, on: remote.host) } catch {
      logger.error(
        "remote session \(id, privacy: .public) left running on its host: \(error, privacy: .public)"
      )
      retryWhenReconnected(sessionID, on: remote.host)
      return false
    }
    guard killed else {
      logger.error("remote session \(id, privacy: .public) left running: kill not acknowledged")
      retryWhenReconnected(sessionID, on: remote.host)
      return false
    }
    dropUnended(sessionID)
    remoteSessions.removeValue(forKey: sessionID)
    releasedRemote.removeValue(forKey: sessionID)
    return true
  }

  /// Ends `sessionID` again each time `host`'s service connection comes up, until it ends (#293).
  /// Once per connection: a host that keeps refusing is asked again only after a reconnect. The
  /// connection the kill just failed on can be asked once more, when it is still up: one request.
  private func retryWhenReconnected(_ sessionID: UUID, on host: HostID) {
    // Forgotten while its kill was in flight: its workroom is being deleted, with the host.
    guard remoteSessions[sessionID] != nil else { return }
    unendedRemote.insert(sessionID)
    guard unendedWatches[host] == nil else { return }
    let updates = hostUpdates
    unendedWatches[host] = Task { [weak self] in
      for await snapshot in await updates(host) {
        guard let self, !Task.isCancelled else { return }
        guard snapshot.status == .connected, let generation = snapshot.lease?.generation else {
          continue
        }
        for id in self.unendedRemote {
          self.scheduleRetry(for: id, on: host, generation: generation)
        }
      }
    }
  }

  /// A pane can reclaim the session between the connection update and the retry's actor turn.
  @discardableResult
  func scheduleRetry(for id: UUID, on host: HostID, generation: UUID) -> Task<Void, Never>? {
    guard unendedRemote.contains(id), remoteSessions[id]?.host == host,
      unendedTriedOn[id] != generation
    else { return nil }
    unendedTriedOn[id] = generation
    return Task {
      guard unendedTriedOn[id] == generation, remoteSessions[id]?.host == host else { return }
      logger.notice("retrying the end of remote session \(id.uuidString, privacy: .public)")
      await endSession(sessionID: id)
    }
  }

  /// `sessionID` no longer needs ending again; its host's watch stops with its last such session.
  /// Before its registration goes, which says which host that is.
  private func dropUnended(_ sessionID: UUID) {
    guard unendedRemote.remove(sessionID) != nil else { return }
    unendedTriedOn.removeValue(forKey: sessionID)
    guard let host = remoteSessions[sessionID]?.host,
      !unendedRemote.contains(where: { remoteSessions[$0]?.host == host })
    else { return }
    unendedWatches.removeValue(forKey: host)?.cancel()
  }
}
