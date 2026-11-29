import DaemonConnection
import XCTest

/// `terminal.capture` as the Agents panel asks it (#764): one session's visible screen, by its
/// full id, soft-wrapped lines joined; and its reply read as the screen, or a refusal.
final class TerminalCaptureWireTests: XCTestCase {
  private let session = UUID(uuidString: "C0FFEE00-1111-4222-8333-44445555BEEF")!

  func testTheRequestNamesTheSessionByItsFullIdAndUnwraps() throws {
    let request = try XCTUnwrap(
      JSONSerialization.jsonObject(with: TerminalCaptureOutcome.request(session: session))
        as? [String: Any])
    XCTAssertEqual(request["method"] as? String, "terminal.capture")
    let params = try XCTUnwrap(request["params"] as? [String: Any])
    XCTAssertEqual(params["target"] as? String, "c0ffee00-1111-4222-8333-44445555beef")
    XCTAssertEqual(params["unwrap"] as? Bool, true)
    XCTAssertNil(params["lines"], "the visible screen only")
    XCTAssertNil(params["all"], "never the whole scrollback")
  }

  /// The reply `terminal.capture`'s schema gives as its example, and a refusal once it has gone.
  func testTheReplyIsReadAsTheScreenOrARefusal() throws {
    func outcome(_ json: String) throws -> TerminalCaptureOutcome {
      try TerminalCaptureOutcome.decode(reply: Data(json.utf8))
    }
    XCTAssertEqual(
      try outcome(
        """
        {"revision":1,"more":false,"result":{"session":"c0ffee00-1111-4222-8333-44445555beef",\
        "text":"$ npm run dev\\n\\n> vite","cursor":{"row":2,"column":0},\
        "alternate_screen":true,"size":{"columns":80,"rows":24},"title":null,"chunk":0}}
        """),
      .captured(
        TerminalScreenCapture(
          text: "$ npm run dev\n\n> vite", alternateScreen: true, columns: 80, rows: 24)))
    XCTAssertEqual(
      try outcome(
        #"{"revision":1,"more":false,"error":{"kind":"SessionEnded","message":"gone"}}"#),
      .refused(kind: "SessionEnded", message: "gone"))
    XCTAssertThrowsError(try outcome(#"{"revision":1,"more":false}"#))
  }
}
