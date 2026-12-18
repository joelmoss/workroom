import DaemonConnection
import XCTest

/// Decodes the daemon's program-status events from the fixtures its serializer tests also read
/// (`testdata/program-status`), so the two halves cannot drift apart.
final class ProgramStatusWireTests: XCTestCase {
  private let boot = "6f1c2e0a-3b4d-4e5f-8a9b-0c1d2e3f4a5b"
  private let session = UUID(uuidString: "9d8c7b6a-5f4e-4d3c-8b2a-1f0e9d8c7b6a")!

  private func fixture(_ name: String) throws -> Data {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return try Data(contentsOf: root.appendingPathComponent("testdata/program-status/\(name).json"))
  }

  func testStatusFixtureDecodes() throws {
    let decoded = try ProgramStatusEvent.decode(fixture("status"))
    XCTAssertEqual(decoded.droppedRecords, 0)
    XCTAssertEqual(
      decoded.event,
      .status(
        boot: boot, session: session, revision: 7, reporting: true,
        records: [
          ProgramStatusRecord(
            id: "", state: .blocked, kind: .permission, progress: -1, app: "claude-code",
            title: "", message: "Apply?", episode: 1, notify: true, changedAt: stamp)
        ],
        resume: .record(
          ProgramResumeRecord(
            argv: ["claude", "--resume", "a-session"], cwd: "/work", reportedAt: 1_795_543_200_000)
        ), detail: .init(changedAt: stamp, now: stamp)))
  }

  private let stamp: UInt64 = 1_795_780_800_000

  /// The coding agent's hook reports (#765–#767) ride the event whole, as the daemon serializes
  /// them (`status-agent`, which its serializer test writes byte for byte).
  func testAgentFixtureDecodes() throws {
    let decoded = try ProgramStatusEvent.decode(fixture("status-agent"))
    guard case .status(_, _, _, _, let records, _, _, _, _, _, let detail) = decoded.event else {
      return XCTFail()
    }
    XCTAssertEqual(records.first?.changedAt, stamp)
    XCTAssertEqual(detail.changedAt, stamp)
    XCTAssertEqual(detail.now, stamp, "the daemon's clock, for time in state")
    XCTAssertNil(detail.held)
    XCTAssertEqual(
      detail.agent,
      ProgramStatusAgent(
        program: "claude", sessionId: "4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b",
        transcriptPath: "/t.jsonl", cwd: "/work/app", title: "Fix the flaky login test",
        prompt: "Fix the login test",
        tool: ProgramStatusAgentTool(name: "Bash", summary: "npm test", at: 1_795_780_780_000),
        subagents: [
          ProgramStatusSubagent(
            id: "a1", type: "Explore",
            tool: ProgramStatusAgentTool(
              name: "Grep", summary: "waitForURL", at: 1_795_780_770_000))
        ],
        todos: [ProgramStatusTodo(id: "1", subject: "Reproduce it", status: "pending")],
        reportedAt: 1_795_780_780_000, ended: false))
  }

  /// An old daemon's event has no stamps, agent or held request: all empty, nothing dropped.
  func testAnOldDaemonsEventHasNoDetail() throws {
    let older =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":1,"reporting":true,"records":[{"id":"","state":"working","kind":"none","progress":-1,"app":"claude-code","title":"","message":"","episode":0,"notify":false}]}"#
    let decoded = try ProgramStatusEvent.decode(Data(older.utf8))
    XCTAssertEqual(decoded.droppedRecords, 0)
    guard case .status(_, _, _, _, let records, _, _, _, _, _, let detail) = decoded.event else {
      return XCTFail()
    }
    XCTAssertEqual(records.first?.changedAt, 0, "0 is not known")
    XCTAssertEqual(detail, ProgramStatusDetail())
  }

  /// The daemon's own held-request event (`status-held`, which its serializer test pins byte for
  /// byte) decodes: the app reads exactly what the daemon sends.
  func testDaemonHeldFixtureDecodes() throws {
    guard
      case .status(_, _, _, _, _, _, _, _, _, _, let detail) = try ProgramStatusEvent.decode(
        fixture("status-held")
      ).event
    else { return XCTFail() }
    XCTAssertEqual(detail.held?.id, "3f9a0c1d2e4b5a67")
    XCTAssertEqual(detail.held?.kind, .question)
    XCTAssertEqual(detail.held?.options.map(\.label), ["Red", "Green", "Blue"])
    XCTAssertEqual(detail.held?.answerable, true)
    XCTAssertNil(detail.held?.alwaysLabel)
    XCTAssertNil(detail.held?.alwaysScope)
    XCTAssertNil(detail.held?.detail, "a question has no detail")
    XCTAssertEqual(detail.held?.sessionId, "df0593bb-4fa8-4028-8746-cd8156f13c89")
    XCTAssertEqual(detail.held?.deadline, 1_795_781_395_000)
  }

  /// The daemon's own stopped turn with a background shell (`status-background`, pinned byte for
  /// byte by its serializer test): the turn finished, and the shell it waits on.
  func testDaemonBackgroundWorkFixtureDecodes() throws {
    guard
      case .status(_, _, _, _, let records, _, _, _, _, _, let detail) =
        try ProgramStatusEvent.decode(fixture("status-background")).event
    else { return XCTFail() }
    XCTAssertEqual(records.map(\.state), [.done])
    XCTAssertEqual(
      detail.backgroundWork,
      [
        ProgramStatusBackgroundWork(
          id: "boaggg65n", kind: "shell", description: "Sleep 20 seconds then echo slept",
          since: 1_795_780_770_000, tracked: true)
      ])
  }

  /// Background work this build can't read costs that entry alone; a daemon that predates it
  /// sends none.
  func testUnreadableBackgroundWorkIsLeftOutAlone() throws {
    let payload = Data(
      """
      {"event":"status","boot":"b","session":"9d8c7b6a-5f4e-4d3c-8b2a-1f0e9d8c7b6a","revision":1,
       "reporting":true,"records":[],"backgroundWork":[{"id":"x"},
       {"id":"y","kind":"subagent","description":"Explore","since":5,"tracked":false}]}
      """.utf8)
    guard
      case .status(_, _, _, _, _, _, _, _, _, _, let detail) = try ProgramStatusEvent.decode(
        payload
      ).event
    else { return XCTFail() }
    XCTAssertEqual(detail.backgroundWork.map(\.id), ["y"])
    guard
      case .status(_, _, _, _, _, _, _, _, _, _, let older) = try ProgramStatusEvent.decode(
        fixture("status")
      ).event
    else { return XCTFail() }
    XCTAssertEqual(older.backgroundWork, [])
  }

  /// The daemon's own held permission whose Always allow covers more than it asks
  /// (`status-held-permission`, pinned byte for byte by its serializer test): the scope to show
  /// with the button, and the request's full text.
  func testDaemonHeldPermissionFixtureDecodesItsScopeAndDetail() throws {
    guard
      case .status(_, _, _, _, _, _, _, _, _, _, let detail) = try ProgramStatusEvent.decode(
        fixture("status-held-permission")
      ).event
    else { return XCTFail() }
    XCTAssertEqual(
      detail.held,
      ProgramStatusHeld(
        id: "5c2e8b1a9d0f4e37", program: "claude",
        sessionId: "1eff92cf-6ff8-4d36-8c51-7521d2ade05b", tool: "Bash",
        summary: "git commit -m 'Fix the flaky login test'", kind: .permission, options: [],
        answerable: true, alwaysLabel: "Always allow", alwaysScope: "Bash(git commit:*)",
        detail: ProgramStatusHeldDetail(
          text: "git commit -m 'Fix the flaky login test'", truncated: false),
        at: 1_795_780_800_000, deadline: 1_795_781_395_000))
  }

  /// Only the daemon can say that the held request belongs to an interactive program.
  func testTerminalReleaseRequiresAnExplicitOffer() throws {
    func held(_ fields: String) throws -> ProgramStatusHeld {
      let data = Data(#"{"id":"h","program":"codex","tool":"Bash"\#(fields)}"#.utf8)
      return try JSONDecoder().decode(ProgramStatusHeld.self, from: data)
    }
    XCTAssertTrue(try held(#","releaseOnFocus":true"#).releaseOnFocus)
    XCTAssertFalse(try held("").releaseOnFocus)
    XCTAssertFalse(try held(#","releaseOnFocus":"yes""#).releaseOnFocus)
  }

  /// A held request (ADR 0084) and the daemon's clock, from `status-held-question`: a question
  /// with its options, answerable, sent with `now`.
  func testHeldFixtureDecodes() throws {
    guard
      case .status(_, _, _, _, _, _, _, _, _, _, let detail) = try ProgramStatusEvent.decode(
        fixture("status-held-question")
      ).event
    else { return XCTFail() }
    XCTAssertEqual(detail.now, 1_795_780_860_000)
    XCTAssertEqual(
      detail.held,
      ProgramStatusHeld(
        id: "h7", program: "claude", tool: "AskUserQuestion",
        summary: "Should the backfill run in batches of 500 or 1000?", kind: .question,
        options: [
          ProgramStatusHeldOption(label: "500", description: "Gentler on the primary"),
          ProgramStatusHeldOption(label: "1000"),
        ], answerable: true, alwaysLabel: nil, at: 1_795_780_800_000,
        deadline: 1_795_781_395_000))
    XCTAssertNotNil(detail.agent)
    XCTAssertNil(detail.agent?.cwd, "a null cwd is none")
  }

  /// The agent's folder (#772), from a daemon that sends it and from one before it, which
  /// doesn't: a cwd that isn't text costs only itself.
  func testAgentCWDIsOptional() throws {
    func agent(_ fields: String) throws -> ProgramStatusAgent? {
      let json =
        #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":1,"reporting":true,"records":[],"changedAt":5,"agent":{"program":"codex","sessionId":"s"\#(fields)}}"#
      guard
        case .status(_, _, _, _, _, _, _, _, _, _, let detail) = try ProgramStatusEvent.decode(
          Data(json.utf8)
        ).event
      else { return nil }
      return detail.agent
    }
    XCTAssertEqual(try agent(#","cwd":"/work/app/sub""#)?.cwd, "/work/app/sub")
    XCTAssertNil(try agent("")?.cwd)
    let malformed = try agent(#","cwd":7"#)
    XCTAssertNil(malformed?.cwd)
    XCTAssertEqual(malformed?.sessionId, "s")
  }

  /// A held permission with Always allow, and the shapes a newer or broken daemon might send: a
  /// numeric id is read as text, an unknown kind can't be answered here, a held request or agent
  /// this build can't read costs only itself.
  func testHeldAndAgentToleratePartsThisBuildCannotRead() throws {
    func detail(_ extra: String) throws -> ProgramStatusDetail {
      let json =
        #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":1,"reporting":true,"records":[],"changedAt":5,\#(extra)}"#
      guard
        case .status(_, _, _, _, _, _, _, _, _, _, let detail) = try ProgramStatusEvent.decode(
          Data(json.utf8)
        ).event
      else {
        XCTFail()
        return ProgramStatusDetail()
      }
      return detail
    }
    let permission = try detail(
      #""held":{"id":42,"program":"claude","tool":"Bash","summary":"npm test","kind":"permission","options":[],"answerable":true,"alwaysLabel":"Always allow","at":1,"deadline":2}"#
    )
    XCTAssertEqual(permission.held?.id, "42")
    XCTAssertEqual(permission.held?.alwaysLabel, "Always allow")
    XCTAssertNil(permission.held?.alwaysScope, "a daemon that predates the scope")
    XCTAssertNil(permission.held?.detail)
    XCTAssertEqual(permission.changedAt, 5)

    let badDetail = try detail(
      #""held":{"id":"d","alwaysScope":"","detail":{"truncated":true},"sessionId":""}"#)
    XCTAssertNotNil(badDetail.held, "a detail with no text costs only itself")
    XCTAssertNil(badDetail.held?.detail)
    XCTAssertNil(badDetail.held?.alwaysScope)
    XCTAssertNil(badDetail.held?.sessionId)
    let cut = try detail(#""held":{"id":"d","detail":{"text":"npm ci\nnpm test"}}"#)
    XCTAssertEqual(cut.held?.detail, ProgramStatusHeldDetail(text: "npm ci\nnpm test"))

    let future = try detail(#""held":{"id":"x","kind":"payment"}"#)
    XCTAssertEqual(future.held?.answerable, false, "a kind this build can't answer")

    let broken = try detail(#""held":{"kind":"permission"},"agent":{"subagents":7},"now":"soon""#)
    XCTAssertNil(broken.held, "no id: nothing to answer")
    XCTAssertEqual(broken.agent?.subagents, [], "a bad list costs only itself")
    XCTAssertNil(broken.now)

    let lossy = try detail(
      #""agent":{"program":"codex","subagents":[{"id":"a"},{"type":"x"}],"todos":{"items":[{"subject":"s","status":"in_progress"},{"status":"pending"}]}}"#
    )
    XCTAssertEqual(lossy.agent?.program, "codex")
    XCTAssertEqual(lossy.agent?.subagents.map(\.id), ["a"])
    XCTAssertEqual(lossy.agent?.todos?.map(\.subject), ["s"])
    XCTAssertEqual(lossy.agent?.todos?.first?.isInProgress, true)
  }

  /// A host's clock that runs two minutes fast still reads a stamp a minute before its `now` as a
  /// minute ago here; with no `now`, the stamp is taken as is, and 0 is not known.
  func testClockPlacesStampsByTheDaemonsNow() {
    let received = Date(timeIntervalSince1970: 1_000)
    let fast = ProgramStatusClock(daemonNow: 1_120_000, receivedAt: received)
    XCTAssertEqual(fast.date(1_060_000), received.addingTimeInterval(-60))
    let none = ProgramStatusClock(daemonNow: nil, receivedAt: received)
    XCTAssertEqual(none.date(1_060_000), Date(timeIntervalSince1970: 1_060))
    XCTAssertNil(none.date(0))
  }

  /// A session's resume record (#824): null is none, and an event with no `resume`, from a daemon
  /// that predates records, says nothing of one.
  func testResumeIsNoneWhenNullAndUnknownWhenAbsent() throws {
    let none = try ProgramStatusEvent.decode(fixture("status-run")).event
    guard
      case .status(_, _, _, _, _, _, let resume, let failed, let started, let declined, _) = none
    else {
      return XCTFail()
    }
    XCTAssertFalse(failed, "sent only once true")
    XCTAssertFalse(started, "sent only once true")
    XCTAssertFalse(declined, "sent only once true")
    XCTAssertEqual(resume, ProgramResumeReport.none)
    let older =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":1,"reporting":false,"records":[]}"#
    guard
      case .status(_, _, _, _, _, _, let absent, _, let notStarted, _, _) =
        try ProgramStatusEvent.decode(Data(older.utf8)).event
    else { return XCTFail() }
    XCTAssertEqual(absent, .unknown)
    XCTAssertFalse(notStarted, "a daemon that predates it never says a resume started")
  }

  /// A resumed program that failed at once (#825) says so with `resumeFailed`, which the daemon
  /// sends only once true.
  func testResumeFailedIsReadWhenSent() throws {
    let failed =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":2,"reporting":false,"records":[],"resume":null,"resumeFailed":true}"#
    guard
      case .status(_, _, _, _, _, _, let resume, let resumeFailed, _, _, _) =
        try ProgramStatusEvent.decode(Data(failed.utf8)).event
    else { return XCTFail() }
    XCTAssertTrue(resumeFailed)
    XCTAssertEqual(resume, ProgramResumeReport.none)
  }

  /// A resume the daemon declined (#825) says so with `resumeDeclined`, sent only once true, with
  /// the record it seeded gone; one this build can't read as a boolean costs that field alone.
  func testResumeDeclinedIsReadWhenSent() throws {
    let declined =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":2,"reporting":false,"records":[],"resume":null,"resumeDeclined":true}"#
    guard
      case .status(_, _, _, _, _, _, let resume, let failed, let started, let resumeDeclined, _) =
        try ProgramStatusEvent.decode(Data(declined.utf8)).event
    else { return XCTFail() }
    XCTAssertTrue(resumeDeclined)
    XCTAssertFalse(started)
    XCTAssertFalse(failed)
    XCTAssertEqual(resume, ProgramResumeReport.none)
    let odd = declined.replacingOccurrences(
      of: #""resumeDeclined":true"#, with: #""resumeDeclined":"yes""#)
    guard
      case .status(_, _, _, _, _, _, _, _, _, let unread, _) = try ProgramStatusEvent.decode(
        Data(odd.utf8)
      ).event
    else { return XCTFail() }
    XCTAssertFalse(unread)
  }

  /// A resumed program that really started (#825) says so with `resumeStarted`; one this build
  /// can't read as a boolean costs that field alone, never the event.
  func testResumeStartedIsReadWhenSent() throws {
    let started =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":2,"reporting":false,"records":[],"resume":null,"resumeStarted":true}"#
    guard
      case .status(_, _, _, _, _, _, _, let failed, let resumeStarted, _, _) =
        try ProgramStatusEvent.decode(Data(started.utf8)).event
    else { return XCTFail() }
    XCTAssertTrue(resumeStarted)
    XCTAssertFalse(failed)
    let odd = started.replacingOccurrences(
      of: #""resumeStarted":true"#, with: #""resumeStarted":1"#)
    guard
      case .status(_, _, _, _, _, _, _, _, let unread, _, _) = try ProgramStatusEvent.decode(
        Data(odd.utf8)
      ).event
    else { return XCTFail() }
    XCTAssertFalse(unread)
  }

  /// A command result (#473) is a record with an exit code, which no program's record carries.
  func testCommandResultFixtureDecodes() throws {
    let decoded = try ProgramStatusEvent.decode(fixture("status-command"))
    XCTAssertEqual(decoded.droppedRecords, 0)
    XCTAssertEqual(
      decoded.event,
      .status(
        boot: boot, session: session, revision: 1, reporting: false,
        records: [
          ProgramStatusRecord(
            id: "shell command", state: .error, message: "npm test", exitCode: 1,
            changedAt: stamp)
        ], resume: .none, detail: .init(changedAt: stamp, now: stamp)))
    let program = try ProgramStatusEvent.decode(fixture("status")).event
    guard case .status(_, _, _, _, let records, _, _, _, _, _, _) = program else {
      return XCTFail()
    }
    XCTAssertNil(records.first?.exitCode)
  }

  /// A run session's state (#522) rides its status event; a shell's has none.
  func testRunFixtureDecodes() throws {
    XCTAssertEqual(
      try ProgramStatusEvent.decode(fixture("status-run")).event,
      .status(
        boot: boot, session: session, revision: 1, reporting: false, records: [],
        run: "exited 3", resume: .none, detail: .init(now: stamp)))
    let shell = try ProgramStatusEvent.decode(fixture("status")).event
    guard case .status(_, _, _, _, _, let run, _, _, _, _, _) = shell else { return XCTFail() }
    XCTAssertNil(run)
  }

  func testEndedAndSnapshotCompleteFixturesDecode() throws {
    XCTAssertEqual(
      try ProgramStatusEvent.decode(fixture("ended")).event, .ended(boot: boot, session: session))
    XCTAssertEqual(
      try ProgramStatusEvent.decode(fixture("snapshot-complete")).event,
      .snapshotComplete(boot: boot, sessions: [session]))
  }

  /// A newer daemon may add fields, states, kinds and events: each costs at most its own record.
  func testUnknownsDropOnlyWhatTheyTouch() throws {
    let record =
      #"{"id":"a","state":"working","kind":"none","progress":40,"app":"x","title":"","message":"","episode":0,"notify":false"#
    let json = """
      {"event":"status","boot":"\(boot)","session":"\(session.uuidString)","revision":1,\
      "reporting":true,"future":1,"records":[\(record),"extra":true},\
      \(record.replacingOccurrences(of: "working", with: "sleeping"))},\
      \(record.replacingOccurrences(of: "\"kind\":\"none\"", with: "\"kind\":\"payment\""))},\
      {"id":"b","state":"done"}]}
      """
    let decoded = try ProgramStatusEvent.decode(Data(json.utf8))
    XCTAssertEqual(decoded.droppedRecords, 3)
    guard case .status(_, _, _, _, let records, _, _, _, _, _, _) = decoded.event else {
      return XCTFail("\(String(describing: decoded.event))")
    }
    XCTAssertEqual(records.map(\.id), ["a"])
    XCTAssertNil(try ProgramStatusEvent.decode(Data(#"{"event":"later"}"#.utf8)).event)
  }

  /// A hostile or broken daemon's payload fails to decode (the connection drops that event) rather
  /// than crashing the app: nested far past any real event, or a record list near the envelope cap.
  func testOversizedAndDeeplyNestedPayloadsFailWithoutCrashing() throws {
    let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
    let nested =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":1,"reporting":true,"records":\#(deep)}"#
    XCTAssertThrowsError(try ProgramStatusEvent.decode(Data(nested.utf8)))

    let record =
      #"{"id":"","state":"working","kind":"none","progress":-1,"app":"a","title":"","message":"\#(String(repeating: "x", count: 900))","episode":0,"notify":false}"#
    let many = Array(repeating: record, count: 1_000).joined(separator: ",")
    let big =
      #"{"event":"status","boot":"b","session":"\#(session.uuidString)","revision":1,"reporting":true,"records":[\#(many)]}"#
    XCTAssertGreaterThan(big.utf8.count, 1_000_000)
    let decoded = try ProgramStatusEvent.decode(Data(big.utf8))
    guard case .status(_, _, _, _, let records, _, _, _, _, _, _) = decoded.event else {
      return XCTFail()
    }
    XCTAssertEqual(records.count, 1_000, "a large but valid event still decodes")
  }

  func testRequestSendsLowercaseSessionAndOmitsAbsentFields() throws {
    let data = try JSONEncoder().encode(
      DaemonProgramStatusRequest(method: "seen", session: session, revision: 3, states: ["done"]))
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(object["session"] as? String, "9d8c7b6a-5f4e-4d3c-8b2a-1f0e9d8c7b6a")
    XCTAssertEqual(object["version"] as? Int, 1)
    let subscribe = try JSONEncoder().encode(DaemonProgramStatusRequest(method: "subscribe"))
    XCTAssertEqual(
      Set((try JSONSerialization.jsonObject(with: subscribe) as? [String: Any])?.keys ?? [:].keys),
      ["version", "method"])
  }
}
