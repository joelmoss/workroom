import Foundation
import WorkroomDomain
import XCTest

@testable import Workroom

final class DashboardPaneLinksTests: XCTestCase {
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

  private func dashboard(_ ids: [String]) throws -> DashboardFooter {
    let accounts = ids.enumerated().map { index, id in
      """
      {"id":"\(id)","active":\(index == 0),"label":"Same",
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
