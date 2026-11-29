import Foundation
import WorkroomDomain
import XCTest

/// `workroom agent-hooks --json`'s envelope, as the app reads it.
final class AgentHooksReportTests: XCTestCase {
  private func decode(_ json: String) throws -> AgentHooksReport {
    try JSONDecoder().decode(AgentHooksReport.self, from: Data(json.utf8))
  }

  /// The CLI's `--json` envelope, with its own fields beside the payload's.
  func testTheEnvelopeDecodes() throws {
    let report = try decode(
      """
      {"ok":true,"schema_version":3,"cli_version":"1.0.0","command":"agent-hooks install",
       "folder":"/Users/me/.local/share/workroom/agent-plugin",
       "profiles":[
         {"agent":"claude","path":"/Users/me/.claude","state":"installed","changed":true},
         {"agent":"codex","path":"/Users/me/.codex","state":"failed","changed":false,
          "message":"codex plugin add failed"},
         {"agent":"codex","path":"/Users/me/.codex2","state":"program-missing","changed":false,
          "message":"`codex` isn't on PATH","kept":true},
         {"agent":"claude","path":"/Users/me/.claude2","state":"not-installed","changed":false},
         {"agent":"claude","path":"/Users/me/.claude3","state":"failed","changed":false}],
       "owners":["cli","com.developwithstyle.workroom"]}
      """)
    XCTAssertEqual(report.folder, "/Users/me/.local/share/workroom/agent-plugin")
    XCTAssertEqual(report.owners, ["cli", "com.developwithstyle.workroom"])
    XCTAssertEqual(report.profiles.map(\.agent), [.claude, .codex, .codex, .claude, .claude])
    XCTAssertEqual(
      report.profiles.map(\.state),
      [
        .installed, .failed("codex plugin add failed"), .notFound, .notInstalled,
        .failed("unknown error"),
      ])
    XCTAssertEqual(report.profiles.map(\.changed), [true, false, false, false, false])
    XCTAssertEqual(
      report.profiles.map(\.kept), [false, false, true, false, false], "absent is not kept")
  }

  /// A profile of a program, or in a state, this build doesn't know is left out, as the rest of
  /// the model ignores what it doesn't know: the others still decode.
  func testAnUnknownProgramOrStateIsLeftOut() throws {
    let report = try decode(
      """
      {"folder":"/f","owners":[],"profiles":[
        {"agent":"aider","path":"/a","state":"installed","changed":false},
        {"agent":"claude","path":"/c","state":"half-installed","changed":false,"kept":true},
        {"agent":"codex","path":"/x","state":"installed","changed":true}]}
      """)
    XCTAssertEqual(
      report.profiles,
      [.init(agent: .codex, path: "/x", state: .installed, changed: true)])
  }

  /// A profile missing a field the CLI always writes fails the whole report, as before.
  func testAMalformedProfileFailsTheReport() {
    XCTAssertThrowsError(
      try decode(
        #"{"folder":"/f","owners":[],"profiles":[{"agent":"claude","state":"installed"}]}"#))
  }

  /// The program's wire name and its name in copy.
  func testTheCodingAgentsNames() throws {
    XCTAssertEqual(CodingAgent.allCases.map(\.rawValue), ["claude", "codex"])
    XCTAssertEqual(CodingAgent.allCases.map(\.name), ["Claude Code", "Codex"])
    XCTAssertEqual(
      try JSONDecoder().decode([CodingAgent].self, from: Data(#"["codex","claude"]"#.utf8)),
      [.codex, .claude])
    XCTAssertEqual(CodingAgent(reportedName: "Claude Code"), .claude)
    XCTAssertEqual(CodingAgent(reportedName: "claude-code"), .claude)
    XCTAssertEqual(CodingAgent(reportedName: "codex-cli"), .codex)
    XCTAssertNil(CodingAgent(reportedName: "aider"))
    XCTAssertNil(CodingAgent(reportedName: "claudette"))
  }
}
