import DaemonConnection
import Foundation
import WorkroomDomain
import WorkroomVCS

// What the Agents view's agent card draws beside a row (#922, #923): everything the row cuts short,
// and what matters for its status, already worded. Built like `AgentRow`, from the same session and
// the row built from it; pure, so every rule is pinned by `AgentCardTests`. It holds no timing:
// `since` is a date the view counts from, and the screen's lines come from `AgentsPanelPreview`.

/// One agent card: the content of the card the Agents view shows beside a row.
struct AgentCard: Equatable {
  /// The held request a Needs you card leads with.
  struct Request: Equatable {
    /// "Wants to Bash: git commit -m '…'", "Asks: Red or blue?", never cut.
    let line: String
    /// The request's full text, in monospace with no limit; nil when the line says it all.
    let command: String?
    /// The daemon cut `command` (at 16 KiB).
    let commandIsCut: Bool
    /// The answers the Agents tab offers, primary first; empty when only the terminal can answer.
    let answers: [AgentAnswer]
    /// What the program's own dialog shows of it on the screen (its command, its question), which
    /// the card's screen lines stop above (`AgentCardScreen.linesBefore`).
    var onScreen: [String] = []

    /// Only the terminal can answer it: the card says so in place of the answers.
    var answerInTerminal: Bool { answers.isEmpty }
  }

  /// How far through its to-do list a Working agent is: "3 of 7".
  struct Progress: Equatable {
    /// The item in progress, counted from 1; with none in progress, how many are completed.
    let position: Int
    let count: Int

    init(position: Int, count: Int) {
      self.position = position
      self.count = count
    }

    /// From the agent's to-do list; nil for none, or an empty one.
    init?(_ todos: [ProgramStatusTodo]?) {
      guard let todos, !todos.isEmpty else { return nil }
      count = todos.count
      position =
        todos.firstIndex(where: \.isInProgress).map { $0 + 1 }
        ?? todos.count { $0.status == "completed" }
    }
  }

  /// Background work a stopped turn left running: a shell (or other work, as the row's shells line
  /// names it), or a background subagent.
  struct Background: Equatable, Identifiable {
    static let mayHaveEnded = "may have ended"

    let id: String
    /// What it is, in full: "npm run dev".
    let description: String
    /// When the turn that left it running stopped, on this Mac's clock; nil when not known.
    let since: Date?
    /// The daemon follows it to its end, so it runs now. When false it may have ended.
    let isTracked: Bool

    /// What the card says beside work it can't vouch for.
    var note: String? { isTracked ? nil : Self.mayHaveEnded }
  }

  /// What the card shows for its status, beyond what every card shows.
  enum Content: Equatable {
    case needsYou(Request)
    /// Its to-do progress, the subagents its turn runs, and the background subagents a stopped
    /// turn left running.
    case working(progress: Progress?, subagents: [AgentRow.Subagent], background: [Background])
    /// Its final message, up to 6 lines (nil when its turn said none), and what it changed.
    case finished(message: String?, changes: AgentChanges)
    /// Its background shells and last prompt, which every card has, are all an Idle card adds.
    case idle
    /// The error in full, every line.
    case failed(error: String)
    /// Its final message, if its last turn left one, and where to resume it, or where it runs
    /// again; `resume` is nil for a conversation nothing can resume (its hooks named none).
    case ended(message: String?, resume: String?)
  }

  static let resumeFromAgentsTab = "Resume it from the Agents tab"

  /// The daemon's session id, as the row's.
  let id: UUID
  let group: AgentStatusGroup
  /// Its status in words: "Waiting for your permission", "Working", "Turn finished".
  let status: String
  /// When it entered its status, on this Mac's clock, which the card counts from; nil when not
  /// known.
  let since: Date?
  /// Which program it is, for its tile.
  let program: AgentProgram
  /// Its host's link is down: what the card shows is the last known state.
  let isStale: Bool
  /// The task title in full, wrapped by the card and never cut.
  let title: String
  let content: Content
  /// The last prompt the user gave it, up to 6 lines.
  let prompt: String?
  /// The background shells its row names, each on its own; empty for none.
  let shells: [Background]
  /// Where it runs: project / workroom, terminal, host, and whether a tab shows it.
  let place: AgentPlace

  /// The card's last line: "acme-app / vivid-wheat · Terminal 1 · boxd · no tab open".
  var placeLine: String { place.line }

  static let mayBeOutOfDate = "May be out of date"

  /// What a stale card says of itself; nil for a live one.
  var staleNote: String? { isStale ? Self.mayBeOutOfDate : nil }

  /// How many of the screen's last lines the card shows under its content: 2 for Needs you, the
  /// lines before the request; 4 for Working and Failed; none for the rest.
  var screenTailLines: Int {
    switch group {
    case .needsYou: 2
    case .working, .failed: 4
    case .finished, .idle, .ended: 0
    }
  }

  /// The card for `row`, built from `session`, the live session it was built from (nil for an
  /// ended one the app keeps), and `workroomStatus`, the VCS status of its workroom. `runningAgain`
  /// is where an Ended row's conversation runs again, if it does (`AgentsList.runningPlace`).
  init(
    row: AgentRow, session: AgentSession?, workroomStatus: WorkroomStatus? = nil,
    runningAgain: AgentRunningPlace? = nil
  ) {
    id = row.id
    group = row.group
    self.status = row.group.headline(kind: row.waitKind)
    since = row.since
    program = row.program
    isStale = row.isStale
    title = row.fullTitle
    let agent = session?.detail.agent
    let work = session?.detail.backgroundWork ?? []
    let background = { (work: [ProgramStatusBackgroundWork]) in
      session.map { Self.background(work, clock: $0.clock) } ?? []
    }
    content =
      switch row.group {
      case .needsYou: .needsYou(Self.request(row: row, session: session))
      case .working:
        .working(
          progress: Progress(agent?.todos), subagents: row.subagents,
          background: background(work.filter(AgentRow.isRunningSubagent)))
      case .finished:
        .finished(message: Self.finalMessage(session), changes: AgentChanges(workroomStatus))
      case .idle: .idle
      case .failed:
        .failed(
          error: session?.rollup.error
            .flatMap { $0.message.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            ?? AgentRow.reportedAnError)
      case .ended:
        .ended(
          message: Self.finalMessage(session),
          // Running again in another terminal: Resume is off, so it says where it runs.
          resume: row.ended == nil ? nil : runningAgain?.note ?? Self.resumeFromAgentsTab)
      }
    // A kept ended session has no session: its row's prompt, already on one line, is all there is.
    prompt = session == nil ? row.prompt : Self.capped(agent?.prompt)
    shells = background(AgentRow.backgroundShells(work))
    place = row.place
  }

  private static func background(
    _ work: [ProgramStatusBackgroundWork], clock: ProgramStatusClock
  ) -> [Background] {
    work.map { work in
      let description = work.description.trimmingCharacters(in: .whitespacesAndNewlines)
      let unnamed =
        work.isShell
        ? "Background shell" : work.isSubagent ? "Background subagent" : "Background task"
      return Background(
        id: work.id, description: description.isEmpty ? unnamed : description,
        since: clock.date(work.since), isTracked: work.tracked)
    }
  }

  /// The most lines the last prompt and the final message show.
  static let lineLimit = 6

  /// `text` without its surrounding blank space, up to `lineLimit` lines, the last ending in "…"
  /// when more were cut; nil when empty.
  static func capped(_ text: String?) -> String? {
    guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
      return nil
    }
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    guard lines.count > lineLimit else { return text }
    return lines.prefix(lineLimit).joined(separator: "\n") + "…"
  }

  /// The message the program finished its turn with: its finished record's, not a command's.
  private static func finalMessage(_ session: AgentSession?) -> String? {
    capped(session?.rollup.done.flatMap { $0.exitCode == nil ? $0.message : nil })
  }

  private static func request(row: AgentRow, session: AgentSession?) -> Request {
    if let held = session?.detail.held, let request = row.request {
      return Request(
        line: AgentRow.waitingLine(held, line: AgentRow.fullLine) ?? request.line,
        command: request.detail?.text, commandIsCut: request.detail?.truncated == true,
        answers: request.answers,
        onScreen: [request.detail?.text, held.summary].compactMap { $0 })
    }
    let blocked = session?.rollup.blocked.first
    let line =
      blocked.flatMap { AgentRow.waitingLine($0.message, kind: $0.kind, line: AgentRow.fullLine) }
      ?? row.rightNow?.text ?? ProgramStatusPresentation.sentence(row.waitKind)
    // "Wants to Fetch: <url>", "Asks: <question>": the screen shows what follows the colon.
    let said = line.range(of: ": ").map { String(line[$0.upperBound...]) } ?? line
    return Request(
      line: line, command: nil, commandIsCut: false, answers: [], onScreen: [said])
  }
}

extension String {
  fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
