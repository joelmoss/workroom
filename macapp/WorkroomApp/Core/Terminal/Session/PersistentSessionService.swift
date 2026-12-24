import DaemonConnection
import Foundation
import HostDrivers
import WorkroomDomain
import WorkroomVCS
import WorkroomWire

enum PersistentSessionLookup {
  case live(SessionDescriptor)
  case missing
  case unreachable
}

@MainActor
final class PersistentSessionService {
  static let shared = PersistentSessionService()

  private let local: LocalSessionControl
  private let remote: RemoteSessionRegistry

  private init() {
    local = LocalSessionControl()
    remote = RemoteSessionRegistry()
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
    endLocal: ((UUID) async -> Bool)? = nil,
    listing: [SessionDescriptor]? = nil
  ) {
    local = LocalSessionControl(
      probe: probe, ownership: ownership, now: now, retag: retag, endLocal: endLocal,
      listing: listing)
    remote = RemoteSessionRegistry(now: now, endRemote: endRemote, hostUpdates: hostUpdates)
  }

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

  var isBackendPrepared: Bool { local.isBackendPrepared }
  var isDaemonReady: Bool { local.isDaemonReady }
  var isAvailable: Bool { local.isAvailable }
  var existingSocketPath: String? { local.existingSocketPath }

  func prepareBackend() async { await local.prepareBackend() }

  func willReplaceRestoredSession(_ sessionID: UUID, wasRestored: Bool) -> Bool {
    !isRemote(sessionID) && local.willReplaceRestoredSession(sessionID, wasRestored: wasRestored)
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
    guard remote || isDaemonReady, let socket = local.socketPath else { return nil }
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

  private func shouldResume(_ session: UUID) -> Bool {
    resumesRegardless.contains(session) || programResumeIsOn()
  }

  var waitingNotice: (HostID) -> String? {
    get { remote.waitingNotice }
    set { remote.waitingNotice = newValue }
  }

  func registerRemoteSession(
    _ sessionID: UUID, on host: HostID, via driver: any HostTerminalDriver,
    workingDirectory: String, metadata: [(key: String, value: String)] = [],
    runCommand: String? = nil
  ) {
    remote.registerRemoteSession(
      sessionID, on: host, via: driver, workingDirectory: workingDirectory, metadata: metadata,
      runCommand: runCommand)
  }

  func isRemote(_ sessionID: UUID) -> Bool {
    remote.isRemote(sessionID)
  }

  func remoteLinkCrossesNetwork(_ sessionID: UUID) -> Bool {
    remote.remoteLinkCrossesNetwork(sessionID)
  }

  func forgetRemoteSession(_ sessionID: UUID) {
    remote.forgetRemoteSession(sessionID)
  }

  func remoteHost(of sessionID: UUID) -> HostID? {
    remote.remoteHost(of: sessionID)
  }

  func remoteWorkingDirectory(of sessionID: UUID) -> String? {
    remote.remoteWorkingDirectory(of: sessionID)
  }

  func paneDetached(_ sessionID: UUID, by pane: UUID) {
    remote.paneDetached(sessionID, by: pane)
  }

  func paneDetached(by pane: UUID) {
    remote.paneDetached(by: pane)
  }

  func hasAttachedPane(on host: HostID) -> Bool {
    remote.hasAttachedPane(on: host)
  }

  func hasAttachedPane(to sessionID: UUID) -> Bool {
    remote.hasAttachedPane(to: sessionID)
  }

  func sessionReleased(_ sessionID: UUID) {
    remote.sessionReleased(sessionID)
  }

  func wasReleasedHere(_ sessionID: UUID) -> Bool {
    remote.wasReleasedHere(sessionID)
  }

  func remoteHostRefusedLastAttach(_ sessionID: UUID) -> Bool {
    remote.remoteHostRefusedLastAttach(sessionID)
  }

  func remoteHostIsGone(_ sessionID: UUID) -> Bool {
    remote.remoteHostIsGone(sessionID)
  }

  func remoteLastAttach(_ sessionID: UUID) -> LastAttach {
    remote.remoteLastAttach(sessionID)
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
    if let attach = remote.attach(
      forSession: sessionID, restored: restored, by: pane, resume: shouldResume(sessionID))
    {
      return attach
    }
    return local.attach(restored: restored)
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
    return local.launchEnvironment(
      sessionID: sessionID, workingDirectory: workingDirectory,
      metadata: metadata + ProgramResume.sessionMetadata(isOn: shouldResume(sessionID)),
      runCommand: runCommand, shell: shell, resourcesDirectory: resourcesDirectory)
  }

  func liveSessions() async -> [SessionDescriptor] { await local.liveSessions() }

  func lookup(sessionID: UUID) async -> PersistentSessionLookup {
    guard !isRemote(sessionID) else { return .unreachable }
    return await local.lookup(sessionID: sessionID)
  }

  /// Whether this Mac's daemon holds `sessionID`; `.unreachable` for a remote session, which it
  /// can't speak for.
  func ownership(of sessionID: UUID) async -> SessionOwnership {
    guard !isRemote(sessionID) else { return .unreachable }
    return await local.ownership(of: sessionID)
  }

  func isLive(sessionID: UUID) async -> Bool {
    if case .live = await lookup(sessionID: sessionID) { return true }
    return false
  }

  /// How asking a run session's supervisor to restart, stop or quit went (#522).
  enum RunSignalOutcome: Equatable, Sendable {
    case delivered
    /// Its daemon holds no such session: the run is gone, and starting it again cannot double it.
    case gone
    /// No answer, or a refusal: the signal may or may not have been sent. Never read as gone, or a
    /// lost reply would start a second server (R9).
    case unknown(String)

    init(_ reply: RunSignalReply?) {
      switch reply {
      case .delivered: self = .delivered
      case .noSuchSession: self = .gone
      case .refused(let reason): self = .unknown(reason)
      case nil: self = .unknown("Workroom's daemon didn't answer.")
      }
    }
  }

  /// Asks run session `sessionID`'s supervisor to `signal`, on its host's daemon for a remote one
  /// and on this Mac's otherwise. A click: an asleep box is woken to be asked.
  func signalRun(sessionID: UUID, _ signal: RunSignal) async -> RunSignalOutcome {
    if let host = remote.remoteHost(of: sessionID) {
      return await remote.signalRun(sessionID: sessionID, signal, on: host)
    }
    return await local.signalRun(sessionID: sessionID, signal)
  }

  /// Tags this Mac's session `sessionID` with `workroom`, so it is that workroom's from now on: kept
  /// at quit, reattached at launch and swept with it. False when it could not be (a remote session,
  /// a daemon that predates retagging or one that refused).
  func retag(sessionID: UUID, workroom: String) async -> Bool {
    guard !isRemote(sessionID) else { return false }
    return await local.retag(sessionID: sessionID, workroom: workroom)
  }

  @discardableResult
  func endSession(sessionID: UUID) async -> Bool {
    if isRemote(sessionID) { return await remote.endSession(sessionID: sessionID) }
    return await local.endSession(sessionID: sessionID)
  }

  func endSessions(matchingWorkroom workroomID: String) async {
    await local.endSessions(matchingWorkroom: workroomID)
  }

  func endOrphanedSessions(resolves: (String) -> Bool) async {
    await local.endOrphanedSessions(resolves: resolves)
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
