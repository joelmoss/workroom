import XCTest

/// Flat tabs (#1005): one row of tabs in the title bar and none above the panes, every tab
/// reachable when they overflow, the buttons beside them, and a drag along the bar.
final class FlatTabsUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  private func launch(flat: Bool = true, frame: String, _ arguments: [String] = [])
    -> XCUIApplication
  {
    let app = XCUIApplication()
    app.launchArguments +=
      [
        "-WorkroomUITestFixture", "1", "-ApplePersistenceIgnoreState", "YES",
        "-WorkroomUITestFlatTabs", flat ? "1" : "0", "-WorkroomUITestWindowFrame", frame,
      ] + arguments
    app.launch()
    addTeardownBlock { app.terminate() }
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    return app
  }

  private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// The tabs, whichever row they are in: `terminal.tab.<title>`.
  private func tabs(_ app: XCUIApplication) -> XCUIElementQuery {
    app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier BEGINSWITH 'terminal.tab.' AND NOT (identifier CONTAINS 'splitBracket')"
      ))
  }

  private func wait(_ timeout: TimeInterval = 10, for condition: @escaping () -> Bool) -> Bool {
    let predicate = NSPredicate { _, _ in condition() }
    return XCTWaiter().wait(
      for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout)
      == .completed
  }

  /// What the bar holds, for a failure's message.
  private func names(_ bar: XCUIElementQuery) -> String {
    bar.allElementsBoundByIndex.map { "\($0.identifier)=\($0.label)" }.joined(separator: "; ")
  }

  /// Takes the pointer off the bar: a tab under it has its ✕ as a second element of the same name,
  /// which would put every later one's place out.
  private func leaveBar(_ app: XCUIApplication) {
    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).hover()
  }

  /// Clicks a tab near its start, clear of the ✕ at its end, once it has stopped moving.
  private func choose(_ tab: XCUIElement) {
    var last = CGRect.null
    _ = wait(5) {
      defer { last = tab.frame }
      return tab.frame == last
    }
    tab.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).click()
  }

  private func shoot(_ app: XCUIApplication, _ name: String) {
    let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  private var many: [String] {
    ["-WorkroomUITestWorkroomCount", "5", "-WorkroomUITestTerminalTabs", "11"]
  }

  /// Fifteen tabs over five workrooms, at the window's smallest and at a large size: all in the
  /// title bar, the last one shown when it is chosen, the buttons still beside them.
  func testFifteenTabsStayReachableAtTheSmallestAndLargestSizes() {
    for (size, frame) in [
      ("small", "{{0, 80}, {900, 560}}"), ("large", "{{0, 40}, {1900, 1000}}"),
    ] {
      let app = launch(frame: frame, many)
      let bar = tabs(app)
      XCTAssertTrue(wait { bar.count == 15 }, "\(size): every tab, once: \(bar.count)")
      let window = app.windows.firstMatch.frame
      XCTAssertTrue(
        bar.allElementsBoundByIndex.allSatisfy { $0.frame.minY < window.minY + 45 },
        "\(size): none in a strip above the panes")
      let plus = element(app, "NewTerminal")
      shoot(app, "flat-\(size)-first")

      app.typeKey("9", modifierFlags: .command)
      let ninth = bar.element(boundBy: 8)
      XCTAssertTrue(
        wait { ninth.isSelected && ninth.frame.maxX <= plus.frame.minX }, "\(size): ⌘9 shows it")
      // To the end of the row, past what the keys reach.
      ninth.scroll(byDeltaX: -4000, deltaY: 0)
      leaveBar(app)
      let last = bar.element(boundBy: 14)
      XCTAssertTrue(wait { last.frame.maxX <= plus.frame.minX }, "\(size): scrolled to the last")
      choose(last)
      leaveBar(app)
      XCTAssertTrue(wait { last.isSelected }, "\(size): the last is chosen")
      XCTAssertTrue(plus.isHittable, "\(size): the new-terminal button stays")
      shoot(app, "flat-\(size)-last")
      // Each workroom button is there beside a full row, and opens its own picker.
      for (button, picker) in [
        ("OpenWorkroom", "openWorkroom.filter"), ("NewWorkroom", "newWorkroom.filter"),
      ] {
        XCTAssertTrue(element(app, button).isHittable, "\(size): \(button) stays")
        element(app, button).click()
        let shown = element(app, picker)
        XCTAssertTrue(shown.waitForExistence(timeout: 5), "\(size): \(button) opens \(picker)")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(shown.waitForNonExistence(timeout: 5), "\(size): \(picker) closes")
      }
      app.terminate()
    }
  }

  /// "+" opens a terminal in the selected workroom, beside its others, and a tab dragged along the
  /// bar lands where it is let go, still its workroom's.
  func testANewTerminalAndADragAlongTheBar() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      ["-WorkroomUITestWorkroomCount", "3", "-WorkroomUITestStandaloneTerminals", "1"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 4 }, names(bar))
    element(app, "NewTerminal").click()
    leaveBar(app)
    XCTAssertTrue(wait { bar.count == 5 }, names(bar))
    XCTAssertTrue(bar.element(boundBy: 1).isSelected, "after its workroom's last tab")
    let label = bar.element(boundBy: 1).label
    shoot(app, "flat-mixed")

    let from = bar.element(boundBy: 1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    let to = bar.element(boundBy: 3).coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
    from.click(
      forDuration: 0.3, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
    leaveBar(app)
    XCTAssertTrue(wait { bar.element(boundBy: 3).isSelected }, "it moved two places")
    XCTAssertEqual(bar.element(boundBy: 3).label, label, "and is its own workroom's still")
    shoot(app, "flat-dragged")
  }

  /// Side by side workrooms have no strips either, their tabs together in the bar, and the setting
  /// brings the grouped tabs and their strips back while the app runs.
  func testSplitsShowAndTheSettingSwitchesLive() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestWorkroomSplit", "1", "-WorkroomUITestWorkroomCount", "2",
        "-WorkroomUITestProgramStatus", "1",
      ])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count >= 6 }, "\(bar.count)")
    let count = bar.count
    shoot(app, "flat-split")

    app.typeKey(",", modifierFlags: .command)
    let appearance = app.descendants(matching: .any).matching(
      NSPredicate(format: "label == 'Appearance' OR value == 'Appearance'")
    ).firstMatch
    XCTAssertTrue(appearance.waitForExistence(timeout: 10))
    appearance.click()
    let toggle = element(app, "settings.control.groupTabsByWorkroom")
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    toggle.click()
    let workroomTabs = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'workroom.tab.'"))
    XCTAssertTrue(wait { workroomTabs.count > 0 }, "grouped tabs are back")
    toggle.click()
    XCTAssertTrue(wait { workroomTabs.count == 0 && bar.count == count }, "and flat ones again")
  }

  /// The grouped look, for comparison with the shots above.
  func testGroupedTabsForComparison() {
    let app = launch(flat: false, frame: "{{0, 40}, {1500, 800}}", many)
    XCTAssertTrue(wait { self.tabs(app).count >= 1 })
    shoot(app, "grouped")
  }
}
