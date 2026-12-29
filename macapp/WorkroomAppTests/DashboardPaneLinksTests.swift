import Defaults
import Foundation
import WorkroomDomain
import XCTest

@testable import Workroom

final class DashboardPaneLinksTests: XCTestCase {
  func testManagedCodexEntryNeedsAnExplicitLinkAndAUniqueUUID() throws {
    let managed = "codex-managed:90dfe7a1-9019-4b07-aab0-4b2fa2810eaa"
    let codex = try XCTUnwrap(DashboardProfile(local: .codex, directory: ""))
    let claude = try XCTUnwrap(DashboardProfile(local: .claude, directory: ""))
    let footer = try dashboard([managed, "codex-managed:1", "claude-swap:1"])
    var links = DashboardPaneLinks()
    XCTAssertNil(links.meter(for: codex, in: footer))
    XCTAssertTrue(footer.choices(for: claude).isEmpty)
    XCTAssertEqual(footer.choices(for: codex).map(\.id.account), [managed])
    links.link(codex, to: .init(provider: "codex", account: managed), in: footer)
    XCTAssertEqual(links.status(for: codex, in: footer), .manual("Account 1"))
    XCTAssertNil(links.meter(for: codex, in: try dashboard([managed, managed])))
  }

  func testCodexHomesSelectIndependentMetersWithoutBorrowingAClaudeLink() throws {
    let footer = try dashboard(["fixture:blue", "fixture:green"])
    func profile(_ home: String?, remote: Bool = false) -> DashboardProfile? {
      DashboardProfile(backend: .codex, claudeProfile: nil, codexHome: home, remote: remote)
    }
    let unset = try XCTUnwrap(profile(""))
    let explicit = try XCTUnwrap(profile("/Users/u/.codex"))
    XCTAssertNil(profile(nil))
    XCTAssertNil(profile("relative"))
    XCTAssertNil(profile("/Users/u/.codex", remote: true))
    var links = DashboardPaneLinks()
    links.link(unset, to: .init(provider: "claude", account: "fixture:blue"), in: footer)
    XCTAssertNil(links.meter(for: unset, in: footer))
    links.link(unset, to: .init(provider: "codex", account: "fixture:blue"), in: footer)
    links.link(explicit, to: .init(provider: "codex", account: "fixture:green"), in: footer)
    let first = try XCTUnwrap(links.meter(for: unset, in: footer))
    let second = try XCTUnwrap(links.meter(for: explicit, in: footer))
    XCTAssertEqual(first.entry.windows.first?.percentage(at: .now), 17)
    XCTAssertEqual(second.entry.windows.first?.percentage(at: .now), 58)
  }

  func testOnlyExplicitLocalProfilesCanBeLinked() throws {
    let directory = "/Users/u/.claude"
    let explicit = try XCTUnwrap(
      DashboardProfile(backend: .claude, claudeProfile: .reported(directory), remote: false))
    let unset = try XCTUnwrap(
      DashboardProfile(backend: .claude, claudeProfile: .reported(""), remote: false))
    XCTAssertNotEqual(explicit, unset)
    XCTAssertNil(
      DashboardProfile(backend: .claude, claudeProfile: .reported(directory), remote: true))
    XCTAssertNil(DashboardProfile(backend: .claude, claudeProfile: .notReported, remote: false))
    XCTAssertNil(DashboardProfile(backend: .claude, claudeProfile: nil, remote: false))
    for backend in [CodingAgent.pi, .omp] {
      XCTAssertNil(
        DashboardProfile(
          backend: backend, claudeProfile: .reported(directory), codexHome: directory, remote: false
        ))
    }
    XCTAssertNil(
      DashboardProfile(backend: .codex, claudeProfile: .reported(directory), remote: false))
  }

  func testOnlyReliableProviderEntriesAreOfferedEvenWithAnActiveSlot() throws {
    let profile = try XCTUnwrap(
      DashboardProfile(
        backend: .claude, claudeProfile: .reported("/u/.claude-swap-backup/sessions/1-me"),
        remote: false))
    let links = DashboardPaneLinks()
    let footer = try dashboard(["claude-swap:1", "unknown", "fixture:blue", "fixture:blue"])
    XCTAssertTrue(footer.choices(for: profile).isEmpty)
    let single = try dashboard(["fixture:blue"])
    XCTAssertEqual(single.choices(for: profile).map(\.label), ["Account 1"])
    XCTAssertNil(links.meter(for: profile, in: single))
  }

  func testLinksSurviveRestartAndUseIDsAcrossMissingOrReorderedAccounts() throws {
    let first = try XCTUnwrap(
      DashboardProfile(backend: .claude, claudeProfile: .reported(""), remote: false))
    let second = try XCTUnwrap(
      DashboardProfile(backend: .claude, claudeProfile: .reported("/u/.claude"), remote: false))
    let footer = try dashboard(["fixture:blue", "fixture:green"])
    var links = DashboardPaneLinks()
    let choices = footer.choices(for: first)
    links.link(first, to: try XCTUnwrap(choices.first).id, in: footer)
    links.link(second, to: try XCTUnwrap(choices.last).id, in: footer)
    links.link(second, to: .init(provider: "codex", account: "fixture:blue"), in: footer)
    let saved = try JSONEncoder().encode(links)
    let restored = try JSONDecoder().decode(DashboardPaneLinks.self, from: saved)
    let missing = try dashboard(["fixture:green"])
    XCTAssertNil(restored.meter(for: first, in: missing))
    let reversed = try dashboard(["fixture:green", "fixture:blue"])
    let one = try XCTUnwrap(restored.meter(for: first, in: reversed))
    let two = try XCTUnwrap(restored.meter(for: second, in: reversed))
    XCTAssertEqual(one.entry.windows.first?.percentage(at: .now), 58)
    XCTAssertEqual(two.entry.windows.first?.percentage(at: .now), 17)
    XCTAssertEqual(one.group.entries.count, 2)
    XCTAssertEqual(one.entry.label, "Account 2")
  }

  func testSettingsCanShareEditIgnoreAndRemoveLinksWithoutRunningPanes() throws {
    let first = try XCTUnwrap(DashboardProfile(local: .claude, directory: ""))
    let second = try XCTUnwrap(DashboardProfile(local: .claude, directory: "/work"))
    let codex = try XCTUnwrap(DashboardProfile(local: .codex, directory: "/work"))
    XCTAssertNil(DashboardProfile(local: .codex, directory: "relative"))
    let footer = try dashboard(["fixture:blue", "fixture:green"])
    var links = DashboardPaneLinks()
    let choices = footer.choices(for: first)
    for profile in [first, second] {
      links.link(profile, to: choices[0].id, in: footer)
      XCTAssertEqual(links.meter(for: profile, in: footer)?.entry.id, choices[0].id)
    }
    links.link(second, to: choices[1].id, in: footer)
    links.ignore(second)
    links = try JSONDecoder().decode(DashboardPaneLinks.self, from: JSONEncoder().encode(links))
    XCTAssertNil(links.meter(for: second, in: footer))
    XCTAssertFalse(links.isIgnored(codex))
    XCTAssertTrue(links.isIgnored(second))
    links.undoIgnore(second)
    XCTAssertEqual(links.meter(for: second, in: footer)?.entry.id, choices[1].id)
    links.remove(second)
    XCTAssertNil(links.meter(for: second, in: footer))
    XCTAssertEqual(links.profiles, [first])
  }

  @MainActor
  func testMovedLocalDirectoryPausesTheSavedLinkUntilRelocated() async throws {
    let original = Defaults[.dashboardPaneLinks]
    defer { Defaults[.dashboardPaneLinks] = original }
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let work = root.appendingPathComponent("work")
    let moved = root.appendingPathComponent("moved")
    try files.createDirectory(
      at: root.appendingPathComponent(".claude"), withIntermediateDirectories: false)
    try files.createDirectory(at: work, withIntermediateDirectories: false)
    let profile = try XCTUnwrap(DashboardProfile(local: .claude, directory: work.path))
    let standard = try XCTUnwrap(DashboardProfile(local: .claude, directory: ""))
    let footer = try dashboard(["fixture:blue"])
    let blue = try XCTUnwrap(footer.choices(for: profile).first).id
    var links = DashboardPaneLinks()
    links.link(profile, to: blue, in: footer)
    links.link(standard, to: blue, in: footer)
    Defaults[.dashboardPaneLinks] = links
    let monitor = CodingAgentUsageMonitor(
      startAutomatically: false, dashboardSource: .init(mode: .cached) { _ in nil },
      dashboardHome: root)
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(Defaults[.dashboardPaneLinks].meter(for: profile, in: footer)?.entry.id, blue)

    try files.moveItem(at: work, to: moved)
    await monitor.checkDashboardDirectories()
    links = Defaults[.dashboardPaneLinks]
    XCTAssertEqual(links.status(for: profile, in: nil), .missing)
    XCTAssertNil(links.meter(for: profile, in: footer))
    XCTAssertEqual(links.meter(for: standard, in: footer)?.entry.id, blue)

    Defaults[.dashboardPaneLinks] = try JSONDecoder().decode(
      DashboardPaneLinks.self, from: JSONEncoder().encode(links))
    try files.moveItem(at: moved, to: work)
    await monitor.checkDashboardDirectories()
    XCTAssertEqual(Defaults[.dashboardPaneLinks].meter(for: profile, in: footer)?.entry.id, blue)

    try files.moveItem(at: work, to: moved)
    await monitor.checkDashboardDirectories()
    try files.createDirectory(at: work, withIntermediateDirectories: false)
    await monitor.checkDashboardDirectories()
    links = Defaults[.dashboardPaneLinks]
    XCTAssertTrue(links.directoryReplaced(profile))
    XCTAssertNil(links.meter(for: profile, in: footer))
    let destination = try XCTUnwrap(DashboardProfile(local: .claude, directory: moved.path))
    XCTAssertTrue(links.canAdd(destination, moving: profile, in: footer))
    links.link(destination, to: blue, in: footer, moving: profile)
    Defaults[.dashboardPaneLinks] = links
    await monitor.checkDashboardDirectories()
    links = Defaults[.dashboardPaneLinks]
    XCTAssertEqual(links.profiles, [standard, destination])
    XCTAssertEqual(links.meter(for: destination, in: footer)?.entry.id, blue)

    // The old path can also be replaced between two checks, with no observed absence.
    try files.moveItem(at: moved, to: root.appendingPathComponent("backup"))
    try files.createDirectory(at: moved, withIntermediateDirectories: false)
    await monitor.checkDashboardDirectories()
    XCTAssertNil(Defaults[.dashboardPaneLinks].meter(for: destination, in: footer))
  }

  func testLocateProfileCannotOverwriteAnotherLinkOrLoseTheSourceOnFailure() throws {
    let original = try XCTUnwrap(DashboardProfile(local: .codex, directory: "/original"))
    let other = try XCTUnwrap(DashboardProfile(local: .codex, directory: "/other"))
    let destination = try XCTUnwrap(DashboardProfile(local: .codex, directory: "/new"))
    let footer = try dashboard(["fixture:blue", "fixture:green"])
    let choices = footer.choices(for: original)
    var links = DashboardPaneLinks()
    links.link(original, to: choices[0].id, in: footer)
    links.link(other, to: choices[1].id, in: footer)
    let saved = links
    XCTAssertFalse(links.canAdd(other, moving: original, in: footer))
    links.link(other, to: choices[0].id, in: footer, moving: original)
    XCTAssertEqual(links, saved)

    let refreshed = try dashboard(["fixture:green"])
    links.link(destination, to: choices[0].id, in: refreshed, moving: original)
    XCTAssertEqual(links, saved)
  }

  @MainActor
  func testForegroundRechecksDefaultHomeWithoutMergingExplicitLinks() async throws {
    let original = Defaults[.dashboardPaneLinks]
    defer { Defaults[.dashboardPaneLinks] = original }
    let files = FileManager.default
    let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: home, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: home) }
    let directory = home.appendingPathComponent(".codex")
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    let standard = try XCTUnwrap(DashboardProfile(local: .codex, directory: ""))
    let explicit = try XCTUnwrap(DashboardProfile(local: .codex, directory: directory.path))
    let footer = try dashboard(["fixture:blue", "fixture:green"])
    let choices = footer.choices(for: standard)
    var links = DashboardPaneLinks()
    links.link(standard, to: choices[0].id, in: footer)
    links.link(explicit, to: choices[1].id, in: footer)
    Defaults[.dashboardPaneLinks] = links
    let monitor = CodingAgentUsageMonitor(
      startAutomatically: false, dashboardSource: .init(mode: .cached) { _ in nil },
      dashboardHome: home)
    await monitor.checkDashboardDirectories(for: standard)
    links = Defaults[.dashboardPaneLinks]
    XCTAssertEqual(links.meter(for: standard, in: footer)?.entry.id, choices[0].id)
    XCTAssertEqual(links.meter(for: explicit, in: footer)?.entry.id, choices[1].id)

    try files.moveItem(at: directory, to: home.appendingPathComponent("old"))
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    let fixture = CodingAgentUsageMonitor(
      startAutomatically: false, dashboardSource: .init(mode: .cached) { _ in nil })
    await fixture.checkDashboardDirectories(for: standard)
    XCTAssertEqual(Defaults[.dashboardPaneLinks], links)
    await monitor.checkDashboardDirectories(for: standard)
    links = Defaults[.dashboardPaneLinks]
    XCTAssertTrue(links.directoryReplaced(standard))
    XCTAssertTrue(links.directoryReplaced(explicit))
    XCTAssertFalse(links.canAdd(standard, moving: nil, in: footer))
    XCTAssertFalse(links.canAdd(explicit, moving: standard, in: footer))
    XCTAssertTrue(links.canAdd(standard, moving: standard, in: footer))
    links.link(standard, to: choices[1].id, in: footer, moving: standard)
    XCTAssertFalse(links.canAdd(standard, moving: standard, in: footer))
    XCTAssertEqual(links.meter(for: standard, in: footer)?.entry.id, choices[1].id)
    XCTAssertNil(links.meter(for: explicit, in: footer))
  }

  func testAgreementClearsOnlyTheSavedConflictAndUnknownCannotClearMissing() throws {
    let profile = try XCTUnwrap(DashboardProfile(local: .codex, directory: ""))
    let footer = try dashboard(["fixture:blue"])
    let blue = try XCTUnwrap(footer.choices(for: profile).first).id
    var links = DashboardPaneLinks()
    var readings = DashboardPaneReadings()
    readings.observe(.verified("fixture:blue"), for: profile, links: &links)
    readings.accept(footer, startedAt: readings.generation)
    links.link(profile, to: blue, in: try XCTUnwrap(readings.footer))
    XCTAssertEqual(links.meter(for: profile, in: footer)?.entry.id, blue)

    readings.observe(.missing, for: profile, links: &links)
    readings.observe(.unknown, for: profile, links: &links)
    XCTAssertEqual(links.status(for: profile, in: footer), .conflict)
    let pending = readings.generation
    readings.observe(.verified("fixture:blue"), for: profile, links: &links)
    readings.accept(footer, startedAt: pending)
    XCTAssertNil(links.meter(for: profile, in: try XCTUnwrap(readings.footer)))
    readings.accept(footer, startedAt: readings.generation)
    readings.observe(.unknown, for: profile, links: &links)
    readings.accept(footer, startedAt: readings.generation)
    let restored = try JSONDecoder().decode(
      DashboardPaneLinks.self, from: JSONEncoder().encode(links))
    XCTAssertEqual(restored.meter(for: profile, in: try XCTUnwrap(readings.footer))?.entry.id, blue)
  }

  func testReusedSlotSuspendsManualLinkUntilTheSameIdentityReturns() throws {
    let slot = try XCTUnwrap(DashboardProfile(local: .claude, directory: "/sessions/1-work"))
    let footer = try dashboard(["fixture:blue", "fixture:green"])
    var links = DashboardPaneLinks()
    let blue = footer.choices(for: slot)[0].id
    links.link(slot, to: blue, in: footer)
    var readings = DashboardPaneReadings()
    readings.observe(.verified("fixture:green"), for: slot, links: &links)
    readings.accept(footer, startedAt: readings.generation)
    let conflict = try XCTUnwrap(readings.footer)
    XCTAssertNil(links.meter(for: slot, in: conflict))
    XCTAssertEqual(links.status(for: slot, in: conflict), .conflict)
    XCTAssertEqual(conflict.choices(for: slot).map(\.id.account), ["fixture:green"])
    links = try JSONDecoder().decode(DashboardPaneLinks.self, from: JSONEncoder().encode(links))
    XCTAssertNil(links.meter(for: slot, in: footer))
    readings.observe(.missing, for: slot, links: &links)
    XCTAssertEqual(links.status(for: slot, in: readings.footer), .missing)
    readings.observe(.unknown, for: slot, links: &links)
    readings.accept(footer, startedAt: readings.generation)
    XCTAssertNil(links.meter(for: slot, in: try XCTUnwrap(readings.footer)))
    readings.observe(.verified("fixture:blue"), for: slot, links: &links)
    readings.accept(footer, startedAt: readings.generation)
    XCTAssertEqual(links.meter(for: slot, in: try XCTUnwrap(readings.footer))?.entry.id, blue)
    readings.accept(try dashboard(["fixture:green"]), startedAt: readings.generation)
    XCTAssertEqual(links.status(for: slot, in: readings.footer), .unavailable)
    readings.accept(footer, startedAt: readings.generation)
    XCTAssertEqual(links.meter(for: slot, in: try XCTUnwrap(readings.footer))?.entry.id, blue)
  }

  func testLoginSwitchDropsOldAndLateReadingsWithoutDisturbingAnotherProfile() throws {
    let profile = try XCTUnwrap(DashboardProfile(local: .claude, directory: ""))
    let other = try XCTUnwrap(DashboardProfile(local: .claude, directory: "/other"))
    let old = try dashboard(["fixture:blue", "fixture:green"])
    var links = DashboardPaneLinks()
    var readings = DashboardPaneReadings()
    readings.observe(.verified("fixture:blue"), for: profile, links: &links)
    readings.observe(.verified("fixture:blue"), for: other, links: &links)
    let started = readings.generation
    readings.accept(old, startedAt: started)
    XCTAssertEqual(links.status(for: profile, in: readings.footer), .automatic("Account 1"))
    readings.observe(.verified("fixture:green"), for: profile, links: &links)
    let pending = try XCTUnwrap(readings.footer)
    XCTAssertNil(links.meter(for: profile, in: pending))
    XCTAssertEqual(links.meter(for: other, in: pending)?.entry.id.account, "fixture:blue")
    let fresh = try dashboard(["fixture:green", "fixture:blue"])
    readings.accept(fresh, startedAt: readings.generation)
    readings.accept(old, startedAt: started)
    let current = try XCTUnwrap(readings.footer)
    let meter = try XCTUnwrap(links.meter(for: profile, in: current))
    XCTAssertEqual(meter.entry.id.account, "fixture:green")
    XCTAssertEqual(meter.entry.windows.first?.percentage(at: .now), 17)
    links.ignore(profile)
    XCTAssertNil(links.meter(for: profile, in: current))
    links.undoIgnore(profile)
    XCTAssertEqual(links.status(for: profile, in: current), .automatic("Account 1"))
  }

  private func dashboard(_ ids: [String]) throws -> DashboardFooter {
    let accounts = ids.enumerated().map { index, id in
      """
      {"id":"\(id)","active":\(index == 0),"label":"same@example.org",
       "windows":[{"kind":"session","usedPercent":\(index == 0 ? 17 : 58)}]}
      """
    }.joined(separator: ",")
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-12-17T00:00:00Z","host":{},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"accounts":[\(accounts)]},
        {"id":"claude","name":"Claude","enabled":true,"accounts":[\(accounts)]}]}
      """
    return try DashboardFooter(CodexBarDashboard.decode(Data(json.utf8)))
  }
}
