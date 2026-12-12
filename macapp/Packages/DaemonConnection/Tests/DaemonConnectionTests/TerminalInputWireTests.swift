import DaemonConnection
import XCTest

/// Reads the terminal API's `events.subscribe` replies (ADR 0079) the way the app keeps them: a
/// `session.input` names who typed into which session, and every other event is passed over.
final class TerminalInputWireTests: XCTestCase {
  private let session = UUID(uuidString: "c0ffee00-1111-4222-8333-44445555beef")!
  private let sender = UUID(uuidString: "5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11")!

  private func reply(_ json: String) throws -> TerminalInputEvent.Reply {
    try TerminalInputEvent.decode(reply: Data(json.utf8))
  }

  /// The example `events.subscribe`'s schema gives for `session.input`, in a live reply.
  func testASendFromAPaneNamesItsSender() throws {
    let decoded = try reply(
      """
      {"revision":1,"more":true,"result":{"event":"session.input","boot":"b","revision":45,\
      "session":"c0ffee00-1111-4222-8333-44445555beef",\
      "scope":{"kind":"workroom","id":"4c0f5f2e-2b49-4c4d-9c1e-6a1b2b3c0d4e"},\
      "sender":"5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11","bytes":14}}
      """)
    XCTAssertEqual(decoded, .event(.input(session: session, sender: sender), more: true))
  }

  /// A send from no pane (a script outside Workroom) has a null sender.
  func testASendFromNoPaneHasNoSender() throws {
    let decoded = try reply(
      """
      {"revision":1,"more":true,"result":{"event":"session.input","boot":"b","revision":46,\
      "session":"c0ffee00-1111-4222-8333-44445555beef","scope":null,"sender":null,"bytes":3}}
      """)
    XCTAssertEqual(decoded, .event(.input(session: session, sender: nil), more: true))
  }

  /// A snapshot's end, a filtered stream's place and an event this build doesn't know are replies
  /// all the same, with nothing in them the app reads.
  func testEveryOtherEventIsAReplyWithNothingToRead() throws {
    for event in [
      #"{"event":"snapshot-complete","boot":"b","revision":3,"sessions":[]}"#,
      #"{"event":"place","boot":"b","revision":90}"#,
      #"{"event":"session.someday","boot":"b","revision":91}"#,
    ] {
      XCTAssertEqual(
        try reply(#"{"revision":1,"more":true,"result":\#(event)}"#), .event(nil, more: true),
        event)
    }
  }

  /// A refusal ends the stream with its error.
  func testARefusalCarriesItsKindAndMessage() throws {
    let decoded = try reply(
      #"{"revision":1,"more":false,"error":{"kind":"Busy","message":"too many subscriptions"}}"#)
    XCTAssertEqual(decoded, .refused(kind: "Busy", message: "too many subscriptions"))
  }

  func testAPayloadThatIsNoReplyThrows() {
    XCTAssertThrowsError(try reply("not json"))
    XCTAssertThrowsError(try reply(#"{"revision":1,"more":true}"#))
  }

  /// Ending a subscription names it by the stream it was asked on.
  func testTheUnsubscribeRequestNamesTheStream() throws {
    let request = try XCTUnwrap(
      JSONSerialization.jsonObject(with: TerminalInputEvent.unsubscribeRequest(stream: 42))
        as? [String: Any])
    XCTAssertEqual(request["method"] as? String, "events.unsubscribe")
    XCTAssertEqual((request["params"] as? [String: Any])?["stream"] as? Int, 42)
  }

  /// The daemon's answer to it is a reply like any other, with no event in it.
  func testTheUnsubscribeReplyIsAReplyWithNothingToRead() throws {
    XCTAssertEqual(
      try reply(#"{"revision":1,"more":false,"result":{"stream":42,"ended":true}}"#),
      .event(nil, more: false))
  }

  /// Every session's typing, creations and ends, whatever scope the daemon finds the app in, and
  /// nothing replayed.
  func testTheSubscribeRequestAsksForEverySessionsTypingAndNoReplay() throws {
    let request = try XCTUnwrap(
      JSONSerialization.jsonObject(with: TerminalInputEvent.subscribeRequest) as? [String: Any])
    XCTAssertEqual(request["method"] as? String, "events.subscribe")
    let params = try XCTUnwrap(request["params"] as? [String: Any])
    XCTAssertEqual(params["all"] as? Bool, true)
    XCTAssertEqual(
      params["types"] as? [String],
      ["session.input", "session.created", "session.ended", "session.labelled"])
    XCTAssertNil(params["since"])
  }

  /// A label given to a session (#694), the events schema's example, is its tabs' name; a cleared
  /// one is null. A snapshot's session says its label as it is, which a Mac catches up from.
  func testALabelAndASnapshotsLabelAreRead() throws {
    let id = session.uuidString.lowercased()
    for (event, expected) in [
      (
        #"{"event":"session.labelled","boot":"b","revision":46,"session":"\#(id)","scope":null,"label":"dev server"}"#,
        TerminalInputEvent.labelled(session: session, label: "dev server")
      ),
      (
        #"{"event":"session.labelled","boot":"b","revision":47,"session":"\#(id)","label":null}"#,
        .labelled(session: session, label: nil)
      ),
      (
        #"{"event":"session","boot":"b","revision":3,"session":"\#(id)","label":"tests"}"#,
        .listed(session: session, label: "tests")
      ),
      (
        #"{"event":"session","boot":"b","revision":3,"session":"\#(id)","label":null}"#,
        .listed(session: session, label: nil)
      ),
    ] {
      XCTAssertEqual(
        try reply(#"{"revision":1,"more":true,"result":\#(event)}"#),
        .event(expected, more: true), event)
    }
  }

  /// A rename sends `session.label` by the session's full id, its label a string, or null (never
  /// left out, which the daemon refuses) to clear it.
  func testTheLabelRequestNamesTheSessionByIdAndSendsNullToClear() throws {
    for label in ["web", nil] as [String?] {
      let request = try XCTUnwrap(
        JSONSerialization.jsonObject(
          with: TerminalInputEvent.labelRequest(session: session, label: label))
          as? [String: Any])
      XCTAssertEqual(request["method"] as? String, "session.label")
      let params = try XCTUnwrap(request["params"] as? [String: Any])
      XCTAssertEqual(params["target"] as? String, session.uuidString.lowercased())
      XCTAssertTrue(params.keys.contains("label"), "\(params)")
      XCTAssertEqual(params["label"] as? String, label)
      if label == nil { XCTAssertTrue(params["label"] is NSNull, "\(params)") }
    }
  }

  /// `session.label`'s reply: labelled, changed or not; refused with its kind; and a daemon
  /// without the method, which refuses it as bad input, has none.
  func testTheLabelReplyIsReadAsItsOutcome() throws {
    func outcome(_ json: String) throws -> TerminalLabelOutcome {
      try TerminalLabelOutcome.decode(reply: Data(json.utf8))
    }
    XCTAssertEqual(
      try outcome(#"{"revision":1,"more":false,"result":{"session":{},"changed":true}}"#),
      .labelled(changed: true))
    XCTAssertEqual(
      try outcome(#"{"revision":1,"more":false,"result":{"session":{},"changed":false}}"#),
      .labelled(changed: false))
    XCTAssertEqual(
      try outcome(
        #"{"revision":1,"more":false,"error":{"kind":"TargetNotFound","message":"gone"}}"#),
      .refused(kind: "TargetNotFound", message: "gone"))
    XCTAssertEqual(
      try outcome(
        #"{"revision":1,"more":false,"error":{"kind":"InvalidRequest","message":"no method"}}"#),
      .unsupported)
    XCTAssertThrowsError(try outcome("not json"))
  }

  /// A `session.created` that `workroom new` made (#693) asks the app to show it: who asked, the
  /// split, the Mac, and the session's workroom, label and run.
  func testANewSessionAsksTheAppToShowIt() throws {
    let decoded = try reply(
      """
      {"revision":1,"more":true,"result":{"event":"session.created","boot":"b","revision":47,\
      "session":"c0ffee00-1111-4222-8333-44445555beef",\
      "scope":{"kind":"workroom","id":"standalone:4C0F5F2E-2B49-4C4D-9C1E-6A1B2B3C0D4E"},\
      "label":"dev server","title":null,"run":true,"cwd":"/w","coding_agent":null,\
      "run_state":null,"exit_code":null,"clients":[],\
      "opened":{"by":"5a1e0f7e-0d6c-4c9f-9c3e-2b7f1d0a8e11","split":"down",\
      "hostname":"joels-macbook.local"}}}
      """)
    XCTAssertEqual(
      decoded,
      .event(
        .opened(
          TerminalOpenRequest(
            session: session, by: sender, split: .down, hostname: "joels-macbook.local",
            workroom: "standalone:4C0F5F2E-2B49-4C4D-9C1E-6A1B2B3C0D4E", label: "dev server",
            run: true)),
        more: true))
  }

  /// From no pane, nobody asked and no Mac shows it; a split this build doesn't know is a tab.
  func testANewSessionFromNoPaneNamesNoCallerAndNoMac() throws {
    let decoded = try reply(
      """
      {"revision":1,"more":true,"result":{"event":"session.created","boot":"b","revision":48,\
      "session":"c0ffee00-1111-4222-8333-44445555beef","scope":null,"label":null,"run":false,\
      "opened":{"by":null,"split":"diagonal","hostname":null}}}
      """)
    XCTAssertEqual(
      decoded,
      .event(
        .opened(
          TerminalOpenRequest(
            session: session, by: nil, split: nil, hostname: nil, workroom: nil, label: nil,
            run: false)),
        more: true))
  }

  /// The app's own sessions say nothing of `opened`, and a shell that exits keeps its pane: only
  /// a `session.ended` that `workroom close` caused closes one.
  func testOnlyANewOpensAndOnlyACloseCloses() throws {
    let id = session.uuidString.lowercased()
    for (event, expected) in [
      (
        #"{"event":"session.created","boot":"b","revision":4,"session":"\#(id)","opened":null}"#,
        nil
      ),
      (#"{"event":"session.created","boot":"b","revision":5,"session":"\#(id)"}"#, nil),
      (
        #"{"event":"session.ended","boot":"b","revision":6,"session":"\#(id)","closed":false}"#,
        nil
      ),
      (#"{"event":"session.ended","boot":"b","revision":7,"session":"\#(id)"}"#, nil),
      (
        #"{"event":"session.ended","boot":"b","revision":8,"session":"\#(id)","closed":true}"#,
        TerminalInputEvent.closed(session: session)
      ),
    ] {
      XCTAssertEqual(
        try reply(#"{"revision":1,"more":true,"result":\#(event)}"#),
        .event(expected, more: true), event)
    }
  }

  // MARK: workroom open (#906)

  /// An app that names its Mac asks for `file.opened` too, and says which Mac it is; one that
  /// names none asks for neither.
  func testNamingTheMacAsksForFileOpens() throws {
    let types = TerminalInputEvent.subscribedTypes(hostname: "studio")
    let request = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: TerminalInputEvent.subscribeRequest(
          types: types, hostname: "studio", app: "com.example.app"))
        as? [String: Any])
    let params = try XCTUnwrap(request["params"] as? [String: Any])
    XCTAssertEqual(params["hostname"] as? String, "studio")
    XCTAssertEqual(params["app"] as? String, "com.example.app")
    XCTAssertEqual((params["types"] as? [String])?.last, "file.opened")

    let unnamed = try XCTUnwrap(
      JSONSerialization.jsonObject(with: TerminalInputEvent.subscribeRequest) as? [String: Any])
    XCTAssertNil((unnamed["params"] as? [String: Any])?["hostname"])
    XCTAssertNil((unnamed["params"] as? [String: Any])?["app"])
    XCTAssertEqual(
      TerminalInputEvent.subscribedTypes(hostname: nil), TerminalInputEvent.subscribedTypes)
  }

  /// The design's `file.opened` example, read whole.
  func testAFileOpenIsRead() throws {
    let id = session.uuidString.lowercased()
    let event =
      #"{"event":"file.opened","boot":"b","revision":9,"request":"r1","path":"/w/app/main.rs","real":"/w/shared/main.rs","line":12,"column":4,"split":"right","wait":true,"new_file":false,"by":"\#(id)","workroom":"wr-1","hostname":"studio","app":"com.example.app"}"#
    XCTAssertEqual(
      try reply(#"{"revision":1,"more":true,"result":\#(event)}"#),
      .event(
        .fileOpened(
          FileOpenRequest(
            request: "r1", path: "/w/app/main.rs", line: 12, column: 4, split: .right, wait: true,
            newFile: false, by: session, workroom: "wr-1", hostname: "studio",
            app: "com.example.app", real: "/w/shared/main.rs")),
        more: true))
  }

  /// One from no pane, with no position: nothing but its request and path.
  func testAFileOpenFromNoPaneHasOnlyItsPath() throws {
    let event =
      #"{"event":"file.opened","boot":"b","revision":9,"request":"r2","path":"/tmp/new.txt","line":null,"column":null,"split":null,"wait":false,"new_file":true,"by":null,"workroom":null,"hostname":"studio"}"#
    XCTAssertEqual(
      try reply(#"{"revision":1,"more":true,"result":\#(event)}"#),
      .event(
        .fileOpened(
          FileOpenRequest(
            request: "r2", path: "/tmp/new.txt", line: nil, column: nil, split: nil, wait: false,
            newFile: true, by: nil, workroom: nil, hostname: "studio")),
        more: true))
  }

  /// A path that isn't absolute is no open the app can act on.
  func testAFileOpenWithARelativePathIsPassedOver() throws {
    let event = #"{"event":"file.opened","request":"r3","path":"main.rs","hostname":"studio"}"#
    XCTAssertEqual(
      try reply(#"{"revision":1,"more":true,"result":\#(event)}"#), .event(nil, more: true))
  }

  /// Each report says its state, with what that state carries.
  func testEachReportSaysItsState() throws {
    func params(_ report: FileOpenReport) throws -> [String: Any] {
      let request = try XCTUnwrap(
        JSONSerialization.jsonObject(with: report.request("r1")) as? [String: Any])
      XCTAssertEqual(request["method"] as? String, "file.report")
      return try XCTUnwrap(request["params"] as? [String: Any])
    }
    let opened = try params(.opened(workroom: "wr-1"))
    XCTAssertEqual(opened["request"] as? String, "r1")
    XCTAssertEqual(opened["state"] as? String, "opened")
    XCTAssertEqual(opened["workroom"] as? String, "wr-1")
    XCTAssertTrue(try params(.focused(workroom: nil))["workroom"] is NSNull)
    let closed = try params(.closed(saved: true))
    XCTAssertEqual(closed["state"] as? String, "closed")
    XCTAssertEqual(closed["saved"] as? Bool, true)
    let failed = try params(.failed(kind: "NoTarget", message: "nowhere"))
    XCTAssertEqual(failed["state"] as? String, "failed")
    XCTAssertEqual((failed["error"] as? [String: String])?["kind"], "NoTarget")
  }
}
