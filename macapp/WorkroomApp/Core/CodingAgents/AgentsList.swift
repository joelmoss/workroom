import DaemonConnection
import Foundation
import Observation
import WorkroomDomain

/// The Agents list every surface draws (#761, #763): the directory's sessions as rows, grouped by
/// status (Needs you, Failed, Working, Finished, Idle, Ended) or by project (then Ended), filtered,
/// with each status's count. While the pointer is over the list its order holds still, so a row
/// never moves out from under a click; the new order applies when the pointer leaves.
///
/// A surface owns one (the sidebar's view and the tab each keep their own grouping, filter and
/// collapsed groups), calls `start()` as it appears and `stop()` as it goes, and reads `sections`
/// and `counts`.
@MainActor
@Observable
final class AgentsList {
  enum Grouping: String, CaseIterable, Sendable {
    case byStatus, byProject

    /// The segmented control's title.
    var title: String {
      switch self {
      case .byStatus: "By status"
      case .byProject: "By project"
      }
    }
  }

  /// One group of rows under its heading.
  struct Section: Identifiable, Equatable {
    /// Stable across updates: `status.<group>` or `project.<name>`, which `collapsed` keeps.
    let id: String
    /// The heading: "Needs you", or the project's name.
    let title: String
    /// The status group it lists: every section grouped by status, and Ended grouped by project.
    let status: AgentStatusGroup?
    var rows: [AgentRow]
    var isCollapsed = false

    /// Finished offers Clear All (`AgentsList.clearFinished`), and so does Ended while it lists a
    /// session the app keeps (`AgentsList.clearEnded`).
    var offersClearAll: Bool {
      switch status {
      case .finished: !rows.isEmpty
      case .ended: rows.contains(where: \.isRecordedEnded)
      default: false
      }
    }
  }

  /// The heading for rows in no project, when grouped by project.
  nonisolated static let noProject = "No project"

  /// The groups to draw, in order.
  private(set) var sections: [Section] = []
  /// How many rows each status has, whatever the filter: the header's counts.
  private(set) var counts: [AgentStatusGroup: Int] = [:]
  /// Every row, filter or not, in status order.
  private(set) var rows: [AgentRow] = []

  var grouping: Grouping = .byStatus {
    didSet { if grouping != oldValue { arrange(holding: false) } }
  }

  /// What the filter field holds: rows match every word of it in their title, project, workroom,
  /// terminal, program, message, right-now line, background shells or prompt
  /// (`AgentRow.searchText`).
  var filter = "" {
    didSet { if filter != oldValue { arrange(holding: false) } }
  }

  /// The pointer is over the list: updates refresh rows in place, and new rows join the end of
  /// their group, until it leaves, when the order catches up.
  var isPointerInside = false {
    didSet { if oldValue, !isPointerInside { arrange(holding: false) } }
  }

  /// The sections collapsed now, by id. Ended and the Agents tab's Running elsewhere start
  /// collapsed.
  private(set) var collapsed: Set<String> = Set(
    AgentStatusGroup.allCases.filter(\.isCollapsedByDefault).map { AgentsList.sectionID($0) }
  ).union([AgentsList.runningElsewhereID])

  /// The Agents tab's Running elsewhere group (`AgentsPastSessions`): its section id, which
  /// `collapsed` keeps as it does a status group's.
  nonisolated static let runningElsewhereID = "past.runningElsewhere"

  /// Where a session is, in names the user knows. A seam for tests.
  @ObservationIgnored var place: @MainActor (AgentSession) -> AgentPlace
  /// A session's tab's terminal title, when a tab shows it. A seam for tests.
  @ObservationIgnored var liveTitle: @MainActor (AgentSession) -> String? = { _ in nil }
  @ObservationIgnored var reader: any RightNowReader = NoRightNowReader()
  @ObservationIgnored var directory: AgentsDirectory
  @ObservationIgnored var monitor: ProgramStatusMonitor
  @ObservationIgnored private var following = false
  /// Each `start()`'s run: a stop ends it, so an observer from an earlier run never rebuilds.
  @ObservationIgnored private var generation = 0

  init(directory: AgentsDirectory = .shared, monitor: ProgramStatusMonitor = .shared) {
    self.directory = directory
    self.monitor = monitor
    place = { [directory] session in AgentsList.place(of: session, directory: directory) }
  }

  // MARK: Following the directory

  /// Follows the directory's sessions until `stop()`.
  func start() {
    guard !following else { return }
    following = true
    generation += 1
    follow(generation)
  }

  func stop() {
    following = false
    generation += 1
  }

  /// Rebuilds every row from the directory as it is: what changes a row without changing the
  /// session, such as a tab onto it opening or closing ("no tab open") or its terminal's title.
  /// A surface calls it when its window's tabs change.
  func refresh() { update(directory.sessions) }

  private func follow(_ generation: Int) {
    guard following, generation == self.generation else { return }
    endedStore?.loadIfNeeded()
    let (sessions, ended) = withObservationTracking {
      (directory.sessions, endedStore?.ended ?? [])
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.follow(generation) }
    }
    update(sessions, ended: ended)
  }

  /// The ended sessions the app keeps (#772), listed in Ended with the live rows; nil lists none
  /// (the panel, which shows only what a terminal still runs).
  @ObservationIgnored var endedStore: AgentsEndedStore?

  /// Rebuilds the rows from `sessions`: the coding agents among them (`AgentRow.isAgent`), and the
  /// kept `ended` sessions whose conversation no live one has taken up again.
  func update(_ sessions: [AgentSession], ended: [EndedAgent]? = nil) {
    let live = sessions.filter(AgentRow.isAgent).map {
      AgentRow(session: $0, place: place($0), liveTitle: liveTitle($0), reader: reader)
    }
    let kept = (ended ?? endedStore?.ended ?? [])
    update(rows: live + Self.endedRows(kept, live: sessions, running: running))
  }

  /// The conversations a host's daemon found running, and where (`AgentsPastSessions.running`),
  /// by `AgentConversation.key`: a kept ended session for one of them is running again, so it
  /// isn't listed once another row shows it (`endedRows`), and never resumes meanwhile.
  var running: [String: AgentRunningPlace] = [:] {
    didSet { if running != oldValue { update(directory.sessions) } }
  }

  /// The kept ended sessions' rows: one per conversation, none for a session still live, a
  /// conversation a live session has taken up again (Resume), which its own row shows, or one
  /// a host's daemon found running again (`running`) where a row shows it: outside Workroom,
  /// which Running elsewhere lists, or in a Workroom terminal with an agent row of its own. Until
  /// that terminal's row is listed (no hooks, and its agent hasn't reported yet), the kept row
  /// stays, its Resume off (`runningPlace`), so the conversation is never missing.
  nonisolated static func endedRows(
    _ ended: [EndedAgent], live sessions: [AgentSession],
    running: [String: AgentRunningPlace] = [:]
  ) -> [AgentRow] {
    let liveIDs = Set(sessions.map(\.id))
    let agentIDs = Set(sessions.filter(AgentRow.isAgent).map(\.id))
    let liveConversations = Set(
      sessions.compactMap { session -> String? in
        guard let agent = session.detail.agent, !agent.sessionId.isEmpty,
          let program = AgentProgram(hook: agent.program, app: nil).agent
        else { return nil }
        return AgentConversation(
          program: program, sessionID: agent.sessionId.lowercased(), host: session.host,
          profile: .unknown
        ).key
      })
    return ended.compactMap(AgentRow.init(ended:)).filter { row in
      guard !liveIDs.contains(row.id) else { return false }
      guard let key = row.ended?.conversation.key else { return true }
      guard !liveConversations.contains(key) else { return false }
      return running[key].map { !rowLists($0, agents: agentIDs) } ?? true
    }
  }

  /// Whether another row lists a conversation a host's daemon found running at `place`: Running
  /// elsewhere, for one outside Workroom; for one in a Workroom terminal, that terminal's own agent
  /// row, when `agents` (the sessions with one, `AgentRow.isAgent`) holds it. Until then, an Ended
  /// row for it stays, its Resume off, so the conversation is never missing (#844, #871).
  nonisolated static func rowLists(_ place: AgentRunningPlace, agents: Set<UUID>) -> Bool {
    switch place {
    case .elsewhere: true
    case .workroom(let session): session.map(agents.contains) ?? false
    }
  }

  /// The sessions with a row of their own (`AgentRow.isAgent`): what `rowLists` takes as `agents`.
  var agentSessionIDs: Set<UUID> {
    Set(directory.sessions.filter(AgentRow.isAgent).map(\.id))
  }

  /// Where `row`'s conversation runs again, when a host's daemon found it running (`running`),
  /// so its Resume is off: nil for a row with no conversation, one not running, or one the daemon
  /// still finds in the row's own terminal, which it hasn't seen leave yet.
  nonisolated static func runningPlace(
    of row: AgentRow, in running: [String: AgentRunningPlace]
  ) -> AgentRunningPlace? {
    guard let key = row.ended?.conversation.key, let place = running[key],
      place != .workroom(session: row.id)
    else { return nil }
    return place
  }

  /// Every conversation a row lists, by `AgentConversation.key`: what the past sessions leave
  /// out, since a row already shows each of them.
  var conversationKeys: Set<String> {
    Set(
      directory.sessions.compactMap { session -> String? in
        guard let agent = session.detail.agent, !agent.sessionId.isEmpty,
          let program = AgentProgram(hook: agent.program, app: nil).agent
        else { return nil }
        return AgentConversation(
          program: program,
          sessionID: agent.sessionId.lowercased(), host: session.host, profile: .unknown
        ).key
      }
    ).union(rows.compactMap { $0.ended?.conversation.key })
  }

  /// Takes `rows` as the list's, held in place while the pointer is over it.
  func update(rows newRows: [AgentRow]) {
    rows = Self.ordered(newRows)
    var counted: [AgentStatusGroup: Int] = [:]
    for row in rows { counted[row.group, default: 0] += 1 }
    if counted != counts { counts = counted }
    arrange(holding: isPointerInside)
  }

  // MARK: Actions

  func setCollapsed(_ sectionID: String, _ isCollapsed: Bool) {
    if isCollapsed { collapsed.insert(sectionID) } else { collapsed.remove(sectionID) }
    applyCollapsed()
  }

  /// Takes `collapsed` as the collapsed sections: what a surface kept from when it was last shown.
  func restoreCollapsed(_ collapsed: Set<String>) {
    guard collapsed != self.collapsed else { return }
    self.collapsed = collapsed
    applyCollapsed()
  }

  private func applyCollapsed() {
    let updated = sections.map { section -> Section in
      var section = section
      section.isCollapsed = collapsed.contains(section.id)
      return section
    }
    if updated != sections { sections = updated }
  }

  func toggleCollapsed(_ sectionID: String) {
    setCollapsed(sectionID, !collapsed.contains(sectionID))
  }

  /// Clear All on Finished: the user has seen every finished row shown, so the daemon drops their
  /// `done` records (`ProgramStatusMonitor.seen`, as focusing the terminal does) and they go Idle
  /// on its next event. A waiting or failed record in the same session stays.
  func clearFinished() {
    let finished = sections.filter { $0.status == .finished }.flatMap(\.rows)
      .filter { $0.group == .finished }
    for row in finished { monitor.seen(row.id, states: ["done"]) }
  }

  /// Clear All on Ended (#772): every ended session the app keeps goes. A conversation that ended
  /// in a terminal still open stays, as its terminal does.
  func clearEnded() { endedStore?.clearAll() }

  /// Clear on one ended row the app keeps.
  func clearEnded(_ row: AgentRow) {
    guard row.isRecordedEnded else { return }
    endedStore?.clear(row.id, host: row.host)
  }

  // MARK: Arranging

  private func arrange(holding: Bool) {
    var next = Self.sections(rows, grouping: grouping, filter: filter)
    if holding { next = Self.holding(sections, toward: next) }
    for index in next.indices { next[index].isCollapsed = collapsed.contains(next[index].id) }
    if next != sections { sections = next }
  }

  nonisolated static func sectionID(_ status: AgentStatusGroup) -> String { "status.\(status)" }
  nonisolated static func sectionID(project: String) -> String { "project.\(project)" }

  /// `rows` in the list's order: by status group; waiting rows longest waiting first (the order
  /// ⇧⌘M steps through), every other group most recent change first; a row whose time isn't known
  /// last; then by id, so the order holds still.
  nonisolated static func ordered(_ rows: [AgentRow]) -> [AgentRow] {
    rows.sorted { lhs, rhs in
      if lhs.group != rhs.group { return lhs.group < rhs.group }
      switch (lhs.since, rhs.since) {
      case (let left?, let right?) where left != right:
        return lhs.group == .needsYou ? left < right : left > right
      case (.some, nil): return true
      case (nil, .some): return false
      default: return lhs.id.uuidString < rhs.id.uuidString
      }
    }
  }

  /// The sections for `rows` (already `ordered`), matching `filter`: one per status that has rows,
  /// in status order; or one per project, by name, rows in status order inside each, with rows in
  /// no project after them, and then Ended, as By status has it (2026-11-28): an ended row is
  /// listed there, not in its project, so both groupings agree on what Ended holds.
  nonisolated static func sections(_ rows: [AgentRow], grouping: Grouping, filter: String)
    -> [Section]
  {
    let shown = rows.filter { $0.matches(filter) }
    switch grouping {
    case .byStatus:
      return AgentStatusGroup.allCases.compactMap { status in
        let members = shown.filter { $0.group == status }
        guard !members.isEmpty else { return nil }
        return Section(
          id: sectionID(status), title: status.title, status: status, rows: members)
      }
    case .byProject:
      let ended = shown.filter { $0.group == .ended }
      // A project's heading names no status, so a row says its own state in words.
      let live = shown.filter { $0.group != .ended }.map { $0.outsideStatusSection() }
      let byProject = Dictionary(grouping: live) { $0.place.project ?? "" }
      let names = byProject.keys.filter { !$0.isEmpty }.sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
      }
      var sections = names.map {
        Section(id: sectionID(project: $0), title: $0, status: nil, rows: byProject[$0] ?? [])
      }
      if let loose = byProject[""] {
        sections.append(
          Section(id: sectionID(project: ""), title: noProject, status: nil, rows: loose))
      }
      if !ended.isEmpty {
        sections.append(
          Section(
            id: sectionID(.ended), title: AgentStatusGroup.ended.title, status: .ended,
            rows: ended))
      }
      return sections
    }
  }

  /// `next` held to `previous`'s order: each section and row stays where it was, with its content
  /// refreshed; a row that has gone drops, and one that is new joins the end of its own section
  /// (or a new section after the rest). A row whose status changed stays where it was until the
  /// order is applied.
  nonisolated static func holding(_ previous: [Section], toward next: [Section]) -> [Section] {
    let fresh = Dictionary(
      next.flatMap(\.rows).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var placed = Set<UUID>()
    var held = previous.map { section -> Section in
      var section = section
      section.rows = section.rows.compactMap { previous in
        guard let row = fresh[previous.id] else { return nil }
        // Until the row moves, its old heading may name the wrong status.
        return section.status == row.group ? row : row.outsideStatusSection()
      }
      placed.formUnion(section.rows.map(\.id))
      return section
    }
    for section in next {
      let newcomers = section.rows.filter { !placed.contains($0.id) }
      guard !newcomers.isEmpty else { continue }
      if let index = held.firstIndex(where: { $0.id == section.id }) {
        held[index].rows += newcomers
      } else {
        var added = section
        added.rows = newcomers
        held.append(added)
      }
      placed.formUnion(newcomers.map(\.id))
    }
    return held.filter { !$0.rows.isEmpty }
  }

  // MARK: Places

  /// Where `session` is: its workroom and project as a window lists them (a remote workroom's
  /// names live only there), else what the session says of itself (`AgentPlace.fallback`); "no
  /// tab open" when no tab shows it.
  static func place(of session: AgentSession, directory: AgentsDirectory) -> AgentPlace {
    var place = AgentPlace.fallback(
      for: session, hasTab: directory.lastFocusedPane(of: session.id) != nil)
    guard session.host != .local else { return place }
    let target = session.workroom.flatMap { key in
      WindowRegistry.shared.allStores.lazy.compactMap {
        $0.agentsTarget(forSessionWorkroom: key, on: session.host)
      }.first
    }
    if let target {
      place.workroom = target.title
      if let project = target.id.projectPath {
        place.project = (project as NSString).lastPathComponent
      }
    }
    place.host = target?.machineName ?? target?.hostKind ?? "remote host"
    return place
  }
}
