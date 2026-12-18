import DaemonConnection
import XCTest

/// What the app sends to answer, release and reply (#770, #771), and how it reads the replies:
/// the daemon's `program_status.rs` `dispatch` and `terminal/api/send.rs`.
final class ProgramStatusAnswerWireTests: XCTestCase {
  private let session = UUID(uuidString: "9D8C7B6A-5F4E-4D3C-8B2A-1F0E9D8C7B6A")!

  private func json(_ request: DaemonProgramStatusRequest) throws -> [String: Any] {
    let data = try JSONEncoder().encode(request)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  func testAnAnswerNamesTheSessionTheHeldRequestAndTheDecision() throws {
    let allow = try json(
      DaemonProgramStatusRequest(
        method: "answer", session: session, held: "5c2e8b1a", decision: .allow))
    XCTAssertEqual(allow["method"] as? String, "answer")
    XCTAssertEqual(allow["session"] as? String, session.uuidString.lowercased())
    XCTAssertEqual(allow["held"] as? String, "5c2e8b1a")
    XCTAssertEqual(allow["decision"] as? String, "allow")
    XCTAssertNil(allow["answers"])
    XCTAssertNil(allow["all"])

    for (decision, word) in [
      (ProgramStatusDecision.always, "always"), (.deny, "deny"), (.release, "release"),
    ] {
      let encoded = try json(
        DaemonProgramStatusRequest(
          method: "answer", session: session, held: "h", decision: decision))
      XCTAssertEqual(encoded["decision"] as? String, word)
    }
    let option = try json(
      DaemonProgramStatusRequest(
        method: "answer", session: session, held: "h", decision: .option(2)))
    XCTAssertEqual((option["decision"] as? [String: Any])?["option"] as? Int, 2)
  }

  func testReleaseAllNamesNoSession() throws {
    let all = try json(DaemonProgramStatusRequest(method: "release", all: true))
    XCTAssertEqual(all["all"] as? Bool, true)
    XCTAssertNil(all["session"])
    let one = try json(DaemonProgramStatusRequest(method: "release", session: session))
    XCTAssertNil(one["all"])
    XCTAssertEqual(one["session"] as? String, session.uuidString.lowercased())
  }

  /// A subscribe with the Labs switch off sends no `answers` at all, as before it existed.
  func testSubscribeSaysAnswersOnlyWhenItAnswers() throws {
    let on = try json(DaemonProgramStatusRequest(method: "subscribe", answers: true))
    XCTAssertEqual(on["answers"] as? Bool, true)
    let off = try json(DaemonProgramStatusRequest(method: "subscribe"))
    XCTAssertNil(off["answers"])
  }

  func testAnswerRepliesMapToTypedErrors() throws {
    XCTAssertNoThrow(
      try DaemonClient.checkAnswerReply(Data(#"{"version":1,"result":{"ok":true}}"#.utf8)))
    let cases: [(String, ProgramStatusAnswerError)] = [
      ("stale", .stale), ("unsupported", .unsupported), ("unknown_session", .unknownSession),
      ("Busy", .refused("Busy")),
    ]
    for (word, expected) in cases {
      let reply = Data(#"{"version":1,"error":"\#(word)"}"#.utf8)
      XCTAssertThrowsError(try DaemonClient.checkAnswerReply(reply)) { error in
        XCTAssertEqual(error as? ProgramStatusAnswerError, expected, word)
      }
    }
  }

  func testASendTypesTheTextThenReturnIntoTheWholeSessionID() throws {
    let data = TerminalSendOutcome.request(session: session, text: "use 500", enter: true)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(object["method"] as? String, "terminal.send")
    let params = try XCTUnwrap(object["params"] as? [String: Any])
    XCTAssertEqual(params["target"] as? String, session.uuidString.lowercased())
    XCTAssertEqual(params["text"] as? String, "use 500")
    XCTAssertEqual(params["enter"] as? Bool, true)
  }

  func testASendReplyReadsItsBytesOrItsRefusal() throws {
    XCTAssertEqual(
      try TerminalSendOutcome.decode(
        reply: Data(#"{"result":{"bytes":21,"session":"x","caller":null,"modes":null}}"#.utf8)),
      .sent(bytes: 21))
    XCTAssertEqual(
      try TerminalSendOutcome.decode(
        reply: Data(#"{"error":{"kind":"SessionEnded","message":"gone"}}"#.utf8)),
      .refused(kind: "SessionEnded", message: "gone"))
  }
}
