import DaemonConnection
import XCTest

/// What the app sends to list past conversations (#772), and how it reads the reply: the daemon's
/// `program_status.rs` `dispatch` and `program_status/transcripts.rs`.
final class ProgramStatusTranscriptsWireTests: XCTestCase {
  private func json(_ request: DaemonProgramStatusRequest) throws -> [String: Any] {
    let data = try JSONEncoder().encode(request)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  /// Each scope sends exactly one of `cwd` and `under`, or neither, never both: the daemon
  /// refuses both as `unsupported`.
  func testEachScopeSendsOneFilterAndTheLimit() throws {
    let workroom = try json(.transcripts(.cwd("/work/app"), limit: 200))
    XCTAssertEqual(workroom["method"] as? String, "transcripts")
    XCTAssertEqual(workroom["cwd"] as? String, "/work/app")
    XCTAssertNil(workroom["under"])
    XCTAssertEqual(workroom["limit"] as? Int, 200)
    XCTAssertNil(workroom["session"])

    let project = try json(.transcripts(.under(["/work/app", "/work/wr/one"]), limit: 400))
    XCTAssertEqual(project["under"] as? [String], ["/work/app", "/work/wr/one"])
    XCTAssertNil(project["cwd"])
    XCTAssertEqual(project["limit"] as? Int, 400)

    let all = try json(.transcripts(.all, limit: 1000))
    XCTAssertNil(all["cwd"])
    XCTAssertNil(all["under"])
    XCTAssertEqual(all["limit"] as? Int, 1000)
  }

  func testAReplyReadsItsRowsAndWhetherItWasCutShort() throws {
    let reply = Data(
      #"""
      {"version":1,"result":{"truncated":true,"transcripts":[
        {"program":"claude","sessionId":"11111111-1111-4111-8111-111111111111","cwd":"/work/app",
         "branch":"main","model":"claude-opus-4-5","title":"My login work","messages":6,
         "messagesCapped":false,"firstPrompt":"Fix the failing login test",
         "updatedAt":1795255200000,"transcriptPath":"/u/.claude-work/projects/-work-app/1.jsonl",
         "configDir":"/u/.claude-work",
         "resume":{"argv":["claude","--resume","11111111-1111-4111-8111-111111111111"],
                   "env":{"CLAUDE_CONFIG_DIR":"/u/.claude-work"}}},
        {"program":"codex","sessionId":"22222222-2222-4222-8222-222222222222","cwd":"/work/app",
         "branch":null,"model":null,"title":null,"messages":3,"messagesCapped":true,
         "firstPrompt":null,"updatedAt":1795255100000,"transcriptPath":"/u/.codex/sessions/r.jsonl",
         "resume":{"argv":["codex","resume","22222222-2222-4222-8222-222222222222"],"env":{}}},
        {"program":"claude","cwd":"/a row this build can't read"}
      ]}}
      """#.utf8)
    guard
      case .listed(let rows, let truncated, let pending) = try ProgramStatusTranscriptsReply.decode(
        reply)
    else { return XCTFail("expected rows") }
    XCTAssertTrue(truncated)
    XCTAssertFalse(pending, "absent means the scan finished")
    XCTAssertEqual(rows.count, 2, "a row it can't read is dropped, not the list")
    XCTAssertEqual(rows[0].title, "My login work")
    XCTAssertEqual(rows[0].configDir, "/u/.claude-work")
    XCTAssertEqual(rows[0].resume.env, ["CLAUDE_CONFIG_DIR": "/u/.claude-work"])
    XCTAssertEqual(rows[1].program, "codex")
    XCTAssertNil(rows[1].codexHome)
    XCTAssertNil(rows[1].branch)
    XCTAssertTrue(rows[1].messagesCapped)
    XCTAssertEqual(rows[1].resume.env, [:])
  }

  /// A deadline's reply, whose scan hadn't finished, says it is still looking.
  func testADeadlineReplySaysItIsStillLooking() throws {
    XCTAssertEqual(
      try ProgramStatusTranscriptsReply.decode(
        Data(
          #"{"version":1,"result":{"transcripts":[],"truncated":true,"pending":true}}"#.utf8)),
      .listed([], truncated: true, pending: true))
    XCTAssertEqual(
      try ProgramStatusTranscriptsReply.decode(
        Data(#"{"version":1,"result":{"transcripts":[],"truncated":false}}"#.utf8)),
      .listed([], truncated: false, pending: false))
  }

  /// An older daemon answers `unsupported`, which hides past sessions quietly; any other error
  /// is a failure the caller sees.
  func testUnsupportedIsAnAnswerAndOtherErrorsThrow() throws {
    XCTAssertEqual(
      try ProgramStatusTranscriptsReply.decode(
        Data(#"{"version":1,"error":"unsupported"}"#.utf8)),
      .unsupported)
    XCTAssertThrowsError(
      try ProgramStatusTranscriptsReply.decode(
        Data(#"{"version":1,"error":"unavailable"}"#.utf8)))
    XCTAssertThrowsError(try ProgramStatusTranscriptsReply.decode(Data(#"{"version":1}"#.utf8)))
  }

  /// Whether each conversation is still running, from the fixture the daemon's serializer test
  /// also reads (`testdata/program-status/transcripts-running.json`): in a process outside any
  /// Workroom terminal, in a Workroom terminal session, running with no process found, and not
  /// running (absent, as an older daemon sends every row).
  func testTheRunningFixtureSaysWhereEachConversationRuns() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let result = try Data(
      contentsOf: root.appendingPathComponent("testdata/program-status/transcripts-running.json"))
    let reply = Data(#"{"version":1,"result":"#.utf8) + result + Data("}".utf8)
    guard case .listed(let rows, let truncated, _) = try ProgramStatusTranscriptsReply.decode(reply)
    else { return XCTFail("expected rows") }
    XCTAssertFalse(truncated)
    XCTAssertEqual(rows.count, 4)
    XCTAssertEqual(rows[0].running, ProgramStatusTranscriptRunning(pid: 39363))
    XCTAssertEqual(rows[0].running?.isInWorkroom, false)
    XCTAssertEqual(
      rows[1].running,
      ProgramStatusTranscriptRunning(pid: 25961, session: "6f1c2a8e-3b4d-4e5f-8a9b-0c1d2e3f4a5b"))
    XCTAssertEqual(rows[1].running?.isInWorkroom, true)
    XCTAssertEqual(rows[2].running, ProgramStatusTranscriptRunning())
    XCTAssertNil(rows[3].running)
  }

  /// A `running` this build can't read leaves its row listed, as not known to be running.
  func testAnUnreadableRunningKeepsTheRow() throws {
    let reply = Data(
      #"""
      {"version":1,"result":{"truncated":false,"transcripts":[
        {"program":"claude","sessionId":"11111111-1111-4111-8111-111111111111","cwd":"/work/app",
         "running":"yes"}
      ]}}
      """#.utf8)
    guard case .listed(let rows, _, _) = try ProgramStatusTranscriptsReply.decode(reply) else {
      return XCTFail("expected rows")
    }
    XCTAssertEqual(rows.count, 1)
    XCTAssertNil(rows[0].running)
  }
}
