import Foundation
import XCTest

@testable import Workroom

final class CodexBarDashboardTests: XCTestCase {
  /// Synthetic dashboard-v1 output with saved Codex and claude-swap rows. The default Codex
  /// reading differs from both managed accounts, which have the same display label.
  func testMixedSnapshotKeepsEachReadingAndFailureWithItsOwnIdentity() throws {
    let file = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "CodexBarDashboardV1", withExtension: "json"))
    let snapshot = try CodexBarDashboard.decode(Data(contentsOf: file))
    XCTAssertEqual(snapshot.host.usageBarsShowUsed, false)
    XCTAssertEqual(snapshot.staleAfterSeconds, 180)
    XCTAssertEqual(snapshot.providers.map(\.id), ["codex", "claude", "other"])
    let codex = try XCTUnwrap(snapshot.providers.first)
    XCTAssertEqual(codex.windows.first?.usedPercent, 28)
    let accounts = try XCTUnwrap(codex.accounts)
    XCTAssertEqual(accounts.count, 2)
    let work = try XCTUnwrap(accounts.first)
    XCTAssertNotEqual(work.id, accounts.last?.id)
    XCTAssertEqual(work.identity?.plan, "Business")
    XCTAssertNil(work.identity?.accountEmail)
    XCTAssertEqual(work.updatedAt, snapshot.generatedAt.addingTimeInterval(-299.5))
    XCTAssertEqual(work.windows.first?.remainingPercent, 60.5)
    XCTAssertEqual(work.pace?.secondary?.summary, "On pace")
    let extra = try XCTUnwrap(work.windows.last)
    XCTAssertEqual(extra.kind, "extra-limit")
    XCTAssertEqual(extra.idle, true)
    XCTAssertNil(extra.usedPercent)
    XCTAssertEqual(extra.resetAt, snapshot.generatedAt.addingTimeInterval(7200))
    XCTAssertNil(accounts.last?.updatedAt)
    XCTAssertEqual(accounts.last?.error, "No saved reading")

    let claude = try XCTUnwrap(snapshot.providers.first { $0.id == "claude" })
    XCTAssertEqual(claude.accountsError, "Account list incomplete")
    XCTAssertEqual(claude.accounts?.first?.id, "claude-swap:2")
    XCTAssertEqual(claude.accounts?.first?.windows.first?.usedPercent, 0)
    XCTAssertEqual(snapshot.providers.last?.error?.message, "Offline")
  }

  func testAllErrorSnapshotDistinguishesMissingInventoryFromAnEmptyList() throws {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","staleAfterSeconds":180,
       "host":{"refreshIntervalSeconds":0},"providers":[
        {"id":"claude","name":"Claude","enabled":true,"source":"unknown","display":{"sortKey":1},
         "windows":[],"accountsError":"Adapter unavailable"},
        {"id":"other","name":"Other","enabled":true,"source":"unknown","display":{"sortKey":2},
         "windows":[],"accounts":[],"error":{"code":2,"message":"Unavailable"}}
       ]}
      """
    let snapshot = try CodexBarDashboard.decode(Data(json.utf8))
    XCTAssertNil(snapshot.host.usageBarsShowUsed)
    XCTAssertNil(snapshot.providers.first?.accounts)
    XCTAssertEqual(snapshot.providers.last?.accounts?.count, 0)
    XCTAssertEqual(snapshot.providers.last?.error?.code, 2)
  }

  func testRejectsUnknownSchemaBeforeInterpretingItsFieldsAndRejectsBrokenOutput() {
    XCTAssertThrowsError(try CodexBarDashboard.decode(Data(#"{"schemaVersion":2}"#.utf8))) {
      XCTAssertEqual($0 as? CodexBarDashboard.Failure, .unsupportedSchema(2))
    }
    for json in ["not JSON", "{}", #"{"schemaVersion":1,"providers":[]}"#] {
      XCTAssertThrowsError(try CodexBarDashboard.decode(Data(json.utf8)))
    }
  }
}
