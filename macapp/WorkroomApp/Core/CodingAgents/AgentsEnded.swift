import DaemonConnection
import Foundation
import OSLog
import Observation
import WorkroomDomain

// Ended coding agent sessions and how they start again (#772). A session whose terminal ended
// stays in the Agents list's Ended group, kept by the app (`AgentsEndedStore`), until its workroom
// is deleted or the user clears it. Each, and each past conversation the host's daemon finds in
// the programs' own transcripts (`AgentsPastSessions`), can be resumed: its program's resume
// command, run as argv in its own folder by a new terminal in its workroom (`AgentResumeCommand`,
// `AgentsNavigator.resume`). Every text here came from a program or a file it wrote, so it is
// untrusted: it is checked before it becomes a word of a command, and shown as plain text.

extension CodingAgent {
  /// Pi and Oh My Pi issue UUIDs even for unsaved sessions. The extension reports a transcript
  /// only once it exists. Claude Code and Codex can resume by ID without reporting a path.
  func resumeID(_ id: String, transcriptPath: String?) -> UUID? {
    switch self {
    case .pi, .omp:
      guard transcriptPath?.isEmpty == false else { return nil }
    case .claude, .codex: break
    }
    return UUID(uuidString: id)
  }
}

/// Which Claude profile, Codex home or Pi or Oh My Pi agent folder a conversation was recorded in.
enum AgentResumeProfile: Equatable, Hashable, Sendable {
  /// The default (`~/.claude`, `~/.codex`, `~/.pi/agent`, `~/.omp/agent`): resumed with the
  /// profile variable unset, so a
  /// terminal whose shell exports one for another profile doesn't resume in the wrong one.
  case standard
  /// Another folder, which the variable names when it resumes.
  case folder(String)
  /// Not known: resumed with the variable as the terminal's shell has it.
  case unknown

  /// The profile a transcript at `path` was recorded in, from where the program writes them:
  /// Claude's `<profile>/projects/<dir>/<id>.jsonl`, Codex's
  /// `<home>/sessions/YYYY/MM/DD/rollout-*.jsonl`, Pi's and Oh My Pi's
  /// `<agent folder>/sessions/<dir>/<time>_<id>.jsonl`. A profile folder named `.claude` or
  /// `.codex`, or an agent folder `.pi/agent` or `.omp/agent`, is the default one, whoever's home
  /// it is in. `unknown` for any other shape.
  static func of(transcript path: String?, program: CodingAgent) -> AgentResumeProfile {
    guard let path, path.hasPrefix("/"), path.hasSuffix(".jsonl") else { return .unknown }
    var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    let depth: Int
    let marker: String
    // The default profile's last folders, innermost last.
    let standard: [String]
    switch program {
    case .claude: (depth, marker, standard) = (3, "projects", [".claude"])
    case .codex: (depth, marker, standard) = (5, "sessions", [".codex"])
    case .pi: (depth, marker, standard) = (3, "sessions", [".pi", "agent"])
    case .omp: (depth, marker, standard) = (3, "sessions", [".omp", "agent"])
    }
    guard parts.count > depth, parts[parts.count - depth] == marker else { return .unknown }
    parts.removeLast(depth)
    let folder = "/" + parts.joined(separator: "/")
    return Array(parts.suffix(standard.count)) == standard ? .standard : .folder(folder)
  }
}

/// A conversation a coding agent can take up again: its program's id for it, where it ran and its
/// transcript.
struct AgentConversation: Equatable, Hashable, Sendable {
  let program: CodingAgent
  /// The program's own id for it, lowercased.
  let sessionID: String
  let host: HostID
  /// The folder it ran in, on its host; nil when not known.
  var cwd: String?
  var transcriptPath: String?
  var profile: AgentResumeProfile

  /// Its key among every surface's rows: one conversation is listed once.
  var key: String { "\(AgentsEndedStore.hostKey(host))|\(program.name)|\(sessionID)" }
}

/// A conversation's resume command: the program's own words for taking it up again, run as argv
/// (never through a shell) in its folder by the launch that opens its terminal (ADR 0082's resume
/// launch, which `execv`s it there). Built from checked parts only: an id that is a UUID, an
/// absolute folder, and a profile folder, none with a control character, so no transcript text
/// can become an option or a word of its own.
struct AgentResumeCommand: Equatable, Sendable {
  /// The words to run, starting with `env` when the profile variable is set or unset.
  let argv: [String]
  /// Where it runs, on its host.
  let cwd: String

  /// The variable each program reads its profile from; Pi and Oh My Pi read the same one.
  static func profileVariable(_ program: CodingAgent) -> String {
    switch program {
    case .claude: "CLAUDE_CONFIG_DIR"
    case .codex: "CODEX_HOME"
    case .pi, .omp: "PI_CODING_AGENT_DIR"
    }
  }

  /// The words that take a conversation up again by its id, as each program's CLI has them (and
  /// as the daemon's `transcripts` builds them).
  static func resumeWords(_ program: CodingAgent, id: String) -> [String] {
    switch program {
    case .claude: ["claude", "--resume", id]
    case .codex: ["codex", "resume", id]
    case .pi: ["pi", "--session", id]
    case .omp: ["omp", "--session", id]
    }
  }

  /// `conversation`'s command, run in `cwd` (its own, else this fallback); nil when any part
  /// fails its check.
  init?(_ conversation: AgentConversation, fallbackCWD: String? = nil) {
    guard
      let id = conversation.program.resumeID(
        conversation.sessionID, transcriptPath: conversation.transcriptPath),
      let cwd = (conversation.cwd ?? fallbackCWD).flatMap(Self.checkedPath)
    else { return nil }
    let variable = Self.profileVariable(conversation.program)
    let word = id.uuidString.lowercased()
    let command = Self.resumeWords(conversation.program, id: word)
    var env: [String] = []
    switch conversation.profile {
    // Joined to its flag, `-uNAME`, as one word: the resume launch names the program by the first
    // word past `env`'s options and assignments, which a separate NAME would be taken for.
    case .standard: env = ["env", "-u\(variable)"]
    case .folder(let folder):
      guard let folder = Self.checkedPath(folder) else { return nil }
      env = ["env", "\(variable)=\(folder)"]
    case .unknown: break
    }
    argv = env + command
    self.cwd = cwd
  }

  /// The folder a conversation resumes in: the one its hooks last reported (`reported`, the
  /// agent's `cwd`) when it passes `checkedPath`, else the folder its terminal started in
  /// (`start`), as from a daemon before the agent's `cwd`.
  static func folder(reported: String?, start: String?) -> String? {
    reported.flatMap(checkedPath) ?? start
  }

  /// `path` when it is absolute and has no control character, so it is one folder and only that.
  static func checkedPath(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.isEmpty, !hasControlCharacter(path) else { return nil }
    return path
  }

  static func hasControlCharacter(_ text: String) -> Bool {
    text.unicodeScalars.contains {
      CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
    }
  }

  /// What Copy Resume Command copies: `cd` to its folder, then the command, each word quoted
  /// for a POSIX shell (zsh, bash) where it needs it, so a pasted line runs exactly these words.
  var shellLine: String {
    (["cd", "--", cwd].map(Self.quoted).joined(separator: " ")) + " && "
      + argv.map(Self.quoted).joined(separator: " ")
  }

  /// `word` as one shell word: bare when every character is one no shell treats specially, else
  /// in single quotes, each `'` in it closed, escaped and reopened.
  static func quoted(_ word: String) -> String {
    let safe = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
    if !word.isEmpty, word.unicodeScalars.allSatisfy(safe.contains), !word.hasPrefix("=") {
      return word
    }
    return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  /// The record the resume launch runs (`ResumeLaunchFile`): this command, in its folder.
  var launchRecord: ResumeRecord {
    ResumeRecord(
      argv: argv, cwd: cwd, reportedAt: UInt64(Date().timeIntervalSince1970 * 1000), boot: "")
  }
}

extension AgentConversation {
  /// A past conversation the host's daemon listed (`transcripts`): its profile is the daemon's
  /// word, the folder it scanned, never anything the file says. Nil for a row that isn't a coding
  /// agent's Workroom knows, or whose id isn't a UUID.
  init?(transcript row: ProgramStatusTranscript, host: HostID) {
    guard let program = AgentProgram(hook: row.program, app: nil).agent,
      program.resumeID(row.sessionId, transcriptPath: row.transcriptPath) != nil
    else { return nil }
    let variable = AgentResumeCommand.profileVariable(program)
    // The resume's own variable first; Pi's and Oh My Pi's rows name their folder only there.
    let named: String? =
      switch program {
      case .claude: row.configDir
      case .codex: row.codexHome
      case .pi, .omp: nil
      }
    let folder = row.resume.env[variable] ?? named
    self.init(
      program: program, sessionID: row.sessionId.lowercased(), host: host,
      cwd: AgentResumeCommand.checkedPath(row.cwd), transcriptPath: row.transcriptPath,
      profile: folder.map { .folder($0) } ?? .standard)
  }
}

/// The conversations whose Resume is under way (#772), by program and the program's id for the
/// conversation, app-wide: from the click until a session reports the conversation running, its
/// resume comes to nothing (`PaneSessionAttachment.launchResumeFailed`), or `timeout` passes.
/// Meanwhile every list in every window offers no Resume for it, so a second click can't run the
/// conversation twice. One whose wait lapsed with nothing heard (no hooks report it) stays off
/// until a read of the past conversations newer than the lapse says whether it runs (#844).
@MainActor
@Observable
final class AgentResumesInFlight {
  static let shared = AgentResumesInFlight()

  /// How long a Resume stays under way with nothing heard of it.
  nonisolated static let timeout: TimeInterval = 30
  /// This instance's: a test seam.
  @ObservationIgnored var timeout = AgentResumesInFlight.timeout
  /// The clock a lapse is recorded on, the one `AgentsPastSessions.loadedAt` is read on. A seam
  /// for tests.
  @ObservationIgnored var now: () -> Date = { Date() }

  private(set) var keys: Set<String> = []
  /// When each Resume whose wait lapsed with nothing heard of it lapsed, by `key`.
  private(set) var lapsed: [String: Date] = [:]
  /// Each Resume's own, so a late word from an earlier one ends nothing a later one began.
  @ObservationIgnored private var tokens: [String: UUID] = [:]

  nonisolated static func key(_ program: CodingAgent, sessionID: String) -> String {
    "\(program.name)|\(sessionID.lowercased())"
  }

  func contains(_ conversation: AgentConversation) -> Bool {
    keys.contains(Self.key(conversation.program, sessionID: conversation.sessionID))
  }

  /// A Resume of `conversation` begins (the caller checked `contains` first): returns what ends
  /// it when it comes to nothing, which ends only this one, however late it is called.
  func begin(_ conversation: AgentConversation) -> @MainActor () -> Void {
    let key = Self.key(conversation.program, sessionID: conversation.sessionID)
    let token = UUID()
    keys.insert(key)
    tokens[key] = token
    if lapsed[key] != nil { lapsed[key] = nil }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
      self?.end(key, token: token, lapsed: true)
    }
    return { [weak self] in self?.end(key, token: token, lapsed: false) }
  }

  /// A Resume of `conversation` lapsed with nothing heard of it at or after `readAt`, when the
  /// past conversations were last read: until a newer read says whether it runs, it may be
  /// starting still, so it isn't offered again.
  func awaitsRead(_ conversation: AgentConversation, readAt: Date) -> Bool {
    guard let lapse = lapsed[Self.key(conversation.program, sessionID: conversation.sessionID)]
    else { return false }
    return readAt <= lapse
  }

  /// A session's coding agent reported conversation `sessionID` of `program` (a hook's names)
  /// running: a Resume of it is no longer under way.
  func reported(program: String, sessionID: String) {
    guard !keys.isEmpty || !lapsed.isEmpty, let agent = AgentProgram(hook: program, app: nil).agent
    else { return }
    let key = Self.key(agent, sessionID: sessionID)
    if lapsed[key] != nil { lapsed[key] = nil }
    guard keys.contains(key) else { return }
    keys.remove(key)
    tokens[key] = nil
  }

  /// Ends the Resume `token` began, unless a later one began since: when its wait `lapsed`, it is
  /// held until a newer read (`awaitsRead`); when it came to nothing, it is offered again at once.
  private func end(_ key: String, token: UUID, lapsed: Bool) {
    guard tokens[key] == token else { return }
    tokens[key] = nil
    keys.remove(key)
    if lapsed { self.lapsed[key] = now() }
  }
}

/// What an Ended row resumes and opens: its conversation, and the workroom its session was tagged
/// with.
struct AgentEndedInfo: Equatable, Sendable {
  var conversation: AgentConversation
  /// `TerminalTarget.sessionWorkroomKey` of the workroom it ran in.
  var workroom: String?
  /// Its terminal has ended (the app keeps the row); false for a conversation that ended in a
  /// terminal still open.
  var isRecorded: Bool
}

// MARK: - Ended sessions the app keeps

/// A coding agent session whose terminal ended (#772): what its hooks last said of it and where it
/// was, kept until its workroom is deleted or it is cleared.
struct EndedAgent: Codable, Equatable, Sendable {
  /// The daemon's session id: with `host`, its key.
  var id: UUID
  /// `local`, or the remote host's id (`AgentsEndedStore.hostKey`).
  var host: String
  /// The program's executable name, as its hooks reported.
  var program: String
  /// The program's own id for the conversation.
  var conversation: String
  var transcriptPath: String?
  /// Its task title, on one line and whole (cut at 120 characters by records from before #922).
  var title: String?
  /// Its last prompt, on one line.
  var prompt: String?
  /// What its session was tagged with (`TerminalTarget.sessionWorkroomKey`).
  var workroom: String?
  /// Its project's path, as its tab tagged it.
  var projectPath: String?
  /// Where it was, in the names the user knew then.
  var projectName: String?
  var workroomName: String?
  var terminal: String
  var hostName: String?
  /// The folder it resumes in, on its host: where its hooks last said the program ran, else where
  /// its terminal started.
  var cwd: String?
  var endedAt: Date

  var hostID: HostID? { AgentsEndedStore.host(fromKey: host) }

  var agentProgram: AgentProgram { AgentProgram(hook: program, app: nil) }

  var conversationValue: AgentConversation? {
    guard let hostID, let agent = agentProgram.agent,
      agent.resumeID(conversation, transcriptPath: transcriptPath) != nil
    else { return nil }
    return AgentConversation(
      program: agent, sessionID: conversation.lowercased(), host: hostID, cwd: cwd,
      transcriptPath: transcriptPath,
      profile: AgentResumeProfile.of(transcript: transcriptPath, program: agent))
  }
}

extension EndedAgent {
  /// `session`'s record as its terminal ends, at `place`; nil without a saved conversation.
  init?(_ session: AgentSession, place: AgentPlace, at date: Date = Date()) {
    guard let agent = session.detail.agent,
      let program = AgentProgram(hook: agent.program, app: nil).agent,
      program.resumeID(agent.sessionId, transcriptPath: agent.transcriptPath) != nil
    else { return nil }
    id = session.id
    host = AgentsEndedStore.hostKey(session.host)
    self.program = program.rawValue
    conversation = agent.sessionId.lowercased()
    transcriptPath = agent.transcriptPath
    // Whole, on one line: its row cuts it (`AgentRow.init?(ended:)`), its agent card doesn't.
    title = agent.title.flatMap(AgentRow.fullLine)
    prompt = agent.prompt.flatMap(ProgramStatusPresentation.oneLine)
    workroom = session.workroom
    projectPath = session.project
    projectName = place.project
    workroomName = place.workroom
    terminal = place.terminal
    hostName = place.host
    cwd = AgentResumeCommand.folder(reported: agent.cwd, start: session.workingDirectory)
    endedAt = date
  }
}

/// The ended sessions the app keeps (#772), on disk in Application Support as JSON so they outlive
/// a relaunch: one per host and daemon session, and one per conversation (the newest). App-wide.
/// Under a test or the UI-test fixture it keeps them in memory only, never in the user's file.
@MainActor
@Observable
final class AgentsEndedStore {
  static let shared = AgentsEndedStore(url: AgentsEndedStore.urlForCurrentEnvironment())

  /// The most it keeps; past that the oldest go.
  nonisolated static let limit = 200

  /// Newest first.
  private(set) var ended: [EndedAgent] = []

  @ObservationIgnored let url: URL?
  @ObservationIgnored private var loaded = false

  nonisolated private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "agents")
  /// Writes go one at a time, in order, off the main thread.
  nonisolated private static let writes = DispatchQueue(label: "workroom.agents-ended")

  /// `url` nil keeps them in memory alone.
  init(url: URL?) {
    self.url = url
  }

  /// The file for this app build: scoped by bundle id, as `SavedLayoutStore`'s is, so a Dev, a
  /// Nightly and a stable app keep their own. Nil, in memory only, in a test process, which a
  /// UI-test fixture launch is too.
  static func urlForCurrentEnvironment(
    bundleID: String? = Bundle.main.bundleIdentifier
  ) -> URL? {
    guard !AppEnvironment.current.isTestProcess else { return nil }
    return FileManager.default.applicationSupport()
      .appendingPathComponent("Workroom", isDirectory: true)
      .appendingPathComponent(bundleID ?? "unknown-bundle", isDirectory: true)
      .appendingPathComponent("agents-ended.json")
  }

  nonisolated static func hostKey(_ host: HostID) -> String {
    switch host {
    case .local: "local"
    case .remote(let id): id.uuidString.lowercased()
    }
  }

  nonisolated static func host(fromKey key: String) -> HostID? {
    key == "local" ? .local : UUID(uuidString: key).map(HostID.remote)
  }

  /// Reads the file once, before the first read or write.
  func loadIfNeeded() {
    guard !loaded else { return }
    loaded = true
    guard let url, let data = try? Data(contentsOf: url) else { return }
    do {
      let records = try JSONDecoder.endedAgents.decode([EndedAgent].self, from: data)
      ended = Self.kept(records)
    } catch {
      Self.logger.error("ended agents file unreadable: \(error.localizedDescription)")
    }
  }

  /// Workrooms being deleted, or deleted, by `hostKey|key`: their terminals end as the delete
  /// stops them, and none of those is kept.
  @ObservationIgnored private var deleting: Set<String> = []

  /// A workroom's delete has begun: the sessions its terminals end now are not kept.
  func beginDeleting(_ key: String, on host: HostID) {
    deleting.insert("\(Self.hostKey(host))|\(key)")
  }

  /// The delete ended: deleted, its ended sessions go with it, and any ending in the next
  /// `deleteGrace` (a stopped terminal's end heard late) is not kept; not deleted (its teardown
  /// failed), they are kept again from now. A workroom made again under the same name after that
  /// keeps its own.
  func endDeleting(_ key: String, on host: HostID, deleted: Bool) {
    let tag = "\(Self.hostKey(host))|\(key)"
    guard deleted else {
      deleting.remove(tag)
      return
    }
    forgetWorkroom(key, on: host)
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.deleteGrace) { [weak self] in
      self?.deleting.remove(tag)
    }
  }

  /// How long after a delete a session of its workroom that ends is still not kept.
  nonisolated static let deleteGrace: TimeInterval = 30

  /// Keeps `record`, in place of one for the same session or the same conversation.
  func record(_ record: EndedAgent) {
    loadIfNeeded()
    if let key = record.workroom, deleting.contains("\(record.host)|\(key)") { return }
    let conversation = record.conversationKey
    var next = ended.filter {
      !($0.host == record.host && $0.id == record.id) && $0.conversationKey != conversation
    }
    next.insert(record, at: 0)
    set(next)
  }

  /// Clear: the user is done with it.
  func clear(_ id: UUID, host: HostID) {
    loadIfNeeded()
    let key = Self.hostKey(host)
    set(ended.filter { !($0.id == id && $0.host == key) })
  }

  /// Clear All in the Ended group's heading.
  func clearAll() {
    loadIfNeeded()
    set([])
  }

  /// A workroom was deleted: its ended sessions go with it. `key` is what its sessions were
  /// tagged with (`TerminalTarget.sessionWorkroomKey`).
  func forgetWorkroom(_ key: String, on host: HostID) {
    loadIfNeeded()
    let hostKey = Self.hostKey(host)
    set(ended.filter { !($0.workroom == key && $0.host == hostKey) })
  }

  /// The ended session the user knows by `id` on `host`.
  func record(_ id: UUID, host: HostID) -> EndedAgent? {
    loadIfNeeded()
    let key = Self.hostKey(host)
    return ended.first { $0.id == id && $0.host == key }
  }

  private func set(_ next: [EndedAgent]) {
    let kept = Self.kept(next)
    guard kept != ended else { return }
    ended = kept
    save()
  }

  /// Newest first, at most `limit`, one per conversation.
  nonisolated static func kept(_ records: [EndedAgent]) -> [EndedAgent] {
    var seen = Set<String>()
    return records.sorted { $0.endedAt > $1.endedAt }
      .filter { seen.insert($0.conversationKey).inserted }
      .prefix(limit).map { $0 }
  }

  private func save() {
    guard let url else { return }
    guard let data = try? JSONEncoder.endedAgents.encode(ended) else { return }
    Self.writes.async {
      do {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
      } catch {
        Self.logger.error("ended agents not saved: \(error.localizedDescription)")
      }
    }
  }
}

extension EndedAgent {
  fileprivate var conversationKey: String { "\(host)|\(program)|\(conversation.lowercased())" }
}

extension JSONDecoder {
  fileprivate static var endedAgents: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    return decoder
  }
}

extension JSONEncoder {
  fileprivate static var endedAgents: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }
}
