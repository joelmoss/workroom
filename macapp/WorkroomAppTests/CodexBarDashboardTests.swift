import Foundation
import XCTest

@testable import Workroom

final class CodexBarDashboardTests: XCTestCase {
  private func snapshot(_ providers: String) throws -> CodexBarDashboard {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","staleAfterSeconds":180,
       "host":{"refreshIntervalSeconds":0},"providers":\(providers)}
      """
    return try CodexBarDashboard.decode(Data(json.utf8))
  }

  func testMalformedProviderDoesNotHideHealthyProvidersOrUnfamiliarErrors() throws {
    let result = try snapshot(
      """
      [{"id":"first","name":"First","enabled":true,"windows":[],"error":{"message":"Offline"}},
       null, {"id":7}, {"id":"other","name":"Other","enabled":true,"error":"Failed","windows":[]},
       {"id":"last","name":"Last","enabled":true,"windows":[{"kind":"weekly","usedPercent":42}]}]
      """)
    XCTAssertEqual(result.providers.map(\.id), ["first", "other", "last"])
    XCTAssertTrue(result.hasMalformedProviders)
    XCTAssertEqual(result.providers.first?.error?.message, "Offline")
    XCTAssertNotNil(result.providers.first { $0.id == "other" }?.error)
    XCTAssertEqual(result.providers.last?.windows.first?.usedPercent, 42)
    XCTAssertThrowsError(try snapshot("{}"))
  }

  func testMalformedAccountsDoNotEraseSiblingsOrReportAnEmptyInventory() throws {
    let result = try snapshot(
      """
      [{"id":"codex","name":"Codex","enabled":true,"source":"oauth","display":{"sortKey":0},
        "windows":[],"accounts":[
        {"id":"a","label":"A","active":true,"windows":[]},
        {"id":12}, null, {"id":"b","label":"B","active":false,"windows":[]}]},
       {"id":"bad","name":"Bad","enabled":true,"windows":[],"accounts":[false]},
       {"id":"broken","name":"Broken","enabled":true,"windows":[],"accounts":{}},
       {"id":"failed","name":"Failed","enabled":true,"windows":[],"accounts":[],
        "accountsError":"Timed out"},
       {"id":"empty","name":"Empty","enabled":true,"windows":[],"accounts":[]}]
      """)
    XCTAssertEqual(result.providers.map(\.id), ["codex", "bad", "broken", "failed", "empty"])
    let codex = try XCTUnwrap(result.providers.first)
    XCTAssertEqual(codex.accounts?.map(\.id), ["a", "b"])
    for provider in result.providers.dropLast() {
      guard case .partial = provider.inventory else {
        return XCTFail("Incomplete inventory for \(provider.id) was not flagged")
      }
    }
    for provider in result.providers.dropFirst().dropLast() {
      XCTAssertNil(provider.accounts)
    }
    guard case .reported = result.providers.last?.inventory else {
      return XCTFail("Expected a successfully reported empty inventory")
    }
    XCTAssertEqual(result.providers.last?.accounts?.count, 0)
    XCTAssertNil(result.providers.last?.accountsError)
  }

  func testMalformedWindowsLeaveOtherQuotasAndAccountIDsIntact() throws {
    let result = try snapshot(
      """
      [{"id":"codex","name":"Codex","enabled":true,"source":"oauth","display":{"sortKey":0},
        "windows":[{"kind":"session","label":"Session","usedPercent":"bad"},
                   {"kind":"weekly","label":"Weekly","usedPercent":20}],
        "accounts":[{"id":"a","label":"A","active":true,"windows":[
          {"kind":"session","usedPercent":0},null,{"kind":"weekly","resetAt":"bad"},
          {"kind":"extra","usedPercent":72}]},
          {"id":"b","label":"B","active":false,"windows":[{}]}]}]
      """)
    let provider = try XCTUnwrap(result.providers.first)
    XCTAssertEqual(provider.windows.map(\.kind), ["weekly"])
    let accounts = try XCTUnwrap(provider.accounts)
    XCTAssertEqual(accounts.map(\.id), ["a", "b"])
    XCTAssertEqual(accounts.first?.windows.compactMap(\.usedPercent), [0, 72])
    XCTAssertEqual(accounts.last?.windows.count, 0)
  }

  func testMissingTimingHintsAndWindowsPreserveErrorsAndUsableAccountQuotas() throws {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z",
       "host":{"refreshIntervalSeconds":null,"usageBarsShowUsed":"yes"},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"error":{"message":"Offline"},
         "accounts":[{"id":"a","active":true,"label":null,"updatedAt":"invalid",
                      "identity":"redacted","pace":{"secondary":{"summary":null}},
                      "windows":[{"kind":"session","usedPercent":39,"label":3,
                                  "resetAt":"invalid","idle":"unknown"}]},
                     {"id":"b","active":false,"label":"Work","error":"Unavailable"}]}]}
      """
    let result = try CodexBarDashboard.decode(Data(json.utf8))
    XCTAssertNil(result.staleAfterSeconds)
    XCTAssertNil(result.host.refreshIntervalSeconds)
    XCTAssertNil(result.host.usageBarsShowUsed)
    let provider = try XCTUnwrap(result.providers.first)
    XCTAssertTrue(provider.windows.isEmpty)
    XCTAssertEqual(provider.error?.message, "Offline")
    let accounts = try XCTUnwrap(provider.accounts)
    XCTAssertEqual(accounts.map(\.id), ["a", "b"])
    XCTAssertNil(accounts.first?.updatedAt)
    XCTAssertEqual(accounts.first?.windows.first?.usedPercent, 39)
    XCTAssertNil(accounts.first?.windows.first?.resetAt)
    XCTAssertEqual(accounts.last?.error, "Unavailable")
    XCTAssertEqual(accounts.last?.windows.count, 0)
  }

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
    guard case .partial(let retained) = claude.inventory else {
      return XCTFail("An incomplete list with usable rows cannot establish removal")
    }
    XCTAssertEqual(retained.map(\.id), ["claude-swap:2"])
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
    guard case .unavailable = snapshot.providers.first?.inventory else {
      return XCTFail("A missing inventory must not imply account removal")
    }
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
