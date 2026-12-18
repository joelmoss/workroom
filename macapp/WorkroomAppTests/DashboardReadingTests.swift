import SwiftUI
import XCTest

@testable import Workroom

final class DashboardReadingTests: XCTestCase {
  @MainActor
  func testPopoverFitsTheReadingBeforePresentation() throws {
    func height(_ entry: DashboardFooter.Entry) -> CGFloat {
      let details = DashboardAccountDetails(
        name: "Codex", entry: entry, showUsed: true, loading: false,
        actions: DashboardDetailActions())
      return NSHostingView(rootView: details.themeTokensRoot()).fittingSize.height
    }
    var reading = try entry()
    let short = height(reading)
    reading.windows += reading.windows
    let medium = height(reading)
    reading.windows += reading.windows
    let long = height(reading)
    XCTAssertLessThan(short, medium, "Use the actual reading height on the first layout")
    XCTAssertLessThan(medium, long)
    reading.windows += reading.windows
    XCTAssertEqual(height(reading), long, "Long readings scroll inside a capped popover")
  }

  func testOverflowCountsAccountsAndKeepsTheSplitProviderInOrder() throws {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"accounts":[
          {"id":"one","active":false,"windows":[{"kind":"session","usedPercent":3}]},
          {"id":"two","active":true,"windows":[{"kind":"session","usedPercent":99}]},
          {"id":"three","active":false,"windows":[],"error":"offline"}]},
        {"id":"other","name":"Other","enabled":true,"windows":[{"kind":"daily","usedPercent":7}]}
      ]}
      """
    let footer = DashboardFooter(try CodexBarDashboard.decode(Data(json.utf8)))
    let narrow = footer.layout(showing: 1)
    XCTAssertEqual(narrow.inline.map(\.id), ["codex"])
    XCTAssertEqual(narrow.inline.first?.entries.map(\.shortLabel), ["Acct 1"])
    XCTAssertEqual(narrow.overflowCount, 3)
    XCTAssertEqual(narrow.overflow.map(\.id), ["codex", "other"])
    XCTAssertEqual(narrow.overflow.first?.entries.map(\.label), ["Account 2", "Account 3"])
    let wide = footer.layout(showing: 4)
    XCTAssertEqual(wide.inline.map(\.id), ["codex", "other"])
    XCTAssertEqual(wide.inline.first?.entries.map(\.shortLabel), ["Acct 1", "Acct 2", "Acct 3"])
    XCTAssertEqual(wide.overflowCount, 0)
    XCTAssertEqual(footer.layout(showing: 0).overflow.map(\.id), ["codex", "other"])
  }

  private func entry(
    time: String = "\"2026-07-16T12:00:00Z\"", threshold: String = "null",
    error: String = "null"
  ) throws -> DashboardFooter.Entry {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-17T12:00:00Z","staleAfterSeconds":\(threshold),
       "host":{"refreshIntervalSeconds":60},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"updatedAt":"2026-07-17T12:00:00Z",
         "accounts":[{"id":"one","active":true,"updatedAt":\(time),"error":\(error),
          "windows":[{"kind":"session","usedPercent":0,"resetAt":"2026-07-16T13:00:00Z"},
                     {"kind":"weekly","usedPercent":44,"resetAt":"2026-07-20T12:00:00Z"},
                     {"kind":"daily","usedPercent":null}]}]}]}
      """
    let footer = DashboardFooter(try CodexBarDashboard.decode(Data(json.utf8)))
    return try XCTUnwrap(footer.groups.first?.entries.first)
  }

  func testOnlyTheElapsedWindowLosesItsReading() throws {
    let windows = try entry().windows
    let reset = try XCTUnwrap(CodingAgentUsageDecoding.parseISO8601("2026-07-16T13:00:00Z"))
    XCTAssertEqual(windows.map { $0.percentage(at: reset.addingTimeInterval(-1)) }, [0, 44, nil])
    XCTAssertEqual(windows.map { $0.percentage(at: reset) }, [nil, 44, nil])
  }

  func testAgeUsesMeasurementAndLiveIntervalEvenWhenSnapshotsArriveEveryMinute() throws {
    let reading = try entry()
    let start = try XCTUnwrap(CodingAgentUsageDecoding.parseISO8601("2026-07-16T12:00:00Z"))
    XCTAssertEqual(reading.freshness(at: start.addingTimeInterval(359)), .current)
    XCTAssertEqual(reading.freshness(at: start.addingTimeInterval(360)), .stale)
    XCTAssertEqual(try entry(threshold: "90").freshness(at: start.addingTimeInterval(90)), .stale)
    XCTAssertEqual(try entry(time: "null").freshness(at: start), .unverified)
    XCTAssertEqual(reading.freshness(at: start.addingTimeInterval(-1)), .unverified)
    let cutoff = start.addingTimeInterval(86400)
    let weekly = try XCTUnwrap(reading.windows.dropFirst().first)
    XCTAssertEqual(weekly.percentage(at: cutoff.addingTimeInterval(-1)), 44)
    XCTAssertEqual(weekly.percentage(at: cutoff), nil)
    XCTAssertEqual(reading.freshness(at: cutoff), .expired)
    XCTAssertEqual(reading.measuredAt, start)
  }

  func testFailureWithSavedWindowsDimsThemUntilANewSuccessfulReading() throws {
    let now = try XCTUnwrap(CodingAgentUsageDecoding.parseISO8601("2026-07-16T12:01:00Z"))
    let saved = try entry(error: "\"private@example.org\"")
    XCTAssertEqual(saved.dimmed(at: now), true)
    XCTAssertEqual(saved.windows.first?.percentage(at: now), 0)
    XCTAssertEqual(
      saved.warning(at: now), "Latest reading unavailable. Check this account in CodexBar.")
    let fresh = try entry(time: "\"2026-07-16T12:01:00Z\"")
    XCTAssertEqual(fresh.dimmed(at: now), false)
    XCTAssertEqual(fresh.warning(at: now), nil)
    XCTAssertEqual(fresh.dimmed(at: now.addingTimeInterval(360)), true)
  }

  func testDetailsKeepRedactedIdentityAndPaceWithTheirOwnAccountAndWindow() throws {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"source":"oauth",
         "warnings":["model-breakdown-unavailable"],"accounts":[
          {"id":"codex-managed:1","active":true,"label":"Private",
           "identity":{"accountEmail":"redacted@example.org","plan":"Business"},
           "windows":[{"kind":"weekly","usedPercent":21}],
           "pace":{"secondary":{"summary":"On pace"}}},
          {"id":"codex-managed:2","active":false,"identity":{"accountEmail":"private@example.org"},
           "windows":[]}]}]}
      """
    let footer = DashboardFooter(try CodexBarDashboard.decode(Data(json.utf8)))
    let entries = try XCTUnwrap(footer.groups.first?.entries)
    let first = try XCTUnwrap(entries.first)
    XCTAssertEqual(first.email, "redacted@example.org")
    XCTAssertEqual(first.plan, "Business")
    XCTAssertEqual(first.source, "Saved Codex account")
    XCTAssertEqual(first.providerWarning, "Usage by model is unavailable.")
    XCTAssertEqual(first.windows.first?.paceSummary, "On pace")
    XCTAssertEqual(entries.last?.email, nil)
  }
}
