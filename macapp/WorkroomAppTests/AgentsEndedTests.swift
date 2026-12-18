import AppKit
import DaemonConnection
import SwiftUI
import WorkroomDomain
import WorkroomWire
import XCTest

@testable import Workroom

/// Ended and past coding agent sessions (#772): the resume command and its checks, Copy Resume
/// Command's quoting, the profile, the ended sessions the app keeps and when, their rows and
/// dedup, and the past sessions' scopes, paging and dedup.
@MainActor
final class AgentsEndedTests: XCTestCase {
  typealias F = AgentFixtures

  private let id = "11111111-1111-4111-8111-111111111111"

  private func conversation(
    _ program: CodingAgent = .claude, id: String? = nil, cwd: String? = "/work/app",
    profile: AgentResumeProfile = .standard, host: HostID = .local
  ) -> AgentConversation {
    AgentConversation(
      program: program, sessionID: id ?? self.id, host: host, cwd: cwd,
      transcriptPath: "/u/.claude/projects/-work-app/\(self.id).jsonl", profile: profile)
  }

  // MARK: The resume command

  /// A default-profile session unsets the variable, so a terminal that exports one for another
  /// profile resumes it in its own; another profile is set; unknown leaves it as it is. The unset
  /// is one word, so the resume launch still names the program.
  func testResumeArgvSetsOrUnsetsTheProfileVariable() throws {
    let standard = try XCTUnwrap(AgentResumeCommand(conversation()))
    XCTAssertEqual(standard.argv, ["env", "-uCLAUDE_CONFIG_DIR", "claude", "--resume", id])
    XCTAssertEqual(standard.cwd, "/work/app")
    XCTAssertEqual(standard.launchRecord.program, "claude")
    XCTAssertEqual(standard.launchRecord.argv, standard.argv)
    XCTAssertEqual(standard.launchRecord.cwd, "/work/app")

    let codex = try XCTUnwrap(
      AgentResumeCommand(conversation(.codex, profile: .folder("/u/.codex-work"))))
    XCTAssertEqual(codex.argv, ["env", "CODEX_HOME=/u/.codex-work", "codex", "resume", id])
    XCTAssertEqual(codex.launchRecord.program, "codex")

    let codexDefault = try XCTUnwrap(AgentResumeCommand(conversation(.codex)))
    XCTAssertEqual(codexDefault.argv, ["env", "-uCODEX_HOME", "codex", "resume", id])

    let unknown = try XCTUnwrap(AgentResumeCommand(conversation(profile: .unknown)))
    XCTAssertEqual(unknown.argv, ["claude", "--resume", id])

    // Pi and Oh My Pi take the id after `--session`, and read the one variable for their folder.
    let pi = try XCTUnwrap(AgentResumeCommand(conversation(.pi)))
    XCTAssertEqual(pi.argv, ["env", "-uPI_CODING_AGENT_DIR", "pi", "--session", id])
    XCTAssertEqual(pi.launchRecord.program, "pi")
    let omp = try XCTUnwrap(
      AgentResumeCommand(conversation(.omp, profile: .folder("/u/agent-work"))))
    XCTAssertEqual(
      omp.argv, ["env", "PI_CODING_AGENT_DIR=/u/agent-work", "omp", "--session", id])
    XCTAssertEqual(omp.launchRecord.program, "omp")
  }

  /// A UUID alone does not mean Pi or Oh My Pi saved a session. Keep its live detail, but
  /// neither offer a command while the terminal is open nor save its prompt when it closes.
  func testUnsavedPiSessionsHaveNoResumeCommandOrEndedRecord() throws {
    for program in [CodingAgent.pi, .omp] {
      var agent = ProgramStatusAgent(
        program: program.rawValue, sessionId: id, title: "Fix login", ended: true)
      let unsaved = F.session(agent: agent)
      let row = F.row(unsaved)
      XCTAssertEqual(row.title.text, "Fix login")
      XCTAssertEqual(row.group, .ended)
      XCTAssertNil(row.ended, "no Resume or Copy Resume Command")
      XCTAssertNil(EndedAgent(unsaved, place: row.place))

      var session = conversation(program)
      session.transcriptPath = nil
      XCTAssertNil(AgentResumeCommand(session, fallbackCWD: "/work"))
      var record = ended(conversation: id)
      record.program = program.rawValue
      XCTAssertNil(AgentRow(ended: record))

      agent.transcriptPath = "/u/.\(program.rawValue)/agent/sessions/--w--/time_\(id).jsonl"
      let saved = F.session(agent: agent)
      let live = try XCTUnwrap(F.row(saved).ended?.conversation)
      XCTAssertEqual(
        AgentResumeCommand(live)?.argv,
        ["env", "-uPI_CODING_AGENT_DIR", program.rawValue, "--session", id])
      XCTAssertEqual(EndedAgent(saved, place: row.place)?.conversationValue, live)
    }
    for program in [CodingAgent.claude, .codex] {
      var session = conversation(program)
      session.transcriptPath = nil
      XCTAssertEqual(AgentResumeCommand(session)?.argv.last, id)
    }
  }

  /// No transcript text becomes an option or a word of its own: the id must be a UUID (lowercased),
  /// the folders absolute with no control or format character, and the program one Workroom knows.
  func testResumeRefusesPartsThatDontCheckOut() {
    XCTAssertNil(AgentResumeCommand(conversation(id: "--dangerously-skip-permissions")))
    XCTAssertNil(AgentResumeCommand(conversation(id: "\(id); rm -rf ~")))
    XCTAssertNil(AgentResumeCommand(conversation(cwd: "work/app")))
    XCTAssertNil(AgentResumeCommand(conversation(cwd: "/work/app\n/etc")))
    XCTAssertNil(AgentResumeCommand(conversation(cwd: "/work/\u{202E}ppa")))
    XCTAssertNil(AgentResumeCommand(conversation(profile: .folder("relative/profile"))))
    XCTAssertNil(AgentResumeCommand(conversation(cwd: nil)))
    XCTAssertEqual(
      AgentResumeCommand(conversation(cwd: nil), fallbackCWD: "/work/fallback")?.cwd,
      "/work/fallback")
    XCTAssertEqual(
      AgentResumeCommand(conversation(id: id.uppercased()))?.argv.last, id,
      "the id is lowercased, as the programs write it")
  }

  /// Copy Resume Command quotes each word for the shell: a folder with spaces or quotes, or a
  /// profile path with `$`, pastes as exactly the words that run.
  func testCopyResumeCommandShellQuotesEachWord() throws {
    let plain = try XCTUnwrap(AgentResumeCommand(conversation()))
    XCTAssertEqual(
      plain.shellLine, "cd -- /work/app && env -uCLAUDE_CONFIG_DIR claude --resume \(id)")

    let odd = try XCTUnwrap(
      AgentResumeCommand(
        conversation(cwd: "/work/it's my app", profile: .folder("/u/$HOME `x`"))))
    XCTAssertEqual(
      odd.shellLine,
      "cd -- '/work/it'\\''s my app' && env 'CLAUDE_CONFIG_DIR=/u/$HOME `x`' claude --resume \(id)"
    )
    XCTAssertEqual(AgentResumeCommand.quoted(""), "''")
    XCTAssertEqual(AgentResumeCommand.quoted("~/x"), "'~/x'", "a tilde would expand")
    XCTAssertEqual(AgentResumeCommand.quoted("a*b"), "'a*b'")
  }

  // MARK: Profiles

  func testProfileFromWhereTheProgramWroteTheTranscript() {
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/Users/me/.claude/projects/-w/\(id).jsonl", program: .claude),
      .standard)
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/Users/me/.claude-work/projects/-w/\(id).jsonl", program: .claude),
      .folder("/Users/me/.claude-work"))
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/home/me/.codex/sessions/2026/11/26/rollout-x.jsonl", program: .codex),
      .standard)
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/home/me/work-codex/sessions/2026/11/26/rollout-x.jsonl", program: .codex),
      .folder("/home/me/work-codex"))
    XCTAssertEqual(AgentResumeProfile.of(transcript: "/tmp/x.jsonl", program: .claude), .unknown)
    XCTAssertEqual(AgentResumeProfile.of(transcript: nil, program: .claude), .unknown)
    // Pi's and Oh My Pi's default is an agent folder two names deep.
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/Users/me/.pi/agent/sessions/--w--/2026-12-01_\(id).jsonl", program: .pi),
      .standard)
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/Users/me/.omp/agent/sessions/-w/2026-12-01_\(id).jsonl", program: .omp),
      .standard)
    XCTAssertEqual(
      AgentResumeProfile.of(
        transcript: "/Users/me/work/agent/sessions/--w--/2026-12-01_\(id).jsonl", program: .pi),
      .folder("/Users/me/work/agent"))
    XCTAssertEqual(
      AgentResumeProfile.of(transcript: "/Users/me/.pi/agent/\(id).jsonl", program: .pi),
      .unknown)
  }

  /// A past row's profile is the daemon's word (its `env`), never anything the file says: none is
  /// the default profile.
  func testAPastRowsProfileIsTheDaemons() throws {
    let custom = ProgramStatusTranscript(
      program: "claude", sessionId: id, cwd: "/work/app", configDir: "/u/.claude-work",
      resume: ProgramStatusTranscriptResume(
        argv: ["claude", "--resume", id], env: ["CLAUDE_CONFIG_DIR": "/u/.claude-work"]))
    XCTAssertEqual(
      AgentConversation(transcript: custom, host: .local)?.profile, .folder("/u/.claude-work"))
    let standard = ProgramStatusTranscript(program: "codex", sessionId: id, cwd: "/work/app")
    XCTAssertEqual(AgentConversation(transcript: standard, host: .local)?.profile, .standard)
    let notAUUID = ProgramStatusTranscript(program: "claude", sessionId: "abc", cwd: "/work/app")
    XCTAssertNil(AgentConversation(transcript: notAUUID, host: .local))
  }

  // MARK: The ended sessions the app keeps

  private func ended(
    _ session: UUID = UUID(), conversation: String? = nil, workroom: String? = "w1",
    host: String = "local", at seconds: TimeInterval = 0
  ) -> EndedAgent {
    EndedAgent(
      id: session, host: host, program: "claude",
      conversation: conversation ?? UUID().uuidString.lowercased(),
      transcriptPath: nil, title: "Fix it", prompt: nil, workroom: workroom,
      projectPath: "/src/acme-app", projectName: "acme-app", workroomName: "vivid-wheat",
      terminal: "Terminal 1", hostName: nil, cwd: "/src/acme-app",
      endedAt: F.base.addingTimeInterval(seconds))
  }

  /// One per conversation, the newest; Clear and Clear All; a deleted workroom's go with it, and
  /// its terminals ending as the delete stops them are never kept; a delete that failed keeps them
  /// again.
  func testTheStoreKeepsOnePerConversationUntilClearedOrItsWorkroomGoes() {
    let store = AgentsEndedStore(url: nil)
    let conversation = UUID().uuidString.lowercased()
    let first = ended(conversation: conversation, at: 0)
    let resumedAndEndedAgain = ended(conversation: conversation, at: 60)
    store.record(first)
    store.record(resumedAndEndedAgain)
    XCTAssertEqual(store.ended.map(\.id), [resumedAndEndedAgain.id])

    let other = ended(workroom: "w2", at: 30)
    store.record(other)
    store.clear(other.id, host: .local)
    XCTAssertEqual(store.ended.map(\.id), [resumedAndEndedAgain.id])

    store.beginDeleting("w1", on: .local)
    store.record(ended(workroom: "w1", at: 90))
    XCTAssertEqual(store.ended.count, 1, "a terminal the delete stops is not kept")
    store.endDeleting("w1", on: .local, deleted: true)
    XCTAssertTrue(store.ended.isEmpty)
    store.record(ended(workroom: "w1", at: 120))
    XCTAssertTrue(store.ended.isEmpty, "nor one ending after the delete")

    store.beginDeleting("w3", on: .local)
    store.endDeleting("w3", on: .local, deleted: false)
    store.record(ended(workroom: "w3"))
    XCTAssertEqual(store.ended.count, 1, "a delete that failed keeps them again")
    store.clearAll()
    XCTAssertTrue(store.ended.isEmpty)
  }

  /// They outlive a relaunch: written to its file and read back, newest first, capped.
  func testTheStorePersistsAndReadsBack() async throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("agents-ended-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("agents-ended.json")
    let store = AgentsEndedStore(url: url)
    let old = ended(at: 0)
    let new = ended(host: UUID().uuidString.lowercased(), at: 60)
    store.record(old)
    store.record(new)
    for _ in 0..<300 where !FileManager.default.fileExists(atPath: url.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(50))
    let reread = AgentsEndedStore(url: url)
    reread.loadIfNeeded()
    XCTAssertEqual(reread.ended, [new, old])

    let many = (0..<(AgentsEndedStore.limit + 5)).map { ended(at: TimeInterval($0)) }
    XCTAssertEqual(AgentsEndedStore.kept(many).count, AgentsEndedStore.limit)
    XCTAssertEqual(AgentsEndedStore.kept(many).first?.endedAt, many.last?.endedAt)
  }

  /// Only a session that ended on its host is kept: one the monitor let go any other way (its host
  /// forgotten) may still be running there. Only a Claude Code or Codex conversation its hooks
  /// named is: nothing else could be resumed.
  func testTheDirectoryKeepsOnlySessionsThatEnded() {
    let monitor = ProgramStatusMonitor()
    let directory = AgentsDirectory()
    directory.monitor = monitor
    directory.listSessions = { _ in [] }
    let store = AgentsEndedStore(url: nil)
    directory.endedStore = store
    let ended = UUID()
    let forgotten = UUID()
    let unnamed = UUID()
    for (session, conversation) in [(ended, id), (forgotten, UUID().uuidString), (unnamed, "")] {
      monitor.seed(
        session, records: [F.record(.working)],
        detail: ProgramStatusDetail(
          agent: ProgramStatusAgent(program: "claude", sessionId: conversation, title: "T")))
    }
    directory.setActive(true)
    directory.apply(
      ProgramStatusMonitor.Change(
        host: .local, sessions: [ended, unnamed], isLaunchSnapshot: false,
        ended: [ended, unnamed]))
    directory.apply(
      ProgramStatusMonitor.Change(host: .local, sessions: [forgotten], isLaunchSnapshot: false))
    XCTAssertEqual(store.ended.map(\.id), [ended])
    XCTAssertEqual(store.ended.first?.conversation, id)
    XCTAssertEqual(store.ended.first?.title, "T")
    directory.setActive(false)
  }

  /// Value: protects=no Ended row for a session of a workroom the app no longer has (deleted here,
  /// from another Mac or the CLI, or a remote one whose end is heard after its delete's grace),
  /// while one of a workroom still listed, or with no workroom tag, is kept; fails_when=a session
  /// whose workroom is gone is kept, or the check drops one whose workroom is there;
  /// why_new=a #772 review (stray Ended rows for a deleted remote workroom); seam=`hasWorkroom`
  func testTheDirectoryKeepsNoSessionOfAWorkroomTheAppNoLongerHas() async {
    let monitor = ProgramStatusMonitor()
    let directory = AgentsDirectory()
    directory.monitor = monitor
    let store = AgentsEndedStore(url: nil)
    directory.endedStore = store
    let host = HostID.remote(UUID())
    let kept = UUID()
    let gone = UUID()
    let untagged = UUID()
    let tags = [kept: "kept-workroom", gone: "deleted-workroom"]
    directory.listSessions = { _ in
      tags.map { session, workroom in
        SessionDescriptor(
          identifier: SessionIdentifier(session), shellProcessID: 1, ttyDevice: 0,
          workingDirectory: "/home/w", isAttached: false,
          metadata: [SessionEnvironmentEntry(key: SessionMetadataKey.workroom, value: workroom)])
      }
    }
    var asked: [String] = []
    directory.hasWorkroom = { key, on in
      XCTAssertEqual(on, host)
      asked.append(key)
      return key == "kept-workroom"
    }
    for session in [kept, gone, untagged] {
      monitor.seed(
        session, host: host, records: [F.record(.working)],
        detail: ProgramStatusDetail(
          agent: ProgramStatusAgent(
            program: "claude", sessionId: UUID().uuidString.lowercased())))
    }
    directory.setActive(true)
    for _ in 0..<200 where directory.session(gone)?.workroom == nil {
      try? await Task.sleep(for: .milliseconds(10))
    }
    directory.apply(
      ProgramStatusMonitor.Change(
        host: host, sessions: [kept, gone, untagged], isLaunchSnapshot: false,
        ended: [kept, gone, untagged]))
    XCTAssertEqual(Set(store.ended.map(\.id)), [kept, untagged])
    XCTAssertEqual(Set(asked), ["kept-workroom", "deleted-workroom"])
    directory.setActive(false)
  }

  /// Value: protects=the app's own answer to whether it still has a session's workroom: a local
  /// workroom or root by its encoded tag, gone once its project or workroom is no longer listed,
  /// and a standalone terminal (which no delete takes) always; fails_when=a deleted workroom
  /// still counts, or a standalone terminal's session is dropped; why_new=a #772 review;
  /// seam=none
  func testTheProjectStoreKnowsWhichSessionWorkroomsItStillHas() {
    let projects = ProjectStore()
    projects.projects = [
      Project(
        path: "/src/acme", vcs: "git",
        workrooms: [Workroom(name: "a", path: "/src/acme/a", vcsName: "a", warnings: [])])
    ]
    let workroom = TargetID.workroom(project: "/src/acme", name: "a").encoded
    let deleted = TargetID.workroom(project: "/src/acme", name: "b").encoded
    XCTAssertTrue(projects.hasSessionWorkroom(workroom, on: .local))
    XCTAssertTrue(
      projects.hasSessionWorkroom(TargetID.root(project: "/src/acme").encoded, on: .local))
    XCTAssertFalse(projects.hasSessionWorkroom(deleted, on: .local))
    XCTAssertFalse(
      projects.hasSessionWorkroom(TargetID.root(project: "/src/gone").encoded, on: .local))
    XCTAssertTrue(
      projects.hasSessionWorkroom(TargetID.standalone(UUID()).encoded, on: .local))
    XCTAssertFalse(
      projects.hasSessionWorkroom(UUID().uuidString, on: .remote(UUID())),
      "no remote workroom has that id")
    projects.projects = []
    XCTAssertFalse(projects.hasSessionWorkroom(workroom, on: .local))
  }

  // MARK: Rows

  /// Value: protects=Resume of an ended session in the folder its program last ran in (the hook
  /// payload's `cwd`), for a kept row and a live one alike, and the terminal's start folder when
  /// the hooks said none or one that doesn't check out (an older daemon); fails_when=a row resumes
  /// in the start folder though its hooks said another, or takes a relative folder;
  /// why_new=a #772 review; seam=none
  func testAnEndedSessionResumesInTheFolderItsHooksLastReported() throws {
    func session(cwd: String?) -> AgentSession {
      F.session(
        agent: ProgramStatusAgent(program: "claude", sessionId: id, cwd: cwd, ended: true))
    }
    let place = AgentPlace(
      project: "acme-app", workroom: "vivid-wheat", terminal: "Terminal 1", host: nil,
      hasTab: false)
    let moved = session(cwd: "/src/acme-app/.workrooms/vivid-wheat/api")
    XCTAssertEqual(
      EndedAgent(moved, place: place)?.cwd, "/src/acme-app/.workrooms/vivid-wheat/api")
    XCTAssertEqual(
      F.row(moved).ended?.conversation.cwd, "/src/acme-app/.workrooms/vivid-wheat/api")
    let command = try XCTUnwrap(
      AgentResumeCommand(XCTUnwrap(EndedAgent(moved, place: place)?.conversationValue)))
    XCTAssertEqual(command.cwd, "/src/acme-app/.workrooms/vivid-wheat/api")

    for said in [nil, "", "relative/api", "/src/\u{202E}api"] as [String?] {
      let older = session(cwd: said)
      XCTAssertEqual(
        EndedAgent(older, place: place)?.cwd, older.workingDirectory, String(describing: said))
      XCTAssertEqual(F.row(older).ended?.conversation.cwd, older.workingDirectory)
    }
  }

  // MARK: Resumes under way

  /// Value: protects=one Resume per conversation at a time, in every window (#772): from the click
  /// until a session reports the conversation running, the resume comes to nothing, or the
  /// timeout; a late word from an earlier Resume ending nothing a later one began, and another
  /// conversation, or the same id of another program, never held up; fails_when=a second click
  /// runs it again, a report of the conversation ended (its old terminal) ends the wait, or a
  /// stale end clears a newer Resume; why_new=a #772 review (double Resume); seam=`timeout`
  func testAResumeIsUnderWayUntilItsConversationReportsOrItComesToNothing() async {
    let resumes = AgentResumesInFlight()
    resumes.timeout = 3600
    let claude = conversation()
    let failed = resumes.begin(claude)
    XCTAssertTrue(resumes.contains(claude))
    XCTAssertFalse(resumes.contains(conversation(id: UUID().uuidString.lowercased())))
    XCTAssertFalse(resumes.contains(conversation(.codex)), "another program's conversation")
    var remote = claude
    remote.cwd = "/elsewhere"
    XCTAssertTrue(resumes.contains(remote), "the conversation, wherever it is listed")

    resumes.reported(program: "codex", sessionID: id)
    XCTAssertTrue(resumes.contains(claude))
    resumes.reported(program: "claude", sessionID: id.uppercased())
    XCTAssertFalse(resumes.contains(claude), "its session reported it")
    failed()

    let again = resumes.begin(claude)
    failed()
    XCTAssertTrue(resumes.contains(claude), "an earlier Resume's end ends nothing now")
    again()
    XCTAssertFalse(resumes.contains(claude), "it came to nothing")

    resumes.timeout = 0.05
    _ = resumes.begin(claude)
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertFalse(resumes.contains(claude), "nothing heard of it within the timeout")
  }

  /// Value: protects=no second Resume when its 30 s wait ran out before a read of the past
  /// conversations could see it running (#844): Resume stays off until a read newer than the
  /// lapse, and comes back at once when the Resume came to nothing or a session reported the
  /// conversation; fails_when=Resume is offered again the moment the wait lapses, or a failed
  /// Resume keeps it off; why_new=the #844 review; seam=`timeout` and `now`
  func testALapsedResumeWaitsForAReadNewerThanItsLapse() async {
    let resumes = AgentResumesInFlight()
    let lapse = Date(timeIntervalSince1970: 1_800_000_000)
    resumes.now = { lapse }
    resumes.timeout = 0.05
    let claude = conversation()
    let navigator = AgentsNavigator()
    navigator.resumesInFlight = resumes
    navigator.stores = { [] }
    navigator.currentStore = { nil }

    _ = resumes.begin(claude)
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertFalse(resumes.contains(claude), "its wait lapsed")
    XCTAssertTrue(resumes.awaitsRead(claude, readAt: lapse.addingTimeInterval(-29)))
    XCTAssertTrue(resumes.awaitsRead(claude, readAt: lapse))
    XCTAssertEqual(
      navigator.resumeOffer(claude, workroom: nil, readAt: lapse), .unavailable(.resuming))
    XCTAssertFalse(navigator.resume(claude, workroom: nil, readAt: lapse))
    XCTAssertFalse(
      resumes.awaitsRead(claude, readAt: lapse.addingTimeInterval(1)), "a newer read decides")
    XCTAssertFalse(
      resumes.awaitsRead(conversation(.codex), readAt: lapse), "another program's conversation")

    resumes.reported(program: "claude", sessionID: id)
    XCTAssertFalse(resumes.awaitsRead(claude, readAt: lapse), "its session reported it")

    resumes.timeout = 3600
    let failed = resumes.begin(claude)
    failed()
    XCTAssertFalse(resumes.awaitsRead(claude, readAt: lapse), "it came to nothing")
  }

  /// Value: protects=Resume offered on no surface, and doing nothing, while one of the same
  /// conversation is under way; fails_when=`canResume` or `resume` ignores the Resume under way;
  /// why_new=a #772 review; seam=the navigator's `resumesInFlight` and `stores`
  func testTheNavigatorOffersNoResumeWhileOneIsUnderWay() {
    let navigator = AgentsNavigator()
    let resumes = AgentResumesInFlight()
    resumes.timeout = 3600
    navigator.resumesInFlight = resumes
    navigator.stores = { [] }
    navigator.currentStore = { nil }
    let claude = conversation()
    _ = resumes.begin(claude)
    XCTAssertFalse(navigator.canResume(claude, workroom: nil))
    XCTAssertFalse(navigator.resume(claude, workroom: nil))
    XCTAssertTrue(resumes.contains(claude), "a refused Resume ends nothing")
  }

  /// A window with no projects, whose new terminals' views are kept to look at.
  private func standaloneStore() -> (store: AppStore, views: () -> [GhosttySurfaceView]) {
    final class Views { var all: [GhosttySurfaceView] = [] }
    let views = Views()
    let store = AppStore(projectStore: ProjectStore(), terminalsSection: TerminalsSection())
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.makeView = { _, cwd, command in
      let view = GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
      views.all.append(view)
      return view
    }
    store.terminals.recordUnrecognizedTool = { _ in }
    store.terminals.recency = SwitcherRecency()
    store.terminals.sessionService = PersistentSessionService(
      probe: { _ in .unhealthy(reason: "isolated") }, ownership: { _ in .notOwned },
      retag: { _, _ in true })
    return (store, { views.all })
  }

  /// Value: protects=Resume of a conversation from a folder no window lists a workroom for, on
  /// this Mac, opening a new standalone terminal in the current window, selected, whose session
  /// runs the resume command in the conversation's own folder; fails_when=it stays off, beeps, or
  /// opens in the window's default folder; why_new=owner decision 2026-11-28; seam=the navigator's
  /// `stores`, `currentStore` and `folderExists`
  func testANoWorkroomConversationResumesInAStandaloneTerminal() throws {
    let (store, views) = standaloneStore()
    let navigator = AgentsNavigator()
    let resumes = AgentResumesInFlight()
    resumes.timeout = 3600
    navigator.resumesInFlight = resumes
    navigator.stores = { [store] }
    navigator.currentStore = { store }
    navigator.folderExists = { $0 == "/work/app" }
    let claude = conversation()

    XCTAssertEqual(
      navigator.resumeOffer(claude, workroom: nil), .standalone(folder: "/work/app"))
    XCTAssertTrue(
      AgentResumeOffer.standalone(folder: "/work/app").help(
        program: .agent(.claude), isRemote: false
      )
      .contains("outside any project in /work/app"))
    XCTAssertTrue(navigator.resume(claude, workroom: nil))

    let sid = try XCTUnwrap(store.selectedTargetID)
    guard case .standalone = sid else { return XCTFail("selects a standalone terminal: \(sid)") }
    XCTAssertEqual(store.terminalsSection.entries.count, 1)
    let record = try XCTUnwrap(views().last?.attachment.launchResume)
    XCTAssertEqual(record.cwd, "/work/app")
    XCTAssertEqual(record.argv, AgentResumeCommand(claude)?.argv)
    XCTAssertTrue(resumes.contains(claude), "it is under way")
    XCTAssertEqual(
      navigator.resumeOffer(claude, workroom: nil), .unavailable(.resuming),
      "and offered nowhere again meanwhile")
  }

  /// Value: protects=Resume off, saying why, for a conversation whose folder on this Mac is gone,
  /// and for a host's conversation no window lists a workroom for (standalone terminals are this
  /// Mac's); fails_when=Resume shows on and beeps, or opens a standalone terminal for a host;
  /// why_new=owner decision 2026-11-28; seam=the navigator's `folderExists`
  func testResumeIsOffWhenItsFolderIsGoneOrItsHostHasNoWorkroom() {
    let (store, _) = standaloneStore()
    let navigator = AgentsNavigator()
    navigator.resumesInFlight = AgentResumesInFlight()
    navigator.stores = { [store] }
    navigator.currentStore = { store }
    navigator.folderExists = { _ in false }
    let gone = conversation()
    XCTAssertEqual(navigator.resumeOffer(gone, workroom: nil), .unavailable(.folderGone))
    XCTAssertFalse(navigator.resume(gone, workroom: nil))
    XCTAssertTrue(store.terminalsSection.entries.isEmpty, "nothing opened")
    XCTAssertTrue(
      AgentResumeOffer.unavailable(.folderGone).help(program: .agent(.claude), isRemote: false)
        .contains("is gone"))

    let remote = conversation(host: .remote(UUID()))
    XCTAssertEqual(navigator.resumeOffer(remote, workroom: nil), .unavailable(.noWorkroomOnHost))
    XCTAssertFalse(navigator.resume(remote, workroom: nil))
    XCTAssertTrue(store.terminalsSection.entries.isEmpty)
  }

  /// Value: protects=the Ended and Running elsewhere rows' time column wording each band, from
  /// "just now" to a date with its year; fails_when=a band's boundary or wording moves, or a
  /// clock ahead of this one shows a negative time; seam=`AgentLastActive.words`' `now`,
  /// `calendar` and `locale`
  func testLastActiveIsRelativeWhileRecentThenADay() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
    let locale = Locale(identifier: "en_GB")
    func at(_ text: String) throws -> Date {
      let formatter = ISO8601DateFormatter()
      return try XCTUnwrap(formatter.date(from: text))
    }
    // Saturday 28 November 2026, 15:00.
    let now = try at("2026-11-28T15:00:00Z")
    func words(_ date: Date) -> String {
      AgentLastActive.words(date, now: now, calendar: calendar, locale: locale)
    }
    XCTAssertEqual(words(now.addingTimeInterval(-30)), "just now")
    XCTAssertEqual(words(now.addingTimeInterval(90)), "just now", "a clock ahead of this one")
    XCTAssertEqual(words(now.addingTimeInterval(-60)), "1m ago")
    XCTAssertEqual(words(now.addingTimeInterval(-5 * 60 - 20)), "5m ago")
    XCTAssertEqual(words(now.addingTimeInterval(-3 * 3600 - 59)), "3h ago")
    XCTAssertEqual(words(try at("2026-11-28T01:00:00Z")), "14h ago", "earlier today")
    XCTAssertEqual(words(try at("2026-11-27T20:00:00Z")), "Yesterday")
    XCTAssertEqual(words(try at("2026-11-27T00:00:00Z")), "Yesterday")
    XCTAssertEqual(words(try at("2026-11-25T10:00:00Z")), "Wed")
    XCTAssertEqual(words(try at("2026-11-22T10:00:00Z")), "Sun", "the last of the week")
    XCTAssertEqual(words(try at("2026-11-21T10:00:00Z")), "21 Nov")
    XCTAssertEqual(words(try at("2026-01-02T10:00:00Z")), "2 Jan")
    XCTAssertEqual(words(try at("2025-11-26T10:00:00Z")), "26 Nov 2025")
  }

  /// Value: protects=an Ended row's time column being as wide for "just now" as for "26 Nov 2025",
  /// with Resume shown or not, so the columns line up down the list, Resume never overlaps the
  /// first line and nothing moves on hover; fails_when=Resume or the longest time outgrows
  /// `endedTimeColumn`, or showing Resume changes the column's width; seam=NSHostingView's
  /// fitting size
  func testTheEndedTimeColumnKeepsOneWidthForEveryTimeAndForResume() throws {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let oldest = try XCTUnwrap(Calendar.current.date(byAdding: .year, value: -1, to: now))
    func width(_ date: Date, showsResume: Bool, resume: Bool = true) -> CGFloat {
      let column = AgentsEndedTimeColumn(date: date, now: now, showsResume: showsResume) {
        if resume {
          AgentsResumeButton(
            program: .agent(.claude), offer: .workroom, isRemote: false, identifier: "t",
            action: {})
        }
      }
      let host = NSHostingView(rootView: column)
      return host.fittingSize.width
    }
    let widths = [
      width(now, showsResume: false), width(now, showsResume: true),
      width(oldest, showsResume: false), width(oldest, showsResume: true),
      width(oldest, showsResume: false, resume: false),
    ]
    for measured in widths {
      XCTAssertEqual(measured, AgentsTabMetrics.endedTimeColumn, accuracy: 0.5, "\(widths)")
    }
  }

  /// Value: protects=the folder check the rows make on every redraw asking the disk at most once
  /// per folder each `ttl`; fails_when=every redraw stats the folder, or a folder that comes back
  /// stays gone; seam=`AgentFolderCheck.now` and `isDirectory`
  func testTheFolderCheckKeepsEachAnswerBriefly() {
    final class Clock { var now = Date(timeIntervalSince1970: 1_795_000_000) }
    final class Asked { var count = 0 }
    let clock = Clock()
    let asked = Asked()
    var there = false
    let check = AgentFolderCheck()
    check.now = { clock.now }
    check.isDirectory = { _ in
      asked.count += 1
      return there
    }
    XCTAssertFalse(check.exists("/work/app"))
    there = true
    XCTAssertFalse(check.exists("/work/app"), "kept")
    XCTAssertEqual(asked.count, 1)
    clock.now += AgentFolderCheck.ttl
    XCTAssertTrue(check.exists("/work/app"), "asked again once the answer is old")
    XCTAssertEqual(asked.count, 2)
  }

  /// Value: protects=the directory ending a Resume under way once a session reports its
  /// conversation running, and not on a report of it ended (the old terminal, still open);
  /// fails_when=a running report leaves Resume off until the timeout, or an ended one turns it
  /// back on early; why_new=a #772 review; seam=the directory's `resumesInFlight`
  func testASessionReportingTheConversationEndsItsResume() {
    let monitor = ProgramStatusMonitor()
    let directory = AgentsDirectory()
    directory.monitor = monitor
    directory.listSessions = { _ in [] }
    let resumes = AgentResumesInFlight()
    resumes.timeout = 3600
    directory.resumesInFlight = resumes
    let claude = conversation()
    _ = resumes.begin(claude)
    directory.setActive(true)
    monitor.seed(
      UUID(), records: [F.record(.working)],
      detail: ProgramStatusDetail(
        agent: ProgramStatusAgent(program: "claude", sessionId: id, ended: true)))
    XCTAssertTrue(resumes.contains(claude), "its old terminal says it ended")
    monitor.seed(
      UUID(), records: [F.record(.working)],
      detail: ProgramStatusDetail(agent: ProgramStatusAgent(program: "claude", sessionId: id)))
    XCTAssertFalse(resumes.contains(claude))
    directory.setActive(false)
  }

  /// A kept ended session lists in Ended with no tab, until a live session takes its conversation
  /// up again (Resume), whose own row shows it.
  func testEndedRowsAreDedupedAgainstLiveConversations() throws {
    let kept = ended(conversation: id)
    let row = try XCTUnwrap(AgentRow(ended: kept))
    XCTAssertEqual(row.group, .ended)
    XCTAssertTrue(row.isRecordedEnded)
    XCTAssertFalse(row.place.hasTab)
    XCTAssertEqual(row.ended?.conversation.sessionID, id)

    XCTAssertEqual(AgentsList.endedRows([kept], live: []).map(\.id), [kept.id])
    let resumed = F.session(
      working: true, agent: ProgramStatusAgent(program: "claude", sessionId: id.uppercased()))
    XCTAssertTrue(AgentsList.endedRows([kept], live: [resumed]).isEmpty)
    let elsewhere = F.session(
      host: .remote(UUID()), working: true,
      agent: ProgramStatusAgent(program: "claude", sessionId: id))
    XCTAssertEqual(
      AgentsList.endedRows([kept], live: [elsewhere]).count, 1,
      "the same id on another host is another conversation")
    let key = try XCTUnwrap(row.ended?.conversation.key)
    XCTAssertTrue(
      AgentsList.endedRows([kept], live: [], running: [key: .elsewhere]).isEmpty,
      "a kept conversation running again outside Workroom isn't ended")
  }

  /// Value: protects=a kept conversation resumed in a Workroom terminal shown once (#844): its
  /// Ended row goes once that terminal's own agent row lists it, and stays, with Resume off,
  /// until then, so it is never missing from the tab; fails_when=the Ended row stays beside the
  /// terminal's row, or goes while no row shows the conversation; why_new=the #844 review;
  /// seam=`AgentsList.endedRows` and `AgentsList.runningPlace`
  func testAConversationRunningInAWorkroomTerminalLeavesEndedOnceItsRowListsIt() throws {
    let kept = ended(conversation: id)
    let row = try XCTUnwrap(AgentRow(ended: kept))
    let key = try XCTUnwrap(row.ended?.conversation.key)
    // Without hooks, the terminal's agent reports its state but no conversation id.
    let reporting = F.session(working: true)
    let quiet = F.session(reporting: false)
    XCTAssertTrue(AgentRow.isAgent(reporting))
    XCTAssertFalse(AgentRow.isAgent(quiet))

    XCTAssertTrue(
      AgentsList.endedRows(
        [kept], live: [reporting], running: [key: .workroom(session: reporting.id)]
      ).isEmpty, "its terminal's row shows it")
    XCTAssertEqual(
      AgentsList.endedRows([kept], live: [quiet], running: [key: .workroom(session: quiet.id)])
        .map(\.id), [kept.id], "no row shows it yet")
    XCTAssertEqual(
      AgentsList.endedRows(
        [kept], live: [reporting], running: [key: .workroom(session: UUID())]
      ).map(\.id), [kept.id], "another terminal's row doesn't")

    XCTAssertEqual(
      AgentsList.runningPlace(of: row, in: [key: .workroom(session: quiet.id)]),
      .workroom(session: quiet.id), "listed, its Resume is off")
    XCTAssertNil(AgentsList.runningPlace(of: row, in: [:]))
    let own = AgentRow(ended: ended(quiet.id, conversation: id))
    XCTAssertNil(
      own.flatMap { AgentsList.runningPlace(of: $0, in: [key: .workroom(session: quiet.id)]) },
      "its own terminal, which the daemon hasn't seen it leave yet, holds nothing up")
  }

  /// A live session whose conversation ended offers Resume with its own conversation; Clear All on
  /// Ended clears only the kept ones.
  func testALiveEndedRowCarriesItsConversation() {
    let session = F.session(
      agent: ProgramStatusAgent(
        program: "claude", sessionId: id,
        transcriptPath: "/Users/me/.claude-work/projects/-w/\(id).jsonl", ended: true))
    let row = F.row(session)
    XCTAssertEqual(row.group, .ended)
    XCTAssertEqual(row.ended?.isRecorded, false)
    XCTAssertEqual(row.ended?.conversation.profile, .folder("/Users/me/.claude-work"))
    XCTAssertEqual(row.ended?.conversation.cwd, session.workingDirectory)

    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    list.place = { AgentPlace.fallback(for: $0, hasTab: true) }
    let store = AgentsEndedStore(url: nil)
    list.endedStore = store
    store.record(ended())
    list.update([session])
    let section = list.sections.first { $0.status == .ended }
    XCTAssertEqual(section?.rows.count, 2)
    XCTAssertEqual(section?.offersClearAll, true)
    list.clearEnded()
    XCTAssertTrue(store.ended.isEmpty)
  }

  // MARK: Past sessions

  /// Every host is asked for every past conversation in all its folders.
  func testEveryHostIsAskedForAllItsFolders() async throws {
    // The hosts are asked at once, so what they were asked is kept under a lock.
    final class Asked: @unchecked Sendable {
      private let lock = NSLock()
      private var asked: [(HostID, ProgramStatusTranscriptScope)] = []
      func add(_ host: HostID, _ scope: ProgramStatusTranscriptScope) {
        lock.withLock { asked.append((host, scope)) }
      }
      var requests: [(HostID, ProgramStatusTranscriptScope)] { lock.withLock { asked } }
    }
    let asked = Asked()
    let remote = HostID.remote(UUID())
    let past = AgentsPastSessions()
    past.allHosts = { [.local, remote] }
    past.match = { _, _ in nil }
    past.fetch = { host, scope, _ in
      asked.add(host, scope)
      return .listed([], truncated: false)
    }
    past.loadIfNeeded()
    for _ in 0..<300 where past.phase != .loaded { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(Set(asked.requests.map(\.0)), [.local, remote])
    XCTAssertEqual(asked.requests.map(\.1), [.all, .all])
  }

  nonisolated private static func transcript(_ n: Int, cwd: String = "/work/app")
    -> ProgramStatusTranscript
  {
    ProgramStatusTranscript(
      program: "claude", sessionId: String(format: "00000000-0000-4000-8000-%012d", n), cwd: cwd,
      title: "Row \(n)", messages: n, updatedAt: UInt64(1_795_000_000_000 + n * 1000))
  }

  /// A reply the daemon's read budget cut short (fewer rows than the limit) is asked again while it
  /// grows; one stopped at the limit offers more; an old daemon lists none.
  func testReadingAskesAgainWhileCutShortAndOffersMoreAtTheLimit() async throws {
    final class Calls: @unchecked Sendable { var count = 0 }
    let calls = Calls()
    let growing:
      @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
        ProgramStatusTranscriptsReply = { _, _, _ in
          calls.count += 1
          let rows = (0..<min(calls.count * 2, 5)).map { Self.transcript($0) }
          return .listed(rows, truncated: calls.count < 3)
        }
    let read = try await AgentsPastSessions.read(.local, .all, limit: 200, fetch: growing)
    XCTAssertEqual(read.rows.count, 5)
    XCTAssertFalse(read.more)
    XCTAssertFalse(read.pending)
    XCTAssertEqual(calls.count, 3)

    let atLimit:
      @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
        ProgramStatusTranscriptsReply = { _, _, limit in
          .listed((0..<limit).map { Self.transcript($0) }, truncated: true)
        }
    let full = try await AgentsPastSessions.read(.local, .all, limit: 3, fetch: atLimit)
    XCTAssertEqual(full.rows.count, 3)
    XCTAssertTrue(full.more)

    let stuck:
      @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
        ProgramStatusTranscriptsReply = { _, _, _ in .listed([Self.transcript(1)], truncated: true)
        }
    let same = try await AgentsPastSessions.read(.local, .all, limit: 200, fetch: stuck)
    XCTAssertEqual(same.rows.count, 1, "a reply that stops growing stands")

    let old:
      @Sendable (HostID, ProgramStatusTranscriptScope, Int) async throws ->
        ProgramStatusTranscriptsReply = { _, _, _ in .unsupported }
    let none = try await AgentsPastSessions.read(.local, .all, limit: 200, fetch: old)
    XCTAssertTrue(none.rows.isEmpty)
  }

  /// A host still looking when it answered: its rows so far are shown with Looking…, never as a
  /// final empty list, and it is asked again after 2 s, then 5 s, until it has finished. A re-ask
  /// that comes back with fewer rows so far doesn't blank the ones shown.
  func testAHostStillLookingIsShownAsLookingAndAskedAgain() async throws {
    final class Log: @unchecked Sendable {
      var calls = 0
      var waits: [Duration] = []
    }
    let log = Log()
    let past = AgentsPastSessions()
    past.allHosts = { [.local] }
    past.match = { _, _ in nil }
    past.sleep = { log.waits.append($0) }
    past.fetch = { _, _, _ in
      log.calls += 1
      switch log.calls {
      case 1: return .listed([], truncated: true, pending: true)
      case 2: return .listed([Self.transcript(1)], truncated: true, pending: true)
      case 3: return .listed([], truncated: true, pending: true)
      default: return .listed([Self.transcript(1), Self.transcript(2)], truncated: false)
      }
    }
    past.loadIfNeeded()
    for _ in 0..<300 where past.looking || log.calls < 4 {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(log.calls, 4)
    XCTAssertEqual(log.waits, [.seconds(2), .seconds(5), .seconds(5)])
    XCTAssertFalse(past.looking)
    XCTAssertEqual(past.phase, .loaded)
    XCTAssertEqual(past.rows.map(\.heading), ["Row 2", "Row 1"])
  }

  /// While a host is still looking, the empty list it has so far is Looking…, not "none".
  func testAnEmptyListStillLookingIsNotFinal() async throws {
    final class Done: @unchecked Sendable { var finished = false }
    let done = Done()
    let past = AgentsPastSessions()
    past.allHosts = { [.local] }
    past.match = { _, _ in nil }
    past.sleep = { _ in try await Task.sleep(for: .milliseconds(20)) }
    past.fetch = { _, _, _ in
      done.finished ? .listed([], truncated: false) : .listed([], truncated: true, pending: true)
    }
    past.loadIfNeeded()
    for _ in 0..<300 where !past.looking { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(past.looking)
    XCTAssertEqual(past.phase, .loaded)
    XCTAssertTrue(past.rows.isEmpty)
    XCTAssertFalse(past.canShowMore)
    // A quiet read leaves a host still looking to its own asks again.
    past.refreshQuietly()
    XCTAssertTrue(past.looking)
    // Once the host has finished, the next ask ends the looking: a finished empty list is final.
    done.finished = true
    for _ in 0..<300 where past.looking { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(past.looking)
    XCTAssertEqual(past.phase, .loaded)
    XCTAssertTrue(past.rows.isEmpty)
  }

  /// Every host's rows, newest first; a host that couldn't be asked is said; the filter covers
  /// title, cwd, branch and first prompt; a conversation a row already shows is left out.
  func testPastRowsAreMergedSortedFilteredAndDeduped() async throws {
    let remote = HostID.remote(UUID())
    let gone = HostID.remote(UUID())
    let past = AgentsPastSessions()
    past.allHosts = { [.local, remote, gone] }
    past.match = { _, _ in nil }
    past.hostName = { _ in "boxd" }
    past.fetch = { host, _, _ in
      if host == gone { throw HostConnectionError.connectionLost }
      if host == .local {
        var row = Self.transcript(1)
        row.branch = "fix-login"
        row.firstPrompt = "Make the login test pass"
        return .listed([row, Self.transcript(3)], truncated: false)
      }
      return .listed([Self.transcript(2, cwd: "/home/me/app")], truncated: false)
    }
    past.loadIfNeeded()
    for _ in 0..<300 where past.phase != .loaded { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(past.rows.map(\.heading), ["Row 3", "Row 2", "Row 1"])
    XCTAssertEqual(past.unreachable, [gone])
    XCTAssertEqual(past.rows[1].hostName, "boxd")

    XCTAssertEqual(past.visible(filter: "fix-login", excluding: []).map(\.heading), ["Row 1"])
    XCTAssertEqual(past.visible(filter: "login pass", excluding: []).map(\.heading), ["Row 1"])
    XCTAssertEqual(past.visible(filter: "/home/me", excluding: []).map(\.heading), ["Row 2"])
    let shown = Set([past.rows[0].id])
    XCTAssertEqual(past.visible(filter: "", excluding: shown).count, 2)
  }

  // MARK: Running elsewhere

  private func loaded(
    _ transcripts: [ProgramStatusTranscript], now: @escaping @MainActor () -> Date = { Date() }
  ) async throws -> AgentsPastSessions {
    let past = AgentsPastSessions()
    past.allHosts = { [.local] }
    past.match = { _, _ in nil }
    past.now = now
    past.fetch = { _, _, _ in .listed(transcripts, truncated: false) }
    past.loadIfNeeded()
    for _ in 0..<300 where past.phase != .loaded { try await Task.sleep(for: .milliseconds(10)) }
    return past
  }

  /// A conversation with no `running` is Ended's; `{}` and a pid alone run outside Workroom, so
  /// Running elsewhere lists them; one with a Workroom terminal session is Ended's, Resume off,
  /// until that terminal's own row lists it. The filter covers Running elsewhere as it does Ended.
  func testPastRowsArePartitionedByWhereTheyRun() async throws {
    var ended = Self.transcript(1)
    ended.firstPrompt = "Tidy the README"
    var unknown = Self.transcript(2)
    unknown.running = ProgramStatusTranscriptRunning()
    var process = Self.transcript(3)
    process.running = ProgramStatusTranscriptRunning(pid: 39363)
    process.firstPrompt = "Rename the module"
    var inWorkroom = Self.transcript(4)
    inWorkroom.running = ProgramStatusTranscriptRunning(
      pid: 25961, session: "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b")
    let past = try await loaded([ended, unknown, process, inWorkroom])

    XCTAssertEqual(past.rows.map(\.heading), ["Row 4", "Row 3", "Row 2", "Row 1"])
    XCTAssertEqual(
      past.rows.map(\.placement), [.inWorkroom, .runningElsewhere, .runningElsewhere, .ended])
    XCTAssertEqual(
      past.rows.map(\.offersResume), [false, false, false, true],
      "only one not known to be running offers Resume")
    XCTAssertEqual(past.visible(filter: "", excluding: []).map(\.heading), ["Row 4", "Row 1"])
    XCTAssertEqual(
      past.visibleRunningElsewhere(filter: "", excluding: []).map(\.heading), ["Row 3", "Row 2"])
    XCTAssertEqual(
      past.visibleRunningElsewhere(filter: "rename", excluding: []).map(\.heading), ["Row 3"])
    XCTAssertTrue(past.visibleRunningElsewhere(filter: "readme", excluding: []).isEmpty)
    let shown = Set([past.rows[1].id])
    XCTAssertEqual(
      past.visibleRunningElsewhere(filter: "", excluding: shown).map(\.heading), ["Row 2"])
  }

  /// Every conversation the host's daemon finds running is known to be running, and where: outside
  /// Workroom, or in a Workroom terminal, by its session. So a kept ended session for it can't be
  /// resumed again, even when its terminal reports no conversation id, as without the hooks
  /// (#844).
  func testAConversationRunningInAWorkroomTerminalIsKnownToBeRunning() async throws {
    let ended = Self.transcript(1)
    var elsewhere = Self.transcript(2)
    elsewhere.running = ProgramStatusTranscriptRunning(pid: 39363)
    var inWorkroom = Self.transcript(3)
    inWorkroom.running = ProgramStatusTranscriptRunning(
      pid: 25961, session: "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b")
    let past = try await loaded([ended, elsewhere, inWorkroom])

    XCTAssertEqual(past.rows.map(\.heading), ["Row 3", "Row 2", "Row 1"])
    XCTAssertEqual(
      past.running,
      [
        "local|Claude Code|00000000-0000-4000-8000-000000000002": .elsewhere,
        "local|Claude Code|00000000-0000-4000-8000-000000000003": .workroom(
          session: UUID(uuidString: "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b")!),
      ])
  }

  /// Value: protects=a past conversation resumed in a Workroom terminal stays listed (#871): Ended
  /// keeps its row, Resume off, until that terminal's own agent row lists it, then lets it go;
  /// fails_when=it leaves Ended while no row shows it (no hooks, its agent hasn't reported), or
  /// stays beside its terminal's row; why_new=#871; seam=`AgentsPastSessions.visible` with the
  /// sessions that have an agent row, as `AgentsList.endedRows` takes them for kept rows
  func testAPastConversationRunningInAWorkroomTerminalStaysInEndedUntilItsRowListsIt()
    async throws
  {
    let terminal = UUID(uuidString: "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b")!
    var inWorkroom = Self.transcript(1)
    inWorkroom.running = ProgramStatusTranscriptRunning(
      pid: 25961, session: terminal.uuidString.lowercased())
    var elsewhere = Self.transcript(2)
    elsewhere.running = ProgramStatusTranscriptRunning(pid: 39363)
    let past = try await loaded([inWorkroom, elsewhere])
    let row = try XCTUnwrap(past.rows.first { $0.heading == "Row 1" })
    XCTAssertEqual(row.runningPlace, .workroom(session: terminal))
    XCTAssertFalse(row.offersResume, "running, it never resumes")

    XCTAssertEqual(
      past.visible(filter: "", excluding: [], agents: []).map(\.heading), ["Row 1"],
      "no row shows it yet")
    XCTAssertEqual(
      past.visible(filter: "", excluding: [], agents: [UUID()]).map(\.heading), ["Row 1"],
      "another terminal's row doesn't")
    XCTAssertTrue(
      past.visible(filter: "", excluding: [], agents: [terminal]).isEmpty,
      "its terminal's row shows it")
    XCTAssertEqual(
      past.visibleRunningElsewhere(filter: "", excluding: []).map(\.heading), ["Row 2"],
      "Running elsewhere lists only one outside Workroom")
  }

  /// While the tab is shown, the rows are read again quietly every 30 s, however recent the last
  /// read: no spinner, as many rows asked for as are listed, and a conversation that ended
  /// elsewhere moves to Ended. Before the first read nothing is asked.
  func testWhileShownTheRowsAreReadAgainQuietly() async throws {
    final class State: @unchecked Sendable {
      var calls = 0
      var limits: [Int] = []
      var running = true
    }
    let state = State()
    let past = AgentsPastSessions()
    past.allHosts = { [.local] }
    past.match = { _, _ in nil }
    past.fetch = { _, _, limit in
      state.calls += 1
      state.limits.append(limit)
      var row = Self.transcript(1)
      if state.running { row.running = ProgramStatusTranscriptRunning(pid: 1) }
      return .listed([row], truncated: false)
    }
    XCTAssertEqual(AgentsPastSessions.refreshInterval, .seconds(30))

    past.refreshQuietly()
    XCTAssertEqual(past.phase, .idle, "the first read waits for the tab")
    past.loadIfNeeded()
    for _ in 0..<300 where past.phase != .loaded { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(state.calls, 1)
    XCTAssertEqual(past.visibleRunningElsewhere(filter: "", excluding: []).count, 1)

    state.running = false
    past.refreshQuietly()
    XCTAssertEqual(past.phase, .loaded, "a quiet read shows no spinner")
    XCTAssertEqual(
      past.visibleRunningElsewhere(filter: "", excluding: []).count, 1,
      "the rows shown stay until the new ones are in")
    for _ in 0..<300 where past.visible(filter: "", excluding: []).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(state.calls, 2)
    XCTAssertEqual(state.limits, [AgentsPastSessions.pageSize, AgentsPastSessions.pageSize])
    XCTAssertTrue(past.visibleRunningElsewhere(filter: "", excluding: []).isEmpty)
    XCTAssertEqual(past.visible(filter: "", excluding: []).map(\.heading), ["Row 1"])
  }

  /// Shown again, the rows are read again once the last read is 30 s old, quietly: no spinner,
  /// the rows kept until the new ones are in, so a conversation that ended elsewhere moves to
  /// Ended. Before the first read, and sooner than 30 s, nothing is asked.
  func testShownAgainReadsAgainQuietlyOnceTheLastReadIsStale() async throws {
    final class State: @unchecked Sendable {
      var calls = 0
      var running = true
    }
    final class Clock { var now = Date(timeIntervalSince1970: 1_795_000_000) }
    let state = State()
    let clock = Clock()
    let past = AgentsPastSessions()
    past.allHosts = { [.local] }
    past.match = { _, _ in nil }
    past.now = { clock.now }
    past.fetch = { _, _, _ in
      state.calls += 1
      var row = Self.transcript(1)
      if state.running { row.running = ProgramStatusTranscriptRunning(pid: 1) }
      return .listed([row], truncated: false)
    }

    past.refreshIfStale()
    XCTAssertEqual(past.phase, .idle, "the first read waits for a group to be shown")
    past.loadIfNeeded()
    for _ in 0..<300 where past.phase != .loaded { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(state.calls, 1)
    XCTAssertEqual(past.visibleRunningElsewhere(filter: "", excluding: []).count, 1)

    clock.now += AgentsPastSessions.staleAfter - 1
    past.refreshIfStale()
    XCTAssertEqual(state.calls, 1, "a recent read stands")

    state.running = false
    clock.now += 1
    past.refreshIfStale()
    XCTAssertEqual(past.phase, .loaded, "a quiet read shows no spinner")
    XCTAssertEqual(
      past.visibleRunningElsewhere(filter: "", excluding: []).count, 1,
      "the rows shown stay until the new ones are in")
    for _ in 0..<300 where state.calls < 2 || past.visible(filter: "", excluding: []).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(state.calls, 2)
    XCTAssertTrue(past.visibleRunningElsewhere(filter: "", excluding: []).isEmpty)
    XCTAssertEqual(past.visible(filter: "", excluding: []).map(\.heading), ["Row 1"])
  }

  /// Running elsewhere starts folded, as Ended does.
  func testRunningElsewhereStartsFolded() {
    let list = AgentsList(directory: AgentsDirectory(), monitor: ProgramStatusMonitor())
    XCTAssertTrue(list.collapsed.contains(AgentsList.runningElsewhereID))
    XCTAssertTrue(list.collapsed.contains(AgentsList.sectionID(.ended)))
  }

  /// Transcript text is shown as plain text: one line, no control or bidi characters.
  func testPastTextIsPlain() {
    XCTAssertEqual(AgentPastRow.plain("Fix\nthe\ttest"), "Fix the test")
    XCTAssertEqual(AgentPastRow.plain("evil\u{202E}txt.exe"), "evil\u{FFFD}txt.exe")
    XCTAssertNil(AgentPastRow.plain("  \n "))
  }
}
