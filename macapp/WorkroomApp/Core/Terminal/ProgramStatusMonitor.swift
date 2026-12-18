import DaemonConnection
import Foundation
import OSLog
import WorkroomDomain
import WorkroomVCS

/// The tunable values of program status (#358), each with the reason for its number. The daemon's
/// side lives in `program_status::limits`.
enum ProgramStatusLimits {
  /// A disconnect shorter than this is not shown: every app update hands the daemon off.
  static let staleGrace: Duration = .seconds(5)
  /// Reconnect backoff for a host whose link dropped: 1 s doubling to 30 s.
  static let backoffFloor: Duration = .seconds(1)
  static let backoffCeiling: Duration = .seconds(30)
  /// How long a reporting program's own notification waits for the request it may announce
  /// (#481): Codex writes it just before its report, which reaches the app by another route.
  static let notificationHold: Duration = .milliseconds(500)
  /// A program's own notification shown this long before its request is raised is withdrawn
  /// (#481): one held past `notificationHold` on a lagging remote link.
  static let notificationBackstop: Duration = .seconds(5)
  /// At most one surfaced "needs you" per tab in this long, so a program toggling its state cannot
  /// flood the user.
  static let notifyCooldown: Duration = .seconds(30)
  /// The same notification raised by several panes of one session within this is one entry.
  static let attachmentDedupe: Duration = .seconds(1)
  /// After this long blocked, the tooltip says how to clear a status that is stuck.
  static let stuckHint: Duration = .seconds(600)
}

/// What one session's records mean for its pane: the precedence blocked > error > working > done,
/// worked out once here and read by every indicator.
struct ProgramStatusRollup: Equatable {
  /// A program reported in the current run. While false, the pane's live OSC 9;4 decides whether
  /// it is running, and a surviving `done` or `error` only adds its mark.
  var reporting: Bool
  /// Waiting records, oldest request first.
  var blocked: [ProgramStatusRecord]
  var error: ProgramStatusRecord?
  var working: Bool
  var done: ProgramStatusRecord?
  /// The session's revision, for `seen`.
  var revision: UInt64
  /// Its host's link is down: the last known state, which may be out of date.
  var stale: Bool
  /// When the oldest waiting request began, as this app first saw it.
  var blockedSince: Date?
  /// The program its latest program record names (`app`), whatever its state: a working or idle
  /// report is the only record a program with one id (Claude Code) leaves, and the only one that
  /// says which program it is. Nil when none names one.
  var app: String? = nil
  /// The background work the coding agent's finished turn left running, which will wake it
  /// (`ProgramStatusDetail.backgroundWork`).
  var backgroundWork: [ProgramStatusBackgroundWork] = []
}

/// One session's records as the daemon last sent them.
struct ProgramStatusSession: Equatable {
  let host: HostID
  var boot: String
  var revision: UInt64
  var reporting: Bool
  var records: [ProgramStatusRecord]
  /// A run session's state as its supervisor last wrote it (#522): `running <pid>`, `stopped`,
  /// `exited <code>`. Nil for a shell.
  var run: String? = nil
  /// Its resume record (#824), which its tab saves in the saved layout (`ProgramStatusBinding`).
  var resume: ProgramResumeReport = .unknown
  /// The program its session was started to resume exited with an error at once (#825): its
  /// pane's "Resumed" toast says it couldn't be resumed (`ProgramStatusBinding`).
  var resumeFailed = false
  /// The program its session was started to resume really started (#825): only then does its
  /// pane say "Resumed" (`PaneSessionAttachment.resumeStarted`).
  var resumeStarted = false
  /// The daemon declined the resume its session was started for (#825): its pane says it got a
  /// new shell, and its tab forgets the record (`PaneSessionAttachment.resumeDeclined`).
  var resumeDeclined = false
  /// When this app first saw each waiting request, by (record id, episode).
  var blockedSince: [String: Date] = [:]
  /// When its state last changed, its coding agent's hook reports and its held request (#762,
  /// ADR 0084), which the Agents rows read (`AgentRow`). `now` is left out: it is the clock below.
  var detail = ProgramStatusDetail()
  /// Focus and status updates can overlap while the daemon still reports the same hold.
  var releaseSent = false
  /// Places the daemon's stamps on this Mac's clock, from the event that last changed this.
  var clock = ProgramStatusClock()

  /// Whether the two differ in anything an indicator, a notification, a toast, the saved layout or
  /// an Agents row reads: `progress` alone is never shown, so a change only to it is not
  /// published.
  func differsVisibly(from other: ProgramStatusSession) -> Bool {
    reporting != other.reporting || boot != other.boot || run != other.run
      || resume != other.resume || resumeFailed != other.resumeFailed
      || resumeStarted != other.resumeStarted || resumeDeclined != other.resumeDeclined
      || detail != other.detail
      || records.map(Self.visible) != other.records.map(Self.visible)
  }

  /// What is shown of a record: a working or idle one's text is not (Claude Code sends a new
  /// activity line every few seconds), so only its state counts.
  private static func visible(_ record: ProgramStatusRecord) -> ProgramStatusRecord {
    let shown = record.state != .working && record.state != .idle
    return ProgramStatusRecord(
      id: record.id, state: record.state, kind: record.kind, app: record.app,
      title: shown ? record.title : "", message: shown ? record.message : "",
      episode: record.episode, notify: record.notify, exitCode: record.exitCode)
  }

  static func blockedKey(_ record: ProgramStatusRecord) -> String {
    "\(record.id)#\(record.episode)"
  }

  /// The id of `heldRecord`'s record, which no program's own record id starts with.
  static let heldRecordPrefix = "held:"

  /// The request the daemon holds (`detail.held`, ADR 0084) as a waiting record (#771): it needs
  /// the user whatever program status reports, and Codex reports `working` while its hook holds.
  /// Its id is the held id's, its kind and message the held request's, and it may alert. Nil when
  /// nothing is held.
  var heldRecord: ProgramStatusRecord? {
    guard let held = detail.held else { return nil }
    return ProgramStatusRecord(
      id: Self.heldRecordPrefix + held.id, state: .blocked,
      kind: held.kind == .question ? .question : .permission, message: held.summary,
      notify: true, changedAt: held.at)
  }

  /// `heldCounts` is whether a held request needs the user here: Settings ▸ Labs ▸ Agents is on
  /// (`ProgramStatusMonitor.answers`). It then shows as a waiting record when no record of the
  /// program's is blocked (Claude Code reports `blocked` for the whole hold), with no message:
  /// the Agents rows show the held request themselves.
  func rollup(stale: Bool, heldCounts: Bool = false) -> ProgramStatusRollup {
    // Between a command result (#473) and a program's finished or failed record, whichever came
    // last shows; a program's live records always stay. The daemon sends the oldest change first.
    let lastProgram = records.lastIndex { $0.exitCode == nil } ?? -1
    let lastCommand = records.lastIndex { $0.exitCode != nil } ?? -1
    let records = records.enumerated().filter { index, record in
      guard record.exitCode == nil else { return index > lastProgram }
      return index > lastCommand || (record.state != .done && record.state != .error)
    }.map(\.element)
    var blocked = records.filter { $0.state == .blocked }.sorted {
      (blockedSince[Self.blockedKey($0)] ?? .distantFuture)
        < (blockedSince[Self.blockedKey($1)] ?? .distantFuture)
    }
    let held = heldCounts ? heldRecord : nil
    if blocked.isEmpty, let held {
      blocked = [
        ProgramStatusRecord(
          id: held.id, state: .blocked, kind: held.kind, notify: true, changedAt: held.changedAt)
      ]
    }
    return ProgramStatusRollup(
      reporting: reporting || held != nil, blocked: blocked,
      error: records.last { $0.state == .error },
      working: records.contains { $0.state == .working },
      done: records.last { $0.state == .done }, revision: revision, stale: stale,
      blockedSince: blocked.first.flatMap { blockedSince[Self.blockedKey($0)] },
      app: records.last { $0.exitCode == nil && !$0.app.isEmpty }?.app,
      backgroundWork: detail.backgroundWork)
  }
}

/// Every host's program status, app-wide (#358): one subscription per host connection, however
/// many windows show its panes. A host is watched once a pane on it asks (`watch`), or, with
/// Settings ▸ Labs ▸ Agents on, once the app is connected to it (`watchEveryConnectedHost`, #760),
/// and its records are kept across a dropped link (shown stale) until the reconnect's snapshot
/// replaces them.
@MainActor
final class ProgramStatusMonitor: ObservableObject {
  static let shared = ProgramStatusMonitor()

  enum HostState: Equatable {
    /// Watched, never connected yet.
    case connecting
    case live
    /// The link dropped more than `staleGrace` ago; the records are the last known.
    case stale
    /// The host's daemon predates the service or keeps no terminal state.
    case unavailable(String)
  }

  /// What changed, for the panes that show it.
  struct Change {
    let host: HostID
    let sessions: Set<UUID>
    /// The first snapshot of this host since launch: every waiting request in it was there before
    /// the app was, so none of them notifies.
    let isLaunchSnapshot: Bool
    /// A subscription's snapshot: every live session on `host` is in `sessions` now, so one that
    /// is not has gone (a restored run tab's, #522).
    var isSnapshot = false
    /// The sessions among `sessions` that ended on their host: its daemon said so, or a new
    /// subscription's snapshot no longer has them. Never one let go any other way (a host
    /// forgotten, a daemon too old to keep status), whose terminal may still be running (#772).
    var ended: Set<UUID> = []
  }

  /// Not `@Published`: panes get it through their tab's state, by listener, and the sidebar and tab
  /// strip, which observe this for `hosts`, would otherwise re-render on every session's change.
  private(set) var sessions: [UUID: ProgramStatusSession] = [:]
  @Published private(set) var hosts: [HostID: HostState] = [:]

  /// Connects `host` and returns its connection: `LocalDaemonVCS` for this Mac, which may start the
  /// daemon, and `HostReachability` for a remote one, which never wakes a sleeping box.
  var connect: @Sendable (HostID) async throws -> any HostServiceConnection = { host in
    if host == .local { return try await LocalDaemonVCS.shared.programStatus() }
    try await RemoteHosts.shared.reachability.ensureConnected(host)
    return try await HostConnectionManager.shared.programStatus(host: host)
  }
  var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  /// Returns once `host`'s link comes up as a new connection (its workroom opened, or a boxd host
  /// woken), so a retry need not wait out its backoff; for this Mac's daemon, once it is handed off
  /// to a new program (`LocalDaemonHandOffs`). A link that is
  /// already up does not count, or a host whose daemon has no program status would be retried
  /// without pause. A background host that was unreachable is not reconnected early:
  /// `HostReachability` holds its retry window, which this monitor's own failed connects keep open.
  var reconnected: @Sendable (HostID) async -> Void = ProgramStatusMonitor.hostReconnected

  /// `reconnected`'s answer for the app's own hosts, which the typing marker's subscription
  /// (`PaneTypingMonitor`) waits on too. This Mac's daemon "reconnects" when it is handed off to
  /// a new program, which may have what the old one refused (#694).
  static let hostReconnected: @Sendable (HostID) async -> Void = { host in
    guard host != .local else {
      await LocalDaemonHandOffs.shared.next()
      return
    }
    var baseline: HostConnectionManager.Snapshot?
    for await snapshot in await HostConnectionManager.shared.updates(for: host) {
      guard let before = baseline else {
        baseline = snapshot
        continue
      }
      if snapshot.status == .connected,
        before.status != .connected || snapshot.lease != before.lease
      {
        return
      }
      baseline = snapshot
    }
  }
  var now: () -> Date = Date.init

  /// Each session's latest revision, for `seen`. Apart from `sessions` so a progress-only event,
  /// which moves it, publishes nothing.
  private var revisions: [UUID: UInt64] = [:]
  private var tasks: [HostID: Task<Void, Never>] = [:]
  private var connections: [HostID: any HostServiceConnection] = [:]
  private var pendingSeen: [UUID: (host: HostID, revision: UInt64, states: [String]?)] = [:]
  private var snapshotted: Set<HostID> = []
  private var listeners: [UUID: (Change) -> Void] = [:]
  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "program-status")

  /// `listener` hears every change until the returned token is dropped from `removeListener`.
  func addListener(_ listener: @escaping (Change) -> Void) -> UUID {
    let id = UUID()
    listeners[id] = listener
    return id
  }

  func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }

  /// False in a test process or a fixture launch, which must never reach the developer's daemon:
  /// tests drive their own monitor, and the fixture seeds records straight in (`seed`). A fixture
  /// launch with a scratch daemon of its own (`UITestFixture.liveDaemonDirectory`) does watch it.
  var watchesHosts: Bool = {
    #if DEBUG
      if UITestFixture.liveDaemonDirectory != nil { return true }
    #endif
    return !AppEnvironment.current.isTestProcess
  }()

  /// Starts following `host`, once: a pane on it asked.
  func watch(_ host: HostID) {
    asked.insert(host)
    follow(host)
  }

  private func follow(_ host: HostID) {
    guard watchesHosts, tasks[host] == nil else { return }
    hosts[host] = .connecting
    tasks[host] = Task { [weak self] in await self?.run(host) }
  }

  /// Hosts a pane asked for (`watch`): kept when app-wide watching stops.
  private var asked: Set<HostID> = []
  private var everyHost: Task<Void, Never>?
  /// Whether every connected host is watched, pane or not (`watchEveryConnectedHost`).
  private(set) var watchesEveryHost = false
  /// Every host connected now, then each as it connects: `HostConnectionManager`'s, which never
  /// connects one itself. A seam for tests.
  var connectedHosts: @Sendable () async -> AsyncStream<HostID> = {
    await HostConnectionManager.shared.connectedHosts()
  }

  /// With Settings ▸ Labs ▸ Agents on (#760): this Mac's daemon from now, and every remote host as
  /// the app connects to it, are watched whether or not a pane shows one of their sessions, so a
  /// coding agent in a session no tab shows is known. A host whose link then drops keeps its
  /// records, shown stale, as a pane's host does. Off: back to watching only the hosts panes asked
  /// for; the others' records go.
  func watchEveryConnectedHost(_ on: Bool) {
    guard on != watchesEveryHost else { return }
    watchesEveryHost = on
    guard on else {
      everyHost?.cancel()
      everyHost = nil
      for host in Array(tasks.keys) where !asked.contains(host) { forget(host) }
      return
    }
    // A test process or a fixture launch with no daemon of its own follows nothing (`watchesHosts`).
    guard watchesHosts else { return }
    follow(.local)
    let connectedHosts = self.connectedHosts
    everyHost = Task { [weak self] in
      for await host in await connectedHosts() {
        guard !Task.isCancelled, let self, self.watchesEveryHost else { return }
        self.follow(host)
      }
    }
  }

  /// Whether this app answers held requests (#770): every subscription says so with `answers`,
  /// so a host's daemon holds a request for a session no tab shows. Follows Settings ▸ Labs ▸
  /// Agents (`AgentsDirectory.start`).
  private(set) var answers = false

  /// Says `on` to every host followed now, on the connection it already has (the daemon swaps its
  /// subscriber in one step and sends a fresh snapshot), and to every host followed from now. Off
  /// is sent before app-wide watching stops, so no host's daemon is left holding requests for an
  /// app that no longer shows them.
  func setAnswers(_ on: Bool) {
    guard on != answers else { return }
    answers = on
    for connection in connections.values {
      Task { try? await connection.resubscribeProgramStatus(answers: on) }
    }
  }

  /// A removed host: everything about it goes now, and late events for it are ignored.
  func forget(_ host: HostID) {
    asked.remove(host)
    tasks.removeValue(forKey: host)?.cancel()
    connections.removeValue(forKey: host)
    pendingSeen = pendingSeen.filter { $0.value.host != host }
    snapshotted.remove(host)
    hosts.removeValue(forKey: host)
    let gone = Set(sessions.filter { $0.value.host == host }.keys)
    for id in gone { sessions.removeValue(forKey: id) }
    notify(Change(host: host, sessions: gone, isLaunchSnapshot: false))
  }

  /// Puts `session`'s records in with no daemon: the UI-test fixture's seam (`UITestFixture`).
  func seed(
    _ session: UUID, host: HostID = .local, reporting: Bool = true,
    records: [ProgramStatusRecord], stale: Bool = false, boot: String = "fixture",
    resume: ProgramResumeReport = .unknown, resumeFailed: Bool = false,
    resumeStarted: Bool = false, resumeDeclined: Bool = false,
    detail: ProgramStatusDetail = .init()
  ) {
    hosts[host] = stale ? .stale : .live
    _ = store(
      ProgramStatusSession(
        host: host, boot: boot, revision: 1, reporting: reporting, records: records,
        resume: resume, resumeFailed: resumeFailed, resumeStarted: resumeStarted,
        resumeDeclined: resumeDeclined, detail: detail),
      for: session)
    notify(Change(host: host, sessions: [session], isLaunchSnapshot: false))
  }

  func rollup(for session: UUID) -> ProgramStatusRollup? {
    guard let record = sessions[session] else { return nil }
    return record.rollup(stale: hosts[record.host] == .stale, heldCounts: answers)
  }

  /// A run session's state as its supervisor last wrote it (#522), or nil for a session this
  /// monitor has no run state for.
  func run(for session: UUID) -> String? { sessions[session]?.run }

  /// What `session`'s daemon, numbering its sessions as `boot`, last said of its resume record
  /// (#824); nil while it says nothing of the session: not heard of yet, ended, or its host gone.
  func resume(for session: UUID) -> (boot: String, report: ProgramResumeReport)? {
    sessions[session].map { ($0.boot, $0.resume) }
  }

  /// Whether the program `session` was started to resume exited with an error at once (#825).
  func resumeFailed(for session: UUID) -> Bool { sessions[session]?.resumeFailed ?? false }

  /// Whether the program `session` was started to resume really started (#825).
  func resumeStarted(for session: UUID) -> Bool { sessions[session]?.resumeStarted ?? false }

  /// Whether the daemon declined the resume `session` was started for (#825).
  func resumeDeclined(for session: UUID) -> Bool { sessions[session]?.resumeDeclined ?? false }

  /// Whether the host's daemon has told this monitor about `session` and not said it ended.
  func hasSession(_ session: UUID) -> Bool { sessions[session] != nil }

  /// Whether `host`'s current subscription has delivered its snapshot, so a session missing from
  /// `sessions` is known to be gone rather than not yet heard of.
  func hasSnapshot(of host: HostID) -> Bool {
    snapshotted.contains(host) && hosts[host] == .live
  }

  /// The user has looked at `session`: its finished and failed records up to now go. With the link
  /// down it is sent once the host is back, after its snapshot; the revision keeps anything newer.
  func seen(_ session: UUID, states: [String]? = nil) {
    guard let record = sessions[session] else { return }
    let revision = revisions[session] ?? record.revision
    guard let connection = connections[record.host] else {
      pendingSeen[session] = (record.host, revision, states)
      return
    }
    Task {
      try? await connection.programStatusSeen(session: session, revision: revision, states: states)
    }
  }

  /// Give the pane its prompt even if another Mac is holding it (#965). Only the daemon
  /// knows whether the program that asked can show a prompt in this pane.
  func releaseForTerminal(_ session: UUID, focused: Bool) {
    guard focused, let record = sessions[session], !record.releaseSent,
      let held = record.detail.held, held.releaseOnFocus,
      let connection = connections[record.host]
    else { return }
    let id = held.id
    sessions[session]?.releaseSent = true
    Task {
      do {
        try await connection.releaseForTerminal(session: session, held: id)
      } catch {
        if sessions[session]?.detail.held?.id == id {
          sessions[session]?.releaseSent = false
        }
      }
    }
  }

  /// Clear status: every record of `session` goes, on the host and here at once.
  func clear(_ session: UUID) {
    guard var record = sessions[session] else { return }
    record.records = []
    record.reporting = false
    sessions[session] = record
    notify(Change(host: record.host, sessions: [session], isLaunchSnapshot: false))
    guard let connection = connections[record.host] else { return }
    Task { try? await connection.programStatusClear(session: session) }
  }

  // MARK: Following a host

  private func run(_ host: HostID) async {
    var backoff = ProgramStatusLimits.backoffFloor
    while !Task.isCancelled {
      let lost = Date()
      do {
        let connection = try await connect(host)
        let (events, continuation) = AsyncStream<ProgramStatusEvent>.makeStream()
        let answering = answers
        let availability = try await connection.subscribeProgramStatus(answers: answering) {
          continuation.yield($0)
        }
        guard !Task.isCancelled else { return }
        switch availability {
        case .available:
          backoff = ProgramStatusLimits.backoffFloor
          connections[host] = connection
          // The switch moved while the subscribe was on its way: `setAnswers` found no connection
          // here to tell, so this one says it now.
          if answers != answering {
            let now = answers
            Task { try? await connection.resubscribeProgramStatus(answers: now) }
          }
          var pending: [UUID: ProgramStatusSession] = [:]
          var inSnapshot = true
          for await event in events {
            guard !Task.isCancelled else { return }
            if case .lost = event { break }
            if inSnapshot,
              case .status(
                let boot, let session, let revision, let reporting, let records, let run,
                let resume, let resumeFailed, let resumeStarted, let resumeDeclined, let detail) =
                event
            {
              pending[session] = self.session(
                host: host, boot: boot, revision: revision, reporting: reporting, records: records,
                run: run, resume: resume, resumeFailed: resumeFailed, resumeStarted: resumeStarted,
                resumeDeclined: resumeDeclined, detail: detail)
              continue
            }
            if inSnapshot, case .snapshotComplete = event {
              inSnapshot = false
              replace(host: host, with: pending)
              continue
            }
            apply(event, host: host)
          }
          connections.removeValue(forKey: host)
          markStaleAfterGrace(host, since: lost)
        case .unsupported, .unavailable:
          let reason: String
          if case .unavailable(let why) = availability {
            reason = why
          } else {
            reason = "Program status: unavailable on this host"
          }
          hosts[host] = .unavailable(reason)
          let gone = Set(sessions.filter { $0.value.host == host }.keys)
          for id in gone { sessions.removeValue(forKey: id) }
          if !gone.isEmpty { notify(Change(host: host, sessions: gone, isLaunchSnapshot: false)) }
          // A daemon is replaced only by an app update, which relaunches this monitor too; a
          // remote host's may be upgraded by a later connect, so look again now and then.
          backoff = ProgramStatusLimits.backoffCeiling
        }
      } catch {
        if hosts[host] == .live { markStaleAfterGrace(host, since: lost) }
      }
      let (sleep, reconnected, wait) = (self.sleep, self.reconnected, backoff)
      await withTaskGroup(of: Void.self) { group in
        group.addTask { try? await sleep(wait) }
        group.addTask { await reconnected(host) }
        await group.next()
        group.cancelAll()
      }
      guard !Task.isCancelled else { return }
      backoff = min(backoff * 2, ProgramStatusLimits.backoffCeiling)
    }
  }

  private func markStaleAfterGrace(_ host: HostID, since: Date) {
    Task { [weak self] in
      guard let self else { return }
      try? await self.sleep(ProgramStatusLimits.staleGrace)
      guard self.connections[host] == nil, self.hosts[host] == .live else { return }
      self.hosts[host] = .stale
      Self.logger.info("program status: \(String(describing: host), privacy: .public) is stale")
      let affected = Set(self.sessions.filter { $0.value.host == host }.keys)
      self.notify(Change(host: host, sessions: affected, isLaunchSnapshot: false))
    }
  }

  /// The snapshot after a subscribe: it replaces whatever was kept for the host.
  private func replace(host: HostID, with snapshot: [UUID: ProgramStatusSession]) {
    let launch = snapshotted.insert(host).inserted
    var changed = Set<UUID>()
    for (id, old) in sessions where old.host == host && snapshot[id] == nil {
      sessions.removeValue(forKey: id)
      changed.insert(id)
    }
    let ended = changed
    // Focus may have moved while the link was down, even on a reconnect within staleGrace.
    for (id, new) in snapshot {
      if store(new, for: id) { changed.insert(id) }
      if new.detail.held?.releaseOnFocus == true {
        sessions[id]?.releaseSent = false
        changed.insert(id)
      }
    }
    let wasStale = hosts[host] == .stale
    hosts[host] = .live
    if wasStale {
      Self.logger.info("program status: \(String(describing: host), privacy: .public) is live")
      changed.formUnion(sessions.filter { $0.value.host == host }.keys)
    }
    notify(
      Change(
        host: host, sessions: changed, isLaunchSnapshot: launch, isSnapshot: true, ended: ended))
    for (session, seen) in pendingSeen where seen.host == host {
      pendingSeen.removeValue(forKey: session)
      guard sessions[session] != nil, let connection = connections[host] else { continue }
      Task {
        try? await connection.programStatusSeen(
          session: session, revision: seen.revision, states: seen.states)
      }
    }
  }

  private func apply(_ event: ProgramStatusEvent, host: HostID) {
    switch event {
    case .status(
      let boot, let session, let revision, let reporting, let records, let run, let resume,
      let resumeFailed, let resumeStarted, let resumeDeclined, let detail):
      let new = self.session(
        host: host, boot: boot, revision: revision, reporting: reporting, records: records,
        run: run, resume: resume, resumeFailed: resumeFailed, resumeStarted: resumeStarted,
        resumeDeclined: resumeDeclined, detail: detail)
      if store(new, for: session) {
        notify(Change(host: host, sessions: [session], isLaunchSnapshot: false))
      }
    case .ended(_, let session):
      revisions.removeValue(forKey: session)
      guard sessions.removeValue(forKey: session) != nil else { return }
      notify(Change(host: host, sessions: [session], isLaunchSnapshot: false, ended: [session]))
    case .snapshotComplete, .lost:
      break
    }
  }

  /// A session from a `status` event received now: its clock from the event's `now`, which is
  /// kept out of `detail` so a new `now` alone publishes nothing.
  private func session(
    host: HostID, boot: String, revision: UInt64, reporting: Bool, records: [ProgramStatusRecord],
    run: String?, resume: ProgramResumeReport, resumeFailed: Bool, resumeStarted: Bool,
    resumeDeclined: Bool, detail: ProgramStatusDetail
  ) -> ProgramStatusSession {
    var kept = detail
    kept.now = nil
    return ProgramStatusSession(
      host: host, boot: boot, revision: revision, reporting: reporting, records: records,
      run: run, resume: resume, resumeFailed: resumeFailed, resumeStarted: resumeStarted,
      resumeDeclined: resumeDeclined, detail: kept,
      clock: ProgramStatusClock(daemonNow: detail.now, receivedAt: now()))
  }

  /// Stores `new`, stamping when each waiting request was first seen, and says whether anything
  /// shown changed. A change to `progress` alone updates nothing on the main actor.
  private func store(_ new: ProgramStatusSession, for id: UUID) -> Bool {
    var new = new
    let old = sessions[id]
    let stamp = now()
    for record in new.records + [new.heldRecord].compactMap(\.self) where record.state == .blocked {
      let key = ProgramStatusSession.blockedKey(record)
      new.blockedSince[key] = old?.blockedSince[key] ?? stamp
    }
    revisions[id] = new.revision
    if let old, !new.differsVisibly(from: old) { return false }
    if let old, old.releaseSent, old.detail.held?.id == new.detail.held?.id {
      new.releaseSent = true
    }
    sessions[id] = new
    return true
  }

  private func notify(_ change: Change) {
    for listener in listeners.values { listener(change) }
  }
}
