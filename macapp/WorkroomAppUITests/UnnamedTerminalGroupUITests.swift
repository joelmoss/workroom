import XCTest

/// Terminal groups made in the real window (#659, ADR 0077), and one not made: ⌘D on a standalone
/// terminal opens another beside it, and closing the new one leaves the first on its own; a
/// standalone terminal's row, or a workroom terminal's tab, dropped on a standalone terminal's row
/// or title-bar tab asks for a name and groups the two under it. Seeded by the fixture's
/// `-WorkroomUITestStandaloneTerminals`, never a real project or config.
final class UnnamedTerminalGroupUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  /// The fixture's fixed ids (`UITestFixture.standaloneTerminalIDs`).
  private let seeded = [
    "standalone:00000000-0000-0000-0000-000000000651",
    "standalone:00000000-0000-0000-0000-000000000652",
  ]

  private func launchedApp(standalone: Int = 2) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestStandaloneTerminals", "\(standalone)"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    app.activate()
    return app
  }

  /// The Quick Terminal's group (#661), always listed: never one of the groups made here.
  private let quickTerminal = "51C10A7E-0D4F-4E6A-9B2C-000000000001"

  /// Elements whose identifier starts with `prefix`, leaving out the Quick Terminal's.
  private func elements(_ app: XCUIApplication, prefix: String) -> XCUIElementQuery {
    app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier BEGINSWITH %@ AND NOT (identifier CONTAINS[c] %@)", prefix,
        quickTerminal))
  }

  private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// Waits for `query` to match `n` distinct identifiers: a List row's element can show up more
  /// than once in the tree, under the same identifier.
  private func waitForRows(_ query: XCUIElementQuery, _ n: Int, timeout: TimeInterval = 10)
    -> Bool
  {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
      if Set(query.allElementsBoundByIndex.map(\.identifier)).count == n { return true }
      Thread.sleep(forTimeInterval: 0.25)
    } while Date() < deadline
    return false
  }

  func testCommandDOpensAnotherStandaloneTerminalBesideItAndMakesNoGroup() {
    let app = launchedApp()
    let first = element(app, "sidebar.open.workroom.\(seeded[0])")
    let second = element(app, "sidebar.open.workroom.\(seeded[1])")
    XCTAssertTrue(first.waitForExistence(timeout: 15))
    XCTAssertTrue(second.waitForExistence(timeout: 5))
    // Both start in the home folder: each is named by its shell and folder, "zsh ~", unnumbered.
    let names = [text(of: first), text(of: second)]
    XCTAssertTrue(
      names.allSatisfy { $0.contains("zsh ~") }, "named by program and folder: \(names)")
    XCTAssertFalse(names.joined().contains("~ 2"), "never numbered apart: \(names)")
    XCTAssertFalse(names.joined().contains("Terminal 1"), "nor numbered as before: \(names)")
    first.click()

    app.typeKey("d", modifierFlags: .command)

    let groups = elements(app, prefix: "sidebar.open.workroom.group:")
    XCTAssertTrue(
      waitForRows(elements(app, prefix: "sidebar.open.workroom.standalone:"), 3), "one more")
    XCTAssertTrue(waitForRows(groups, 0), "and no group")
    XCTAssertTrue(first.exists, "the split terminal keeps its row")
    XCTAssertTrue(waitForRows(elements(app, prefix: "workroom.tab.standalone:"), 3))
    let panes = app.descendants(matching: .any).matching(
      identifier: "terminal.pane.titlebar")
    let deadline = Date().addingTimeInterval(8)
    while panes.count != 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.25) }
    XCTAssertEqual(panes.count, 2, "side by side")
    let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
    shot.name = "standalone-split"
    shot.lifetime = .keepAlways
    add(shot)

    // ⌃⌘← to the first and back, so ⌘W closes the new one.
    let tab = element(app, "workroom.tab.\(seeded[0])")
    XCTAssertFalse(tab.isSelected)
    app.typeKey(.leftArrow, modifierFlags: [.command, .control])
    let selected = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "isSelected == true"), object: tab)
    XCTAssertEqual(XCTWaiter().wait(for: [selected], timeout: 5), .completed, "focus crosses")
    app.typeKey(.rightArrow, modifierFlags: [.command, .control])
    let left = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "isSelected == false"), object: tab)
    XCTAssertEqual(XCTWaiter().wait(for: [left], timeout: 5), .completed, "and back")
    app.typeKey("w", modifierFlags: .command)

    XCTAssertTrue(
      waitForRows(elements(app, prefix: "sidebar.open.workroom.standalone:"), 2),
      "back to two standalone rows")
    XCTAssertTrue(waitForRows(elements(app, prefix: "workroom.tab.standalone:"), 2))
  }

  /// A row's label and value: a StaticText's text may be in either.
  private func text(of row: XCUIElement) -> String {
    [row.label, row.value as? String ?? ""].joined(separator: " ")
  }

  /// Whether the one group's row (or title-bar tab, under `prefix`) shows `name`, the name the
  /// drop asked for, not its terminals' names.
  private func groupIsNamed(
    _ app: XCUIApplication, _ name: String, prefix: String = "sidebar.open.workroom.group:"
  ) -> Bool {
    let named = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", name, name)
    let row = elements(app, prefix: prefix).firstMatch
    return XCTWaiter().wait(
      for: [XCTNSPredicateExpectation(predicate: named, object: row)], timeout: 6) == .completed
  }

  /// `click(forDuration:thenDragTo:)`, the mouse drag: on macOS 27 `press` posts no mouse events
  /// from an element, so nothing drags (#269).
  private func drag(_ from: XCUIElement, to: XCUIElement, dy: CGFloat = 0.5) {
    from.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
      forDuration: 0.6,
      thenDragTo: to.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: dy)))
  }

  /// A standalone terminal's row let go over the middle of another's asks for a name: Cancel
  /// leaves both as they were; a name makes a group of the two under it, in the destination's
  /// place. Let go at another's edge, it only reorders, and asks nothing.
  func testDroppingAStandaloneRowOnAnotherGroupsThemAndAtItsEdgeReorders() {
    let app = launchedApp(standalone: 3)
    let rows = seeded + ["standalone:00000000-0000-0000-0000-000000000653"]
    let first = element(app, "sidebar.open.workroom.\(rows[0])")
    let second = element(app, "sidebar.open.workroom.\(rows[1])")
    let third = element(app, "sidebar.open.workroom.\(rows[2])")
    XCTAssertTrue(first.waitForExistence(timeout: 15))
    XCTAssertTrue(third.waitForExistence(timeout: 5))

    // At the top edge of the first: the third goes above it, and nothing groups.
    drag(third, to: first, dy: 0.1)
    let reordered = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in third.frame.minY < first.frame.minY }, object: nil)
    XCTAssertEqual(XCTWaiter().wait(for: [reordered], timeout: 6), .completed, "it reorders")
    let groups = elements(app, prefix: "sidebar.open.workroom.group:")
    XCTAssertTrue(waitForRows(groups, 0, timeout: 1), "and groups nothing")

    XCTAssertFalse(
      app.textFields["terminalGroup.name.field"].exists, "a reorder asks for no name")

    // Over the middle of the first, cancelled: nothing groups.
    drag(second, to: first)
    app.answerNewGroupName(nil)
    XCTAssertTrue(waitForRows(groups, 0, timeout: 2), "Cancel groups nothing")
    XCTAssertTrue(
      waitForRows(elements(app, prefix: "sidebar.open.workroom.standalone:"), 3), "all three stay")

    // Again, named: the second joins it in a group under that name.
    drag(second, to: first)
    app.answerNewGroupName("Build")
    XCTAssertTrue(waitForRows(groups, 1), "the two become a group")
    XCTAssertTrue(
      waitForRows(elements(app, prefix: "sidebar.open.workroom.standalone:"), 1),
      "the third is left alone")
    XCTAssertTrue(groupIsNamed(app, "Build"), "under the name given")
    XCTAssertLessThan(third.frame.minY, groups.firstMatch.frame.minY, "in the first's place")
  }

  /// A workroom terminal's tab let go on a standalone terminal's row groups the two.
  func testATabDroppedOnAStandaloneRowGroupsThem() {
    let app = launchedApp(standalone: 1)
    let row = element(app, "sidebar.open.workroom.\(seeded[0])")
    let chip = element(app, "terminal.tab.Terminal 1")
    XCTAssertTrue(chip.waitForExistence(timeout: 15), "the fixture workroom's terminal tab")
    XCTAssertTrue(row.waitForExistence(timeout: 5))

    drag(chip, to: row)
    app.answerNewGroupName("Ops")

    XCTAssertTrue(waitForRows(elements(app, prefix: "sidebar.open.workroom.group:"), 1), "a group")
    XCTAssertTrue(waitForRows(elements(app, prefix: "sidebar.open.workroom.standalone:"), 0))
    XCTAssertTrue(groupIsNamed(app, "Ops"), "under the name given")
  }

  /// A workroom terminal's tab let go on a standalone terminal's title-bar tab groups the two.
  func testATabDroppedOnAStandaloneTitleBarTabGroupsThem() {
    let app = launchedApp(standalone: 1)
    let tab = element(app, "workroom.tab.\(seeded[0])")
    let chip = element(app, "terminal.tab.Terminal 1")
    XCTAssertTrue(chip.waitForExistence(timeout: 15), "the fixture workroom's terminal tab")
    XCTAssertTrue(tab.waitForExistence(timeout: 5))

    drag(chip, to: tab)
    app.answerNewGroupName("Ops")

    XCTAssertTrue(waitForRows(elements(app, prefix: "workroom.tab.group:"), 1), "a group's tab")
    XCTAssertTrue(waitForRows(elements(app, prefix: "workroom.tab.standalone:"), 0))
    XCTAssertTrue(groupIsNamed(app, "Ops", prefix: "workroom.tab.group:"), "under the name given")
  }
}
