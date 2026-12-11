import DaemonConnection
import Foundation
import OSLog
import Observation
import WorkroomDomain

/// Where a past conversation's cwd is, in the names the user knows.
struct AgentPastMatch: Equatable, Sendable {
  var project: String?
  var workroom: String?
  /// What its sessions are tagged with, which Resume opens in.
  var workroomKey: String?
}

/// Where a conversation the `transcripts` read found belongs in the Agents tab.
enum AgentPastPlacement: Equatable, Sendable {
  /// Not known to be running: Ended, with Resume.
  case ended
  /// Running in a terminal outside Workroom: Running elsewhere, with no Resume, since resuming it
  /// would run it twice.
  case runningElsewhere
  /// Running in a Workroom terminal: Ended, with Resume off, until that terminal's own row lists
  /// it (`AgentsPastSessions.visible`); then in neither (#871).
  case inWorkroom
}

/// Where a conversation a host's daemon found running runs (`AgentsPastSessions.running`).
enum AgentRunningPlace: Equatable, Sendable {
  /// In a terminal outside Workroom: Running elsewhere lists it.
  case elsewhere
  /// In the Workroom terminal whose daemon session is `session`; nil when the daemon named none
  /// that is a UUID.
  case workroom(session: UUID?)

  init(_ running: ProgramStatusTranscriptRunning) {
    self =
      running.isInWorkroom
      ? .workroom(session: running.session.flatMap(UUID.init(uuidString:))) : .elsewhere
  }

  static let elsewhereNote = "Running in a terminal outside Workroom. Resume it there."
  /// The conversation runs again in another Workroom terminal (#844).
  static let workroomNote = "Running again in a Workroom terminal. Resume it there."

  /// What an Ended row's Resume, and its agent card, say while its conversation runs here.
  var note: String {
    switch self {
    case .elsewhere: Self.elsewhereNote
    case .workroom: Self.workroomNote
    }
  }
}

/// One past conversation in the Ended group (#772): what the program recorded of it, read by the
/// host's daemon. Every text came from the transcript, so it is shown as plain text only.
struct AgentPastRow: Identifiable, Equatable, Sendable {
  /// `AgentConversation.key`.
  let id: String
  let conversation: AgentConversation
  /// Claude's title for it, else its first prompt; nil for neither.
  let title: String?
  let firstPrompt: String?
  /// Where it ran, on its host: `~` for this Mac's home.
  let cwdLine: String
  let branch: String?
  let model: String?
  let messages: Int
  let messagesCapped: Bool
  /// When its transcript last changed, on this Mac's clock as near as its host's allows.
  let updatedAt: Date?
  /// Its workroom, when a window lists one there.
  let match: AgentPastMatch?
  /// The host it is on; nil for this Mac.
  let hostName: String?
  /// Its program is still running it, as the host's daemon found it; nil when it isn't known to
  /// be.
  let running: ProgramStatusTranscriptRunning?

  init?(
    _ row: ProgramStatusTranscript, host: HostID, hostName: String?, match: AgentPastMatch?
  ) {
    guard let conversation = AgentConversation(transcript: row, host: host),
      let cwd = conversation.cwd
    else { return nil }
    id = conversation.key
    self.conversation = conversation
    title = row.title.flatMap(Self.plain)
    firstPrompt = row.firstPrompt.flatMap(Self.plain)
    cwdLine = Self.cwdLine(cwd, onThisMac: host == .local)
    branch = row.branch.flatMap(Self.plain)
    model = row.model.flatMap(Self.plain)
    messages = max(0, row.messages)
    messagesCapped = row.messagesCapped
    updatedAt = row.updatedAt > 0 ? Date(timeIntervalSince1970: Double(row.updatedAt) / 1000) : nil
    self.match = match
    self.hostName = hostName
    running = row.running
  }

  var program: AgentProgram { .agent(conversation.program) }

  /// Which group lists it: Ended, Running elsewhere, or, for one a Workroom terminal runs, Ended
  /// until that terminal's own row shows it.
  var placement: AgentPastPlacement {
    guard let running else { return .ended }
    return running.isInWorkroom ? .inWorkroom : .runningElsewhere
  }

  /// Where it runs, when the host's daemon found it running: outside Workroom, or in the Workroom
  /// terminal of its session.
  var runningPlace: AgentRunningPlace? { running.map(AgentRunningPlace.init) }

  /// Whether it offers Resume and Copy Resume Command: only one not known to be running, since
  /// resuming a running one would run it twice.
  var offersResume: Bool { placement == .ended }

  /// The row's title line: its title, else its first prompt, else the program's own words.
  var heading: String { title ?? firstPrompt ?? "Untitled conversation" }

  /// "acme-app / vivid-wheat · main · claude-opus-4-5 · 12 messages".
  var metaLine: String {
    var parts: [String] = []
    if let match {
      switch (match.project, match.workroom) {
      case (let project?, let workroom?) where project != workroom:
        parts.append("\(project) / \(workroom)")
      case (_, let workroom?): parts.append(workroom)
      case (let project?, nil): parts.append(project)
      default: break
      }
    }
    if let branch { parts.append(branch) }
    if let model { parts.append(model) }
    parts.append(messageCount)
    if let hostName { parts.append(hostName) }
    return parts.joined(separator: " · ")
  }

  var messageCount: String {
    let count = messagesCapped ? "\(messages)+" : "\(messages)"
    return messages == 1 && !messagesCapped ? "1 message" : "\(count) messages"
  }

  /// Everything the filter matches: title, cwd, branch and first prompt (#772), and the program
  /// and workroom it ran in.
  var searchText: String {
    [
      title, firstPrompt, conversation.cwd, cwdLine, branch, model, program.name, match?.workroom,
      match?.project,
    ].compactMap { $0 }.joined(separator: "\n")
  }

  func matches(_ query: String) -> Bool {
    let words = query.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return true }
    let text = searchText
    return words.allSatisfy {
      text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
  }

  /// `text` on one line, with no control or format characters (a bidi override would make a
  /// title read as something it isn't); nil when nothing is left.
  static func plain(_ text: String) -> String? {
    let scalars = text.unicodeScalars.map { scalar -> Character in
      if CharacterSet.newlines.contains(scalar) || scalar == "\t" { return " " }
      if CharacterSet.controlCharacters.contains(scalar)
        || scalar.properties.generalCategory == .format
      {
        return "\u{FFFD}"
      }
      return Character(scalar)
    }
    return ProgramStatusPresentation.oneLine(String(scalars))
  }

  /// `cwd` as the row shows it: plain, and with this Mac's home as `~`.
  static func cwdLine(_ cwd: String, onThisMac: Bool) -> String {
    let shown = plain(cwd) ?? cwd
    guard onThisMac else { return shown }
    return (shown as NSString).abbreviatingWithTildeInPath
  }
}

/// The past Claude Code and Codex conversations the Agents tab's Ended group lists (#772): every
/// one on this Mac and each connected host, from each host's `transcripts` of all its folders.
/// Newest first, without the conversations a row already shows. Read when the tab is first shown,
/// quietly when it is shown again after `staleAfter`, and quietly every `refreshInterval` while it
/// stays shown (`refreshWhileShown`), so Running elsewhere stays current; a reply a newer read
/// overtook is dropped. A conversation still running doesn't resume: one running outside Workroom
/// is listed in the tab's Running elsewhere, and one a Workroom terminal runs stays in Ended, its
/// Resume off, until that terminal's own row lists it (`AgentPastPlacement`).
@MainActor
@Observable
final class AgentsPastSessions {
  enum Phase: Equatable {
    case idle, loading, loaded
  }

  /// The rows, newest first.
  private(set) var rows: [AgentPastRow] = []
  /// Every conversation a host's daemon found running, by `AgentConversation.key`, and where:
  /// outside Workroom, or in a Workroom terminal. An ended session the app keeps for one of them
  /// is running again, so it never resumes, even when its terminal reports no conversation id, as
  /// without the hooks (#844); `AgentsList.endedRows` says when it is listed.
  private(set) var running: [String: AgentRunningPlace] = [:]
  private(set) var phase: Phase = .idle
  /// Some host said older conversations may exist past the limit: Show More asks for more.
  private(set) var canShowMore = false
  /// A host's daemon couldn't be asked (not connected, or it failed): its rows are missing.
  private(set) var unreachable: Set<HostID> = []
  /// A host was still looking through its transcripts when it answered: the rows are what it had
  /// found by then, more may come, and it is asked again after `lookingDelay`. While this holds,
  /// no list is final, so an empty one is not "none".
  private(set) var looking = false

  /// How many rows each host is asked for, and the most it may be.
  nonisolated static let pageSize = 200
  nonisolated static let maxLimit = 1000
  /// How many times a reply cut short by the host's read budget is asked again before the rows
  /// shown stand.
  nonisolated static let maxRetries = 3

  /// How long to wait before asking a host that was still looking again: 2 s the first time,
  /// then 5 s each time after.
  nonisolated static func lookingDelay(_ attempt: Int) -> Duration {
    attempt == 0 ? .seconds(2) : .seconds(5)
  }

  /// One host's answer: its rows, whether more may exist past the limit, and whether the host
  /// was still looking when it answered.
  struct HostRead: Equatable, Sendable {
    var rows: [ProgramStatusTranscript]
    var more: Bool
    var pending: Bool
  }

  /// The wait before asking again while a host is still looking. A seam for tests.
  @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = {
    try await Task.sleep(for: $0)
  }

  /// A host's `transcripts`: over the connection program status has, never a new one. A seam for
  /// tests and the UI-test fixture.
  @ObservationIgnored var fetch:
    @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
      ProgramStatusTranscriptsReply = AgentsPastSessions.daemonFetch
  /// The hosts All asks: this Mac and every remote host program status is live on.
  @ObservationIgnored var allHosts: @MainActor () -> [HostID] = {
    [.local]
      + ProgramStatusMonitor.shared.hosts.filter { $0.key != .local && $0.value == .live }
      .map(\.key)
  }
  /// The workroom a conversation's cwd is in, on its host. A seam for tests.
  @ObservationIgnored var match: @MainActor (HostID, String) -> AgentPastMatch? =
    AgentsPastSessions.windowMatch
  /// A host's name, for rows from another host.
  @ObservationIgnored var hostName: @MainActor (HostID) -> String? = AgentsPastSessions.windowHost

  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var limit = AgentsPastSessions.pageSize
  @ObservationIgnored private var loading: Task<Void, Never>?

  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "agents")

  /// Reads them once, the first time the group is shown.
  func loadIfNeeded() {
    guard phase == .idle else { return }
    reload()
  }

  /// How old the last read may be when the tab is shown again before it is read again, so a
  /// conversation that ended in another terminal moves from Running elsewhere to Ended. The
  /// daemon caches what it read, so asking again is cheap.
  nonisolated static let staleAfter: TimeInterval = 30

  /// The clock `staleAfter` is measured on. A seam for tests.
  @ObservationIgnored var now: @MainActor () -> Date = { Date() }

  /// The tab is shown again: once read, reads again quietly when the last read is older than
  /// `staleAfter`, with no spinner and the rows shown kept until the new ones are in. Before the
  /// first read it does nothing: that starts when a group listing them is first shown.
  func refreshIfStale() {
    guard phase == .loaded, let loadedAt, now().timeIntervalSince(loadedAt) >= Self.staleAfter
    else { return }
    reload(limit: limit, quietly: true)
  }

  /// How often the rows are read again while the tab stays shown: a Codex thread stays marked
  /// running about 60 s after it quits, so Running elsewhere lets it go within a minute or so.
  /// The daemon rereads only the transcripts that changed, so asking is cheap.
  nonisolated static let refreshInterval: Duration = .seconds(30)

  /// While the tab is shown: reads the rows again quietly every `refreshInterval`, until the task
  /// it runs in is cancelled as the tab goes.
  func refreshWhileShown() async {
    while true {
      do { try await Task.sleep(for: Self.refreshInterval) } catch { return }
      refreshQuietly()
    }
  }

  /// Once read, reads them again quietly, as many as are listed, with no spinner and the rows
  /// shown kept until the new ones are in. Not while a host is still looking: its own asks again
  /// every few seconds keep the rows current.
  func refreshQuietly() {
    guard phase == .loaded, !looking else { return }
    reload(limit: limit, quietly: true)
  }

  /// When the rows were last read, on `now`'s clock. Observed: the Ended rows word when they were
  /// last active as of it (`AgentLastActive`), so each read draws them again.
  private(set) var loadedAt: Date?

  /// Show More: asks each host for more, up to `maxLimit`.
  func showMore() {
    guard canShowMore else { return }
    reload(limit: min(limit + Self.pageSize, Self.maxLimit))
  }

  /// Ended's rows for `filter`, without any conversation in `shown` (rows the list already has):
  /// those not known to be running, and those running in a Workroom terminal that has no agent row
  /// yet (`agents`, the sessions with one: `AgentsList.agentSessionIDs`), as without the hooks
  /// until its agent first reports, so the conversation is never missing (#871).
  func visible(filter: String, excluding shown: Set<String>, agents: Set<UUID> = [])
    -> [AgentPastRow]
  {
    rows.filter { row in
      guard !shown.contains(row.id), row.matches(filter) else { return false }
      return row.runningPlace.map { !AgentsList.rowLists($0, agents: agents) } ?? true
    }
  }

  /// Running elsewhere's rows for `filter`, without any conversation in `shown`: those running in
  /// a terminal outside Workroom.
  func visibleRunningElsewhere(filter: String, excluding shown: Set<String>) -> [AgentPastRow] {
    rows.filter {
      $0.placement == .runningElsewhere && !shown.contains($0.id) && $0.matches(filter)
    }
  }

  /// `conversation` as its host's daemon read it, when it lists it: the profile it ran in and its
  /// own cwd, which an ended session's hooks don't report. As it is otherwise.
  func resolved(_ conversation: AgentConversation) -> AgentConversation {
    guard let listed = rows.first(where: { $0.id == conversation.key })?.conversation else {
      return conversation
    }
    var resolved = conversation
    resolved.profile = listed.profile
    resolved.cwd = listed.cwd ?? conversation.cwd
    resolved.transcriptPath = listed.transcriptPath ?? conversation.transcriptPath
    return resolved
  }

  /// Reads them again, from every host's folders. `quietly` keeps the phase and Looking… as they are, so nothing spins and
  /// the rows shown stay until the new ones replace them.
  private func reload(limit: Int = AgentsPastSessions.pageSize, quietly: Bool = false) {
    generation += 1
    let generation = generation
    self.limit = limit
    loading?.cancel()
    if !quietly {
      phase = .loading
      looking = false
    }
    let requests: [(HostID, ProgramStatusTranscriptScope)] = allHosts().map { ($0, .all) }
    let fetch = fetch
    let sleep = sleep
    loading = Task { [weak self] in
      var reads: [HostID: HostRead] = [:]
      var unreachable: Set<HostID> = []
      var asking = requests
      var attempt = 0
      // Each round asks the hosts still looking, after a pause, until none is.
      while true {
        for (host, result) in await Self.readAll(asking, limit: limit, fetch: fetch) {
          switch result {
          case .success(var read):
            // A host still looking never shows fewer rows than it already has: a re-ask that
            // lands behind another scan comes back with none so far.
            if read.pending, let shown = reads[host], shown.rows.count > read.rows.count {
              read.rows = shown.rows
            }
            reads[host] = read
          case .failure:
            reads[host]?.pending = false
            unreachable.insert(host)
          }
        }
        asking = requests.filter { reads[$0.0]?.pending == true }
        guard !Task.isCancelled, self?.generation == generation else { return }
        self?.apply(
          requests.compactMap { request in reads[request.0].map { (request.0, $0.rows) } },
          more: limit < Self.maxLimit && reads.values.contains(where: \.more),
          unreachable: unreachable, looking: !asking.isEmpty)
        guard !asking.isEmpty else { return }
        do { try await sleep(Self.lookingDelay(attempt)) } catch { return }
        attempt += 1
        guard !Task.isCancelled, self?.generation == generation else { return }
      }
    }
  }

  /// Every host's read for its scope, at once.
  nonisolated private static func readAll(
    _ requests: [(HostID, ProgramStatusTranscriptScope)], limit: Int,
    fetch:
      @escaping @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
      ProgramStatusTranscriptsReply
  ) async -> [(HostID, Result<HostRead, Error>)] {
    await withTaskGroup(of: (HostID, Result<HostRead, Error>).self) { group in
      for (host, scope) in requests {
        group.addTask {
          do {
            return (host, .success(try await read(host, scope, limit: limit, fetch: fetch)))
          } catch {
            return (host, .failure(error))
          }
        }
      }
      var results: [(HostID, Result<HostRead, Error>)] = []
      for await result in group { results.append(result) }
      return results
    }
  }

  /// One host's rows for `scope`: asked again while its reply was cut short by the daemon's read
  /// budget (fewer rows than the limit) and still growing, up to `maxRetries`. `more` says it
  /// stopped at the limit, so more may exist. A reply from a host still looking is returned as it
  /// is (`pending`): the caller asks again after a pause. A daemon too old to list them lists
  /// none.
  nonisolated static func read(
    _ host: HostID, _ scope: ProgramStatusTranscriptScope, limit: Int,
    fetch:
      @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
      ProgramStatusTranscriptsReply
  ) async throws -> HostRead {
    var rows: [ProgramStatusTranscript] = []
    for attempt in 0...maxRetries {
      try Task.checkCancellation()
      switch try await fetch(host, scope, limit) {
      case .unsupported:
        return HostRead(rows: [], more: false, pending: false)
      case .listed(let listed, let truncated, let pending):
        if pending {
          return HostRead(
            rows: listed.count >= rows.count ? listed : rows, more: false, pending: true)
        }
        let grew = listed.count > rows.count
        rows = listed
        if !truncated { return HostRead(rows: rows, more: false, pending: false) }
        if rows.count >= limit { return HostRead(rows: rows, more: true, pending: false) }
        if !grew || attempt == maxRetries {
          return HostRead(rows: rows, more: false, pending: false)
        }
      }
    }
    return HostRead(rows: rows, more: false, pending: false)
  }

  private func apply(
    _ found: [(HostID, [ProgramStatusTranscript])], more: Bool, unreachable: Set<HostID>,
    looking: Bool
  ) {
    var seen = Set<String>()
    var next: [AgentPastRow] = []
    var running: [String: AgentRunningPlace] = [:]
    for (host, transcripts) in found {
      let name = host == .local ? nil : hostName(host)
      for transcript in transcripts {
        guard
          let row = AgentPastRow(
            transcript, host: host, hostName: name, match: match(host, transcript.cwd))
        else { continue }
        if let place = row.runningPlace { running[row.id] = place }
        guard seen.insert(row.id).inserted else { continue }
        next.append(row)
      }
    }
    if running != self.running { self.running = running }
    next.sort { lhs, rhs in
      switch (lhs.updatedAt, rhs.updatedAt) {
      case (let left?, let right?) where left != right: return left > right
      case (.some, nil): return true
      case (nil, .some): return false
      default: return lhs.id < rhs.id
      }
    }
    if next != rows { rows = next }
    canShowMore = more
    if self.unreachable != unreachable { self.unreachable = unreachable }
    if self.looking != looking { self.looking = looking }
    phase = .loaded
    loadedAt = now()
  }

  // MARK: The app's

  @Sendable
  private static func daemonFetch(
    _ host: HostID, _ scope: ProgramStatusTranscriptScope, _ limit: Int
  ) async throws -> ProgramStatusTranscriptsReply {
    #if DEBUG
      if UITestFixture.agents { return UITestFixture.pastTranscripts(scope, host: host) }
    #endif
    // A test process never reaches the developer's daemon.
    if AppEnvironment.current.isTestProcess { return .unsupported }
    let connection: any HostServiceConnection =
      host == .local
      ? try await LocalDaemonVCS.shared.programStatus()
      : try await HostConnectionManager.shared.programStatus(host: host)
    return try await connection.transcripts(scope, limit: limit)
  }

  /// The workroom whose folder is `cwd` or holds it, in any window.
  private static func windowMatch(_ host: HostID, _ cwd: String) -> AgentPastMatch? {
    for store in WindowRegistry.shared.allStores {
      guard let target = store.agentsTarget(containing: cwd, on: host) else { continue }
      return AgentPastMatch(
        project: target.id.projectPath.map { ($0 as NSString).lastPathComponent },
        workroom: target.title, workroomKey: target.sessionWorkroomKey)
    }
    return nil
  }

  private static func windowHost(_ host: HostID) -> String? {
    for store in WindowRegistry.shared.allStores {
      for project in store.projectStore.projects {
        for workroom in project.workrooms {
          let target = workroom.target(inProject: project.path)
          if target.hostID == host { return target.machineName ?? target.hostKind }
        }
      }
    }
    return "remote host"
  }
}
