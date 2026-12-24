import Combine
import Defaults
import XCTest

@testable import Workroom

/// `UserDefaults` tells its observers of a change on whichever thread delivers it, which needn't be
/// the main one: a crash had Metal registering its own defaults on a Core Animation queue, which
/// delivered a pending change there. An observer closure isolated to the main actor traps on entry
/// then, before any check of its own. Each test here makes the change off the main thread, so with
/// such a closure it crashes the test process rather than failing an assertion.
@MainActor
final class OffMainPreferenceChangeTests: XCTestCase {
  private static let keys: [Defaults._AnyKey] = [
    .agentsLab, .glassOpacity, .themeFavouritesOnly, .usageInPaneFooter, .dashboardPaneLinks,
  ]
  private var saved: [String: Any] = [:]

  override func setUp() async throws {
    for key in Self.keys { saved[key.name] = UserDefaults.app.object(forKey: key.name) }
  }

  override func tearDown() async throws {
    for key in Self.keys { UserDefaults.app.set(saved[key.name], forKey: key.name) }
  }

  /// Makes `change` on a background queue, and returns once its observers have been called.
  private func offMain(_ change: @escaping @Sendable () -> Void) async {
    await withCheckedContinuation { done in
      DispatchQueue.global().async {
        dispatchPrecondition(condition: .notOnQueue(.main))
        change()
        done.resume()
      }
    }
  }

  func testTheAgentsLabAndItsShortcutsFollow() async throws {
    Defaults[.agentsLab] = false
    let lab = AgentsLab()
    Shortcuts.shared.setAgentsLab(false)

    await offMain { Defaults[.agentsLab] = true }
    try await waitFor { lab.isOn && Shortcuts.shared.agentsLab }

    await offMain { Defaults[.agentsLab] = false }
    try await waitFor { !lab.isOn && !Shortcuts.shared.agentsLab }
  }

  func testGlassFollows() async throws {
    Defaults[.glassOpacity] = 0.9
    let service = GlassService(readReduceTransparency: { false }, accessibilityCenter: .init())
    await offMain { Defaults[.glassOpacity] = 0.8 }
    try await waitFor { service.opacity == 0.8 }
  }

  func testAThemeListFollows() async throws {
    Defaults[.themeFavouritesOnly] = false
    let favourites = ThemeListFavourites()
    await offMain { Defaults[.themeFavouritesOnly] = true }
    try await waitFor { favourites.favouritesOnly }
  }

  func testUsagePollsWhenAFooterIsTurnedOn() async throws {
    Defaults[.usageInPaneFooter] = false
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("off-main-usage-\(UUID().uuidString)", isDirectory: true)
    let monitor = CodingAgentUsageMonitor(
      codexSessionsURL: root.appendingPathComponent("sessions", isDirectory: true),
      claudeCacheURL: root.appendingPathComponent("claude-rate-limits.json"),
      pollers: CodingAgentUsagePollers(
        cswap: { _ in .notInstalled }, codexServer: { _ in .notInstalled }),
      initialPollDelay: 1000, pollingEnabled: { true })
    await offMain { Defaults[.usageInPaneFooter] = true }
    try await waitFor { monitor.completedPollCount == 1 }
  }

  func testTheDashboardIsReadWhenAFooterIsTurnedOn() async throws {
    Defaults[.usageInPaneFooter] = false
    var enabled = false
    var reads = 0
    let monitor = CodingAgentUsageMonitor(
      dashboardSource: .init(mode: .cached, schedule: { _, _ in AnyCancellable {} }) { _ in
        reads += 1
        return nil
      },
      pollingEnabled: { enabled })
    monitor.setDashboardWindow(UUID(), visible: true)
    enabled = true
    // Any change of the links reaches their observer, which only re-checks directories.
    await offMain { UserDefaults.app.set("changed", forKey: "dashboardPaneLinks") }
    XCTAssertEqual(reads, 0)

    await offMain { Defaults[.usageInPaneFooter] = true }
    try await waitFor { reads == 1 }
  }
}
