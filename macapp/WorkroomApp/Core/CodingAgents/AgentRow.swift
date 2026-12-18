import DaemonConnection
import Foundation
import WorkroomDomain

// What every Agents surface (the sidebar's Agents view, the Agents tab and the ⌥⌘A panel) shows of
// one coding agent (#761, #762, #763): one value per session, built from what the daemon says of it
// (`AgentSession`: its rollup, its hook reports, its held request) and where it is (`AgentPlace`).
// Pure, so every rule is pinned by `AgentRowTests`; `AgentsList` groups, orders and filters the
// rows, and `AgentsTicker` with `AgentDuration` says how long each has been in its state.

/// The group a row is listed under, in the order the groups are shown.
enum AgentStatusGroup: Int, CaseIterable, Comparable, Sendable {
  /// A request waits on the user: a waiting record, or a request the daemon holds.
  case needsYou
  /// The program reported an error.
  case failed
  case working
  /// It finished its turn and the user hasn't looked yet.
  case finished
  /// At its prompt, or reporting nothing. Its rows have no right-now line.
  case idle
  /// Its conversation ended (`SessionEnd`), with nothing left to show.
  case ended

  static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

  /// The group's heading.
  var title: String {
    switch self {
    case .needsYou: "Needs you"
    case .failed: "Failed"
    case .working: "Working"
    case .finished: "Finished"
    case .idle: "Idle"
    case .ended: "Ended"
    }
  }

  /// Ended starts collapsed: nothing in it runs. Idle starts open, so an agent at its prompt with
  /// a background shell still running stays in view.
  var isCollapsedByDefault: Bool { self == .ended }

  /// The first line of a row's tooltip, and what VoiceOver says of its state.
  func headline(kind: ProgramStatusKind) -> String {
    switch self {
    case .needsYou: ProgramStatusPresentation.sentence(kind)
    case .failed: "The program reported an error"
    case .working: "Working"
    case .finished: ProgramStatusPresentation.turnFinished
    case .idle: "Idle"
    case .ended: "Conversation ended"
    }
  }
}

/// Which program a row's tile shows.
enum AgentProgram: Equatable, Hashable, Sendable {
  /// A coding agent Workroom recognizes.
  case agent(CodingAgent)
  /// Any other program that reports status, by the name it reports (`aider`); empty when unknown.
  case other(String)

  /// From its hooks' program (`claude`, `codex`), else the app its records name (`claude-code`).
  init(hook: String?, app: String?) {
    for name in [hook, app].compactMap({ $0 }) where !name.isEmpty {
      if let agent = CodingAgent(reportedName: name) {
        self = .agent(agent)
        return
      }
    }
    self = .other(app ?? hook ?? "")
  }

  /// The coding agent it is; nil for any other program.
  var agent: CodingAgent? {
    if case .agent(let agent) = self { return agent }
    return nil
  }

  /// Its name in copy and tooltips.
  var name: String {
    switch self {
    case .agent(let agent): agent.name
    case .other(let name): name.isEmpty ? "Program" : name
    }
  }

  /// What it calls itself in a terminal title: a title that is only one of these says nothing.
  var bareTitles: Set<String> {
    switch self {
    case .agent(.claude): ["claude", "claude code", "claude-code"]
    case .agent(.codex): ["codex"]
    case .agent(.pi): ["pi", "π"]
    case .agent(.omp): ["omp", "oh-my-pi", "oh my pi"]
    case .other(let name): [name.lowercased()]
    }
  }
}

/// Where a row's session is, in the names the user knows: "project / workroom · terminal".
struct AgentPlace: Equatable, Sendable {
  /// Its project's name; nil for a terminal in no project.
  var project: String?
  /// Its workroom's name, the project's for a root; nil for a terminal in no workroom.
  var workroom: String?
  /// The terminal's name, as its tab shows it.
  var terminal: String
  /// The host it runs on; nil for this Mac.
  var host: String?
  /// Some tab shows it now.
  var hasTab: Bool

  init(
    project: String?, workroom: String?, terminal: String, host: String? = nil, hasTab: Bool
  ) {
    self.project = project
    self.workroom = workroom
    self.terminal = terminal
    self.host = host
    self.hasTab = hasTab
  }

  /// "project / workroom", or whichever of the two it has; nil for neither.
  var workroomPath: String? {
    switch (project, workroom) {
    case (let project?, let workroom?): "\(project) / \(workroom)"
    case (let project?, nil): project
    case (nil, let workroom?): workroom
    case (nil, nil): nil
    }
  }

  /// `workroomPath`, but only the project for a root, whose workroom has the project's name:
  /// "acme-app / vivid-wheat", "acme-app".
  var shortPath: String? { project != nil && project == workroom ? project : workroomPath }

  /// The row's place line: "acme-app / vivid-wheat · Terminal 1 · boxd · no tab open".
  var line: String {
    var parts = [workroomPath.map { "\($0) · \(terminal)" } ?? terminal]
    if let host { parts.append(host) }
    if !hasTab { parts.append(AgentRow.noTabOpen) }
    return parts.joined(separator: " · ")
  }

  /// The tooltip's last line: "Terminal 1 in vivid-wheat · on boxd · no tab open".
  var tooltipLine: String {
    var line = workroom.map { "\(terminal) in \($0)" } ?? terminal
    if let host { line += " · on \(host)" }
    if !hasTab { line += " · \(AgentRow.noTabOpen)" }
    return line
  }

  /// What a session says of itself, with no window to ask: its workroom from a tag this Mac wrote
  /// (`TargetID`), else the folder it runs in; its project from the path it was tagged with.
  static func fallback(for session: AgentSession, hasTab: Bool, host: String? = nil) -> AgentPlace {
    let target = session.host == .local ? session.workroom.flatMap(TargetID.init(encoded:)) : nil
    var project = session.project.map(Self.lastComponent)
    var workroom = session.workingDirectory.map(Self.lastComponent)
    switch target {
    case .root(let path):
      project = Self.lastComponent(path)
      workroom = project
    case .workroom(let path, let name):
      project = Self.lastComponent(path)
      workroom = name
    default:
      if session.isUnscopedNew { (project, workroom) = (nil, nil) }
    }
    return AgentPlace(
      project: project?.nilIfEmpty, workroom: workroom?.nilIfEmpty,
      terminal: session.label ?? session.name ?? "Terminal", host: host, hasTab: hasTab)
  }

  private static func lastComponent(_ path: String) -> String {
    (path as NSString).lastPathComponent
  }
}

/// A screen-read stand-in for a working row's right-now line, for a program whose hooks say
/// nothing of what it runs (Codex, or one not hooked): read from its terminal's screen. Nil when it
/// has nothing, and the row shows the tool it ran last this turn, dimmed, or no right-now line: its
/// Working section says it already.
protocol RightNowReader {
  func rightNow(for session: AgentSession) -> String?
}

/// Reads nothing: the default until a screen reader exists.
struct NoRightNowReader: RightNowReader {
  func rightNow(for session: AgentSession) -> String? { nil }
}

/// How a held request can be answered from Workroom; step 8 sends it as the ProgramStatus
/// service's `answer` (`docs/designs/coding-agents.md`).
enum AgentAnswerDecision: Equatable, Hashable, Sendable {
  case allow
  /// The held request's `alwaysLabel`: Always allow, or Allow all edits.
  case always
  case deny
  /// A question's option, by its index in `ProgramStatusHeld.options`.
  case option(Int)
}

/// One answer button on a waiting row.
struct AgentAnswer: Equatable, Hashable, Sendable, Identifiable {
  /// The held request it answers (`ProgramStatusHeld.id`): a late answer to one that has gone is
  /// refused as stale.
  let heldID: String
  let decision: AgentAnswerDecision
  /// The button's title, in title case for the fixed ones: "Allow", "Always Allow", "Deny".
  let label: String
  /// The first answer is the primary button.
  let isPrimary: Bool
  /// What the button says beyond its title: a question option's description, or for Always
  /// allow what it covers beyond this request (`ProgramStatusHeld.alwaysScope`, such as
  /// "Bash(git commit:*)"), shown with the button and in its tooltip. Nil when Always allow
  /// covers exactly this request.
  let detail: String?

  var id: AgentAnswerDecision { decision }

  /// The decision as the daemon's `answer` takes it.
  var wire: ProgramStatusDecision {
    switch decision {
    case .allow: .allow
    case .always: .always
    case .deny: .deny
    case .option(let index): .option(index)
    }
  }

  /// What VoiceOver says of the button: its title, and for Always allow what it covers beyond
  /// this request, never left unsaid ("Always Allow, covers Bash(git commit:*)").
  var accessibilityLabel: String {
    guard let detail, !detail.isEmpty else { return label }
    return decision == .always ? "\(label), covers \(detail)" : "\(label), \(detail)"
  }
}

/// The request a daemon holds for a session (ADR 0084), as every answering surface shows it: the
/// tab's rows, the panel's preview and the notification.
struct AgentRequest: Equatable {
  /// The held request's id, which an answer names.
  let heldID: String
  let kind: ProgramStatusHeldKind
  /// "Wants to Bash: git commit -m 'Fix the flaky login test'", "Asks: Red or blue?".
  let line: String
  /// The request's full text (the whole command, an edit's strings), shown on demand; nil for a
  /// question, or one the daemon gave none for.
  let detail: ProgramStatusHeldDetail?
  /// The answer buttons, primary first; empty when only the terminal can answer it (several
  /// questions, a multiple choice) or its host's daemon can't be answered.
  let answers: [AgentAnswer]
  /// Who asks.
  let program: AgentProgram

  /// `held` as the surfaces show it; `canAnswer` false hides its answers (an old daemon).
  init(_ held: ProgramStatusHeld, program: AgentProgram, canAnswer: Bool = true) {
    heldID = held.id
    kind = held.kind
    line =
      AgentRow.waitingLine(held)
      ?? ProgramStatusPresentation.sentence(held.kind == .question ? .question : .permission)
    let text = held.detail.map {
      ProgramStatusHeldDetail(
        text: $0.text.trimmingCharacters(in: .newlines), truncated: $0.truncated)
    }
    // A detail that only repeats the one-line summary has nothing more to show.
    detail = text.flatMap { detail in
      detail.text.isEmpty || (detail.text == held.summary && !detail.truncated) ? nil : detail
    }
    answers = canAnswer ? AgentRow.answers(held) : []
    self.program = program
  }

  /// Only the terminal can answer it: Workroom offers Go to Terminal alone.
  var isTerminalOnly: Bool { answers.isEmpty }

  /// What VoiceOver reads of the request: who asks, what, and how it can be answered.
  var accessibilityLabel: String {
    var parts = ["\(program.name) \(kind == .question ? "asks" : "wants permission")", line]
    if let detail { parts.append(detail.truncated ? "\(detail.text), cut short" : detail.text) }
    if isTerminalOnly { parts.append("Answer it in the terminal") }
    return parts.joined(separator: ". ")
  }
}

/// One Agents row: everything a surface draws of one session, already worded.
struct AgentRow: Identifiable, Equatable {
  static let noTabOpen = "no tab open"
  static let working = "Working"
  static let finishedItsTurn = "Finished its turn"
  static let reportedAnError = "The program reported an error"

  /// The task title, and whether it is only the workroom's name (drawn weak).
  struct Title: Equatable {
    var text: String
    var isWeak = false
  }

  /// What the right-now line is about, for its glyph and tint.
  enum RightNowTone: Equatable {
    case waiting, failed, finished, tool, ended
  }

  struct RightNow: Equatable {
    var tone: RightNowTone
    var text: String
    /// The tool a working agent ran last, shown dimmed between its tools so the row holds still.
    var isLast = false

    /// It in words that stand alone, for VoiceOver and for a line that can't dim it (the Agents
    /// panel's list): a last tool says it ran, not that it runs now.
    var spoken: String { isLast ? "Last ran \(text)" : text }
  }

  /// A subagent the coding agent runs, with its current tool on one line.
  struct Subagent: Equatable, Identifiable {
    let id: String
    /// Its kind: `Explore`.
    let type: String
    /// "Grep: waitForURL"; nil between tools.
    let tool: String?
  }

  /// The daemon's session id.
  let id: UUID
  let host: HostID
  let group: AgentStatusGroup
  /// What a waiting row waits for (permission, question, sign-in); `.none` otherwise.
  let waitKind: ProgramStatusKind
  let program: AgentProgram
  let title: Title
  /// The title as `title` chooses it, on one line but never cut: what the agent card shows.
  let fullTitle: String
  let place: AgentPlace
  /// Nil for an Idle row: its section already says it is at its prompt, so the row shows its
  /// background shells line in this one's place, or nothing. Nil too for a Working, Finished,
  /// Failed or Ended row with nothing to say beyond its section's heading; under a heading that
  /// names no status (By project), `outsideStatusSection()` puts its state in words.
  private(set) var rightNow: RightNow?
  /// The last prompt the user gave it, on one line.
  let prompt: String?
  let subagents: [Subagent]
  /// The background shells a stopped turn left running, on one line: "2 shells running: npm run
  /// dev, Watch PR 847's checks"; nil for none. Its own line on the row, under the right-now line,
  /// or in its place on an Idle row.
  let backgroundShells: String?
  /// When it entered its state, on this Mac's clock: what the time column counts from. Nil when
  /// not known.
  let since: Date?
  /// Its host's link is down: the last known state.
  let isStale: Bool
  /// The answer buttons, primary first; empty when nothing can be answered from Workroom (no held
  /// request, or one only the terminal can answer). Failed rows offer only Go to Terminal.
  let answers: [AgentAnswer]
  /// The request its daemon holds for an answer; nil for none. While there is one the reply field
  /// is off: the answers are how to answer it.
  let request: AgentRequest?
  /// The status message in full, on one line, for the tooltip.
  let message: String?
  /// An Ended row's conversation, which Resume, Copy Resume Command and Copy Session ID act on
  /// (#772); nil for every other row, and for one whose hooks named no conversation.
  var ended: AgentEndedInfo? = nil

  /// Its terminal has ended too: the app keeps it (`AgentsEndedStore`) until it is cleared, and
  /// its id names no live session, so nothing that opens or answers one applies.
  var isRecordedEnded: Bool { ended?.isRecorded == true }

  /// It takes a reply in your own words: a live program that waits on no request. An ended one's
  /// words would go to the shell, and a held request is answered by its answers.
  var takesReply: Bool { group != .ended && request == nil }

  // MARK: Building

  /// The row for `session`, at `place`. `liveTitle` is its tab's terminal title, when a tab shows
  /// it; `reader` stands in for a working row's tool when its hooks say nothing.
  init(
    session: AgentSession, place: AgentPlace, liveTitle: String? = nil,
    reader: any RightNowReader = NoRightNowReader()
  ) {
    let agent = session.detail.agent
    let held = session.detail.held
    let status = Status(session)
    let group = status.group
    let app =
      status.records.compactMap { $0?.app }.first { !$0.isEmpty } ?? session.rollup.app
    let program = AgentProgram(hook: agent?.program ?? held?.program, app: app)
    let kind: ProgramStatusKind =
      group != .needsYou
      ? .none
      : status.blocked?.kind
        ?? (held?.kind == .question ? .question : .permission)

    id = session.id
    host = session.host
    self.group = group
    waitKind = kind
    self.program = program
    self.place = place
    title = Self.title(
      agent: agent, liveTitle: liveTitle, records: status.records, program: program,
      place: place)
    fullTitle =
      Self.title(
        agent: agent, liveTitle: liveTitle, records: status.records, program: program,
        place: place, line: Self.fullLine
      ).text
    let request = held.map {
      AgentRequest($0, program: program, canAnswer: session.canAnswer)
    }
    self.request = request
    answers = request?.answers ?? []
    message =
      switch group {
      case .needsYou:
        if held?.program == CodingAgent.omp.rawValue {
          request?.line
        } else {
          // Claude Code's `approve ` and `answer: ` say only what the headline says.
          status.line.map { Self.claudeWaiting($0)?.rest ?? $0 }
            // A request held with no record of its own (Codex sends none): its summary.
            ?? held.flatMap { Self.waitingLine($0) }
        }
      case .failed, .finished: status.line
      default: nil
      }
    rightNow = Self.rightNow(status, session: session, reader: reader)
    prompt = agent?.prompt.flatMap(ProgramStatusPresentation.oneLine)
    subagents = (agent?.subagents ?? []).map {
      Subagent(id: $0.id, type: $0.type, tool: $0.tool.map(Self.toolLine))
    }
    backgroundShells = Self.shellsLine(status.backgroundShells)
    since = Self.since(status, session: session)
    isStale = session.rollup.stale
    if group == .ended, let agent, let coding = program.agent,
      coding.resumeID(agent.sessionId, transcriptPath: agent.transcriptPath) != nil
    {
      ended = AgentEndedInfo(
        conversation: AgentConversation(
          program: coding, sessionID: agent.sessionId.lowercased(), host: session.host,
          cwd: AgentResumeCommand.folder(reported: agent.cwd, start: session.workingDirectory),
          transcriptPath: agent.transcriptPath,
          profile: .of(transcript: agent.transcriptPath, program: coding)),
        workroom: session.workroom, isRecorded: false)
    }
  }

  /// The row of an ended session the app keeps (#772): in the Ended group, at the place it was,
  /// since it ended, with no tab.
  init?(ended record: EndedAgent) {
    guard let host = record.hostID, let conversation = record.conversationValue else {
      return nil
    }
    id = record.id
    self.host = host
    group = .ended
    waitKind = .none
    program = .agent(conversation.program)
    place = AgentPlace(
      project: record.projectName, workroom: record.workroomName, terminal: record.terminal,
      host: record.hostName, hasTab: false)
    title =
      record.title.flatMap(ProgramStatusPresentation.oneLine).map { Title(text: $0) }
      ?? Title(text: place.workroom ?? place.terminal, isWeak: true)
    // A record from before it kept the whole title has only the cut one.
    fullTitle = record.title.flatMap(Self.fullLine) ?? title.text
    rightNow = RightNow(tone: .ended, text: Self.terminalEnded)
    prompt = record.prompt.flatMap(ProgramStatusPresentation.oneLine)
    subagents = []
    backgroundShells = nil
    since = record.endedAt
    isStale = false
    answers = []
    request = nil
    message = nil
    ended = AgentEndedInfo(conversation: conversation, workroom: record.workroom, isRecorded: true)
  }

  static let terminalEnded = "Its terminal ended"

  /// The Agents panel list's second line: "acme-app / vivid-wheat · Wants to Bash: npm test"; an
  /// Idle row names its background shells, or only where it is. A last tool says it ran ("Last
  /// ran Bash: npm test"), since this line has no dimmer style for it.
  var panelLine: String {
    let location = place.workroomPath ?? place.terminal
    guard let now = rightNow?.spoken ?? backgroundShells else { return location }
    return "\(location) · \(now)"
  }

  /// Under a project or a previous status, the heading doesn't say the row's current state.
  /// A Working, Finished or Failed row with nothing more to say says it in words.
  func outsideStatusSection() -> AgentRow {
    guard rightNow == nil else { return self }
    var row = self
    switch group {
    case .working: row.rightNow = RightNow(tone: .tool, text: Self.working)
    case .finished: row.rightNow = RightNow(tone: .finished, text: Self.finishedItsTurn)
    case .failed: row.rightNow = RightNow(tone: .failed, text: Self.reportedAnError)
    case .needsYou, .idle, .ended: return self
    }
    return row
  }

  /// Whether `session` belongs in the Agents list at all: its coding agent has reported through
  /// its hooks, or a program in it reports status. A shell whose only report is a command result
  /// (#473) is not one.
  static func isAgent(_ session: AgentSession) -> Bool {
    let rollup = session.rollup
    return session.detail.agent != nil || session.detail.held != nil || rollup.reporting
      || rollup.working || !rollup.blocked.isEmpty
      || rollup.error.map { $0.exitCode == nil } == true
      || rollup.done.map { $0.exitCode == nil } == true
  }

  /// A session's state as its row words it: its group, and the records it was chosen from, picked
  /// once, so the message, the right-now line and the time all word the same record.
  private struct Status {
    let group: AgentStatusGroup
    /// The first waiting record.
    let blocked: ProgramStatusRecord?
    /// The error and the finished turn the program reported; a command's result (with an exit
    /// code) is not one.
    let error: ProgramStatusRecord?
    let done: ProgramStatusRecord?
    /// The background subagents a stopped turn left running. Each one's end wakes the agent with
    /// a turn of its own, so while any runs the agent is Working, not finished or idle.
    let backgroundSubagents: [ProgramStatusBackgroundWork]
    /// The rest of that background work: shells, which may never end (a dev server, a watcher),
    /// so they leave the agent at its prompt and are only named on its row. Any other kind Claude
    /// Code names goes with them: nothing says its end wakes the agent.
    let backgroundShells: [ProgramStatusBackgroundWork]

    init(_ session: AgentSession) {
      let rollup = session.rollup
      blocked = rollup.blocked.first
      error = rollup.error.flatMap { $0.exitCode == nil ? $0 : nil }
      done = rollup.done.flatMap { $0.exitCode == nil ? $0 : nil }
      let work = session.detail.backgroundWork
      backgroundSubagents = work.filter(AgentRow.isRunningSubagent)
      backgroundShells = AgentRow.backgroundShells(work)
      group =
        if session.detail.held != nil || !rollup.blocked.isEmpty {
          .needsYou
        } else if error != nil {
          .failed
        } else if rollup.working || !backgroundSubagents.isEmpty {
          .working
        } else if done != nil {
          .finished
        } else {
          session.detail.agent?.ended == true ? .ended : .idle
        }
    }

    /// All three, for what any of them may name (the title, the app).
    var records: [ProgramStatusRecord?] { [blocked, error, done] }

    /// The record its group is about: the waiting one for Needs you, the error for Failed, the
    /// turn for Finished; nil for the rest.
    var record: ProgramStatusRecord? {
      switch group {
      case .needsYou: blocked
      case .failed: error
      case .finished: done
      case .working, .idle, .ended: nil
      }
    }

    /// That record's message, on one line.
    var line: String? { record.flatMap { ProgramStatusPresentation.oneLine($0.message) } }
  }

  /// What Claude Code writes before a waiting record's message (`docs/program-status.md`):
  /// `approve ` for a permission, `answer: ` for a question.
  enum ClaudeWaitingPrefix: String, CaseIterable {
    case approve = "approve "
    case answer = "answer: "
  }

  /// `line` without Claude Code's prefix, and which one it had; nil when it has neither.
  static func claudeWaiting(_ line: String) -> (prefix: ClaudeWaitingPrefix, rest: String)? {
    for prefix in ClaudeWaitingPrefix.allCases where line.hasPrefix(prefix.rawValue) {
      return (prefix, String(line.dropFirst(prefix.rawValue.count)))
    }
    return nil
  }

  /// Only a subagent the daemon follows to its end is known to run now; one it doesn't
  /// (`tracked: false`) may have ended, so it is only named, with the shells.
  static func isRunningSubagent(_ work: ProgramStatusBackgroundWork) -> Bool {
    work.isSubagent && work.tracked
  }

  /// The background work a row names as its shells: all of it but the subagents known to run.
  static func backgroundShells(
    _ work: [ProgramStatusBackgroundWork]
  ) -> [ProgramStatusBackgroundWork] {
    work.filter { !isRunningSubagent($0) }
  }

  /// `text` on one line, never cut; nil when empty. What the agent card shows where a row cuts
  /// (`ProgramStatusPresentation.oneLine`).
  static func fullLine(_ text: String) -> String? {
    let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
    return line.isEmpty ? nil : line
  }

  /// The in-progress todo item with its place in the list; else the live title, unless it only
  /// names the program; else the workroom's name, weak. Each candidate is put on one line by
  /// `line`: cut for a row, whole for the agent card.
  static func title(
    agent: ProgramStatusAgent?, liveTitle: String?, records: [ProgramStatusRecord?],
    program: AgentProgram, place: AgentPlace,
    line: (String) -> String? = ProgramStatusPresentation.oneLine
  ) -> Title {
    if let todos = agent?.todos, let index = todos.firstIndex(where: \.isInProgress),
      let subject = line(todos[index].subject)
    {
      return Title(text: "\(subject) (\(index + 1) of \(todos.count))")
    }
    let candidates = [agent?.title, liveTitle] + records.map { $0?.title }
    for candidate in candidates {
      guard let text = candidate.flatMap(line),
        !program.bareTitles.contains(text.lowercased())
      else { continue }
      return Title(text: text)
    }
    return Title(text: place.workroom ?? place.terminal, isWeak: true)
  }

  private static func rightNow(
    _ status: Status, session: AgentSession, reader: any RightNowReader
  ) -> RightNow? {
    let agent = session.detail.agent
    switch status.group {
    case .needsYou:
      if let held = session.detail.held, let text = waitingLine(held) {
        return RightNow(tone: .waiting, text: text)
      }
      if let text = status.blocked.flatMap({ waitingLine($0.message, kind: $0.kind) }) {
        return RightNow(tone: .waiting, text: text)
      }
      let text =
        reader.rightNow(for: session)
        ?? ProgramStatusPresentation.sentence(status.blocked?.kind ?? .permission)
      return RightNow(tone: .waiting, text: text)
    // A line that would only say what its section's heading and the row's mark already say
    // ("Working", "Finished its turn") is left out, as an Idle row's is.
    case .failed:
      return status.line.map { RightNow(tone: .failed, text: $0) }
    case .finished:
      return status.line.map { RightNow(tone: .finished, text: $0) }
    case .working:
      if let tool = agent?.tool { return RightNow(tone: .tool, text: toolLine(tool)) }
      if let subagent = agent?.subagents.first(where: { $0.tool != nil }), let tool = subagent.tool
      {
        let line = toolLine(tool)
        return RightNow(
          tone: .tool, text: subagent.type.isEmpty ? line : "\(subagent.type): \(line)")
      }
      // Its turn stopped with subagents running: its screen shows only its prompt.
      if let line = subagentsLine(status.backgroundSubagents) {
        return RightNow(tone: .tool, text: line)
      }
      if let line = reader.rightNow(for: session) { return RightNow(tone: .tool, text: line) }
      // Between tools: the last one, dimmed, so the line doesn't come and go with each tool.
      return session.lastTool.map { RightNow(tone: .tool, text: toolLine($0), isLast: true) }
    case .idle, .ended:
      return nil
    }
  }

  /// Background subagents on one line: "1 subagent running: Review the diff", "2 subagents
  /// running: Review the diff, Run the tests"; nil for none.
  static func subagentsLine(_ work: [ProgramStatusBackgroundWork]) -> String? {
    runningLine(work, noun: ("subagent", "subagents"))
  }

  /// The rest of the background work on one line: "2 shells running: npm run dev, Watch PR 847's
  /// checks"; "background tasks" when any is not a shell (Claude Code may name other kinds); nil
  /// for none.
  static func shellsLine(_ work: [ProgramStatusBackgroundWork]) -> String? {
    let noun =
      work.allSatisfy(\.isShell) ? ("shell", "shells") : ("background task", "background tasks")
    return runningLine(work, noun: noun)
  }

  /// "<count> <noun> running", then the work's descriptions.
  private static func runningLine(
    _ work: [ProgramStatusBackgroundWork], noun: (one: String, many: String)
  ) -> String? {
    guard !work.isEmpty else { return nil }
    let lead = "\(work.count) \(work.count == 1 ? noun.one : noun.many) running"
    let names = work.compactMap { ProgramStatusPresentation.oneLine($0.description) }
      .joined(separator: ", ")
    return names.isEmpty ? lead : "\(lead): \(names)"
  }

  /// A held request in the row's words: "Wants to Bash: npm test", "Asks: Red or blue?". Its
  /// summary is put on one line by `line`: cut for a row, whole for the agent card.
  static func waitingLine(
    _ held: ProgramStatusHeld, line: (String) -> String? = ProgramStatusPresentation.oneLine
  ) -> String? {
    switch held.kind {
    case .question:
      return line(held.summary).map { "Asks: \($0)" }
    case .permission:
      let summary = line(held.summary)
      // Oh My Pi's compact dialog already names the tool and its final arguments.
      if held.program == CodingAgent.omp.rawValue { return summary }
      let tool = held.tool.isEmpty ? nil : held.tool
      switch (tool, summary) {
      case (let tool?, let summary?) where summary != tool: return "Wants to \(tool): \(summary)"
      case (let tool?, _): return "Wants to use \(tool)"
      case (nil, let summary?): return "Wants to \(summary)"
      case (nil, nil): return nil
      }
    }
  }

  /// A waiting record's message in the row's words. Claude Code writes `approve Fetch: <url>` for
  /// a permission and `answer: <question> (Red · Blue)` for a question (`docs/program-status.md`);
  /// any other program's message is shown as it is.
  static func waitingLine(
    _ message: String, kind: ProgramStatusKind,
    line oneLine: (String) -> String? = ProgramStatusPresentation.oneLine
  ) -> String? {
    guard let line = oneLine(message) else { return nil }
    switch claudeWaiting(line) {
    case (.approve, let rest)?:
      return "Wants to " + rest
    case (.answer, var question)?:
      if question.hasSuffix(")"), let open = question.range(of: " (", options: .backwards) {
        question = String(question[..<open.lowerBound])
      }
      return "Asks: \(question)"
    case nil:
      return line
    }
  }

  /// A tool on one line: "Bash: npm test", or its name when its summary is only that.
  static func toolLine(_ tool: ProgramStatusAgentTool) -> String {
    guard let summary = ProgramStatusPresentation.oneLine(tool.summary), summary != tool.name
    else { return tool.name }
    return tool.name.isEmpty ? summary : "\(tool.name): \(summary)"
  }

  /// When the row entered its state: a waiting one when its oldest request began (the daemon's
  /// stamp, else when the hold began, else when this app first saw it); a failed or finished one
  /// when its record did; any other when the session's state last changed.
  private static func since(_ status: Status, session: AgentSession) -> Date? {
    let clock = session.clock
    let changed = clock.date(session.detail.changedAt)
    switch status.group {
    case .needsYou:
      // Every waiting record's stamp, not only the first's: the oldest request began first.
      let stamped = session.rollup.blocked.compactMap { clock.date($0.changedAt) }.min()
      return stamped ?? session.detail.held.flatMap { clock.date($0.at) }
        ?? session.rollup.blockedSince ?? changed
    case .failed, .finished: return status.record.flatMap { clock.date($0.changedAt) } ?? changed
    case .working, .idle, .ended: return changed
    }
  }

  static func answers(_ held: ProgramStatusHeld?) -> [AgentAnswer] {
    guard let held, held.answerable else { return [] }
    switch held.kind {
    case .question:
      return held.options.enumerated().map { index, option in
        AgentAnswer(
          heldID: held.id, decision: .option(index), label: option.label, isPrimary: index == 0,
          detail: option.description)
      }
    case .permission:
      var answers = [
        AgentAnswer(heldID: held.id, decision: .allow, label: "Allow", isPrimary: true, detail: nil)
      ]
      if let always = held.alwaysLabel {
        answers.append(
          AgentAnswer(
            heldID: held.id, decision: .always, label: always.capitalized, isPrimary: false,
            detail: held.alwaysScope))
      }
      answers.append(
        AgentAnswer(heldID: held.id, decision: .deny, label: "Deny", isPrimary: false, detail: nil))
      return answers
    }
  }

  // MARK: Words

  /// The title in the sidebar's Agents list, which has no place line: a weak title (only the
  /// workroom's name) says where the terminal is instead, "acme-app / vivid-wheat".
  var sidebarTitle: String {
    title.isWeak ? place.shortPath ?? title.text : title.text
  }

  /// The row's tooltip: what it is doing, the message in full, a stale link, and where it is.
  var tooltip: String {
    var lines = [group.headline(kind: waitKind)]
    if let message { lines.append(message) }
    if let backgroundShells { lines.append(backgroundShells) }
    if isStale { lines.append(ProgramStatusPresentation.staleLine) }
    lines.append(place.tooltipLine)
    return lines.joined(separator: "\n")
  }

  /// What VoiceOver says of the row, with how long it has been in its state as of `now`: "Claude
  /// Code, Fix the flaky login test, waiting for your permission, Wants to Bash: npm test, for 6
  /// minutes, acme-app / vivid-wheat · Terminal 1 · no tab open".
  func accessibilityLabel(now: Date) -> String {
    var parts = [program.name, title.text]
    let state = group.headline(kind: waitKind).lowercased()
    parts.append(state)
    if let rightNow, rightNow.text.lowercased() != state { parts.append(rightNow.spoken) }
    if let backgroundShells { parts.append(backgroundShells) }
    if let since { parts.append("for \(AgentDuration.spoken(from: since, to: now))") }
    if isStale { parts.append(ProgramStatusPresentation.mayBeOutOfDate) }
    parts.append(place.line)
    return parts.joined(separator: ", ")
  }

  /// Everything the filter matches: title, project, workroom, terminal, program, message, the
  /// right-now line, the background shells and the last prompt.
  var searchText: String {
    [
      title.text, place.project, place.workroom, place.terminal, place.host, program.name,
      message, rightNow?.text, backgroundShells, prompt,
    ].compactMap { $0 }.joined(separator: "\n")
  }

  /// Whether `query` matches: every word of it, anywhere, ignoring case and diacritics.
  func matches(_ query: String) -> Bool {
    let words = query.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return true }
    let text = searchText
    return words.allSatisfy {
      text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
