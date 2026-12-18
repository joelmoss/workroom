import Defaults
import WorkroomDomain
import XCTest

@testable import Workroom

final class SidebarSelectionIsolationTests: XCTestCase {
  // Class setup runs before XCTest announces the first case. Simulate the selection a previous
  // test left in this worker, even when this case runs alone (#942).
  override class func setUp() {
    super.setUp()
    Defaults[.sidebarSelection] = TargetID.workroom(project: "/p", name: "a").encoded
  }

  @MainActor
  func testOnlyStoresInTheSameTestShareTheSavedSelection() async {
    let project = Project(
      path: "/p", vcs: "git",
      workrooms: [Workroom(name: "a", path: "/p/a", vcsName: "workroom/a", warnings: [])])
    let cli = FakeWorkroomCLI(canonical: "/p", projects: [project])
    let first = AppStore(cli: cli)
    await first.reload()
    XCTAssertNil(first.selectedTargetID, "the previous test's selection must not be restored")

    first.selectedTargetID = .workroom(project: "/p", name: "a")
    let second = AppStore(cli: cli)
    await second.reload()
    XCTAssertEqual(second.selectedTargetID, .workroom(project: "/p", name: "a"))
  }
}

/// Tests must never read or write the developer's real state (user instruction, 2026-09-11).
///
/// The hazard is structural, not incidental: `WorkroomAppTests` is hosted by `Workroom Dev.app`, so
/// the whole app boots for every `make app-test` run, and `Defaults.Key` captures its suite at
/// DECLARATION with `UserDefaults.standard` as the default. One key declared without a suite is
/// enough to put a test's writes into the preferences the developer actually uses — theme, release
/// channel, inspector layout, run commands. `UserDefaults.app` redirects to a throwaway suite under
/// test; these two tests keep that redirect honest.
final class DefaultsIsolationTests: XCTestCase {

  func testTheAppSuiteIsIsolatedWhileTesting() {
    XCTAssertNotEqual(
      UserDefaults.app, UserDefaults.standard,
      "under XCTest the app's preference domain must be a throwaway suite, never the real one")
  }

  /// Scans the source rather than the runtime, because there is no way to enumerate `Defaults.Keys`
  /// — and a key added tomorrow without `suite: .app` is exactly the regression worth catching.
  func testEveryShippedKeyDeclaresTheAppSuite() throws {
    let keysFile = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // WorkroomAppTests
      .deletingLastPathComponent()  // macapp
      .appendingPathComponent("WorkroomApp/Core/AppShell/DefaultsKeys.swift")
    let source = try String(contentsOf: keysFile, encoding: .utf8)

    // Declarations are `static let <name> = Key<…>(…)`, one per key, so splitting on the keyword
    // gives one chunk per declaration.
    let declarations = source.components(separatedBy: "static let ").dropFirst()
    let keyDeclarations = declarations.filter { $0.contains("= Key<") }
    XCTAssertGreaterThanOrEqual(
      keyDeclarations.count, 41, "parse looks wrong — the file declares at least this many keys")

    for declaration in keyDeclarations {
      let name = declaration.prefix { $0 != " " }
      XCTAssertTrue(
        declaration.contains("suite: .app"),
        "`\(name)` is declared without `suite: .app`, so it writes the developer's real preferences"
      )
    }
  }
}

final class WorkroomTabOrderIsolationTests: XCTestCase {
  // Class setup runs before XCTest announces the first case. Leave the worker in the state a
  // previous test could have left it in, even when this test runs alone.
  override class func setUp() {
    super.setUp()
    Defaults[.workroomTabOrder] = ["b", "a"].map {
      TargetID.workroom(project: "/p", name: $0).encoded
    }
  }

  @MainActor
  func testTheFirstStoreDoesNotInheritThePreviousTestsTabOrder() {
    XCTAssertEqual(AppStore().workroomTabOrder, [])
  }
}
