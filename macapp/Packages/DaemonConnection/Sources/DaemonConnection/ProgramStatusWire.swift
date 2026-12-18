import Foundation

// `Service::ProgramStatus` (#358): what a program in a terminal reports about itself over OSC 7501,
// as the daemon keeps it. The schema is pinned by `testdata/program-status/*.json`, which the daemon's
// serializer tests and this package's decode tests both read.

/// A record's state. `clear` is not one: the daemon applies it and the record is gone.
public enum ProgramStatusState: String, Sendable, Equatable {
  case idle, working, done, blocked, error
}

/// What a `blocked` record waits for.
public enum ProgramStatusKind: String, Sendable, Equatable {
  case none, permission, question, auth
}

/// One record of a session, as the daemon sends it: `app` already inherited from its ancestors,
/// `title` and `message` already sanitised.
public struct ProgramStatusRecord: Sendable, Equatable {
  public let id: String
  public let state: ProgramStatusState
  public let kind: ProgramStatusKind
  /// 0-100, or -1 for "no percentage". Not shown anywhere.
  public let progress: Int
  public let app: String
  public let title: String
  public let message: String
  /// Which time this record entered `blocked`, from one counter per session, so a request that
  /// resolves and a new one with the same id never share a number. 0 for a record never blocked.
  public let episode: UInt64
  /// Whether the program that reported it answered the daemon's support probe in its current run.
  /// Only these may notify: a bare `printf` of a report still shows, but never alerts.
  public let notify: Bool
  /// Set only on a command result (#473): the shell, not the program, reported it, and this is
  /// how its command exited. `message` is then the command line, or empty.
  public let exitCode: Int32?
  /// When this record's state last changed (#762), in the daemon's wall-clock milliseconds since
  /// the Unix epoch; 0 when not known (a daemon that predates the stamp, or a record handed off by
  /// one).
  public let changedAt: UInt64

  public init(
    id: String, state: ProgramStatusState, kind: ProgramStatusKind = .none, progress: Int = -1,
    app: String = "", title: String = "", message: String = "", episode: UInt64 = 0,
    notify: Bool = false, exitCode: Int32? = nil, changedAt: UInt64 = 0
  ) {
    self.changedAt = changedAt
    self.id = id
    self.state = state
    self.kind = kind
    self.progress = progress
    self.app = app
    self.title = title
    self.message = message
    self.episode = episode
    self.notify = notify
    self.exitCode = exitCode
  }
}

/// How a session's program last said, over OSC 7577, it should be started again (ADR 0082, #824):
/// its resume record whole, which the app saves in the tab's saved-layout entry. The arguments can
/// hold secrets: only this service carries them, and nothing logs them.
public struct ProgramResumeRecord: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let argv: [String]
  /// Where it starts: the folder it reported, else its own when it reported.
  public let cwd: String?
  /// When it reported, in milliseconds since the Unix epoch.
  public let reportedAt: UInt64

  public init(argv: [String], cwd: String?, reportedAt: UInt64) {
    self.argv = argv
    self.cwd = cwd
    self.reportedAt = reportedAt
  }

  /// The program alone, never its arguments.
  public var description: String {
    "ProgramResumeRecord(\(argv.first.map { ($0 as NSString).lastPathComponent } ?? ""))"
  }

  public var debugDescription: String { description }
}

/// What a `status` event says of its session's resume record.
public enum ProgramResumeReport: Sendable, Equatable {
  /// Nothing: a daemon that predates resume records, or a record this build cannot read.
  case unknown
  /// The session has none: no program reported one, or it cleared.
  case none
  case record(ProgramResumeRecord)
}

public enum ProgramStatusEvent: Sendable, Equatable {
  /// Every record of `session`, never a delta, so a lost event is healed by the next. `run` is set
  /// only for a run session (#522): what its supervisor last wrote, such as `running 4123`,
  /// `stopped 1` or `exited 1 2` (ending in the launch's number). `resume` is its resume record
  /// (#824). `resumeFailed`: the program the session was started to resume (#825) exited with an
  /// error at once, so the pane says it couldn't be resumed. `resumeStarted`: that program really
  /// started (its helper's report was accepted), so the pane says it resumed; a daemon that
  /// predates it never says so. `resumeDeclined`: the daemon declined that resume (its folder is
  /// gone, its shell has no Workroom hook, or the hook never ran), so the pane says it got a new
  /// shell and the tab forgets the record. `detail`: when the session's state last changed, its
  /// coding agent's hook reports and its held request (#762, ADR 0084).
  case status(
    boot: String, session: UUID, revision: UInt64, reporting: Bool, records: [ProgramStatusRecord],
    run: String? = nil, resume: ProgramResumeReport = .unknown, resumeFailed: Bool = false,
    resumeStarted: Bool = false, resumeDeclined: Bool = false,
    detail: ProgramStatusDetail = .init())
  case ended(boot: String, session: UUID)
  /// Closes the snapshot that follows a subscribe: a session the snapshot did not name has gone.
  case snapshotComplete(boot: String, sessions: [UUID])
  /// The connection ended. Never on the wire: delivered once by the connection itself, as
  /// `FileWatchEvent.lost` is, so a subscriber knows to subscribe again on the next one.
  case lost

  /// The event in `payload`, nil for an event kind this build does not know (a newer daemon may
  /// add one). Records with an unknown state or kind, or a missing field, are left out one by one
  /// and counted in `droppedRecords`; only a payload that is not an event at all throws.
  public static func decode(_ payload: Data) throws -> (event: Self?, droppedRecords: Int) {
    let wire = try JSONDecoder().decode(Wire.self, from: payload)
    switch wire.event {
    case "status":
      guard let boot = wire.boot, let session = wire.session.flatMap(UUID.init(uuidString:)),
        let revision = wire.revision, let records = wire.records
      else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "status")) }
      let kept = records.compactMap(\.record)
      return (
        .status(
          boot: boot, session: session, revision: revision, reporting: wire.reporting ?? false,
          records: kept, run: wire.run, resume: wire.resume,
          resumeFailed: wire.resumeFailed ?? false, resumeStarted: wire.resumeStarted ?? false,
          resumeDeclined: wire.resumeDeclined ?? false,
          detail: ProgramStatusDetail(
            changedAt: wire.changedAt ?? 0, now: wire.now, agent: wire.agent, held: wire.held,
            backgroundWork: wire.backgroundWork)),
        records.count - kept.count
      )
    case "ended":
      guard let boot = wire.boot, let session = wire.session.flatMap(UUID.init(uuidString:))
      else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "ended")) }
      return (.ended(boot: boot, session: session), 0)
    case "snapshot-complete":
      guard let boot = wire.boot, let sessions = wire.sessions else {
        throw DecodingError.dataCorrupted(
          .init(codingPath: [], debugDescription: "snapshot-complete"))
      }
      return (.snapshotComplete(boot: boot, sessions: sessions.compactMap(UUID.init)), 0)
    default:
      return (nil, 0)
    }
  }

  private struct Wire: Decodable {
    let event: String
    let boot: String?
    let session: String?
    let revision: UInt64?
    let reporting: Bool?
    let records: [LossyRecord]?
    let sessions: [String]?
    let run: String?
    /// A daemon that knows resume records always sends `resume`, null for none: one that leaves it
    /// out predates them, which says nothing about a record.
    let resume: ProgramResumeReport
    /// Sent only once true (#825).
    let resumeFailed: Bool?
    /// Absent or false until the resumed program really started (#825); absent from a daemon that
    /// predates it.
    let resumeStarted: Bool?
    /// Sent only once true (#825).
    let resumeDeclined: Bool?
    /// Absent from a daemon that predates time in state (#762).
    let changedAt: UInt64?
    /// The daemon's clock as it sent the event; absent from a daemon that doesn't send it.
    let now: UInt64?
    /// Null for none; absent from a daemon that predates hooks; one this build can't read is
    /// nil too, costing only itself.
    let agent: ProgramStatusAgent?
    /// As `agent`.
    let held: ProgramStatusHeld?
    /// Sent only while there is some; an entry this build can't read is left out alone.
    let backgroundWork: [ProgramStatusBackgroundWork]

    private enum CodingKeys: String, CodingKey {
      case event, boot, session, revision, reporting, records, sessions, run, resume, resumeFailed
      case resumeStarted, resumeDeclined, changedAt, now, agent, held, backgroundWork
    }

    private struct LossyBackgroundWork: Decodable {
      let work: ProgramStatusBackgroundWork?
      init(from decoder: Decoder) throws {
        work = try? ProgramStatusBackgroundWork(from: decoder)
      }
    }

    private struct ResumeFields: Decodable {
      let argv: [String]
      let cwd: String?
      let reportedAt: UInt64
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      event = try container.decode(String.self, forKey: .event)
      boot = try container.decodeIfPresent(String.self, forKey: .boot)
      session = try container.decodeIfPresent(String.self, forKey: .session)
      revision = try container.decodeIfPresent(UInt64.self, forKey: .revision)
      reporting = try container.decodeIfPresent(Bool.self, forKey: .reporting)
      records = try container.decodeIfPresent([LossyRecord].self, forKey: .records)
      sessions = try container.decodeIfPresent([String].self, forKey: .sessions)
      run = try container.decodeIfPresent(String.self, forKey: .run)
      resumeFailed = try? container.decodeIfPresent(Bool.self, forKey: .resumeFailed)
      resumeStarted = try? container.decodeIfPresent(Bool.self, forKey: .resumeStarted)
      resumeDeclined = try? container.decodeIfPresent(Bool.self, forKey: .resumeDeclined)
      changedAt = (try? container.decodeIfPresent(UInt64.self, forKey: .changedAt)) ?? nil
      now = (try? container.decodeIfPresent(UInt64.self, forKey: .now)) ?? nil
      agent = (try? container.decodeIfPresent(ProgramStatusAgent.self, forKey: .agent)) ?? nil
      held = (try? container.decodeIfPresent(ProgramStatusHeld.self, forKey: .held)) ?? nil
      backgroundWork =
        ((try? container.decodeIfPresent([LossyBackgroundWork].self, forKey: .backgroundWork))
        ?? nil)?.compactMap(\.work) ?? []
      if !container.contains(.resume) {
        resume = .unknown
      } else if try container.decodeNil(forKey: .resume) {
        resume = .none
      } else if let fields = try? container.decode(ResumeFields.self, forKey: .resume) {
        resume = .record(
          ProgramResumeRecord(argv: fields.argv, cwd: fields.cwd, reportedAt: fields.reportedAt))
      } else {
        // One this build cannot read costs the record alone, never the event.
        resume = .unknown
      }
    }
  }

  /// Decodes one record or nothing, so one bad record never costs the event.
  private struct LossyRecord: Decodable {
    let record: ProgramStatusRecord?

    private struct Fields: Decodable {
      let id: String
      let state: String
      let kind: String
      let progress: Int
      let app: String
      let title: String
      let message: String
      let episode: UInt64
      let notify: Bool
      let exitCode: Int32?
      let changedAt: UInt64?
    }

    init(from decoder: Decoder) throws {
      guard let fields = try? Fields(from: decoder),
        let state = ProgramStatusState(rawValue: fields.state),
        let kind = ProgramStatusKind(rawValue: fields.kind)
      else {
        record = nil
        return
      }
      record = ProgramStatusRecord(
        id: fields.id, state: state, kind: kind, progress: fields.progress, app: fields.app,
        title: fields.title, message: fields.message, episode: fields.episode,
        notify: fields.notify, exitCode: fields.exitCode, changedAt: fields.changedAt ?? 0)
    }
  }
}

// MARK: - Coding agents (ADR 0084, #762, #765–#767)

/// What a `status` event says beyond its records (#762, ADR 0084): when the session's state last
/// changed, what its coding agent last told its hooks, and the request the daemon holds for an
/// answer. Every field is empty from a daemon that predates them.
public struct ProgramStatusDetail: Sendable, Equatable {
  /// When the session's rolled-up state last changed, in the daemon's wall-clock milliseconds
  /// since the Unix epoch; 0 when not known.
  public var changedAt: UInt64
  /// The daemon's own clock when it sent the event, in milliseconds since the Unix epoch; nil
  /// from a daemon that doesn't send it. With it, a host whose clock is off still measures "6m"
  /// right (`ProgramStatusClock`).
  public var now: UInt64?
  /// What the session's coding agent last told its hooks; nil until its first report, from a
  /// daemon that predates hooks, or one this build cannot read.
  public var agent: ProgramStatusAgent?
  /// The permission request or question the daemon holds for an answer; nil for none.
  public var held: ProgramStatusHeld?
  /// The background work the coding agent's stopped turn left running, which will wake it with a
  /// turn of its own (`program_status/stopped.rs`); its records show that turn finished
  /// meanwhile. Empty for none, and from a daemon that predates it.
  public var backgroundWork: [ProgramStatusBackgroundWork]

  public init(
    changedAt: UInt64 = 0, now: UInt64? = nil, agent: ProgramStatusAgent? = nil,
    held: ProgramStatusHeld? = nil, backgroundWork: [ProgramStatusBackgroundWork] = []
  ) {
    self.changedAt = changedAt
    self.now = now
    self.agent = agent
    self.held = held
    self.backgroundWork = backgroundWork
  }
}

/// One piece of background work a coding agent's stopped turn left running (a shell run in the
/// background, a background subagent), as the daemon follows it.
public struct ProgramStatusBackgroundWork: Sendable, Equatable, Decodable {
  /// The program's own id for it.
  public var id: String
  /// `shell` or `subagent`, as the program names it; empty when it named none.
  public var kind: String
  /// What it is, for people.
  public var description: String
  /// When the turn that left it running stopped, in the daemon's wall-clock milliseconds.
  public var since: UInt64
  /// The daemon follows it to its end, so it is running now. When false, the program sends no
  /// record of it: it was running at `since`, and may have ended since.
  public var tracked: Bool

  /// A background subagent: its end wakes the agent with a turn of its own.
  public var isSubagent: Bool { kind == "subagent" }
  /// A shell run in the background, which may never end (a dev server, a watcher).
  public var isShell: Bool { kind == "shell" }

  public init(id: String, kind: String, description: String, since: UInt64, tracked: Bool) {
    self.id = id
    self.kind = kind
    self.description = description
    self.since = since
    self.tracked = tracked
  }
}

/// A session's coding agent as its hooks report it (`program_status/agent.rs`, camelCased).
public struct ProgramStatusAgent: Sendable, Equatable, Decodable {
  /// The hook that reported: `claude` or `codex`, or a program this build doesn't know.
  public var program: String
  /// The program's own conversation id.
  public var sessionId: String
  public var transcriptPath: String?
  /// The folder the program runs in, as its latest hook report said (#772); nil from a daemon
  /// before it.
  public var cwd: String?
  /// The conversation's title (Claude Code's `session_title`).
  public var title: String?
  /// The last prompt the user submitted, sanitised and cut to 512 bytes.
  public var prompt: String?
  /// The tool running now; nil between tools.
  public var tool: ProgramStatusAgentTool?
  public var subagents: [ProgramStatusSubagent]
  /// The todo list; nil when the program has none.
  public var todos: [ProgramStatusTodo]?
  /// When its hooks last reported, daemon milliseconds.
  public var reportedAt: UInt64
  /// The conversation ended (`SessionEnd`).
  public var ended: Bool

  public init(
    program: String, sessionId: String = "", transcriptPath: String? = nil, cwd: String? = nil,
    title: String? = nil, prompt: String? = nil, tool: ProgramStatusAgentTool? = nil,
    subagents: [ProgramStatusSubagent] = [], todos: [ProgramStatusTodo]? = nil,
    reportedAt: UInt64 = 0, ended: Bool = false
  ) {
    self.program = program
    self.sessionId = sessionId
    self.transcriptPath = transcriptPath
    self.cwd = cwd
    self.title = title
    self.prompt = prompt
    self.tool = tool
    self.subagents = subagents
    self.todos = todos
    self.reportedAt = reportedAt
    self.ended = ended
  }

  private enum CodingKeys: String, CodingKey {
    case program, sessionId, transcriptPath, cwd, title, prompt, tool, subagents, todos
    case reportedAt, ended
  }

  private struct Todos: Decodable {
    let items: [Lossy<ProgramStatusTodo>]?
  }

  /// Every field defaults, as the daemon's struct does; a malformed tool, subagent or todo item
  /// costs itself alone.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    program = (try? container.decodeIfPresent(String.self, forKey: .program)) ?? ""
    sessionId = (try? container.decodeIfPresent(String.self, forKey: .sessionId)) ?? ""
    transcriptPath = try? container.decodeIfPresent(String.self, forKey: .transcriptPath)
    cwd = try? container.decodeIfPresent(String.self, forKey: .cwd)
    title = try? container.decodeIfPresent(String.self, forKey: .title)
    prompt = try? container.decodeIfPresent(String.self, forKey: .prompt)
    tool = try? container.decodeIfPresent(ProgramStatusAgentTool.self, forKey: .tool)
    subagents =
      ((try? container.decodeIfPresent([Lossy<ProgramStatusSubagent>].self, forKey: .subagents))
      ?? nil)?.compactMap(\.value) ?? []
    todos = ((try? container.decodeIfPresent(Todos.self, forKey: .todos)) ?? nil)
      .map { ($0.items ?? []).compactMap(\.value) }
    reportedAt = (try? container.decodeIfPresent(UInt64.self, forKey: .reportedAt)) ?? 0
    ended = (try? container.decodeIfPresent(Bool.self, forKey: .ended)) ?? false
  }
}

/// A tool a coding agent or one of its subagents runs now.
public struct ProgramStatusAgentTool: Sendable, Equatable, Decodable {
  /// The program's tool name: `Bash`, `Edit`, `Grep`.
  public var name: String
  /// One line: the `Bash` command, an edit's or read's path, a search's pattern, a fetch's URL,
  /// else the tool name.
  public var summary: String
  /// When it started, daemon milliseconds.
  public var at: UInt64

  public init(name: String, summary: String = "", at: UInt64 = 0) {
    self.name = name
    self.summary = summary
    self.at = at
  }

  private enum CodingKeys: String, CodingKey { case name, summary, at }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decode(String.self, forKey: .name)
    summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? ""
    at = (try? container.decodeIfPresent(UInt64.self, forKey: .at)) ?? 0
  }
}

/// A subagent the coding agent started (`SubagentStart`), until it stops.
public struct ProgramStatusSubagent: Sendable, Equatable, Decodable {
  public var id: String
  /// Its kind, as the program names it: `Explore`, `general-purpose`.
  public var type: String
  public var tool: ProgramStatusAgentTool?

  public init(id: String, type: String, tool: ProgramStatusAgentTool? = nil) {
    self.id = id
    self.type = type
    self.tool = tool
  }

  private enum CodingKeys: String, CodingKey { case id, type, tool }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    type = (try? container.decodeIfPresent(String.self, forKey: .type)) ?? ""
    tool = try? container.decodeIfPresent(ProgramStatusAgentTool.self, forKey: .tool)
  }
}

/// One item of a coding agent's todo list.
public struct ProgramStatusTodo: Sendable, Equatable, Decodable {
  public var id: String?
  public var subject: String
  /// As the program says: `pending`, `in_progress`, `completed`.
  public var status: String
  /// The present-tense form Claude Code shows while it runs: "Running the tests".
  public var activeForm: String?

  public init(id: String? = nil, subject: String, status: String, activeForm: String? = nil) {
    self.id = id
    self.subject = subject
    self.status = status
    self.activeForm = activeForm
  }

  public var isInProgress: Bool { status == "in_progress" }
}

/// What a held request waits for.
public enum ProgramStatusHeldKind: String, Sendable, Equatable {
  case permission, question
}

/// One option of a held question (AskUserQuestion's `options`).
public struct ProgramStatusHeldOption: Sendable, Equatable, Decodable {
  public var label: String
  public var description: String?

  public init(label: String, description: String? = nil) {
    self.label = label
    self.description = description
  }
}

/// A held request's full text (`held.detail`): the whole command, an edit's path and strings, a
/// write's content, a patch. Line breaks kept; `truncated` when the daemon cut it at 16 KiB.
public struct ProgramStatusHeldDetail: Sendable, Equatable, Decodable {
  public var text: String
  public var truncated: Bool

  public init(text: String, truncated: Bool = false) {
    self.text = text
    self.truncated = truncated
  }

  private enum CodingKeys: String, CodingKey { case text, truncated }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    text = try container.decode(String.self, forKey: .text)
    truncated = (try? container.decodeIfPresent(Bool.self, forKey: .truncated)) ?? false
  }
}

/// The permission request or question the daemon holds for an answer (ADR 0084): answered with
/// the ProgramStatus service's `answer`, by `id`.
public struct ProgramStatusHeld: Sendable, Equatable, Decodable {
  /// What an answer names, so a late one for a request that has gone is refused (`stale`).
  public var id: String
  public var program: String
  /// The conversation that asked (its `session_id`); nil when it named none. A nested run's
  /// request carries its own, which can differ from the session's agent data.
  public var sessionId: String?
  /// The tool asking: `Bash`, `Edit`, `AskUserQuestion`.
  public var tool: String
  /// One line, as a tool summary is; for a question, the question.
  public var summary: String
  public var kind: ProgramStatusHeldKind
  /// A question's options, in order; empty for a permission.
  public var options: [ProgramStatusHeldOption]
  /// Whether Workroom can answer it. False for one only the terminal can answer (several
  /// questions, a multi-select), which is held until it does.
  public var answerable: Bool
  /// The pane can show its own prompt only after this hook returns. Absent on older hosts.
  public var releaseOnFocus: Bool
  /// The third button's label for a permission ("Always allow", "Allow all edits"); nil when it
  /// isn't offered.
  public var alwaysLabel: String?
  /// What the third button covers beyond this request, to show with it: Claude's rules as it
  /// writes them ("Bash(git commit:*)"), or "every edit this session". Nil when it covers exactly
  /// this request.
  public var alwaysScope: String?
  /// The request's full text, beside the one-line `summary`; nil for a question.
  public var detail: ProgramStatusHeldDetail?
  /// When the hold began, daemon milliseconds.
  public var at: UInt64
  /// When the hold gives up and the program's own prompt takes over, daemon milliseconds; 0 for
  /// not known.
  public var deadline: UInt64

  public init(
    id: String, program: String = "", sessionId: String? = nil, tool: String = "",
    summary: String = "", kind: ProgramStatusHeldKind = .permission,
    options: [ProgramStatusHeldOption] = [], answerable: Bool = true, alwaysLabel: String? = nil,
    alwaysScope: String? = nil, detail: ProgramStatusHeldDetail? = nil, at: UInt64 = 0,
    deadline: UInt64 = 0, releaseOnFocus: Bool = false
  ) {
    self.id = id
    self.program = program
    self.sessionId = sessionId
    self.tool = tool
    self.summary = summary
    self.kind = kind
    self.options = options
    self.answerable = answerable
    self.releaseOnFocus = releaseOnFocus
    self.alwaysLabel = alwaysLabel
    self.alwaysScope = alwaysScope
    self.detail = detail
    self.at = at
    self.deadline = deadline
  }

  private enum CodingKeys: String, CodingKey {
    case id, program, sessionId, tool, summary, kind, options, answerable, alwaysLabel
    case alwaysScope, detail, at, deadline, releaseOnFocus
  }

  /// Only `id` is required (a string or a number); a kind this build doesn't know reads as a
  /// permission that can't be answered here, so the row still says it waits, with Go to Terminal.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    if let text = try? container.decode(String.self, forKey: .id) {
      id = text
    } else {
      id = String(try container.decode(UInt64.self, forKey: .id))
    }
    program = (try? container.decodeIfPresent(String.self, forKey: .program)) ?? ""
    sessionId = ((try? container.decodeIfPresent(String.self, forKey: .sessionId)) ?? nil)
      .flatMap { $0.isEmpty ? nil : $0 }
    tool = (try? container.decodeIfPresent(String.self, forKey: .tool)) ?? ""
    summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ?? ""
    let rawKind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? nil
    let known = rawKind.flatMap(ProgramStatusHeldKind.init(rawValue:))
    kind = known ?? .permission
    options =
      ((try? container.decodeIfPresent([Lossy<ProgramStatusHeldOption>].self, forKey: .options))
      ?? nil)?.compactMap(\.value) ?? []
    let said = (try? container.decodeIfPresent(Bool.self, forKey: .answerable)) ?? nil
    answerable = (said ?? true) && (rawKind == nil || known != nil)
    releaseOnFocus = (try? container.decode(Bool.self, forKey: .releaseOnFocus)) ?? false
    alwaysLabel = ((try? container.decodeIfPresent(String.self, forKey: .alwaysLabel)) ?? nil)
      .flatMap { $0.isEmpty ? nil : $0 }
    alwaysScope = ((try? container.decodeIfPresent(String.self, forKey: .alwaysScope)) ?? nil)
      .flatMap { $0.isEmpty ? nil : $0 }
    detail = (try? container.decodeIfPresent(ProgramStatusHeldDetail.self, forKey: .detail)) ?? nil
    at = (try? container.decodeIfPresent(UInt64.self, forKey: .at)) ?? 0
    deadline = (try? container.decodeIfPresent(UInt64.self, forKey: .deadline)) ?? 0
  }
}

/// Turns a host daemon's millisecond stamps into this Mac's dates. With the event's `now`, a stamp
/// is placed by how long before `now` it was, counted from when this Mac received the event, so a
/// host whose clock is off still reads "6m" for six minutes; without it, the stamp is taken as is.
public struct ProgramStatusClock: Sendable, Equatable {
  /// This Mac's time minus the daemon's, in seconds: 0 when the daemon sent no `now`.
  public var offset: TimeInterval

  public init(offset: TimeInterval = 0) { self.offset = offset }

  /// The clock for an event the daemon sent at `daemonNow` and this Mac received at `receivedAt`.
  public init(daemonNow: UInt64?, receivedAt: Date) {
    offset = daemonNow.map { receivedAt.timeIntervalSince1970 - Double($0) / 1000 } ?? 0
  }

  /// `milliseconds` on this Mac's clock; nil for 0, which the daemon sends for not known.
  public func date(_ milliseconds: UInt64) -> Date? {
    guard milliseconds > 0 else { return nil }
    return Date(timeIntervalSince1970: Double(milliseconds) / 1000 + offset)
  }
}

/// One element of a list, or nothing, so one bad element never costs the list.
private struct Lossy<Value: Decodable>: Decodable {
  let value: Value?

  init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// A Program Status request (`program_status.rs`). Every field but `method` is left out when nil.
public struct DaemonProgramStatusRequest: Encodable, Sendable {
  public var version = 1
  public let method: String
  public var session: String?
  public var revision: UInt64?
  public var states: [String]?
  /// `subscribe`'s: this app answers held requests (#770), sent while Settings ▸ Labs ▸ Agents is
  /// on. Left out, not false, when off: a daemon that predates it ignores it either way.
  public var answers: Bool?
  /// The request `answer` or `releaseForTerminal` names (`ProgramStatusHeld.id`).
  public var held: String?
  /// `answer`'s decision.
  public var decision: ProgramStatusDecision?
  /// `release`'s: every session's held request, with no `session`.
  public var all: Bool?
  /// `transcripts`'s scope (#772): the conversations whose recorded cwd is `cwd` exactly, or at
  /// or inside one of `under`; neither lists them all. Never both.
  public var cwd: String?
  public var under: [String]?
  /// `transcripts`'s most rows: 200 by default, at most 1000.
  public var limit: Int?

  public init(
    method: String, session: UUID? = nil, revision: UInt64? = nil, states: [String]? = nil,
    answers: Bool? = nil, held: String? = nil, decision: ProgramStatusDecision? = nil,
    all: Bool? = nil, cwd: String? = nil, under: [String]? = nil, limit: Int? = nil
  ) {
    self.method = method
    // The daemon's session ids are lowercase (`SessionId::to_hyphenated`).
    self.session = session?.uuidString.lowercased()
    self.revision = revision
    self.states = states
    self.answers = answers
    self.held = held
    self.decision = decision
    self.all = all
    self.cwd = cwd
    self.under = under
    self.limit = limit
  }

  /// A `transcripts` request for `scope`, with at most `limit` rows.
  public static func transcripts(_ scope: ProgramStatusTranscriptScope, limit: Int) -> Self {
    switch scope {
    case .cwd(let path): Self(method: "transcripts", cwd: path, limit: limit)
    case .under(let paths): Self(method: "transcripts", under: paths, limit: limit)
    case .all: Self(method: "transcripts", limit: limit)
    }
  }
}

// MARK: - Past conversations (#772)

/// Which past conversations `transcripts` lists, by the cwd each records.
public enum ProgramStatusTranscriptScope: Sendable, Equatable, Hashable {
  /// Exactly this folder: one workroom.
  case cwd(String)
  /// At or inside one of these folders: a project's root and its workrooms.
  case under([String])
  /// Every one on the host.
  case all
}

/// One past Claude Code or Codex conversation, as the host's daemon found it in the program's own
/// transcript (`docs/program-status.md`). Every text in it came from a file the program wrote, so
/// it is untrusted: the daemon made it safe and cut it, and the app shows it as plain text.
public struct ProgramStatusTranscript: Sendable, Equatable, Decodable {
  /// `claude` or `codex`.
  public var program: String
  /// The program's conversation id, a UUID.
  public var sessionId: String
  /// The folder it ran in, on its host: absolute, with no control characters.
  public var cwd: String
  public var branch: String?
  public var model: String?
  /// Claude's title for it; nil from Codex.
  public var title: String?
  public var messages: Int
  /// The count stopped short: the file is long, or the scan's budget ran out.
  public var messagesCapped: Bool
  public var firstPrompt: String?
  /// When the transcript last changed, wall-clock milliseconds on its host.
  public var updatedAt: UInt64
  public var transcriptPath: String
  /// The Claude profile it was recorded in, only when it isn't the default `~/.claude`.
  public var configDir: String?
  /// The Codex home it was recorded in, only when it isn't the default `~/.codex`.
  public var codexHome: String?
  public var resume: ProgramStatusTranscriptResume
  /// The program is still running the conversation, as the host's daemon found it; nil when it
  /// isn't known to be (and from a daemon too old to say).
  public var running: ProgramStatusTranscriptRunning?

  public init(
    program: String, sessionId: String, cwd: String, branch: String? = nil, model: String? = nil,
    title: String? = nil, messages: Int = 0, messagesCapped: Bool = false,
    firstPrompt: String? = nil, updatedAt: UInt64 = 0, transcriptPath: String = "",
    configDir: String? = nil, codexHome: String? = nil,
    resume: ProgramStatusTranscriptResume = ProgramStatusTranscriptResume(argv: []),
    running: ProgramStatusTranscriptRunning? = nil
  ) {
    self.program = program
    self.sessionId = sessionId
    self.cwd = cwd
    self.branch = branch
    self.model = model
    self.title = title
    self.messages = messages
    self.messagesCapped = messagesCapped
    self.firstPrompt = firstPrompt
    self.updatedAt = updatedAt
    self.transcriptPath = transcriptPath
    self.configDir = configDir
    self.codexHome = codexHome
    self.resume = resume
    self.running = running
  }

  private enum CodingKeys: String, CodingKey {
    case program, sessionId, cwd, branch, model, title, messages, messagesCapped, firstPrompt
    case updatedAt, transcriptPath, configDir, codexHome, resume, running
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    program = try container.decode(String.self, forKey: .program)
    sessionId = try container.decode(String.self, forKey: .sessionId)
    cwd = try container.decode(String.self, forKey: .cwd)
    branch = try container.decodeIfPresent(String.self, forKey: .branch)
    model = try container.decodeIfPresent(String.self, forKey: .model)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    messages = try container.decodeIfPresent(Int.self, forKey: .messages) ?? 0
    messagesCapped = try container.decodeIfPresent(Bool.self, forKey: .messagesCapped) ?? false
    firstPrompt = try container.decodeIfPresent(String.self, forKey: .firstPrompt)
    updatedAt = try container.decodeIfPresent(UInt64.self, forKey: .updatedAt) ?? 0
    transcriptPath = try container.decodeIfPresent(String.self, forKey: .transcriptPath) ?? ""
    configDir = try container.decodeIfPresent(String.self, forKey: .configDir)
    codexHome = try container.decodeIfPresent(String.self, forKey: .codexHome)
    resume =
      try container.decodeIfPresent(ProgramStatusTranscriptResume.self, forKey: .resume)
      ?? ProgramStatusTranscriptResume(argv: [])
    // A `running` this build can't read leaves the row as not known to be running, rather than
    // dropping it.
    running =
      (try? container.decodeIfPresent(ProgramStatusTranscriptRunning.self, forKey: .running))
      ?? nil
  }
}

/// Where a past conversation's program is still running it, on its host: `{}` when the process
/// wasn't found, `pid` alone outside any Workroom terminal, and `session` too inside that Workroom
/// terminal session.
public struct ProgramStatusTranscriptRunning: Sendable, Equatable, Decodable {
  public var pid: Int?
  /// The Workroom terminal session running it, a UUID.
  public var session: String?

  public init(pid: Int? = nil, session: String? = nil) {
    self.pid = pid
    self.session = session
  }

  /// It runs in a Workroom terminal, whose own row shows it.
  public var isInWorkroom: Bool { session != nil }
}

/// How a past conversation is started again, as its host's daemon words it: the command, run in
/// the conversation's cwd, and the profile variable it needs (none for the default profile).
public struct ProgramStatusTranscriptResume: Sendable, Equatable, Decodable {
  public var argv: [String]
  public var env: [String: String]

  public init(argv: [String], env: [String: String] = [:]) {
    self.argv = argv
    self.env = env
  }

  private enum CodingKeys: String, CodingKey { case argv, env }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    argv = try container.decodeIfPresent([String].self, forKey: .argv) ?? []
    env = try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
  }
}

/// What `transcripts` answered.
public enum ProgramStatusTranscriptsReply: Sendable, Equatable {
  /// The rows, newest first. `truncated`: older ones may exist. `pending`: the host's scan hadn't
  /// finished by its deadline, so these are what it found so far and asking again finds more.
  case listed([ProgramStatusTranscript], truncated: Bool, pending: Bool = false)
  /// The host's daemon predates `transcripts` (or program status): it lists none, quietly.
  case unsupported

  /// Reads a `transcripts` reply: its rows, a row this build can't read dropped rather than the
  /// whole list; `unsupported` for that bare error. Any other error, or an unreadable reply,
  /// throws.
  public static func decode(_ reply: Data) throws -> Self {
    let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
    if let error = object?["error"] {
      if error as? String == "unsupported" { return .unsupported }
      throw ProgramStatusAnswerError(daemonError: error as? String ?? "\(error)")
    }
    guard let result = object?["result"] as? [String: Any],
      let rows = result["transcripts"] as? [Any]
    else { throw ProgramStatusAnswerError.refused("unreadable reply") }
    let decoder = JSONDecoder()
    let listed = rows.compactMap { row -> ProgramStatusTranscript? in
      guard let data = try? JSONSerialization.data(withJSONObject: row) else { return nil }
      return try? decoder.decode(ProgramStatusTranscript.self, from: data)
    }
    return .listed(
      listed, truncated: result["truncated"] as? Bool ?? false,
      pending: result["pending"] as? Bool ?? false)
  }
}

/// An answer to a held request: `"allow"`, `"always"`, `"deny"` or `{"option": n}` for a
/// question's option by its index in `ProgramStatusHeld.options`.
public enum ProgramStatusDecision: Sendable, Equatable, Hashable, Encodable {
  case allow
  case always
  case deny
  case option(Int)

  private struct Option: Encodable { let option: Int }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .allow: try container.encode("allow")
    case .always: try container.encode("always")
    case .deny: try container.encode("deny")
    case .option(let index): try container.encode(Option(option: index))
    }
  }
}

/// Why `answer` or `release` was refused (#770), from the reply's bare `error` string.
public enum ProgramStatusAnswerError: Error, Sendable, Equatable {
  /// The request it named is no longer held: answered first elsewhere, released, or ended. The
  /// next `status` event clears its buttons; nothing to tell the user.
  case stale
  /// The daemon has no `answer` or `release` (it predates them, or program status), or the
  /// request doesn't offer that decision, which leaves it held.
  case unsupported
  /// The daemon holds no such session: it ended.
  case unknownSession
  /// Any other refusal, as the daemon worded it.
  case refused(String)

  /// The error a reply's `error` string names.
  public init(daemonError: String) {
    switch daemonError {
    case "stale": self = .stale
    case "unsupported": self = .unsupported
    case "unknown_session": self = .unknownSession
    default: self = .refused(daemonError)
    }
  }
}

/// How a subscribe ended.
public enum ProgramStatusAvailability: Sendable, Equatable {
  /// Subscribed: the snapshot and live events follow on the handler.
  case available
  /// The daemon has the service but cannot keep status, with its reason (built without
  /// `terminal-state`).
  case unavailable(String)
  /// The daemon predates the service.
  case unsupported
}
