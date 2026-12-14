import DaemonConnection
import Foundation
import Observation
import WorkroomDomain
import WorkroomWire

/// One terminal session the app knows program status for, with or without a tab (#760): what the
/// Agents tab and panel list, and what `AgentsNavigator` opens.
struct AgentSession: Identifiable, Equatable {
  /// The daemon's session id.
  let id: UUID
  let host: HostID
  /// What its records mean, as a tab's mark reads them; `stale` while its host's link is down.
  var rollup: ProgramStatusRollup
  /// What the session is tagged with (`TerminalTarget.sessionWorkroomKey`): nil for one
  /// `workroom new` made from no pane, or until its host's session list has been read.
  var workroom: String?
  /// Its project's path, as its tab tagged it.
  var project: String?
  /// Its label (#694), the name its tab shows when the user named it.
  var label: String?
  /// The name a tab onto it shows unnamed: its label, else its shell and folder
  /// (`DetachedSessionList.name`). Nil until its host's session list has been read.
  var name: String?
  /// The folder it runs in, on its host.
  var workingDirectory: String?
  /// `workroom new` made it from no pane, so it belongs to no workroom (#693,
  /// `DetachedSessionList.isUnscopedNew`).
  var isUnscopedNew = false
  /// When its state last changed, its coding agent's hook reports and its held request (#762,
  /// ADR 0084), stamped on its daemon's clock.
  var detail = ProgramStatusDetail()
  /// Places `detail`'s and the records' stamps on this Mac's clock.
  var clock = ProgramStatusClock()
  /// Its host's daemon can be answered: false once it refused an answer as `unsupported` (a
  /// daemon that predates answering), until its next subscription's snapshot. Every surface hides
  /// the answer buttons while it is false, and offers Go to Terminal.
  var canAnswer = true
  /// The tool its coding agent ran last in this turn, kept between tools (its hooks clear
  /// `detail.agent.tool` after each one) so a Working row's right-now line holds still; nil once
  /// the turn stops working.
  var lastTool: ProgramStatusAgentTool?
}

/// A tab showing a session: where `AgentsNavigator` goes first.
struct AgentPane: Equatable {
  /// The window, or the Quick Terminal's panel, that holds it.
  let holder: ObjectIdentifier
  let target: TerminalTarget.ID
  let tab: TerminalTab.ID
}

/// Every session the app knows program status for, on every connected host, pane or not (#760):
/// the monitor's rollups with each session's identity, read from its host's session list. App-wide
/// and one instance (`shared`), kept only while Settings ▸ Labs ▸ Agents is on; empty while off.
@MainActor
@Observable
final class AgentsDirectory {
  static let shared = AgentsDirectory()

  /// Waiting longest first, then every other session, by host and id so the order holds still.
  private(set) var sessions: [AgentSession] = []

  /// How many coding agents wait on the user (Needs you: a held request or a waiting record), as
  /// the Agents tab's badge counts them (#754).
  var needsYouCount: Int {
    sessions.count { $0.detail.held != nil || !$0.rollup.blocked.isEmpty }
  }

  @ObservationIgnored var monitor: ProgramStatusMonitor = .shared
  /// A host's sessions as its daemon lists them: this Mac's helpers', or over the connection
  /// already there for a remote host, never a new one. A seam for tests.
  /// A host's session list, or nil when the read failed (the host's connection dropped, say).
  @ObservationIgnored var listSessions: (HostID) async -> [SessionDescriptor]? =
    AgentsDirectory.hostSessions

  private static func hostSessions(_ host: HostID) async -> [SessionDescriptor]? {
    guard host != .local else { return await PersistentSessionService.shared.liveSessions() }
    return try? await HostConnectionManager.shared.sessions(on: host)
  }
  /// Every holder of tabs, and the order tabs were last focused in, for `lastFocusedPane`.
  @ObservationIgnored var holders: () -> [any NotifyingHost] = {
    WindowRegistry.shared.notifyingHosts
  }
  @ObservationIgnored var paneRecency: () -> [TerminalTab.ID] = { SwitcherRecency.shared.panes.ids }

  @ObservationIgnored private(set) var isActive = false
  @ObservationIgnored private var listener: UUID?
  @ObservationIgnored private var following: Task<Void, Never>?
  @ObservationIgnored private var entries: [UUID: AgentSession] = [:]
  @ObservationIgnored private var descriptors: [UUID: SessionDescriptor] = [:]
  /// Sessions a read of their host's list did not name (a session that ended as it was read, or a
  /// helper the list cannot reach): not read again for them alone.
  @ObservationIgnored private var unlisted: Set<UUID> = []
  @ObservationIgnored private var reading: Set<HostID> = []
  @ObservationIgnored private var readAgain: Set<HostID> = []

  /// Follows the Labs switch for the app: with it on, every connected host is watched
  /// (`ProgramStatusMonitor.watchEveryConnectedHost`), this directory is kept, and ⇧⌘M reaches
  /// sessions no tab shows; off, all three go back to what they were. Once, at launch.
  func start(lab: AgentsLab = .shared, alerts: ProgramStatusAlerts = .shared) {
    guard following == nil else { return }
    following = Task { [weak self] in
      for await on in lab.updates() {
        guard let self else { return }
        // Before watching changes, so a host followed from now subscribes saying it, and a host
        // about to be let go is told first.
        self.monitor.setAnswers(on)
        self.monitor.watchEveryConnectedHost(on)
        self.setActive(on)
        alerts.recomputeWaiting()
      }
    }
  }

  /// Keeps the directory (on), or empties it and stops listening (off).
  func setActive(_ on: Bool) {
    guard on != isActive else { return }
    isActive = on
    if on {
      listener = monitor.addListener { [weak self] change in self?.apply(change) }
      update(Set(monitor.sessions.keys))
    } else {
      if let listener { monitor.removeListener(listener) }
      listener = nil
      entries = [:]
      descriptors = [:]
      unlisted = []
      readAgain = []
      cannotAnswer = []
      if !sessions.isEmpty { sessions = [] }
    }
  }

  func session(_ id: UUID) -> AgentSession? { entries[id] }

  /// Hosts whose daemon refused an answer as `unsupported`: they predate answering.
  @ObservationIgnored private var cannotAnswer: Set<HostID> = []

  /// `host`'s daemon can't be answered (`AgentSession.canAnswer`): its rows lose their answer
  /// buttons until its next subscription's snapshot, which may be a newer daemon's.
  func markCannotAnswer(_ host: HostID) {
    guard cannotAnswer.insert(host).inserted else { return }
    for (id, entry) in entries where entry.host == host { entries[id]?.canAnswer = false }
    publish()
  }

  /// The tab showing `session` that was focused last, in any window or the Quick Terminal; nil
  /// when no tab shows it.
  func lastFocusedPane(of session: UUID) -> AgentPane? {
    let recency = paneRecency()
    let panes = holders().flatMap { holder in
      holder.terminals.attachments(of: session).map {
        AgentPane(holder: ObjectIdentifier(holder), target: $0.target, tab: $0.tab)
      }
    }
    return panes.min {
      (recency.firstIndex(of: $0.tab) ?? .max) < (recency.firstIndex(of: $1.tab) ?? .max)
    }
  }

  // MARK: Following the monitor

  func apply(_ change: ProgramStatusMonitor.Change) {
    guard isActive else { return }
    keepEnded(change.ended)
    if change.isSnapshot, cannotAnswer.remove(change.host) != nil {
      for (id, entry) in entries where entry.host == change.host { entries[id]?.canAnswer = true }
    }
    update(change.sessions)
    if change.isSnapshot { publish() }
  }

  /// Where a session whose terminal ended is kept (#772). A seam for tests.
  @ObservationIgnored var endedStore: AgentsEndedStore = .shared

  /// The Resumes under way, which a session reporting its conversation ends (#772). A seam.
  @ObservationIgnored var resumesInFlight: AgentResumesInFlight = .shared

  /// Whether the app still has the workroom a session was tagged `key` on `host` with (#772): a
  /// session of one it no longer has (deleted here, from another Mac or the CLI, or being deleted)
  /// is never kept as Ended. A seam for tests.
  @ObservationIgnored var hasWorkroom: @MainActor (_ key: String, _ host: HostID) -> Bool = {
    ProjectStore.shared.hasSessionWorkroom($0, on: $1)
  }

  /// Keeps each of `ended`, sessions whose terminal ended on their host, that was a Claude Code or
  /// Codex conversation its hooks named, as it was last known, so the Ended group still lists it.
  private func keepEnded(_ ended: Set<UUID>) {
    for id in ended {
      guard let entry = entries[id] else { continue }
      if let key = entry.workroom, !hasWorkroom(key, entry.host) { continue }
      var place = AgentsList.place(of: entry, directory: self)
      place.hasTab = false
      if let record = EndedAgent(entry, place: place) { endedStore.record(record) }
    }
  }

  private func update(_ ids: Set<UUID>) {
    var toRead: Set<HostID> = []
    for id in ids {
      // A run tab's session is Run's, never a terminal to open (#522).
      guard let status = monitor.sessions[id], status.run == nil,
        let rollup = monitor.rollup(for: id)
      else {
        entries.removeValue(forKey: id)
        descriptors.removeValue(forKey: id)
        unlisted.remove(id)
        continue
      }
      var entry = Self.entry(id, status: status, rollup: rollup, descriptor: descriptors[id])
      entry.canAnswer = !cannotAnswer.contains(status.host)
      entry.lastTool = Self.lastTool(entry, before: entries[id])
      entries[id] = entry
      // A Resume of its conversation is no longer under way once it runs here (#772).
      if let agent = entry.detail.agent, !agent.ended {
        resumesInFlight.reported(program: agent.program, sessionID: agent.sessionId)
      }
      if descriptors[id] == nil, !unlisted.contains(id) { toRead.insert(status.host) }
    }
    publish()
    for host in toRead { read(host) }
  }

  /// Reads `host`'s session list for the identity of its sessions; one read per host at a time,
  /// and one more after it when a session was heard of meanwhile.
  private func read(_ host: HostID) {
    guard reading.insert(host).inserted else {
      readAgain.insert(host)
      return
    }
    Task { [weak self] in
      while let self {
        self.readAgain.remove(host)
        let listed = await self.listSessions(host)
        guard self.isActive else { break }
        // A read that failed names no session as missing: the next update reads again.
        if let listed { self.described(host, by: listed) }
        guard self.readAgain.contains(host) else { break }
      }
      self?.reading.remove(host)
    }
  }

  private func described(_ host: HostID, by listed: [SessionDescriptor]) {
    for descriptor in listed {
      guard let id = descriptor.identifier.uuid, entries[id]?.host == host else { continue }
      descriptors[id] = descriptor
      unlisted.remove(id)
    }
    for (id, entry) in entries where entry.host == host {
      if descriptors[id] == nil { unlisted.insert(id) }
      var described = Self.entry(
        id, host: host, rollup: entry.rollup, descriptor: descriptors[id])
      described.detail = entry.detail
      described.clock = entry.clock
      described.canAnswer = entry.canAnswer
      described.lastTool = entry.lastTool
      entries[id] = described
    }
    publish()
  }

  /// `entry`'s tool, else the one it ran last while its turn is still working; nil once it stops,
  /// so the next turn never shows the last one's tool.
  nonisolated static func lastTool(
    _ entry: AgentSession, before: AgentSession?
  ) -> ProgramStatusAgentTool? {
    if let tool = entry.detail.agent?.tool { return tool }
    return entry.rollup.working ? before?.lastTool : nil
  }

  private static func entry(
    _ id: UUID, status: ProgramStatusSession, rollup: ProgramStatusRollup,
    descriptor: SessionDescriptor?
  ) -> AgentSession {
    var entry = entry(id, host: status.host, rollup: rollup, descriptor: descriptor)
    entry.detail = status.detail
    entry.clock = status.clock
    return entry
  }

  private static func entry(
    _ id: UUID, host: HostID, rollup: ProgramStatusRollup, descriptor: SessionDescriptor?
  ) -> AgentSession {
    let label = descriptor.flatMap {
      TerminalPanes.cleanedName($0.value(forMetadataKey: SessionMetadataKey.title))
    }
    return AgentSession(
      id: id, host: host, rollup: rollup,
      workroom: descriptor?.value(forMetadataKey: SessionMetadataKey.workroom),
      project: descriptor?.value(forMetadataKey: SessionMetadataKey.project),
      label: label.flatMap { TerminalState.isNumberedName($0) ? nil : $0 },
      name: descriptor.map(DetachedSessionList.name(of:)),
      workingDirectory: descriptor?.workingDirectory,
      isUnscopedNew: descriptor.map(DetachedSessionList.isUnscopedNew) ?? false)
  }

  private func publish() {
    let ordered = entries.values.sorted { lhs, rhs in
      switch (lhs.rollup.blockedSince, rhs.rollup.blockedSince) {
      case (let left?, let right?) where left != right: return left < right
      case (.some, nil): return true
      case (nil, .some): return false
      default:
        return (String(describing: lhs.host), lhs.id.uuidString)
          < (String(describing: rhs.host), rhs.id.uuidString)
      }
    }
    if ordered != sessions { sessions = ordered }
  }
}

extension ProjectStore {
  /// Whether a session tagged `key` on `host` (`TerminalTarget.sessionWorkroomKey`) belongs to a
  /// workroom or project root still listed (#772): on a remote host the workroom whose own id it
  /// is, on this Mac the workroom or root its tag encodes. A standalone terminal or a terminal
  /// group, which no delete takes, always does.
  func hasSessionWorkroom(_ key: String, on host: HostID) -> Bool {
    guard host == .local else {
      return projects.contains { project in
        project.workrooms.contains {
          let target = $0.target(inProject: project.path)
          return target.hostID == host && target.sessionWorkroomKey == key
        }
      }
    }
    switch TargetID(encoded: key) {
    case .root(let path): return project(at: path) != nil
    case .workroom(let path, let name):
      return project(at: path)?.workrooms.contains { $0.name == name } ?? false
    case .creation, .standalone, .terminalGroup, nil: return true
    }
  }
}
