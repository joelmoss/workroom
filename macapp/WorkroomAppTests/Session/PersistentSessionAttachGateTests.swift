import Foundation
import XCTest

@testable import Workroom

/// Thrown after an `XCTFail` so the test stops without the failure reading as a skip. The source
/// file is located by `#filePath` and therefore always exists: a symbol that cannot be found is
/// the test's subject moving, not a missing dependency.
private enum GateTestError: Error {
  case symbolMissing
}

/// The one thing about `PaneSessionAttachment.launch` (once the surface view's
/// `applyPersistentSession`) that a behavioural test cannot reach: that it does **not** consult the
/// global `PersistentSessionService.isAvailable` before attaching.
///
/// **Why this is a source-parsing test.** The obvious version drives the service and asserts
/// `attachCommand(forSession:)` is non-nil while `isAvailable` is false — which is true whatever
/// the view does, so reintroducing the guard leaves it green. That was measured, not assumed:
/// putting the guard back and re-running `PersistentSessionRoutingTests` produced 3 passes. A test
/// that cannot fail for the reason it was written is worse than no test, and this repo has paid for
/// that twice already (see the commit "cover the wiring, not just the writer" and the "verify the
/// premise" rule in `macapp/AGENTS.md`).
///
/// `launch` runs without a view now, but the case the guard would break needs a session the retired
/// helper holds, its binary resolved from the app bundle, while the daemon is unhealthy, which the
/// test host cannot stage, so the call site itself is the only observable.
/// `DefaultsIsolationTests.testEveryShippedKeyDeclaresTheAppSuite` already parses source to enforce
/// a rule the type system cannot, which is the same trade: a cheap, blunt check that actually fires.
///
/// What it costs: it is sensitive to how the guard is spelled, not to what it means. A future
/// author could route the same value through a differently-named helper and slip past. It catches
/// the realistic regression — someone "restoring" the availability check — and nothing subtler.
final class PersistentSessionAttachGateTests: XCTestCase {
  /// Walks up from this file rather than reading a bundle resource: the app sources are not in the
  /// test bundle, and `#filePath` is stable across every configuration this suite runs in.
  private static var attachmentSource: String {
    get throws {
      let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Session/
        .deletingLastPathComponent()  // WorkroomAppTests/
        .deletingLastPathComponent()  // macapp/
        .appendingPathComponent("WorkroomApp/Core/Terminal/Session/PaneSessionAttachment.swift")
      return try String(contentsOf: url, encoding: .utf8)
    }
  }

  /// The body of `launch`, from its declaration to the next declaration at the same indentation.
  ///
  /// Matching `"\n  private func"` was wrong: the next declaration was not private, so the
  /// extracted "body" ran on past the end of the function it was supposed to bound. Matching any
  /// `func` at two-space indentation is what the comment always claimed.
  private static func launchBody(in source: String) throws -> String {
    guard let start = source.range(of: "\n  func launch(") else {
      XCTFail("PaneSessionAttachment.launch has been renamed; update this test deliberately")
      throw GateTestError.symbolMissing
    }
    let rest = source[start.upperBound...]
    guard
      let end = rest.range(
        of: "\n  (?:private |fileprivate |internal )?(?:static )?func ",
        options: .regularExpression)
    else { return String(rest) }
    return String(rest[rest.startIndex..<end.lowerBound])
  }

  func testTheAttachGuardDoesNotConsultGlobalAvailability() throws {
    let body = try Self.launchBody(in: Self.attachmentSource)

    // No discount for the log line, deliberately: the diff removed the only prose use, so any
    // occurrence at all is a fresh one. A future author who wants the value for diagnostics should
    // read this and decide consciously rather than have it slip back in as a condition. The code
    // asks its injected `service`; the singleton spelling is counted too.
    let uses =
      ["service.isAvailable", "PersistentSessionService.shared.isAvailable"]
      .map { body.components(separatedBy: $0).count - 1 }.reduce(0, +)

    XCTAssertEqual(
      uses, 0,
      """
      launch references PersistentSessionService.isAvailable again. That answers \
      for the backend a NEW session would go to, so an unhealthy daemon makes it false and strands \
      every session the retired Swift helper is still holding — the exact case the attach-only \
      client exists to serve. Route per session through attachCommand(forSession:) instead. \
      See docs/designs/remote-workrooms.md.
      """)
  }

  /// The complement: the attach really is routed per session, so the test above is asserting the
  /// absence of a guard from a function that still does the right thing rather than from one that
  /// has stopped attaching altogether.
  ///
  /// Scoped to the body, and matched on the FULLY QUALIFIED call. Both were wrong before: the
  /// first version searched the whole 2000-line file, and the second searched the body for
  /// `attachCommand(` — which the body's own prose comment contains, so deleting the real call left
  /// it green. That is the same discriminator the availability test already relies on: the comments
  /// write `attachCommand(forSession:)` and `PersistentSessionService.isAvailable`, the code writes
  /// `service.…`, its injected service.
  func testTheAttachGuardRoutesPerSession() throws {
    let body = try Self.launchBody(in: Self.attachmentSource)
    XCTAssertTrue(
      // `attach(forSession:)`, `attachCommand(forSession:)` saying whether it reaches the
      // session (#826).
      body.contains("service.attach("),
      "launch no longer resolves an attach command")
    XCTAssertTrue(
      body.contains("forSession: sessionID"),
      "launch no longer routes per session")
    // Without its token the pane's attach holds nothing, and its host is not reconnected for it.
    XCTAssertTrue(
      body.contains("by: token"), "launch no longer marks the pane attached")
    // Without it a restored pane's attach creates a session it lost, rather than showing it ended.
    // A tab opened to resume a conversation attaches as a restored pane too, until its session is
    // heard (#772).
    XCTAssertTrue(
      body.contains("let restored = isRestored ||") && body.contains("restored: restored"),
      "launch no longer says whether the pane was restored")
  }

  /// The other call site this commit added, and the one with the same blind spot.
  ///
  /// `HelperSessionSubstitutionTests` drives `confirmBeforeAttach` through the service and proves
  /// the rule; none of it reaches the attach. Deleting the call from `launch` leaves
  /// every one of those tests green while restoring the bug in full: a reattach to a session the
  /// v2.0.0 helper has lost, which it answers by forking a new shell and passing it off as the
  /// user's. Same "cover the wiring, not just the writer" failure this file was written for.
  ///
  /// Order is asserted too. A confirmation made AFTER the attach command is resolved is useless:
  /// the stale helper owner it is supposed to drop has already been routed to.
  func testTheAttachIsConfirmedWithTheHelperBeforeItIsRouted() throws {
    let body = try Self.launchBody(in: Self.attachmentSource)

    guard let confirm = body.range(of: "confirmBeforeAttach(") else {
      return XCTFail(
        """
        launch no longer asks the helper whether it still holds this session. The \
        shipped v2.0.0 helper CREATES a session on attach for an id it does not hold, so a cached \
        ownership answer that has outlived its session turns a reattach into a brand new shell \
        with nothing to mark it as one. See PersistentSessionService.confirmBeforeAttach.
        """)
    }

    guard let attach = body.range(of: "service.attach(") else {
      return XCTFail("launch no longer resolves an attach command")
    }
    XCTAssertTrue(
      confirm.lowerBound < attach.lowerBound,
      """
      the helper is asked whether it still holds the session AFTER the attach command has been \
      resolved, so a stale helper owner is still the one routed to. Confirm first, then route.
      """)
  }

  /// FINDING 1 from the adversarial pass. The availability gate is asked at TWO layers, and pinning
  /// only the view left the other one unpinned — which is the same defect one level up.
  ///
  /// Every test in `TerminalPersistentSessionPolicyTests` calls `usesPersistentSession` directly
  /// with literal arguments, so changing the CALLER to `hasExistingSession: false` restores the
  /// original bug — an unhealthy daemon strands every helper-held terminal — with all of them still
  /// green. The argument-passing half is what this commit added, and it needs its own pin.
  func testAssignedSessionIDReportsWhetherTheSessionAlreadyExists() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("WorkroomApp/Core/Terminal/TerminalPanes.swift")
    let source = try String(contentsOf: url, encoding: .utf8)

    guard let start = source.range(of: "private func assignedSessionID") else {
      XCTFail("assignedSessionID has been renamed; update this test deliberately")
      throw GateTestError.symbolMissing
    }
    let rest = source[start.upperBound...]
    let body =
      rest.range(
        of: "\n  (?:private |fileprivate |internal )?(?:static )?func ",
        options: .regularExpression
      ).map { String(rest[rest.startIndex..<$0.lowerBound]) } ?? String(rest)

    XCTAssertTrue(
      body.contains("hasExistingSession: persisted != nil"),
      """
      assignedSessionID no longer tells the policy whether the pane already has a session. Passing \
      a constant there re-strands every session the retired Swift helper holds whenever the daemon \
      is unhealthy, and TerminalPersistentSessionPolicyTests cannot see it: those tests call the \
      policy directly with literals, so they stay green. See docs/designs/remote-workrooms.md.
      """)
  }
}
