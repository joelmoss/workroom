import Foundation
import WorkroomDomain
import XCTest

/// `workroom daemon restart --json`'s envelopes as the app reads them: the success payload, which
/// the CLI flattens into the envelope, and the `SessionsWouldEnd` refusal with its `details`.
final class DaemonRestartEnvelopeTests: XCTestCase {
  private func data(_ json: String) -> Data { Data(json.utf8) }

  func testASuccessReadsItsOutcomeAndBothPids() throws {
    let report = try JSONDecoder().decode(
      DaemonRestartReport.self,
      from: data(
        #"{"cli_version":"1","command":"daemon restart","ok":true,"outcome":"kept_sessions","#
          + #""pid":42,"previous_pid":41,"schema_version":1}"#))
    XCTAssertEqual(report, DaemonRestartReport(outcome: .keptSessions, pid: 42, previousPID: 41))
  }

  func testASuccessWithNoPreviousDaemonAndItsPayloadUnderData() throws {
    let report = try JSONDecoder().decode(
      DaemonRestartReport.self,
      from: data(#"{"ok":true,"data":{"outcome":"started","pid":7},"schema_version":1}"#))
    XCTAssertEqual(report, DaemonRestartReport(outcome: .started, pid: 7, previousPID: nil))
  }

  func testSessionsWouldEndCarriesItsDetails() throws {
    let envelope = try JSONDecoder().decode(
      Envelope.self,
      from: data(
        #"{"error":{"kind":"SessionsWouldEnd","message":"The daemon can't keep its terminals.","#
          + #""details":{"reason":"repository_busy","detail":"git status is running","pid":9}},"#
          + #""ok":false,"schema_version":1}"#))
    let error = try XCTUnwrap(WorkroomCLIError(envelope: envelope))
    XCTAssertEqual(error.kind, "SessionsWouldEnd")
    XCTAssertEqual(error.errorDescription, "The daemon can't keep its terminals.")
    guard case .sessionsWouldEnd(let why, _) = error else {
      return XCTFail("expected sessionsWouldEnd, got \(error)")
    }
    XCTAssertEqual(
      why, SessionsWouldEnd(reason: .repositoryBusy, detail: "git status is running", pid: 9))
  }

  /// A `details` of another shape, as a terminal API error's, never costs the envelope: the
  /// refusal is still one, read as `failed`'s.
  func testUnreadableDetailsStillMakeASessionsWouldEnd() throws {
    let envelope = try JSONDecoder().decode(
      Envelope.self,
      from: data(
        #"{"error":{"kind":"SessionsWouldEnd","message":"No.","details":[1,2]},"ok":false}"#))
    guard case .sessionsWouldEnd(let why, _) = try XCTUnwrap(WorkroomCLIError(envelope: envelope))
    else { return XCTFail("expected sessionsWouldEnd") }
    XCTAssertEqual(why.reason, .failed)
    XCTAssertEqual(why.detail, "No.")
  }

  /// Every reason the CLI names reads as its case and back; one this build doesn't know is kept
  /// by name as `other`, and still makes the refusal.
  func testEachReasonReadsAsItsCaseAndAnUnknownOneAsOther() throws {
    let known: [(String, SessionsWouldEnd.Reason)] = [
      ("repository_busy", .repositoryBusy), ("filesystem_stuck", .filesystemStuck),
      ("sessions_busy", .sessionsBusy), ("hand_off_in_progress", .handOffInProgress),
      ("predates_hand_off", .predatesHandOff), ("unresponsive", .unresponsive),
      ("failed", .failed), ("cosmic_rays", .other("cosmic_rays")),
    ]
    for (name, reason) in known {
      let why = try JSONDecoder().decode(
        SessionsWouldEnd.self, from: data(#"{"reason":"\#(name)","detail":"d","pid":null}"#))
      XCTAssertEqual(why.reason, reason, name)
      XCTAssertEqual(reason.rawValue, name)
      let again = try JSONDecoder().decode(
        SessionsWouldEnd.self, from: try JSONEncoder().encode(why))
      XCTAssertEqual(again, why, "\(name) round-trips")
    }
  }

  /// Another kind's `details` is not read as a `SessionsWouldEnd`, and the kind maps as before.
  func testAnotherKindIsUnchanged() throws {
    let envelope = try JSONDecoder().decode(
      Envelope.self,
      from: data(
        #"{"error":{"kind":"DaemonUnavailable","message":"Nothing answers.","#
          + #""details":{"exit_code":3}},"ok":false}"#))
    let error = try XCTUnwrap(WorkroomCLIError(envelope: envelope))
    XCTAssertEqual(error.kind, "DaemonUnavailable")
    XCTAssertEqual(error.errorDescription, "Nothing answers.")
  }
}
