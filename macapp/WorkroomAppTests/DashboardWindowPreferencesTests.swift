import Foundation
import XCTest

@testable import Workroom

final class DashboardWindowPreferencesTests: XCTestCase {
  private let first = "codex-managed:90dfe7a1-9019-4b07-aab0-4b2fa2810eaa"
  private let second = "codex-managed:b44fef4a-c3ee-4f6a-9eef-53157db7213a"

  @MainActor
  func testFreshStoreReadsOnlyDurableWindowChoicesFromAppPreferences() throws {
    let store = DashboardWindowStore()
    let original = store.preferences
    defer { store.preferences = original }
    store.preferences = DashboardWindowPreferences()
    let raw = try inventory([first, second])
    let entries = raw.groups[0].entries
    store.preferences.orderAccounts(entries.reversed())
    store.preferences.setLabel("Office", for: entries[1])
    store.preferences.setVisible(false, for: raw.groups[1].entries[0])

    let relaunched = DashboardWindowStore()
    let window = relaunched.preferences.window(try inventory([first, second], label: "New"))
    XCTAssertEqual(window.groups[0].entries.map(\.label), ["Office", "Account 1"])
    XCTAssertEqual(window.groups.map(\.id), ["codex", "claude"])
    XCTAssertEqual(raw.groups[0].entries.map(\.id.account), [first, second])
  }

  private func inventory(_ ids: [String], label: String = "Work") throws -> DashboardFooter {
    let accounts = ids.map {
      """
      {"id":"\($0)","label":"\(label)","active":false,
       "identity":{"accountEmail":"private@example.org"},
       "windows":[{"kind":"weekly","usedPercent":31}]}
      """
    }.joined(separator: ",")
    let json = """
      {"schemaVersion":1,"generatedAt":"2026-07-16T12:00:00Z","host":{},"providers":[
        {"id":"codex","name":"Codex","enabled":true,"accounts":[\(accounts)]},
        {"id":"claude","name":"Claude","enabled":true,
         "accounts":[{"id":"claude-swap:2","active":true,"label":"Private"}]}
      ]}
      """
    return DashboardFooter(try CodexBarDashboard.decode(Data(json.utf8)))
  }

  func testIdenticalNamesAcrossRelaunchAndUpstreamRename() throws {
    let raw = try inventory([first, second])
    let entries = raw.groups[0].entries
    var choices = DashboardWindowPreferences()
    choices.setVisible(false, for: entries[0])
    choices.setLabel("Team", for: entries[1])
    XCTAssertEqual(choices.window(raw).groups[0].entries.map(\.label), ["Team"])
    XCTAssertEqual(raw.groups[0].entries.map(\.label), ["Account 1", "Account 2"])

    let saved = try JSONEncoder().encode(choices)
    let text = String(decoding: saved, as: UTF8.self)
    XCTAssertFalse(text.contains("private@example.org"))
    XCTAssertFalse(text.contains("Work"))
    let restored = try JSONDecoder().decode(DashboardWindowPreferences.self, from: saved)
    let renamed = try inventory([second, first], label: "Renamed")
    let visible = restored.window(renamed).groups[0].entries
    XCTAssertEqual(visible.map(\.id.account), [second])
    XCTAssertEqual(visible.map(\.label), ["Team"])
    XCTAssertEqual(restored.settingsGroups(renamed)[0].entries.count, 2)
  }

  func testReusedSlotNeverInheritsLocalChoices() throws {
    let raw = try inventory([first])
    let slot = raw.groups[1].entries[0]
    var choices = DashboardWindowPreferences()
    choices.setLabel("Temporary", for: slot)
    XCTAssertEqual(choices.window(raw).groups[1].entries[0].label, "Temporary")
    choices.setVisible(false, for: slot)
    XCTAssertEqual(choices.window(raw).groups.map(\.id), ["codex"])
    let saved = String(decoding: try JSONEncoder().encode(choices), as: UTF8.self)
    XCTAssertFalse(saved.contains("claude-swap"))
    XCTAssertFalse(saved.contains("Temporary"))
    let next = choices.window(try inventory([first]))
    XCTAssertNotEqual(slot.inspectorID, next.groups[1].entries[0].inspectorID)
    XCTAssertEqual(raw.groups[0].entries[0].inspectorID, next.groups[0].entries[0].inspectorID)
    XCTAssertEqual(next.groups.last?.entries.first?.label, "Account 1")
  }

  func testReorderBothLevelsThenRestoreCurrentCodexBarOrderWithoutLosingLabels() throws {
    let raw = try inventory([first, second])
    let entries = raw.groups[0].entries
    var choices = DashboardWindowPreferences()
    choices.setLabel("Office", for: entries[0])
    choices.orderProviders(raw.groups.reversed())
    choices.orderAccounts(entries.reversed())
    let data = try JSONEncoder().encode(choices)
    var restored = try JSONDecoder().decode(DashboardWindowPreferences.self, from: data)
    let third = "codex-managed:25282f91-045a-4f87-a242-5e9486761a2a"
    let updated = try inventory([third, first, second])
    let window = restored.window(updated)
    XCTAssertEqual(window.groups.map(\.id), ["claude", "codex"])
    XCTAssertEqual(window.groups[1].entries.map(\.id.account), [second, first, third])
    restored.restoreOrder()
    let original = restored.window(updated)
    XCTAssertEqual(original.groups.map(\.id), ["codex", "claude"])
    XCTAssertEqual(original.groups[0].entries.map(\.id.account), [third, first, second])
    XCTAssertEqual(original.groups[0].entries[1].label, "Office")
  }

  func testPartialRefreshKeepsManagedOrderWhenOnlyFirstReadingSurvives() throws {
    var raw = try inventory([first, second, "ambient"])
    let entries = raw.groups[0].entries
    var choices = DashboardWindowPreferences()
    choices.orderAccounts([entries[2], entries[1], entries[0]])
    XCTAssertEqual(
      choices.window(raw).groups[0].entries.map(\.id.account), ["ambient", second, first])

    let fresh = try inventory([first, second, "ambient"])
    raw.groups[0].entries = [entries[0]] + fresh.groups[0].entries.dropFirst()
    XCTAssertEqual(
      choices.window(raw).groups[0].entries.map(\.id.account), [second, first, "ambient"])
  }

  func testSpokenLabelsDistinguishIdenticalNamesAcrossOverflowAndKeepASoleAlias() throws {
    let raw = try inventory([first, second])
    let entries = raw.groups[0].entries
    var choices = DashboardWindowPreferences()
    for entry in entries { choices.setLabel("Workspace North", for: entry) }
    func spoken(_ section: DashboardFooter.Section) throws -> String {
      let entry = try XCTUnwrap(section.entries.first)
      return section.group.spoken(
        entry, now: .now, showUsed: true, loading: false, highlighted: false)
    }
    let layout = choices.window(raw).layout(showing: 1)
    let inline = try spoken(XCTUnwrap(layout.inline.first))
    let overflow = try spoken(XCTUnwrap(layout.overflow.first))
    XCTAssertNotEqual(inline, overflow)
    for label in [inline, overflow] {
      XCTAssertTrue(label.contains("Workspace North"))
      XCTAssertTrue(label.contains("31% used"))
      XCTAssertFalse(label.contains("private"))
    }
    choices.setVisible(false, for: entries[0])
    let sole = choices.window(raw).layout(showing: 1)
    XCTAssertTrue(try spoken(XCTUnwrap(sole.inline.first)).contains("Workspace North"))
  }

  func testShortLabelsDisambiguateOnlyVisibleAccountsAndClearingRestoresNumber() throws {
    let raw = try inventory([first, second])
    let entries = raw.groups[0].entries
    var choices = DashboardWindowPreferences()
    choices.setLabel("Workspace North", for: entries[0])
    choices.setLabel("Workspace South", for: entries[1])
    let shown = choices.window(raw).groups[0].entries
    XCTAssertEqual(shown.map(\.label), ["Workspace North", "Workspace South"])
    XCTAssertEqual(Set(shown.map(\.shortLabel)).count, 2)
    XCTAssertTrue(shown.allSatisfy { $0.shortLabel.count <= 8 })
    choices.setVisible(false, for: entries[1])
    XCTAssertEqual(choices.window(raw).groups[0].entries[0].shortLabel, "Workspa…")
    choices.setLabel("", for: entries[0])
    XCTAssertEqual(choices.window(raw).groups[0].entries[0].label, "Account 1")
  }
}
