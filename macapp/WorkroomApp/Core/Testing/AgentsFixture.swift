import DaemonConnection
import Foundation
import WorkroomDomain
import WorkroomWire

// Debug only, as the rest of the fixture (`UITestFixture.swift`, ADR 0022).
#if DEBUG

  extension UITestFixture {
    /// `-WorkroomUITestAgents 1` (with `-WorkroomUITestAgentsLab 1`): the Agents tab and the
    /// sidebar's Agents view list nine coding agents in the fixture project with no daemon, one in
    /// each state and with the hook detail each draws (`agentSessions`). For the Agents UI tests
    /// (`AgentsTabUITests`) and for looking at the rows by eye. Answering one does what the daemon
    /// would: its request goes and it is working again.
    static var agents: Bool {
      // `bool(forKey:)`, as every fixture flag: a launch argument arrives as the string "1".
      UserDefaults.standard.bool(forKey: "WorkroomUITestAgents")
    }

    /// `-WorkroomUITestAgentsBetweenTools 1` (with `-WorkroomUITestAgents 1`): once the Agents
    /// list has the working agent's tool, it ends that tool as Claude Code's `PostToolUse` does,
    /// with the turn still working, so its row shows the tool it ran last, dimmed. For looking at
    /// it by eye; no UI test passes it.
    static var agentsBetweenTools: Bool {
      UserDefaults.standard.bool(forKey: "WorkroomUITestAgentsBetweenTools")
    }

    /// The fixture agents' fixed session ids, so a test can name a row
    /// (`agents.row.<uuid>`).
    enum AgentID {
      static let permission = UUID(uuidString: "00000000-0000-0000-0000-000000000761")!
      static let question = UUID(uuidString: "00000000-0000-0000-0000-000000000762")!
      static let working = UUID(uuidString: "00000000-0000-0000-0000-000000000763")!
      static let stale = UUID(uuidString: "00000000-0000-0000-0000-000000000764")!
      static let failed = UUID(uuidString: "00000000-0000-0000-0000-000000000765")!
      static let finished = UUID(uuidString: "00000000-0000-0000-0000-000000000766")!
      static let idle = UUID(uuidString: "00000000-0000-0000-0000-000000000767")!
      static let ended = UUID(uuidString: "00000000-0000-0000-0000-000000000768")!
      /// Idle, with the background shells its stopped turn left running.
      static let backgroundShells = UUID(uuidString: "00000000-0000-0000-0000-000000000771")!
    }

    /// What the permission agent's Always allow covers beyond its request, which every surface
    /// shows with the button.
    static let permissionScope = "Bash(npm test:*)"
    /// The permission agent's task title: longer than the sidebar's row shows, so the agent card's
    /// whole title is something to test (`AgentCardUITests`).
    static let permissionTitle =
      "Fix the flaky login test that fails one run in five on CI before the release"
    /// The permission agent's request in full, which its row's and panel's detail shows.
    static let permissionDetail = "npm test -- --watch=false\n  # then the login suite again"

    /// The stale agent's host: a remote id no real host has, whose link is down.
    static let agentsStaleHost = HostID.remote(
      UUID(uuidString: "00000000-0000-0000-0000-000000000769")!)

    /// One fixture agent: its session as its daemon would report it, and its terminal's name.
    struct FixtureAgent {
      let id: UUID
      var host: HostID = .local
      let label: String
      /// In the fixture project's root, else its first workroom.
      var inRoot = false
      var records: [ProgramStatusRecord]
      var agent: ProgramStatusAgent
      var held: ProgramStatusHeld?
      /// The background work its stopped turn left running.
      var backgroundWork: [ProgramStatusBackgroundWork] = []
      var stale = false
      /// How long ago it entered its state.
      let ago: TimeInterval
    }

    /// The nine agents, waiting longest first as the tab lists them.
    @MainActor
    static func agentSessions(now: Date = Date()) -> [FixtureAgent] {
      func ms(_ ago: TimeInterval) -> UInt64 {
        UInt64(now.addingTimeInterval(-ago).timeIntervalSince1970 * 1000)
      }
      func record(
        _ state: ProgramStatusState, kind: ProgramStatusKind = .none, message: String = "",
        ago: TimeInterval
      ) -> ProgramStatusRecord {
        ProgramStatusRecord(
          id: "", state: state, kind: kind, app: "claude-code", message: message, episode: 1,
          changedAt: ms(ago))
      }
      return [
        FixtureAgent(
          id: AgentID.question, label: "Backfill", inRoot: true,
          records: [
            record(
              .blocked, kind: .question,
              message: "answer: Should the backfill run in batches of 500 or 1000? (500 · 1000)",
              ago: 402)
          ],
          agent: ProgramStatusAgent(
            program: "claude", title: "Backfill user_sessions.region",
            prompt: "Backfill the region column on user_sessions from the IP lookup table"),
          held: ProgramStatusHeld(
            id: "fixture-question", program: "claude", tool: "AskUserQuestion",
            summary: "Should the backfill run in batches of 500 or 1000?", kind: .question,
            options: [
              ProgramStatusHeldOption(label: "500", description: "Slower, lighter on the database"),
              ProgramStatusHeldOption(label: "1000", description: "Twice as fast"),
            ],
            at: ms(402)),
          ago: 402),
        FixtureAgent(
          id: AgentID.permission, label: "Login test",
          records: [
            record(
              .blocked, kind: .permission, message: "approve Bash: npm test -- --watch=false",
              ago: 74)
          ],
          agent: ProgramStatusAgent(
            program: "claude", title: Self.permissionTitle,
            prompt:
              "The login test fails one run in five on CI. Find out why, fix it, and run the "
              + "suite until it passes ten times in a row."),
          held: ProgramStatusHeld(
            id: "fixture-permission", program: "claude", tool: "Bash",
            summary: "npm test -- --watch=false", alwaysLabel: "always allow",
            alwaysScope: permissionScope,
            detail: ProgramStatusHeldDetail(text: permissionDetail), at: ms(74)),
          ago: 74),
        FixtureAgent(
          id: AgentID.failed, label: "Reattach",
          records: [
            record(
              .error, message: "API Error: 529 Overloaded. Retrying failed after 10 attempts",
              ago: 305)
          ],
          agent: ProgramStatusAgent(program: "claude", title: "Daemon reattach backoff"),
          ago: 305),
        FixtureAgent(
          id: AgentID.working, label: "Rate limiter",
          records: [record(.working, ago: 212)],
          agent: ProgramStatusAgent(
            program: "claude", title: "Rate limiter backoff tests",
            prompt: "Cap the exponential backoff at 30s and cover it with tests",
            tool: ProgramStatusAgentTool(name: "Grep", summary: "waitForURL"),
            subagents: [
              ProgramStatusSubagent(
                id: "a", type: "Explore",
                tool: ProgramStatusAgentTool(name: "Read", summary: "app/services/rate_limiter.rb")),
              ProgramStatusSubagent(id: "b", type: "general-purpose"),
            ]),
          ago: 212),
        FixtureAgent(
          id: AgentID.stale, host: agentsStaleHost, label: "Ledger",
          records: [record(.working, ago: 540)],
          agent: ProgramStatusAgent(
            program: "claude", title: "Ledger reconciliation job",
            tool: ProgramStatusAgentTool(name: "Bash", summary: "bin/rails test test/jobs")),
          stale: true, ago: 540),
        FixtureAgent(
          id: AgentID.finished, label: "Snapshot",
          records: [
            record(
              .done,
              message: "Fixed the flaky SwitcherRail snapshot test; 3 files changed, tests pass",
              ago: 760)
          ],
          agent: ProgramStatusAgent(program: "claude", title: "SwitcherRail snapshot flake"),
          ago: 760),
        FixtureAgent(
          id: AgentID.idle, label: "Docs", inRoot: true,
          records: [record(.idle, ago: 1800)],
          agent: ProgramStatusAgent(program: "codex"), ago: 1800),
        FixtureAgent(
          id: AgentID.backgroundShells, label: "Dev server",
          records: [record(.idle, ago: 2400)],
          agent: ProgramStatusAgent(program: "claude", title: "Preview the billing page"),
          backgroundWork: [
            ProgramStatusBackgroundWork(
              id: "fixture-shell-1", kind: "shell", description: "npm run dev",
              since: ms(2400), tracked: true),
            ProgramStatusBackgroundWork(
              id: "fixture-shell-2", kind: "shell", description: "Watch PR 847's checks",
              since: ms(2400), tracked: true),
          ],
          ago: 2400),
        FixtureAgent(
          id: AgentID.ended, label: "Spike",
          records: [],
          agent: ProgramStatusAgent(
            program: "claude", sessionId: PastID.liveEnded,
            transcriptPath: "/fixture/.claude/projects/-fixture/\(PastID.liveEnded).jsonl",
            title: "Try the QUIC transport", ended: true),
          ago: 3900),
      ]
    }

    // MARK: Ended and past conversations (#772)

    /// The fixture's conversation ids: the ended sessions the app keeps, and the past ones its
    /// fake `transcripts` lists.
    enum PastID {
      /// The live Ended row's conversation, which a past row repeats (left out as a duplicate).
      static let liveEnded = "77200000-0000-4000-8000-000000000001"
      /// An ended session whose terminal closed, kept by the app.
      static let recorded = "77200000-0000-4000-8000-000000000002"
      /// Past: Claude Code in the fixture workroom.
      static let workroom = "77200000-0000-4000-8000-000000000003"
      /// Past: Codex in the project's root.
      static let project = "77200000-0000-4000-8000-000000000004"
      /// Past: Claude Code in another profile, in a folder no project has.
      static let elsewhere = "77200000-0000-4000-8000-000000000005"
      /// Codex in the fixture workroom, still running in a terminal outside Workroom: listed in
      /// Running elsewhere, with no Resume.
      static let runningElsewhere = "77200000-0000-4000-8000-000000000006"
      /// Claude Code in the fixture workroom, still running in a Workroom terminal session that no
      /// fixture row shows: listed in Ended, Resume off, until that terminal has a row (#871).
      static let runningInSession = "77200000-0000-4000-8000-000000000007"
    }

    /// The kept ended session's daemon session id (`agents.row.<uuid>`).
    static let recordedEndedSession = UUID(uuidString: "00000000-0000-0000-0000-000000000770")!

    /// The fixture project's root and workroom folders, where the fake `transcripts` puts its
    /// conversations.
    nonisolated(unsafe) static var pastFolders: (root: String, workroom: String)?

    /// The fake `transcripts` (`AgentsPastSessions.fetch`): every one of the fixture's past
    /// conversations, as a daemon would list them, newest first. The app always asks for all.
    nonisolated static func pastTranscripts(
      _ scope: ProgramStatusTranscriptScope, host: HostID, now: Date = Date()
    ) -> ProgramStatusTranscriptsReply {
      guard host == .local, let folders = pastFolders else { return .listed([], truncated: false) }
      func ms(_ ago: TimeInterval) -> UInt64 {
        UInt64(now.addingTimeInterval(-ago).timeIntervalSince1970 * 1000)
      }
      func claude(_ id: String, profile: String? = nil) -> ProgramStatusTranscriptResume {
        ProgramStatusTranscriptResume(
          argv: ["claude", "--resume", id],
          env: profile.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:])
      }
      let rows = [
        ProgramStatusTranscript(
          program: "claude", sessionId: PastID.workroom, cwd: folders.workroom,
          branch: "release-notes", model: "claude-opus-4-5", title: "Tidy the release notes",
          messages: 42, firstPrompt: "Group the release notes by area and cut the duplicates",
          updatedAt: ms(7200),
          transcriptPath: "/fixture/.claude/projects/-fixture/\(PastID.workroom).jsonl",
          resume: claude(PastID.workroom)),
        ProgramStatusTranscript(
          program: "claude", sessionId: PastID.liveEnded, cwd: folders.workroom,
          title: "Try the QUIC transport", messages: 9, updatedAt: ms(3900),
          transcriptPath: "/fixture/.claude/projects/-fixture/\(PastID.liveEnded).jsonl",
          resume: claude(PastID.liveEnded)),
        ProgramStatusTranscript(
          program: "codex", sessionId: PastID.project, cwd: folders.root, branch: "main",
          model: "gpt-5-codex", messages: 17,
          firstPrompt: "Add a --json flag to the export command", updatedAt: ms(86_400),
          transcriptPath: "/fixture/.codex/sessions/2026/11/26/rollout-\(PastID.project).jsonl",
          resume: ProgramStatusTranscriptResume(argv: ["codex", "resume", PastID.project])),
        ProgramStatusTranscript(
          program: "claude", sessionId: PastID.elsewhere, cwd: "/fixture/elsewhere/ledger",
          branch: "wal", model: "claude-sonnet-4-5", title: "Spike: SQLite WAL mode",
          messages: 1000, messagesCapped: true, firstPrompt: "Try WAL mode and measure it",
          updatedAt: ms(3 * 86_400),
          transcriptPath: "/fixture/.claude-work/projects/-elsewhere/\(PastID.elsewhere).jsonl",
          configDir: "/fixture/.claude-work",
          resume: claude(PastID.elsewhere, profile: "/fixture/.claude-work")),
        ProgramStatusTranscript(
          program: "codex", sessionId: PastID.runningElsewhere, cwd: folders.workroom,
          branch: "importer", model: "gpt-5-codex", messages: 23,
          firstPrompt: "Speed up the CSV importer", updatedAt: ms(120),
          transcriptPath:
            "/fixture/.codex/sessions/2026/11/28/rollout-\(PastID.runningElsewhere).jsonl",
          resume: ProgramStatusTranscriptResume(argv: ["codex", "resume", PastID.runningElsewhere]),
          running: ProgramStatusTranscriptRunning(pid: 4242)),
        ProgramStatusTranscript(
          program: "claude", sessionId: PastID.runningInSession, cwd: folders.workroom,
          title: "Wire up the billing webhook", messages: 31, updatedAt: ms(60),
          transcriptPath: "/fixture/.claude/projects/-fixture/\(PastID.runningInSession).jsonl",
          resume: claude(PastID.runningInSession),
          running: ProgramStatusTranscriptRunning(
            pid: 4343, session: "77200000-0000-4000-8000-0000000000aa")),
      ]
      return .listed(rows, truncated: false)
    }

    /// The ended session the app keeps in the fixture: its terminal in the fixture workroom has
    /// closed.
    @MainActor
    static func seedEnded(
      projectPath: String, workroom: String, store: AgentsEndedStore, now: Date = Date()
    ) {
      store.record(
        EndedAgent(
          id: recordedEndedSession, host: "local", program: "claude",
          conversation: PastID.recorded,
          transcriptPath: "/fixture/.claude/projects/-fixture/\(PastID.recorded).jsonl",
          title: "Migrate the settings store", prompt: "Move the settings store to the new schema",
          workroom: TargetID.workroom(project: projectPath, name: workroom).encoded,
          projectPath: projectPath, projectName: (projectPath as NSString).lastPathComponent,
          workroomName: workroom, terminal: "Settings", hostName: nil, cwd: nil,
          endedAt: now.addingTimeInterval(-5400)))
    }

    /// With `-WorkroomUITestAgents 1`, the fixture agents in the fixture project. Once, at launch.
    @MainActor
    static func seedAgents() {
      guard agents, let project = projects().first else { return }
      let workroom = project.workrooms.first?.name ?? workroomName
      seedAgents(
        projectPath: project.path, workroom: workroom, monitor: .shared, directory: .shared)
      let workroomPath =
        project.workrooms.first.map { $0.target(inProject: project.path).path } ?? project.path
      pastFolders = (root: project.path, workroom: workroomPath)
      seedEnded(projectPath: project.path, workroom: workroom, store: .shared)
      if agentsBetweenTools { endWorkingAgentsTool(monitor: .shared, directory: .shared) }
    }

    /// `agentsBetweenTools`: waits (up to 30 seconds) for the directory, which starts listening
    /// only once the Labs switch is read, to keep the working agent's tool, then reports that
    /// agent with no tool running, its subagents' too (a subagent's tool outranks the last one).
    @MainActor
    private static func endWorkingAgentsTool(
      monitor: ProgramStatusMonitor, directory: AgentsDirectory
    ) {
      Task { @MainActor in
        for _ in 0..<300 where directory.session(AgentID.working)?.lastTool == nil {
          try? await Task.sleep(for: .milliseconds(100))
        }
        guard directory.session(AgentID.working)?.lastTool != nil,
          var fixture = agentSessions().first(where: { $0.id == AgentID.working })
        else { return }
        fixture.agent.tool = nil
        fixture.agent.subagents = fixture.agent.subagents.map {
          ProgramStatusSubagent(id: $0.id, type: $0.type)
        }
        seed(fixture, changedAt: Date().addingTimeInterval(-fixture.ago), in: monitor)
      }
    }

    /// Puts the fixture agents in `monitor` as their daemon would, in the root and `workroom` of the
    /// project at `projectPath`, with the session list `directory` reads their names and workrooms
    /// from.
    @MainActor
    static func seedAgents(
      projectPath: String, workroom: String, monitor: ProgramStatusMonitor,
      directory: AgentsDirectory, now: Date = Date()
    ) {
      let fixtures = agentSessions(now: now)
      func tag(_ fixture: FixtureAgent) -> String {
        fixture.inRoot
          ? TargetID.root(project: projectPath).encoded
          : TargetID.workroom(project: projectPath, name: workroom).encoded
      }
      let descriptors = fixtures.map { fixture in
        (
          fixture.host,
          SessionDescriptor(
            identifier: SessionIdentifier(fixture.id), shellProcessID: 0, ttyDevice: 0,
            workingDirectory: projectPath, isAttached: false,
            metadata: [
              SessionEnvironmentEntry(key: SessionMetadataKey.workroom, value: tag(fixture)),
              SessionEnvironmentEntry(key: SessionMetadataKey.project, value: projectPath),
              SessionEnvironmentEntry(key: SessionMetadataKey.title, value: fixture.label),
            ])
        )
      }
      directory.listSessions = { host in descriptors.filter { $0.0 == host }.map(\.1) }
      for fixture in fixtures {
        seed(fixture, changedAt: now.addingTimeInterval(-fixture.ago), in: monitor)
      }
    }

    @MainActor
    private static func seed(
      _ fixture: FixtureAgent, changedAt: Date, in monitor: ProgramStatusMonitor
    ) {
      monitor.seed(
        fixture.id, host: fixture.host, records: fixture.records, stale: fixture.stale,
        detail: ProgramStatusDetail(
          changedAt: UInt64(changedAt.timeIntervalSince1970 * 1000), agent: fixture.agent,
          held: fixture.held, backgroundWork: fixture.backgroundWork))
    }

    /// The fixture's answerer (`AgentAnswerers.shared`): the request goes, as the daemon's answer
    /// releases it, and the agent is working again, on the tool it asked for. A turn later, as the
    /// daemon's status event arrives after the answer went: never inside the key press or click
    /// that answered, whose view update would then publish the change and leave rows unredrawn.
    @MainActor
    struct AgentsAnswering: AgentAnswering {
      var monitor: ProgramStatusMonitor = .shared

      func answer(_ answer: AgentAnswer, for session: AgentSession) {
        let monitor = monitor
        Task { @MainActor in Self.apply(answer, for: session, in: monitor) }
      }

      private static func apply(
        _ answer: AgentAnswer, for session: AgentSession, in monitor: ProgramStatusMonitor
      ) {
        guard
          var fixture = UITestFixture.agentSessions().first(where: { $0.id == session.id }),
          fixture.held?.id == answer.heldID
        else { return }
        let tool = fixture.held.map { ProgramStatusAgentTool(name: $0.tool, summary: $0.summary) }
        fixture.held = nil
        fixture.records = [
          ProgramStatusRecord(id: "", state: .working, app: "claude-code", episode: 2)
        ]
        fixture.agent.tool = tool
        UITestFixture.seed(fixture, changedAt: Date(), in: monitor)
      }
    }

    /// The fixture's replier (`AgentRepliers.shared`): the reply reaches the agent as a prompt
    /// would, so its row's last prompt line shows it and it is working again.
    @MainActor
    struct AgentsReplying: AgentReplying {
      var monitor: ProgramStatusMonitor = .shared

      func reply(_ text: String, to session: AgentSession) async -> AgentReplyOutcome {
        guard var fixture = UITestFixture.agentSessions().first(where: { $0.id == session.id })
        else { return .failed("This terminal has ended.") }
        fixture.held = nil
        fixture.records = [
          ProgramStatusRecord(id: "", state: .working, app: "claude-code", episode: 2)
        ]
        fixture.agent.prompt = text
        UITestFixture.seed(fixture, changedAt: Date(), in: monitor)
        return .sent
      }
    }
  }

#endif
