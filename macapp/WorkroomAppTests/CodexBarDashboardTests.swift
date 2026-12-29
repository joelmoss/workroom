import Foundation
import Synchronization
import WorkroomSystem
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

  private func installation(_ version: String) throws -> CodexBarInstallation {
    CodexBarInstallation(
      executable: URL(fileURLWithPath: "/fake/\(UUID().uuidString)/codexbar"), source: .selected,
      version: try XCTUnwrap(SemanticVersion(version)))
  }

  /// Full `--all-accounts` output as the pinned upstream builder shapes it: emails as labels, raw
  /// account errors, and an expired and a missing login beside a healthy sibling.
  static let expandedFixture = """
    {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","staleAfterSeconds":180,
     "host":{"codexBarVersion":"0.88.0","refreshIntervalSeconds":0,"usageBarsShowUsed":false},
     "providers":[{"id":"codex","name":"Codex","enabled":true,"source":"oauth",
      "display":{"sortKey":0},"identity":{"accountEmail":"owner@example.org"},
      "windows":[{"kind":"session","usedPercent":12}],
      "error":null,"updatedAt":"2026-07-16T11:59:00Z","accountsError":"Account list incomplete",
      "accounts":[
       {"id":"codex:a","label":"owner@example.org","active":true,
        "identity":{"accountEmail":"owner@example.org"},
        "windows":[{"kind":"session","usedPercent":12},{"kind":"weekly","usedPercent":40}],
        "updatedAt":"2026-07-16T11:59:00Z"},
       {"id":"codex:b","label":"owner@example.net — Work","active":false,"identity":null,
        "windows":[],"error":"Token expired for owner@example.net"},
       {"id":"codex:c","label":"owner@example.com","active":false,"windows":[],
        "error":"No login for owner@example.com"}]}]}
    """

  func testCapableBuildCollectsEveryAccountAndKeepsEmailsAndErrorsOutOfTheFooter()
    async throws
  {
    let runner = DashboardRunner(help: "codexbar dashboard [--no-cost] [--all-accounts]")
    let collected = await CodexBarDashboard.collect(
      installation: try installation("0.88.0"), runner: runner,
      capabilities: CodexBarDashboard.Capabilities(), home: "/tmp")
    let snapshot = try XCTUnwrap(collected)
    XCTAssertEqual(
      runner.calls.last, ["dashboard", "--no-cost", "--identity", "full", "--all-accounts"])
    let codex = try XCTUnwrap(snapshot.providers.first)
    guard case .partial(let accounts) = codex.inventory else {
      return XCTFail("An incomplete expanded list must not establish removal")
    }
    XCTAssertEqual(accounts.map(\.id), ["codex:a", "codex:b", "codex:c"])
    XCTAssertEqual(accounts.first?.windows.compactMap(\.usedPercent), [12, 40])
    XCTAssertNil(accounts.first?.error)
    XCTAssertTrue(accounts.dropFirst().allSatisfy { $0.error != nil && $0.windows.isEmpty })
    let footer = DashboardFooter(snapshot)
    XCTAssertEqual(footer.groups.first?.entries.map(\.failed), [false, true, true])
    // Reflection reaches private and nested values too.
    var dumped = ""
    dump(footer, to: &dumped)
    XCTAssertTrue(dumped.contains("redacted@example.org"))
    XCTAssertFalse(dumped.contains("owner@"))
  }

  private static let accountA = "codex-managed:90dfe7a1-9019-4b07-aab0-4b2fa2810eaa"
  private static let accountB = "codex-managed:556bdf68-3c5f-43b2-941d-71ed2a5ee0ec"
  private static let accountC = "codex-managed:0f0c3c5e-4a0e-4c57-9a53-1f0a5d9f7a11"

  private func row(_ id: String, used: Int? = 40) -> String {
    guard let used else {
      return #"{"id":"\#(id)","active":false,"windows":[],"error":"Account usage unavailable"}"#
    }
    return """
      {"id":"\(id)","active":false,"updatedAt":"2026-07-16T11:59:00Z",
       "windows":[{"kind":"weekly","usedPercent":\(used)}]}
      """
  }

  private func codex(_ rows: [String]?, _ extra: String = "") -> String {
    let accounts = rows.map { #","accounts":[\#($0.joined(separator: ","))]"# } ?? ""
    return """
      {"id":"codex","name":"Codex","enabled":true,"windows":[]\(accounts)\(extra)}
      """
  }

  /// Collect as the app does, so only `--all-accounts` output counts as expanded.
  private func collected(_ providers: [String], expanded: Bool = true) async throws
    -> CodexBarDashboard
  {
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","staleAfterSeconds":180,
       "host":{"codexBarVersion":"0.88.0"},"providers":[\(providers.joined(separator: ","))]}
      """
    let runner = DashboardRunner(
      help: expanded ? "[--all-accounts]" : "[--pretty]",
      dashboard: CommandResult(stdout: json, stderr: "", exitCode: 0, timedOut: false))
    let snapshot = await CodexBarDashboard.collect(
      installation: try installation("0.88.0"), runner: runner,
      capabilities: CodexBarDashboard.Capabilities(), home: "/tmp")
    return try XCTUnwrap(snapshot)
  }

  private func accounts(_ footer: DashboardFooter) -> [String: Bool] {
    let rows = footer.groups.first { $0.id == "codex" }?.entries ?? []
    return Dictionary(uniqueKeysWithValues: rows.map { ($0.id.account ?? "default", $0.failed) })
  }

  func testAccountMissingFromACompleteListIsRemovedEvenBesideOtherFailures() async throws {
    let (a, b, c) = (Self.accountA, Self.accountB, Self.accountC)
    let previous = DashboardFooter(try await collected([codex([row(a), row(b)])]))
    let offline = #"{"id":"other","name":"Other","enabled":true,"error":{"kind":"network"}}"#
    let cases: [([String], [String: Bool], Bool)] = [
      ([codex([row(a)])], [a: false], false),
      ([codex([row(a, used: nil)])], [a: true], true),
      ([codex([row(a)]), offline], [a: false], true),
      ([codex([row(c), row(a)])], [a: false, c: false], false),
    ]
    for (providers, expected, partial) in cases {
      var next = DashboardFooter(try await collected(providers))
      next.retainReadings(from: previous, scope: .all, failed: false, stableIDs: [])
      XCTAssertEqual(accounts(next), expected)
      XCTAssertEqual(next.partial, partial)
      XCTAssertFalse(next.linkableIDs.contains(.init(provider: "codex", account: b)))
    }
  }

  func testAccountIsKeptAndMarkedFailedUnlessItsListIsComplete() async throws {
    let (a, b) = (Self.accountA, Self.accountB)
    let previous = DashboardFooter(try await collected([codex([row(a), row(b)])]))
    let incomplete = #","accountsError":"Account list incomplete""#
    let timeout = #","error":{"kind":"provider"}"#
    let cases: [(String, [String], Bool, DashboardSource.Scope)] = [
      ("incomplete list", [codex([row(a)], incomplete)], true, .all),
      ("malformed row", [codex([row(a), "null"])], true, .all),
      ("duplicate row", [codex([row(a), row(a)])], true, .all),
      ("unnamed row", [codex([row(a), row("")])], true, .all),
      ("repeated provider", [codex([row(a)]), codex([row(b)])], true, .all),
      ("empty list", [codex([])], true, .all),
      ("omitted list", [codex(nil, timeout)], true, .all),
      ("omitted provider", [], true, .all),
      ("no --all-accounts", [codex([row(a)])], false, .all),
      ("filtered read", [codex([row(a)])], true, .provider("codex")),
    ]
    for (name, providers, expanded, scope) in cases {
      var next = DashboardFooter(try await collected(providers, expanded: expanded))
      next.retainReadings(from: previous, scope: scope, failed: false, stableIDs: [])
      XCTAssertEqual(accounts(next)[b], true, name)
      XCTAssertTrue(next.partial, name)
    }
    // A failed read reuses the last footer, whose own list was complete.
    var failed = previous
    failed.retainReadings(from: previous, scope: .all, failed: true, stableIDs: [])
    XCTAssertEqual(accounts(failed), [a: true, b: true])
  }

  func testRemovedAccountKeepsItsLinkAndWindowChoicesForItsReturn() async throws {
    let (a, b) = (Self.accountA, Self.accountB)
    let id = DashboardFooter.Entry.ID(provider: "codex", account: b)
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: "/work"))
    let both = try await collected([codex([row(a), row(b, used: 17)])])
    let previous = DashboardFooter(both)
    var links = DashboardPaneLinks()
    links.link(profile, to: id, in: previous)
    var preferences = DashboardWindowPreferences()
    let entries = try XCTUnwrap(previous.groups.first?.entries)
    preferences.setLabel("Work", for: entries[1])
    preferences.setVisible(false, for: entries[1])
    preferences.orderAccounts(entries.reversed())

    var removed = DashboardFooter(try await collected([codex([row(a)])]))
    removed.retainReadings(from: previous, scope: .all, failed: false, stableIDs: [])
    links = try JSONDecoder().decode(DashboardPaneLinks.self, from: JSONEncoder().encode(links))
    XCTAssertEqual(links.status(for: profile, in: removed), .unavailable)
    XCTAssertEqual(preferences.settingsGroups(removed).first?.entries.map(\.id.account), [a])

    var returned = DashboardFooter(both)
    returned.retainReadings(from: removed, scope: .all, failed: false, stableIDs: [])
    let meter = try XCTUnwrap(links.meter(for: profile, in: returned))
    XCTAssertEqual(meter.entry.windows.first?.percentage(at: .distantPast), 17)
    XCTAssertEqual(preferences.label(for: meter.entry), "Work")
    XCTAssertFalse(preferences.isVisible(meter.entry))
    XCTAssertEqual(preferences.settingsGroups(returned).first?.entries.map(\.id.account), [b, a])
  }

  func testRemovedAccountLeavesNoRetryOrWarning() async throws {
    let (a, b) = (Self.accountA, Self.accountB)
    let source = DashboardSource(mode: .live) { _ in nil }
    let request = DashboardSource.Request(mode: .live, manual: false, entry: nil, scope: .all)
    let start = Date(timeIntervalSince1970: 1_784_203_200)
    var schedule = DashboardSchedule()
    var footer: DashboardFooter?
    let reads = [codex([row(a), row(b, used: nil)]), codex([row(a)])]
    for (index, provider) in reads.enumerated() {
      let snapshot = try await collected([provider])
      let now = start.addingTimeInterval(Double(index) * 180)
      var next = DashboardFooter(snapshot)
      next.retainReadings(from: footer, scope: .all, failed: false, stableIDs: [])
      schedule.record(request, result: snapshot, footer: next, source: source, at: now)
      next.apply(schedule, filtering: source.filtering)
      footer = next
      XCTAssertEqual(schedule.recovery == nil, index == 1)
      XCTAssertEqual(next.partial, index == 0)
    }
    XCTAssertEqual(
      schedule.next(filtering: .entry, now: start.addingTimeInterval(180)).date,
      start.addingTimeInterval(360))
  }

  func testManagedOnlyExpansionDoesNotRepeatSelectedAccountAsDefault() async throws {
    let payload = Self.expandedFixture.replacingOccurrences(of: "codex:", with: "codex-managed:")
    for expanded in [true, false] {
      let runner = DashboardRunner(
        help: expanded ? "[--all-accounts]" : "[--pretty]",
        dashboard: CommandResult(stdout: payload, stderr: "", exitCode: 0, timedOut: false))
      let result = await CodexBarDashboard.collect(
        installation: try installation("0.88.0"), runner: runner,
        capabilities: CodexBarDashboard.Capabilities(), home: "/tmp")
      let snapshot = try XCTUnwrap(result)
      let entries = try XCTUnwrap(DashboardFooter(snapshot).groups.first?.entries)
      XCTAssertEqual(entries.count, expanded ? 3 : 4)
      XCTAssertEqual(entries.first?.id.account, expanded ? "codex-managed:a" : nil)
    }
  }

  func testReleasedBuildWithoutTheFlagUsesThePlainDashboardAndProbesOnce() async throws {
    let runner = DashboardRunner(help: "codexbar dashboard [--pretty] [--no-cost]")
    let capabilities = CodexBarDashboard.Capabilities()
    let released = try installation("0.87.0")
    for _ in 0..<2 {
      let snapshot = await CodexBarDashboard.collect(
        installation: released, runner: runner, capabilities: capabilities, home: "/tmp")
      XCTAssertNotNil(snapshot)
    }
    XCTAssertEqual(
      runner.calls,
      [
        ["dashboard", "--help"], ["dashboard", "--no-cost", "--identity", "full"],
        ["dashboard", "--no-cost", "--identity", "full"],
      ])
  }

  func testFailedOrTruncatedRunReportsNoSnapshot() async throws {
    for result in [
      CommandResult(stdout: "", stderr: "", exitCode: 1, timedOut: false),
      CommandResult(
        stdout: Self.expandedFixture, stderr: "", exitCode: 0, timedOut: false,
        stdoutTruncated: true),
      CommandResult(stdout: Self.expandedFixture, stderr: "", exitCode: 0, timedOut: true),
    ] {
      let runner = DashboardRunner(help: "", dashboard: result)
      let snapshot = await CodexBarDashboard.collect(
        installation: try installation("0.87.0"), runner: runner,
        capabilities: CodexBarDashboard.Capabilities(), home: "/tmp")
      XCTAssertNil(snapshot)
    }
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

/// Answers `dashboard --help` with `help` and any other call with `dashboard`.
private final class DashboardRunner: StatusCommandRunning, Sendable {
  private let help: String
  private let dashboard: CommandResult
  private let recorded = Mutex<[[String]]>([])
  var calls: [[String]] { recorded.withLock { $0 } }

  init(
    help: String,
    dashboard: CommandResult = CommandResult(
      stdout: CodexBarDashboardTests.expandedFixture, stderr: "", exitCode: 0, timedOut: false)
  ) {
    self.help = help
    self.dashboard = dashboard
  }

  func run(_ executable: String, _ args: [String], in directory: String, timeout: TimeInterval)
    async -> CommandResult
  {
    recorded.withLock { $0.append(args) }
    guard args != ["dashboard", "--help"] else {
      return CommandResult(stdout: help, stderr: "", exitCode: 0, timedOut: false)
    }
    return dashboard
  }

  func run(
    _ executable: String, _ args: [String], in directory: String, timeout: TimeInterval,
    environment: [String: String]
  ) async -> CommandResult {
    await run(executable, args, in: directory, timeout: timeout)
  }
}
