import SwiftUI
import XCTest

@testable import Workroom

final class DashboardReadingTests: XCTestCase {
  /// The creation checklist takes focus as it is inserted into the window's `NavigationSplitView`,
  /// and SwiftUI then reads the footer meters' focus bindings as true: every meter drew a ring.
  @MainActor
  func testAMeterDrawsNoFocusRingWhileAPaneInTheSplitViewHasFocus() throws {
    let footer = try inventory([account("a", used: 10), account("b", used: 20)])
    let group = try XCTUnwrap(footer.groups.first)
    let monitor = CodingAgentUsageMonitor(startAutomatically: false)
    let model = LatePaneModel()
    let meters = HStack(spacing: 20) {
      ForEach(group.entries) { entry in
        DashboardMeter(
          group: group, entry: entry,
          presentation: DashboardMeterPresentation(now: .now, showUsed: true, loading: false),
          width: 44)
      }
    }
    let content = VStack(spacing: 0) {
      NavigationSplitView(columnVisibility: .constant(.detailOnly)) {
        EmptyView()
      } detail: {
        LatePane(model: model)
      }
      meters.frame(maxWidth: .infinity).frame(height: 40)
    }
    let hosting = NSHostingView(rootView: content.environmentObject(monitor).themeTokensRoot())
    hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
    let window = NSWindow(
      contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = hosting
    showTestWindow(window, makeKey: true)
    defer { window.close() }

    func meterPixels() throws -> Data {
      RunLoop.main.run(until: Date().addingTimeInterval(0.6))
      hosting.layoutSubtreeIfNeeded()
      let strip = NSRect(
        x: 0, y: hosting.isFlipped ? hosting.bounds.height - 40 : 0,
        width: hosting.bounds.width, height: 40)
      let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: strip))
      hosting.cacheDisplay(in: strip, to: rep)
      return try XCTUnwrap(rep.tiffRepresentation)
    }
    _ = try meterPixels()
    model.shown = true
    let paneFocused = try meterPixels()
    XCTAssertFalse(window.firstResponder === window, "the pane didn't take focus")
    window.makeFirstResponder(nil)
    XCTAssertEqual(
      paneFocused, try meterPixels(), "a meter draws a focus ring the keyboard isn't on")
  }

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

  private func inventory(
    _ accounts: [String], provider: String = "codex", otherFirst: Bool = false,
    showUsed: Bool = true, accountsError: String = "null"
  ) throws -> DashboardFooter {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:30:00Z",
       "host":{"usageBarsShowUsed":\(showUsed)},"providers":[
        {"id":"\(provider)","name":"Agent","enabled":true,"display":{"sortKey":1},
         "windows":[{"kind":"session","usedPercent":17}],"accountsError":\(accountsError),
         "accounts":[\(accounts.joined(separator: ","))]},
        {"id":"other","name":"Other","enabled":true,"display":{"sortKey":\(otherFirst ? 0 : 2)},
         "windows":[{"kind":"daily","usedPercent":7}]}]}
      """
    return DashboardFooter(try CodexBarDashboard.decode(Data(json.utf8)))
  }

  private func account(_ id: String, used: Int, minute: String = "00") -> String {
    """
    {"id":"\(id)","active":false,"updatedAt":"2026-07-16T12:\(minute):00Z",
     "windows":[{"kind":"weekly","usedPercent":\(used)}]}
    """
  }

  func testFullInventoryFollowsCurrentProviderAndAccountOrderWithStableNumbers() throws {
    let a = account("a", used: 10)
    let b = account("b", used: 20)
    let previous = try inventory([a, b])
    let stable = Set(previous.groups.flatMap(\.entries).map(\.id))
    var next = try inventory([account("new", used: 30), b, a], otherFirst: true)
    next.retainReadings(from: previous, scope: .all, failed: false, stableIDs: stable)
    XCTAssertFalse(next.partial)
    XCTAssertEqual(next.groups.map(\.id), ["other", "codex"])
    let entries = try XCTUnwrap(next.groups.last?.entries)
    XCTAssertEqual(entries.map(\.id.account), ["new", "b", "a"])
    XCTAssertEqual(entries.map(\.number), [3, 2, 1])
  }

  func testRestoreOrderKeepsAmbientAccountFirstAfterRefreshingClaudeSwapAccounts() throws {
    let id = "claude-swap:1"
    let previous = try inventory([account(id, used: 22)], provider: "claude")
    var preferences = DashboardWindowPreferences()
    preferences.orderAccounts(previous.groups[0].entries.reversed())
    var next = try inventory([account(id, used: 35, minute: "10")], provider: "claude")
    next.retainReadings(from: previous, scope: .all, failed: false, stableIDs: [])
    preferences.restoreOrder()
    XCTAssertEqual(preferences.window(next).groups[0].entries.map(\.id.account), [nil, id])
  }

  func testPartialAndFilteredInventoriesKeepOrderAndOnlyDimMissingInScopeRows() throws {
    let a = account("a", used: 10)
    let b = account("b", used: 20)
    let c = account("c", used: 30)
    let previous = try inventory([a, b, c])
    let stable = Set(previous.groups.flatMap(\.entries).map(\.id))
    let cases: [(DashboardSource.Scope, [String], Bool)] = [
      (.all, [b, a], true),
      (.all, [b, a, c, "null"], false),
      (.provider("codex"), [b, a, c], false),
      (.provider("other"), [b, a], false),
    ]
    for (scope, rows, missing) in cases {
      var next = try inventory(
        rows, otherFirst: true, accountsError: missing ? "\"Timed out\"" : "null")
      next.retainReadings(from: previous, scope: scope, failed: false, stableIDs: stable)
      XCTAssertEqual(next.groups.map(\.id), ["codex", "other"])
      let entries = try XCTUnwrap(next.groups.first?.entries)
      XCTAssertEqual(entries.map(\.id.account), ["a", "b", "c"])
      XCTAssertEqual(entries.map(\.failed), [false, false, missing])
    }
  }

  func testOlderCacheKeepsNewerReadingOnlyForSameStableAccount() throws {
    let previous = try inventory([
      account("a", used: 25, minute: "10"), account("b", used: 50, minute: "10"),
    ])
    let first = try XCTUnwrap(previous.groups.first?.entries.first)
    var next = try inventory(
      [account("b", used: 3), account("a", used: 4)], showUsed: false)
    next.retainReadings(from: previous, scope: .all, failed: false, stableIDs: [first.id])
    let now = try XCTUnwrap(first.measuredAt)
    let entries = try XCTUnwrap(next.groups.first?.entries)
    XCTAssertEqual(entries.map(\.id.account), ["b", "a"])
    XCTAssertEqual(entries.map { $0.windows.first?.percentage(at: now) }, [97, 75])
    XCTAssertEqual(entries.last?.snapshotID, first.snapshotID)
    XCTAssertFalse(next.partial)
  }

  func testOlderReadingCannotClearFailureButNewerReadingRecovers() throws {
    let previous = try inventory([account("a", used: 25, minute: "10")])
    let first = try XCTUnwrap(previous.groups.first?.entries.first)
    var failed = previous
    failed.retainReadings(
      from: previous, scope: .entry(first.id), failed: true, stableIDs: [first.id])
    var older = try inventory([account("a", used: 5)])
    older.retainReadings(from: failed, scope: .all, failed: false, stableIDs: [first.id])
    XCTAssertEqual(older.groups.first?.entries.first?.failed, true)
    XCTAssertEqual(older.groups.first?.entries.first?.measuredAt, first.measuredAt)
    var newer = try inventory([account("a", used: 40, minute: "20")])
    newer.retainReadings(from: older, scope: .all, failed: false, stableIDs: [first.id])
    XCTAssertFalse(newer.partial)
    let now = try XCTUnwrap(newer.groups.first?.entries.first?.measuredAt)
    XCTAssertEqual(newer.groups.first?.entries.first?.windows.first?.percentage(at: now), 40)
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

  func testOnlyClaudeSwapReadingsCanBeOlderThanTheDashboardRefreshInterval() throws {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:07:20Z","staleAfterSeconds":180,
       "host":{"refreshIntervalSeconds":0},"providers":[
        {"id":"claude","name":"Claude","enabled":true,"accounts":[
          {"id":"claude-swap:1","active":false,"updatedAt":"2026-07-16T12:00:00Z",
           "windows":[{"kind":"weekly","usedPercent":44}]},
          {"id":"claude-swap:2","active":true,"updatedAt":"2026-07-16T12:00:00Z",
           "error":"offline","windows":[{"kind":"weekly","usedPercent":10}]}]},
        {"id":"codex","name":"Codex","enabled":true,"accounts":[
          {"id":"codex-managed:1","active":true,"updatedAt":"2026-07-16T12:00:00Z",
           "windows":[{"kind":"weekly","usedPercent":7}]}]}]}
      """
    let snapshot = try CodexBarDashboard.decode(Data(json.utf8))
    let now = snapshot.generatedAt
    let entries = DashboardFooter(snapshot).groups.flatMap(\.entries)
    XCTAssertEqual(entries.count, 3)
    for reading in entries {
      XCTAssertEqual(reading.measuredAt, now.addingTimeInterval(-440))
      if reading.id.account == "claude-swap:1" {
        XCTAssertNil(reading.warning(at: now))
        XCTAssertFalse(reading.dimmed(at: now.addingTimeInterval(5 * 60)))
        XCTAssertNotNil(reading.warning(at: now.addingTimeInterval(10 * 60)))
      } else {
        XCTAssertNotNil(reading.warning(at: now))
        XCTAssertTrue(reading.dimmed(at: now))
      }
    }
  }

  func testAgeUsesMeasurementAndLiveIntervalEvenWhenSnapshotsArriveEveryMinute() throws {
    let reading = try entry()
    let start = try XCTUnwrap(CodingAgentUsageDecoding.parseISO8601("2026-07-16T12:00:00Z"))
    XCTAssertEqual(reading.freshness(at: start.addingTimeInterval(359)), .current)
    XCTAssertEqual(reading.freshness(at: start.addingTimeInterval(360)), .stale)
    XCTAssertNil(try entry(threshold: "90").warning(at: start.addingTimeInterval(180)))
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
           "identity":{"accountEmail":"owner@example.org","plan":"Business"},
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
    XCTAssertEqual(first.source, "oauth")
    XCTAssertNil(entries.last?.source)
    XCTAssertEqual(first.providerWarning, "Usage by model is unavailable.")
    XCTAssertEqual(first.windows.first?.paceSummary, "On pace")
    XCTAssertEqual(entries.last?.email, "redacted@example.org")
  }
}

@Observable private final class LatePaneModel {
  var shown = false
}

private struct LatePane: View {
  let model: LatePaneModel

  var body: some View {
    if model.shown { FocusTakingPane() } else { Text("Empty") }
  }
}

/// Takes focus as it appears, as the creation checklist does.
private struct FocusTakingPane: View {
  @FocusState private var focused: Bool

  var body: some View {
    Text("Pane").focusable().focusEffectDisabled().focused($focused).onAppear { focused = true }
  }
}
