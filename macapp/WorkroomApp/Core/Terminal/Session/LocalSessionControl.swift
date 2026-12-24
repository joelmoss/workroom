import DaemonConnection
import Foundation
import WorkroomDomain
import WorkroomVCS
import WorkroomWire
import os

/// Controls only this Mac's daemon. A sweep stays here even if a host uses the same UUID.
@MainActor
final class LocalSessionControl {
  private let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  /// The bundled daemon only needs to pass its protocol check once per launch. A failed probe
  /// costs up to two seconds, so retry after a cooldown rather than once per restored pane.
  private var daemonReady = false
  private var lastProbeAt: Double?
  /// Whether the first health check has answered, so a pane created now knows its backend.
  var isBackendPrepared: Bool { lastProbeAt != nil }
  /// One background re-probe at a time; a burst of panes must not spawn one each.
  private var isReprobing = false
  /// Shared by startup windows before any of them publishes projects or restores panes.
  private var initialPreparation: Task<Bool, Never>?
  /// A stalled daemon must not cost another two seconds per restored pane on the main actor.
  private var lastUnreachableAt: Double?
  static let probeRetryInterval: Double = 30

  /// How the daemon's health is measured. Injected so a test can drive the unhealthy path without
  /// a real `workroomd` to break.
  private let probe: @Sendable () -> SessionBackendAvailability
  /// A test's answer to the daemon lookup for a restored pane.
  private let ownershipOverride: ((UUID) -> SessionOwnership)?
  /// Monotonic seconds, for the probe cooldown. `systemUptime` rather than `Date()` so a clock
  /// adjustment cannot make the cooldown never expire.
  private let now: () -> Double
  /// A test's answer to `retag`, in place of this Mac's daemon. Nil in production.
  private var retagOverride: ((UUID, String) async -> Bool)?
  /// Test answers in place of this Mac's daemon.
  private var endLocalOverride: ((UUID) async -> Bool)?
  private var listingOverride: [SessionDescriptor]?

  init() {
    let probeLogger = Logger(
      subsystem: "com.developwithstyle.workroom", category: "PersistentSession")
    self.probe = {
      let availability = SessionBackendProbe.probe()
      // A failed probe leaves every new pane a plain shell until a re-probe succeeds, and nothing
      // else records why.
      if !availability.isReady {
        probeLogger.error(
          "workroom probe failed: \(String(describing: availability), privacy: .public)"
        )
      }
      return availability
    }
    self.ownershipOverride = nil
    self.now = { ProcessInfo.processInfo.systemUptime }
  }

  /// Tests can substitute the daemon's probe, listing and replies.
  init(
    probe: @escaping @Sendable () -> SessionBackendAvailability,
    ownership: @escaping (UUID) -> SessionOwnership = { _ in .notOwned },
    now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
    retag: ((UUID, String) async -> Bool)? = nil,
    endLocal: ((UUID) async -> Bool)? = nil,
    listing: [SessionDescriptor]? = nil
  ) {
    self.listingOverride = listing
    self.retagOverride = retag
    self.endLocalOverride = endLocal
    self.probe = probe
    self.ownershipOverride = ownership
    self.now = now
  }

  /// Startup awaits `prepareBackend` before restoring panes. Direct callers can still make the
  /// first check synchronously. Retries never block the main actor: while one runs, local panes
  /// open a plain shell and the next pane can use the result.
  var isDaemonReady: Bool {
    if daemonReady { return true }
    guard initialPreparation == nil else { return false }
    let currentTime = now()
    guard let lastProbeAt else {
      self.lastProbeAt = currentTime
      daemonReady = probe().isReady
      return daemonReady
    }
    guard currentTime - lastProbeAt >= Self.probeRetryInterval else { return false }
    self.lastProbeAt = currentTime
    reprobeInBackground()
    return false
  }

  /// Await the first health check off main, sharing it across concurrent startup windows. Both a
  /// healthy answer and a failure are published before callers proceed with pane creation.
  func prepareBackend() async {
    guard lastProbeAt == nil else { return }
    let interval = LaunchSignposts.begin("Prepare session backend")
    defer { LaunchSignposts.end("Prepare session backend", interval) }
    let task: Task<Bool, Never>
    if let initialPreparation {
      task = initialPreparation
    } else {
      let probe = self.probe
      task = Task.detached(priority: .userInitiated) {
        probe().isReady
      }
      initialPreparation = task
    }
    let resolved = await task.value
    // Several windows can resume from the same answer; only the first publishes it.
    if lastProbeAt == nil {
      daemonReady = resolved
      lastProbeAt = now()
    }
    initialPreparation = nil
  }

  /// Re-probe off the main actor and publish the answer back onto it.
  ///
  /// The caller already started the cooldown, so a failure leaves it in place.
  private func reprobeInBackground() {
    guard !isReprobing else { return }
    isReprobing = true
    let probe = self.probe
    Task.detached(priority: .utility) {
      let resolved = probe().isReady
      await MainActor.run { [weak self] in
        guard let self else { return }
        self.isReprobing = false
        self.daemonReady = resolved
      }
    }
  }

  /// Never cache either socket name. A daemon on the old name can exit during this launch, and
  /// using its stale name would start a second daemon with a different single-instance lock.
  var socketPath: String? {
    do {
      return try PersistentSessionPaths.resolveSocketPath()
    } catch {
      logger.error("unable to resolve the session socket path: \(String(describing: error))")
      return nil
    }
  }

  var existingSocketPath: String? { (try? PersistentSessionPaths.daemonSocket())?.live }

  /// The relay needs both its executable and its socket. A command without an environment exits
  /// immediately instead of letting the pane fall back to a login shell.
  private var localLaunch: (binary: String, socket: String)? {
    guard isDaemonReady, let binary = PersistentSessionPaths.binaryURL(), let socketPath else {
      return nil
    }
    return (binary.path, socketPath)
  }

  var isAvailable: Bool { localLaunch != nil }

  /// Whether a restored local pane's session has ended, so its `--no-create` attach will be refused
  /// and the relay will start a new session under the same id (#459), which the pane says so of.
  ///
  /// Asked before attaching, so it can go stale: a session that ends between this and the attach
  /// misses its notice, and one this could not ask about may get a notice it did not need. Either
  /// costs one toast, never a session; the attach itself still decides. Not a terminal
  /// notification from the relay: libghostty drops all but one desktop notification a second,
  /// app-wide, so after a reboot every restored pane but the first would have said nothing.
  func willReplaceRestoredSession(_ sessionID: UUID, wasRestored: Bool) -> Bool {
    guard wasRestored, isDaemonReady else { return false }
    let currentTime = now()
    if let lastUnreachableAt, currentTime - lastUnreachableAt < Self.probeRetryInterval {
      return true
    }
    let answer: SessionOwnership
    if let ownershipOverride {
      answer = ownershipOverride(sessionID)
    } else {
      guard let existingSocketPath else { return true }
      answer = DaemonControlClient(socketPath: existingSocketPath)
        .ownership(identifier: SessionIdentifier(sessionID))
    }
    if answer == .unreachable { lastUnreachableAt = currentTime }
    return answer != .owned
  }

  func attach(restored: Bool) -> PersistentSessionService.PaneAttach? {
    guard let launch = localLaunch else { return nil }
    let command = launch.binary.replacingOccurrences(of: " ", with: "\\ ") + " attach"
    // A restored id the daemon no longer holds is refused rather than silently created; the relay
    // then says the session ended and creates a new one under the same id (`attach.rs`, #459).
    return .init(
      command: restored ? command + " --no-create" : command,
      reachesSession: true)
  }

  /// `runCommand` makes the session a run session (#522): the daemon runs it under the run
  /// supervisor, which the app stops and restarts through the daemon (`signalRun`).
  func launchEnvironment(
    sessionID: UUID,
    workingDirectory: String,
    metadata: [(key: String, value: String)],
    runCommand: String? = nil,
    shell: String,
    resourcesDirectory: String?
  ) -> [(key: String, value: String)] {
    guard let launch = localLaunch else { return [] }
    var entries: [(key: String, value: String)] = [
      ("WORKROOM_SESSION_ID", sessionID.uuidString),
      ("WORKROOM_SESSION_SOCKET", launch.socket),
      ("WORKROOM_SESSION_SHELL", shell),
      ("WORKROOM_SESSION_CWD", workingDirectory),
      ("WORKROOM_SESSION_COMMAND", runCommand ?? ""),
    ]
    if runCommand != nil {
      entries.append(("WORKROOM_SESSION_RUN", "1"))
    }
    if let resourcesDirectory {
      entries.append(("WORKROOM_SESSION_RESOURCES", resourcesDirectory))
    }
    let variables = Dictionary(
      uniqueKeysWithValues: SessionMetadataKey.environmentVariables)
    for entry in metadata {
      guard let variable = variables[entry.key], !entry.value.isEmpty else { continue }
      entries.append((variable, entry.value))
    }
    return entries
  }

  /// List a running daemon's sessions even when the bundled binary failed its startup probe.
  func liveSessions() async -> [SessionDescriptor] {
    if let listingOverride { return listingOverride }
    guard let existingSocketPath else { return [] }
    return await Task.detached(priority: .utility) {
      DaemonControlClient(socketPath: existingSocketPath).list()
    }.value
  }

  func lookup(sessionID: UUID) async -> PersistentSessionLookup {
    guard isDaemonReady, let existingSocketPath else { return .unreachable }
    return await Task.detached(priority: .utility) {
      let client = DaemonControlClient(socketPath: existingSocketPath)
      if let descriptor = client.info(identifier: SessionIdentifier(sessionID)) {
        return .live(descriptor)
      }
      return .missing
    }.value
  }

  /// Whether the daemon holds `sessionID`. `.notOwned` only when it answered without naming it,
  /// which `lookup` can't say: its `.missing` is also a daemon that didn't answer.
  func ownership(of sessionID: UUID) async -> SessionOwnership {
    if let ownershipOverride { return ownershipOverride(sessionID) }
    guard isDaemonReady, let existingSocketPath else { return .unreachable }
    return await Task.detached(priority: .userInitiated) {
      DaemonControlClient(socketPath: existingSocketPath)
        .ownership(identifier: SessionIdentifier(sessionID))
    }.value
  }

  func signalRun(sessionID: UUID, _ signal: RunSignal) async
    -> PersistentSessionService.RunSignalOutcome
  {
    guard isDaemonReady, let socketPath = existingSocketPath
    else { return .unknown("Workroom's daemon isn't running.") }
    let client = DaemonControlClient(socketPath: socketPath)
    let reply = await Task.detached(priority: .userInitiated) {
      client.signal(session: sessionID, signal)
    }.value
    return .init(reply)
  }

  /// Tags the session so it survives quit and is restored and swept with its workroom.
  /// Returns false if the daemon refuses or predates retagging.
  func retag(sessionID: UUID, workroom: String) async -> Bool {
    if let retagOverride { return await retagOverride(sessionID, workroom) }
    guard isDaemonReady, let socketPath = existingSocketPath
    else { return false }
    let client = DaemonControlClient(socketPath: socketPath)
    return await Task.detached(priority: .userInitiated) {
      client.retag(session: sessionID, workroom: workroom)
    }.value ?? false
  }

  @discardableResult
  func endSession(sessionID: UUID) async -> Bool {
    if let endLocalOverride { return await endLocalOverride(sessionID) }
    // Reap gates worktree deletion on this answer. A failed probe is not proof the shell ended.
    guard isDaemonReady else {
      logger.error(
        "daemon unavailable for session \(sessionID.uuidString, privacy: .public); not killed")
      return false
    }
    guard let existingSocketPath else { return true }
    let client = DaemonControlClient(socketPath: existingSocketPath)
    // `notice`, which the log store keeps: a session that vanished has to be told apart from one
    // this app ended. The daemon logs the same kill with this process's pid (`workroomd.log`).
    logger.notice("ending persistent session \(sessionID.uuidString, privacy: .public)")
    let killed = await Task.detached(priority: .utility) {
      client.kill(identifier: SessionIdentifier(sessionID))
    }.value
    if !killed {
      logger.error("failed to kill persistent session \(sessionID.uuidString, privacy: .public)")
    }
    return killed
  }

  /// Awaits every kill before returning so a caller can safely delete the workroom's directory
  /// afterward — a persisted shell that's still exiting must not be racing the teardown (issue #7).
  func endSessions(matchingWorkroom workroomID: String) async {
    let sessions = await liveSessions()
    for session in sessions
    where session.value(forMetadataKey: SessionMetadataKey.workroom) == workroomID {
      if let uuid = session.identifier.uuid { await endSession(sessionID: uuid) }
    }
  }

  /// Ends every session whose workroom no longer exists. Sessions always outlive a quit, so one
  /// whose workroom was deleted while the app was closed has no tab to come back to and no
  /// Detached-terminals list that would show it: without this it runs until the helper dies.
  func endOrphanedSessions(resolves: (String) -> Bool) async {
    let ended = await Self.endOrphans(in: await liveSessions(), resolves: resolves) {
      await self.endSession(sessionID: $0)
    }
    if !ended.isEmpty { logger.notice("ended \(ended.count) orphaned persistent session(s)") }
  }

  /// The sweep itself, apart from the helpers: ends each orphan in `sessions` through `end` and
  /// returns what it ended.
  static func endOrphans(
    in sessions: [SessionDescriptor], resolves: (String) -> Bool, end: (UUID) async -> Void
  ) async -> [UUID] {
    let orphans = orphanedSessionIDs(sessions, resolves: resolves)
    for id in orphans { await end(id) }
    return orphans
  }

  /// The sessions tagged with a workroom `resolves` rejects. Two kinds are left alone: a session
  /// with no workroom tag, since nothing says which workroom it belonged to, and one a client is
  /// attached to right now (an external `attach`, say), since someone is using it.
  nonisolated static func orphanedSessionIDs(
    _ sessions: [SessionDescriptor], resolves: (String) -> Bool
  ) -> [UUID] {
    sessions.compactMap { session in
      guard !session.isAttached,
        let workroom = session.value(forMetadataKey: SessionMetadataKey.workroom),
        !resolves(workroom)
      else { return nil }
      return session.identifier.uuid
    }
  }
}
