import DaemonConnection
import Foundation
import HostDrivers
import WorkroomDomain
import WorkroomVCS
import WorkroomWire
import os

enum PersistentSessionLookup {
  case live(SessionDescriptor)
  case missing
  case unreachable
}

@MainActor
final class PersistentSessionService {
  static let shared = PersistentSessionService()

  private let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  /// How many of `TerminalPanes.closeTab`'s kills are in flight, local and remote apart. Counted
  /// so quitting can wait for them: `closeTab` stays synchronous (it's called from UI actions, not
  /// `async` contexts), and an unawaited kill racing an immediate quit would leave that pane's
  /// session running although its user closed it moments before. Counted here rather than per
  /// window, so a quit also waits for the kill of a pane whose window has closed since (#297).
  private var localCloseKillsInFlight = 0
  private var remoteCloseKillsInFlight = 0

  func closeKillStarted(remote: Bool) {
    if remote { remoteCloseKillsInFlight += 1 } else { localCloseKillsInFlight += 1 }
  }

  func closeKillEnded(remote: Bool) {
    if remote { remoteCloseKillsInFlight -= 1 } else { localCloseKillsInFlight -= 1 }
  }

  /// How long a quit waits for close kills that are REMOTE: a remote kill on a host that cannot be
  /// reached can take as long as an ssh connect (#283), and a quit must not wait that out with no
  /// sign of why. Local kills are not bounded by it: they end within the daemon control client's own
  /// deadlines, and a slow local helper is no reason to leave a closed pane's shell running.
  static let closeKillQuitBudget: Duration = .seconds(5)

  /// Waits for every close kill still in flight: every local one, and remote ones until `deadline`.
  /// Called at quit.
  func awaitPendingCloseKills(until deadline: ContinuousClock.Instant) async {
    // Polled rather than awaited: `await task.value` cannot be given up on.
    while Self.quitKeepsWaiting(
      local: localCloseKillsInFlight, remote: remoteCloseKillsInFlight,
      pastDeadline: ContinuousClock.now >= deadline)
    {
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  /// Whether a quit still waits, given the kills in flight: always for a local one, and for a remote
  /// one until the deadline has passed.
  nonisolated static func quitKeepsWaiting(local: Int, remote: Int, pastDeadline: Bool) -> Bool {
    local > 0 || (remote > 0 && !pastDeadline)
  }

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
  /// Sessions on a remote host, and the driver that reaches it (#229). Checked before any local
  /// owner: a remote session's owner is known by construction, and no local socket can answer for
  /// it. Registered by whoever makes a pane for a remote workroom; nothing persists it yet, so a
  /// relaunch re-registers it (Phase 4).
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

  /// How the daemon's health is measured. Injected so a test can drive the unhealthy path without
  /// a real `workroomd` to break.
  private let probe: @Sendable () -> SessionBackendAvailability
  /// A test's answer to the daemon lookup for a restored pane.
  private let ownershipOverride: ((UUID) -> SessionOwnership)?
  /// Monotonic seconds, for the probe cooldown. `systemUptime` rather than `Date()` so a clock
  /// adjustment cannot make the cooldown never expire.
  private let now: () -> Double
  /// Ends a session on its host (#283), connecting to the host first if need be. Throws when the
  /// host cannot be reached; false when its daemon did not acknowledge the kill.
  private let endRemote: (UUID, HostID) async throws -> Bool
  /// A host's service connection as it changes (`HostConnectionManager.updates(for:)`), which a
  /// closed pane's unended session waits on to be ended again (#293).
  private let hostUpdates: (HostID) async -> AsyncStream<HostConnectionManager.Snapshot>
  /// A test's answer to `retag`, in place of this Mac's daemon. Nil for `shared`.
  private var retagOverride: ((UUID, String) async -> Bool)?
  /// A test's answer to `endSession` for a session on this Mac, in place of its daemon. Nil for
  /// `shared`.
  private var endLocalOverride: ((UUID) async -> Bool)?
  /// What a remote pane says while it waits on its host (`HostReachability.waitingNotice`); a
  /// test's own answer in place of it.
  var waitingNotice: (HostID) -> String? = {
    RemoteHosts.shared.reachability.waitingNotice(for: $0)
  }

  private init() {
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

  /// Test seam. `shared` never uses it; every other behaviour is identical.
  init(
    probe: @escaping @Sendable () -> SessionBackendAvailability,
    ownership: @escaping (UUID) -> SessionOwnership = { _ in .notOwned },
    now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
    endRemote: @escaping (UUID, HostID) async throws -> Bool = { _, _ in false },
    hostUpdates: @escaping (HostID) async -> AsyncStream<HostConnectionManager.Snapshot> = {
      _ in AsyncStream { $0.finish() }
    },
    retag: ((UUID, String) async -> Bool)? = nil,
    endLocal: ((UUID) async -> Bool)? = nil
  ) {
    self.retagOverride = retag
    self.endLocalOverride = endLocal
    self.probe = probe
    self.ownershipOverride = ownership
    self.now = now
    self.endRemote = endRemote
    self.hostUpdates = hostUpdates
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
  private var socketPath: String? {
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
    guard wasRestored, !isRemote(sessionID), isDaemonReady else { return false }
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

  /// Hands a restored pane's resume record (ADR 0082, #825) to the relay that will make its gone
  /// session again: the file's path, which `launchEnvironment`'s caller adds as
  /// `ResumeLaunchFile.variable`, or nil for no resume (a folder that is gone, no socket).
  /// `savedFolder` is the pane's own, where a record that names none runs. A local pane's only
  /// after `willReplaceRestoredSession` said the session is gone.
  ///
  /// A remote pane's (#826) at every restored launch, since only its host knows whether the
  /// session is gone: in this Mac's folder all the same, where its client runs, dialed from here,
  /// or which a container's attach copies into the container (`ContainerExecTransport`). Its
  /// folder is the host's, which the host's daemon checks.
  func writeResumeLaunch(_ record: ResumeRecord, for sessionID: UUID, savedFolder: String)
    -> String?
  {
    let remote = isRemote(sessionID)
    guard remote || isDaemonReady, let socket = socketPath else { return nil }
    return ResumeLaunchFile.write(
      record, for: sessionID, savedFolder: savedFolder,
      in: resumeLaunchDirectory ?? ResumeLaunchFile.directory(socketPath: socket),
      onThisMac: !remote)
  }

  /// Test seam: where `writeResumeLaunch` puts its files instead of beside the socket.
  var resumeLaunchDirectory: URL?

  /// Whether programs resume (#827), read as each pane attaches: `ProgramResume`'s, or a test's.
  var programResumeIsOn: () -> Bool = { ProgramResume.isOn }

  /// Sessions made to resume a conversation the user chose (#772,
  /// `PaneSessionAttachment.launchResume`): their attach says resume is on whatever the setting,
  /// or the daemon would not run the record they are made with. Each goes once its record has
  /// been handed over (its session heard) or never can be (the pane's `dropLaunchResume`).
  var resumesRegardless: Set<UUID> = []

  /// `metadata` and what a session's attach says of the resume setting (`ProgramResume`), which
  /// the daemon that creates the session reads, on this Mac or a host.
  private func withResumeSetting(_ metadata: [(key: String, value: String)], for session: UUID)
    -> [(key: String, value: String)]
  {
    metadata
      + ProgramResume.sessionMetadata(
        isOn: resumesRegardless.contains(session) || programResumeIsOn())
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

  /// `pane`, when given, is the pane whose ssh will run the command: it counts as attached to the
  /// host until it detaches (`paneDetached`). Nil means no pane runs it (a probe), so none is recorded.
  func attachCommand(
    forSession sessionID: UUID, restored: Bool = false, by pane: UUID? = nil
  ) -> String? {
    attach(forSession: sessionID, restored: restored, by: pane)?.command
  }

  /// What a pane runs for `sessionID` (`attachCommand`), and whether it is a relay to the session.
  struct PaneAttach: Equatable {
    let command: String
    /// False for a remote pane whose host's attach couldn't be built: its command only says so,
    /// and no relay runs to claim a resume launch file handed to it (#826).
    let reachesSession: Bool
  }

  /// `attachCommand`, saying whether the command is a relay to the session.
  func attach(
    forSession sessionID: UUID, restored: Bool = false, by pane: UUID? = nil
  ) -> PaneAttach? {
    if let remote = remoteSessions[sessionID] {
      // A pane here holds it again, however its attach goes: no longer one this Mac let go.
      if pane != nil { releasedRemote.removeValue(forKey: sessionID) }
      do {
        let command = try remote.driver.attachCommand(
          to: remote.host, session: sessionID, workingDirectory: remote.workingDirectory,
          restored: restored, metadata: withResumeSetting(remote.metadata, for: sessionID),
          runCommand: remote.runCommand)
        guard let pane else { return PaneAttach(command: command, reachesSession: true) }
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
          return PaneAttach(
            command: SSHTransport.withRetryNotice(notice, command), reachesSession: true)
        }
        return PaneAttach(command: command, reachesSession: true)
      } catch {
        logger.error(
          "no attach command for remote session \(sessionID.uuidString, privacy: .public): \(error)"
        )
        // Not nil: nil opens a plain shell, which for this pane would run on the Mac while it
        // reads as the remote workroom's. A pane that says why it could not reach the host is
        // honest; one on the wrong machine is not.
        let notice = "Could not reach this terminal's host: \(error.localizedDescription)"
        return PaneAttach(
          command: "/bin/sh -c "
            + SSHTransport.shellQuoted(
              "printf '%s\\n' " + SSHTransport.shellQuoted(notice)),
          reachesSession: false)
      }
    }
    guard let launch = localLaunch else { return nil }
    let command = launch.binary.replacingOccurrences(of: " ", with: "\\ ") + " attach"
    // A restored id the daemon no longer holds is refused rather than silently created; the relay
    // then says the session ended and creates a new one under the same id (`attach.rs`, #459).
    return PaneAttach(
      command: restored ? command + " --no-create" : command,
      reachesSession: true)
  }

  /// `runCommand` makes the session a run session (#522): the daemon runs it under the run
  /// supervisor, which the app stops and restarts through the daemon (`signalRun`).
  func launchEnvironment(
    sessionID: UUID,
    workingDirectory: String,
    metadata: [(key: String, value: String)] = [],
    runCommand: String? = nil,
    shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
    resourcesDirectory: String? = GhosttyResources.bundledURL?.path
  ) -> [(key: String, value: String)] {
    // None for a pane on a remote host: its command carries the session's variables to the host
    // itself (`HostTerminalDriver.attachCommand`), and a `WORKROOM_SESSION_*` left in this pane's
    // environment would point a local `workroomd` typed there at a session it cannot reach.
    if isRemote(sessionID) { return [] }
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
    for entry in withResumeSetting(metadata, for: sessionID) {
      guard let variable = variables[entry.key], !entry.value.isEmpty else { continue }
      entries.append((variable, entry.value))
    }
    return entries
  }

  /// List a running daemon's sessions even when the bundled binary failed its startup probe.
  func liveSessions() async -> [SessionDescriptor] {
    guard let existingSocketPath else { return [] }
    return await Task.detached(priority: .utility) {
      DaemonControlClient(socketPath: existingSocketPath).list()
    }.value
  }

  func lookup(sessionID: UUID) async -> PersistentSessionLookup {
    guard !isRemote(sessionID), isDaemonReady, let existingSocketPath else { return .unreachable }
    return await Task.detached(priority: .utility) {
      let client = DaemonControlClient(socketPath: existingSocketPath)
      if let descriptor = client.info(identifier: SessionIdentifier(sessionID)) {
        return .live(descriptor)
      }
      return .missing
    }.value
  }

  func isLive(sessionID: UUID) async -> Bool {
    if case .live = await lookup(sessionID: sessionID) { return true }
    return false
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

  /// How asking a run session's supervisor to restart, stop or quit went (#522).
  enum RunSignalOutcome: Equatable, Sendable {
    case delivered
    /// Its daemon holds no such session: the run is gone, and starting it again cannot double it.
    case gone
    /// No answer, or a refusal: the signal may or may not have been sent. Never read as gone, or a
    /// lost reply would start a second server (R9).
    case unknown(String)
  }

  /// Asks run session `sessionID`'s supervisor to `signal`, on its host's daemon for a remote one
  /// and on this Mac's otherwise. A click: an asleep box is woken to be asked.
  func signalRun(sessionID: UUID, _ signal: RunSignal) async -> RunSignalOutcome {
    let reply: RunSignalReply?
    if let remote = remoteSessions[sessionID] {
      // A restart is the user asking for the run to go, so a stopped container is started for it
      // (`docs/remote-host-states.md`). A stop or a quit's stop never starts one just to stop a run
      // that isn't going.
      if signal == .restart { RemoteHosts.shared.reachability.activate(remote.host) }
      do {
        try await RemoteHosts.shared.reachability.ensureConnected(remote.host, wake: true)
        reply = try await HostConnectionManager.shared.signalSession(
          sessionID, signal, on: remote.host)
      } catch {
        return .unknown(error.localizedDescription)
      }
    } else {
      guard isDaemonReady, let socketPath = existingSocketPath
      else { return .unknown("Workroom's daemon isn't running.") }
      let client = DaemonControlClient(socketPath: socketPath)
      reply = await Task.detached(priority: .userInitiated) {
        client.signal(session: sessionID, signal)
      }.value
    }
    switch reply {
    case .delivered: return .delivered
    case .noSuchSession: return .gone
    case .refused(let reason): return .unknown(reason)
    case nil: return .unknown("Workroom's daemon didn't answer.")
    }
  }

  /// Tags this Mac's session `sessionID` with `workroom`, so it is that workroom's from now on: kept
  /// at quit, reattached at launch and swept with it. False when it could not be (a remote session,
  /// a daemon that predates retagging or one that refused).
  func retag(sessionID: UUID, workroom: String) async -> Bool {
    if let retagOverride { return await retagOverride(sessionID, workroom) }
    guard !isRemote(sessionID), isDaemonReady, let socketPath = existingSocketPath
    else { return false }
    let client = DaemonControlClient(socketPath: socketPath)
    return await Task.detached(priority: .userInitiated) {
      client.retag(session: sessionID, workroom: workroom)
    }.value ?? false
  }

  @discardableResult
  func endSession(sessionID: UUID) async -> Bool {
    // Never routed to a local helper, which would be asked to kill an id it does not hold: its
    // host's daemon ends it (#283). If that fails the registration STAYS: the session is still
    // running there, and without it a retry would ask the local daemon (which "kills" an id it never
    // held) and a reattach would open a new session on this Mac.
    if let remote = remoteSessions[sessionID] {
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
        for id in self.unendedRemote
        where self.remoteSessions[id]?.host == host && self.unendedTriedOn[id] != generation {
          self.unendedTriedOn[id] = generation
          self.logger.notice(
            "retrying the end of remote session \(id.uuidString, privacy: .public)")
          // Through `endSession`, so its host's kill limit holds, and a success forgets it.
          Task { await self.endSession(sessionID: id) }
        }
      }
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

  /// The sessions "Stop Detached Terminals" may end: not held by any window (`held`) and with no
  /// client attached. The attachment flag covers clients the app does not own, such as another
  /// app instance or an external `attach`, which the helper's kill would not protect.
  nonisolated static func detachedSessionIDs(
    _ sessions: [SessionDescriptor], held: Set<UUID>
  ) -> [UUID] {
    sessions.compactMap { session in
      guard !session.isAttached, let id = session.identifier.uuid, !held.contains(id) else {
        return nil
      }
      return id
    }
  }
}
