import XCTest

/// Flat tabs (#1005): one row of tabs in the title bar and none above the panes, every tab
/// reachable when they overflow, the buttons beside them, drags along the bar and into the panes,
/// and a tab's menu.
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
    // Wherever the last test left the pointer.
    leaveBar(app)
    return app
  }

  private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// The tabs, whichever row they are in: `terminal.tab.<title>`.
  private func tabs(_ app: XCUIApplication) -> XCUIElementQuery {
    app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier BEGINSWITH 'terminal.tab.' AND NOT (identifier CONTAINS 'waitingEdge')"
      ))
  }

  private func wait(_ timeout: TimeInterval = 10, for condition: @escaping () -> Bool) -> Bool {
    let predicate = NSPredicate { _, _ in condition() }
    return XCTWaiter().wait(
      for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout)
      == .completed
  }

  /// The tabs left to right.
  private func inOrder(_ bar: XCUIElementQuery) -> [XCUIElement] {
    bar.allElementsBoundByIndex.map { ($0, $0.frame.minX) }.sorted { $0.1 < $1.1 }.map(\.0)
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
    settle(tab)
    tab.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).click()
  }

  /// Waits for `tab` to stop moving, as a scroll of the bar goes on after the last wheel event.
  private func settle(_ tab: XCUIElement) {
    var frame = CGRect.null
    var still = 0
    _ = wait(8) {
      let now = tab.frame
      still = now == frame ? still + 1 : 0
      frame = now
      Thread.sleep(forTimeInterval: 0.2)
      return still >= 3
    }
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
      let plus = element(app, "TitleBar.NewTerminal")
      XCTAssertLessThan(
        window.maxX - element(app, "NewWorkroom").frame.maxX, 24, "\(size): at the far right")
      shoot(app, "flat-\(size)-first")

      app.typeKey("9", modifierFlags: .command)
      let ninth = bar.element(boundBy: 8)
      XCTAssertTrue(
        wait { ninth.isSelected && ninth.frame.maxX <= plus.frame.minX }, "\(size): ⌘9 shows it")
      // To the end of the row, past what the keys reach. The pointer is there first, as a hand's is:
      // a wheel that starts as it arrives goes to what was under it before, not to the bar.
      ninth.hover()
      Thread.sleep(forTimeInterval: 0.5)
      ninth.scroll(byDeltaX: -4000, deltaY: 0)
      settle(bar.element(boundBy: 0))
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

  /// With the bar overflowing, the selected tab is in view again when the tabs come back: hiding them
  /// scrolls the empty run back to its start.
  func testShowingTheTabsAgainRevealsTheSelectedTab() {
    let app = launch(frame: "{{0, 80}, {900, 560}}", many)
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 15 }, "\(bar.count)")
    let plus = element(app, "TitleBar.NewTerminal")
    app.typeKey("9", modifierFlags: .command)
    let ninth = bar.element(boundBy: 8)
    XCTAssertTrue(wait { ninth.isSelected && ninth.frame.maxX <= plus.frame.minX }, "⌘9 shows it")
    settle(ninth)

    // Twice, as the second starts from what the first left.
    for round in 1...2 {
      ninth.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).rightClick()
      let hide = app.menuItems["Show Tabs"]
      XCTAssertTrue(hide.waitForExistence(timeout: 5), "\(round): the tab's menu")
      hide.click()
      XCTAssertTrue(wait { bar.count == 0 }, "\(round): the tabs hide")
      plus.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        .withOffset(CGVector(dx: -150, dy: 0)).rightClick()
      let show = app.menuItems["Show Tabs"]
      XCTAssertTrue(show.waitForExistence(timeout: 5), "\(round): the bar's menu")
      show.click()
      leaveBar(app)
      XCTAssertTrue(wait { bar.count == 15 }, "\(round): the tabs come back")
      settle(ninth)
      XCTAssertTrue(ninth.isSelected, "\(round)")
      XCTAssertLessThanOrEqual(ninth.frame.maxX, plus.frame.minX, "\(round): in view again")
      XCTAssertTrue(ninth.isHittable, "\(round)")
    }
  }

  /// "+" opens a terminal in the selected workroom, beside its others, and a tab dragged along the
  /// bar lands where it is let go among them, and past their end is a standalone terminal.
  func testANewTerminalAndADragAlongTheBar() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestWorkroomCount", "3", "-WorkroomUITestTerminalTabs", "2",
        "-WorkroomUITestStandaloneTerminals", "1",
      ])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 5 }, names(bar))
    element(app, "TitleBar.NewTerminal").click()
    leaveBar(app)
    XCTAssertTrue(wait { bar.count == 6 }, names(bar))
    func selected() -> Int? { inOrder(bar).firstIndex { $0.isSelected } }
    let start = selected() ?? -1
    XCTAssertGreaterThanOrEqual(start, 2, "after its workroom's last tab")
    let label = inOrder(bar)[start].label
    shoot(app, "flat-mixed")

    func drag(_ index: Int, to target: Int, at x: CGFloat) {
      let tabs = inOrder(bar)
      tabs[index].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click(
        forDuration: 0.3,
        thenDragTo: tabs[target].coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)),
        withVelocity: .slow, thenHoldForDuration: 0.3)
      leaveBar(app)
    }
    drag(start, to: start - 2, at: 0.1)
    XCTAssertTrue(wait { selected() == start - 2 }, "first of its workroom's: \(names(bar))")
    XCTAssertEqual(inOrder(bar)[start - 2].label, label, "and is its own workroom's still")
    shoot(app, "flat-dragged")
    // Past the standalone terminal after them.
    drag(start - 2, to: start + 1, at: 0.9)
    XCTAssertTrue(
      wait { self.inOrder(bar).filter { !$0.label.contains("UITestProject") }.count == 2 },
      "out of its workroom: \(names(bar))")
    XCTAssertTrue(wait { selected() == start + 1 }, "after the other one: \(names(bar))")
    shoot(app, "flat-dragged-out")
  }

  /// A pane dragged by its title bar lands among the flat tabs: in a group where it is let go, and in
  /// the space beside them on its own.
  func testAPaneDraggedByItsTitleBarLandsAmongTheTabs() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}", ["-WorkroomUITestTerminalGroup", "1"])
    let bar = tabs(app)
    func members() -> [XCUIElement] { inOrder(bar).filter { $0.label.contains(", Ops") } }
    XCTAssertTrue(wait { members().count == 2 }, names(bar))
    let count = bar.count
    func dragPane(to end: XCUICoordinate) {
      let pane = element(app, "terminal.pane.titlebar")
      pane.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).click(
        forDuration: 0.4, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.6)
      leaveBar(app)
    }
    dragPane(to: members()[0].coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)))
    XCTAssertTrue(wait { members().count == 3 }, "into Ops: \(names(bar))")
    XCTAssertTrue(wait { members()[0].isSelected }, "before its first: \(names(bar))")
    shoot(app, "pane-joined")

    dragPane(
      to: element(app, "TitleBar.NewTerminal").coordinate(
        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
      ).withOffset(CGVector(dx: -120, dy: 0)))
    XCTAssertTrue(wait { members().count == 2 }, "out of Ops: \(names(bar))")
    XCTAssertEqual(bar.count, count, names(bar))
    XCTAssertTrue(wait { self.inOrder(bar).last?.isSelected == true }, "last: \(names(bar))")
    shoot(app, "pane-alone")
  }

  /// A tab dragged along the bar onto another group's tabs joins it, and clear of every group goes
  /// alone. A group's only tab, let go on the middle of another group, takes the group into it.
  func testATabDraggedIntoAndOutOfAGroup() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      ["-WorkroomUITestTerminalGroup", "1", "-WorkroomUITestSecondTerminalGroup", "1"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count >= 4 }, names(bar))
    let count = bar.count
    func members(_ group: String) -> [XCUIElement] {
      inOrder(bar).filter { $0.label.contains(", \(group)") }
    }
    XCTAssertEqual(members("Ops").count, 2, names(bar))
    XCTAssertEqual(members("Dev").count, 1, names(bar))
    func drag(_ tab: XCUIElement, to end: XCUICoordinate) {
      tab.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
        forDuration: 0.3, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.5)
      leaveBar(app)
    }

    drag(
      members("Ops")[0],
      to: members("Dev")[0].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)))
    XCTAssertTrue(
      wait { members("Dev").count == 2 && members("Ops").count == 1 }, "into Dev: \(names(bar))")
    shoot(app, "groups-joined")

    // The empty bar before the buttons.
    let plus = element(app, "TitleBar.NewTerminal")
    drag(
      members("Dev")[0],
      to: plus.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        .withOffset(CGVector(dx: -120, dy: 0)))
    XCTAssertTrue(wait { members("Dev").count == 1 }, "out of Dev: \(names(bar))")
    XCTAssertEqual(bar.count, count, names(bar))
    let last = inOrder(bar)[count - 1]
    XCTAssertFalse(last.label.contains(", Dev") || last.label.contains(", Ops"), names(bar))
    shoot(app, "groups-left")

    drag(
      last, to: members("Ops")[0].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)))
    XCTAssertTrue(wait { members("Ops").count == 2 }, "into Ops: \(names(bar))")

    // Dev's only tab, on the middle of Ops' two: one group.
    settle(members("Dev")[0])
    drag(
      members("Dev")[0],
      to: members("Ops")[0].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
    XCTAssertTrue(
      wait { members("Dev").isEmpty && members("Ops").count == 3 }, "merged: \(names(bar))")
    XCTAssertEqual(bar.count, count, names(bar))
    shoot(app, "groups-merged")
  }

  /// A tab let go on the middle of a standalone terminal's asks for a name, and makes a group.
  func testATabDroppedOnAStandaloneTerminalMakesAGroup() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestTerminalTabs", "2", "-WorkroomUITestStandaloneTerminals", "1",
      ])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 3 }, names(bar))
    func alone() -> [XCUIElement] {
      inOrder(bar).filter { !$0.label.contains("UITestProject") }
    }
    XCTAssertEqual(alone().count, 1, names(bar))
    let dragged = inOrder(bar).first { $0.label.contains("UITestProject") } ?? bar.firstMatch
    dragged.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
      forDuration: 0.3,
      thenDragTo: alone()[0].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 0.5)
    let field = app.sheets.textFields.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 5), "it asks for a name")
    field.typeKey("a", modifierFlags: .command)
    field.typeText("Pair\n")
    leaveBar(app)
    XCTAssertTrue(
      wait { self.inOrder(bar).filter { $0.label.contains(", Pair") }.count == 2 }, names(bar))
    shoot(app, "groups-named")
  }

  /// The traffic lights, the bar's buttons and the tabs are centred on one line, in both layouts.
  /// AppKit puts the lights back in its own row as it lays the window out, so also after a resize.
  func testEverythingInTheTitleBarIsOnOneLine() {
    for flat in [true, false] {
      let app = launch(flat: flat, frame: "{{100, 80}, {1200, 700}}")
      let window = app.windows.firstMatch
      let workroomTabs = app.descendants(matching: .any).matching(
        NSPredicate(format: "identifier BEGINSWITH 'workroom.tab.'"))
      let tab = (flat ? tabs(app) : workroomTabs).firstMatch
      XCTAssertTrue(tab.waitForExistence(timeout: 10))
      func check(_ when: String) {
        for part in [
          window.buttons[XCUIIdentifierCloseWindow].firstMatch,
          window.buttons[XCUIIdentifierMinimizeWindow].firstMatch,
          window.buttons[XCUIIdentifierFullScreenWindow].firstMatch,
          element(app, "toolbar.toggleSidebar"), element(app, "TitleBar.NewTerminal"),
        ] {
          XCTAssertEqual(
            part.frame.midY, tab.frame.midY, accuracy: 0.6, "flat \(flat), \(when): \(part)")
        }
      }
      check("at launch")
      let before = window.frame.size
      let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
        .withOffset(CGVector(dx: -1, dy: -1))
      corner.click(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: -150, dy: -80)))
      XCTAssertNotEqual(window.frame.size, before, "resized")
      check("resized")
      app.terminate()
    }
  }

  /// The bar is taller than the system's title bar, which answers a double-click only in its own
  /// height: one just above the bar's bottom edge zooms the window too.
  func testADoubleClickLowInTheTitleBarZoomsTheWindow() {
    // Whatever this Mac's own setting for a title bar double-click is.
    let app = launch(
      frame: "{{100, 80}, {1200, 700}}", ["-AppleActionOnDoubleClick", "Maximize"])
    XCTAssertTrue(wait { self.tabs(app).count == 1 })
    let window = app.windows.firstMatch
    let before = window.frame
    let button = app.buttons["TitleBar.NewTerminal"].firstMatch
    XCTAssertTrue(button.waitForExistence(timeout: 5))
    window.coordinate(withNormalizedOffset: .zero)
      .withOffset(CGVector(dx: button.frame.minX - before.minX - 80, dy: 38)).doubleClick()
    XCTAssertTrue(wait { window.frame.size != before.size }, "\(window.frame)")
  }

  /// Tabs closed one after another with the pointer held still: each time the next tab's ✕ is where
  /// the last one's was, and the rest widen only once the pointer leaves the bar.
  func testTabsCloseInARowUnderAStillPointer() {
    let app = launch(
      frame: "{{100, 80}, {1500, 700}}",
      ["-WorkroomUITestTerminalTabs", "9", "-confirmOnCloseTerminal", "0"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 9 }, names(bar))
    let window = app.windows.firstMatch
    let third = inOrder(bar)[2].frame
    XCTAssertGreaterThan(third.width, 100, "with room to widen")
    XCTAssertLessThan(third.width, 200)
    // The middle of its ✕ (`TabHoverCloseMetrics`), as a place in the window: one in the tab would
    // follow it.
    let close = window.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(
        dx: third.maxX - 11.5 - window.frame.minX, dy: third.midY - window.frame.minY))
    for _ in 0..<3 {
      close.click()
      Thread.sleep(forTimeInterval: 0.6)
    }
    leaveBar(app)
    XCTAssertTrue(wait { bar.count == 6 }, "each click closed one: \(names(bar))")
    XCTAssertTrue(
      wait { self.inOrder(bar)[0].frame.width > third.width + 20 }, "and the rest widen after")
  }

  /// Each tab says its workroom and that it has uncommitted changes, and a workroom's only tab dragged
  /// past another workroom's takes the workroom along: its terminal stays its own.
  func testAWorkroomsOnlyTabMovesTheWorkroom() throws {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestWorkroomCount", "3", "-WorkroomUITestTerminalTabs", "3",
        "-WorkroomUITestStandaloneTerminals", "1", "-WorkroomUITestAppearance", "dark",
      ])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 6 }, names(bar))
    XCTAssertTrue(
      wait {
        self.inOrder(bar)[0].label.contains(
          ", UITestProject / uitest-room, Working tree has changes")
      }, names(bar))
    let place = ", UITestProject / uitest-room-2"
    let only = inOrder(bar).filter { $0.label.contains(place) }
    XCTAssertEqual(only.count, 1, names(bar))
    XCTAssertFalse(inOrder(bar)[0].label.contains(place), names(bar))
    shoot(app, "workrooms")
    // Onto the first one's start, clear of the middle.
    try XCTUnwrap(only.first).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
      forDuration: 0.3,
      thenDragTo: inOrder(bar)[0].coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 0.3)
    leaveBar(app)
    XCTAssertTrue(wait { self.inOrder(bar)[0].label.contains(place) }, "first: \(names(bar))")
    XCTAssertEqual(
      inOrder(bar).filter { $0.label.contains(place) }.count, 1, "nothing joined: \(names(bar))")
    XCTAssertEqual(bar.count, 6, names(bar))
    shoot(app, "workrooms-moved")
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
    /// Every tab, once, in the title bar: a strip's would be the same tabs again, above the panes.
    func isFlat() -> Bool {
      let top = app.windows.containing(.any, identifier: "TitleBar.NewTerminal").firstMatch.frame
      let shown = bar.allElementsBoundByIndex
      return shown.count == 6 && shown.allSatisfy { $0.frame.minY < top.minY + 45 }
    }
    XCTAssertTrue(wait { isFlat() }, names(bar))
    shoot(app, "flat-split")

    app.typeKey(",", modifierFlags: .command)
    let appearance = app.descendants(matching: .any).matching(
      NSPredicate(format: "label == 'Appearance' OR value == 'Appearance'")
    ).firstMatch
    XCTAssertTrue(appearance.waitForExistence(timeout: 10))
    appearance.click()
    let grouping = element(app, "settings.control.groupTabsByWorkroom")
    XCTAssertTrue(grouping.waitForExistence(timeout: 10))
    XCTAssertEqual("\(grouping.value ?? "")", "Never", "one row")

    grouping.click()
    app.menuItems["In the title bar"].firstMatch.click()
    let workroomTabs = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'workroom.tab.'"))
    XCTAssertTrue(wait { workroomTabs.count > 0 }, "grouped tabs are back")
    XCTAssertTrue(wait { bar.count > 0 && !isFlat() }, "and the strips: \(names(bar))")

    // A strip's tab is as wide as its title, so without the folder it is narrower.
    let folders = element(app, "settings.control.showTabFolders")
    let wide = bar.element(boundBy: 0).frame.width
    folders.click()
    XCTAssertTrue(wait { bar.element(boundBy: 0).frame.width < wide - 20 }, "no folder")
    folders.click()
    XCTAssertTrue(wait { bar.element(boundBy: 0).frame.width == wide }, "and back again")
    grouping.click()
    app.menuItems["Never"].firstMatch.click()
    XCTAssertTrue(wait { workroomTabs.count == 0 && isFlat() }, "and flat ones again")

    // Without its folder a tab is as wide as before, and is still called the same.
    let first = bar.element(boundBy: 0)
    let (width, label) = (first.frame.width, first.label)
    folders.click()
    XCTAssertTrue(wait { "\(folders.value ?? "")" == "0" })
    XCTAssertEqual(first.frame.width, width)
    XCTAssertEqual(first.label, label)
    let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    shot.name = "flat-no-folders"
    shot.lifetime = .keepAlways
    add(shot)
    folders.click()
  }

  /// A tab let go on its own workroom's panes splits them, and on another's splits the two
  /// workrooms; the tab stays where it belongs.
  func testATabDraggedIntoThePanesSplitsThem() {
    let app = launch(
      frame: "{{0, 40}, {1700, 900}}",
      ["-WorkroomUITestWorkroomCount", "3", "-WorkroomUITestTerminalTabs", "2"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 4 }, names(bar))
    func drop(_ index: Int, onPaneAt x: CGFloat) {
      let tab = bar.element(boundBy: index)
      let pane = element(app, "workroom.pane")
      tab.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
        forDuration: 0.3,
        thenDragTo: pane.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.6)),
        withVelocity: .slow, thenHoldForDuration: 0.4)
      leaveBar(app)
    }

    drop(0, onPaneAt: 0.9)
    XCTAssertTrue(
      wait { bar.element(boundBy: 0).label.contains("in a split of 2 tabs") }, "its own panes")
    XCTAssertFalse(bar.element(boundBy: 0).label.contains("workroom split"), names(bar))
    let label = bar.element(boundBy: 2).label
    drop(2, onPaneAt: 0.95)
    XCTAssertTrue(
      wait { bar.element(boundBy: 2).label.contains("in a workroom split") }, "another workroom's")
    XCTAssertTrue(
      bar.element(boundBy: 0).label.contains("in a split of 2 tabs"), "the first split stays")
    XCTAssertEqual(bar.count, 4, "nothing moved between workrooms: \(names(bar))")
    XCTAssertTrue(bar.element(boundBy: 2).isSelected)
    XCTAssertTrue(bar.element(boundBy: 2).label.hasPrefix(label), bar.element(boundBy: 2).label)
    XCTAssertFalse(bar.element(boundBy: 3).label.contains("workroom split"), names(bar))
    shoot(app, "flat-nested-splits")
  }

  /// A tab dragged out of the window gets a window of its own, alone: its workroom and the rest of
  /// its tabs stay, and so does its own place in the bar.
  func testATabDraggedOutOfTheWindowGoesAlone() {
    let app = launch(
      frame: "{{0, 400}, {1100, 600}}",
      ["-WorkroomUITestWorkroomCount", "2", "-WorkroomUITestTerminalTabs", "2"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 3 }, names(bar))
    let windows = app.windows.count
    inOrder(bar)[0].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
      forDuration: 0.3,
      thenDragTo: app.windows.firstMatch.coordinate(
        withNormalizedOffset: CGVector(dx: 1.3, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 0.4)
    XCTAssertTrue(wait { app.windows.count == windows + 1 }, "a window of its own")
    XCTAssertTrue(wait { bar.count == 3 }, "every tab keeps its place: \(names(bar))")
    XCTAssertTrue(
      wait {
        self.inOrder(bar).map { $0.label.contains("another window") } == [true, false, false]
      },
      "the one dragged, still first: \(names(bar))")
  }

  /// A tab's menu says whose tabs it closes, and has its workroom's items in one submenu.
  func testATabsMenuNamesItsWorkroom() throws {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      ["-WorkroomUITestWorkroomCount", "2", "-WorkroomUITestTerminalTabs", "2"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 3 }, names(bar))
    bar.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
      .rightClick()
    let name = "UITestProject / uitest-room"
    XCTAssertNotNil(app.waitForHittableMenuItem(titled: "Close Others in \(name)", timeout: 5))
    XCTAssertNotNil(app.hittableMenuItem(titled: "Close All in \(name)"))
    let workroom = try XCTUnwrap(app.hittableMenuItem(titled: name), "its workroom's submenu")
    workroom.hover()
    XCTAssertNotNil(app.waitForHittableMenuItem(titled: "Delete Workroom…", timeout: 5))
    shoot(app, "flat-menu")
    app.typeKey(.escape, modifierFlags: [])
    app.typeKey(.escape, modifierFlags: [])

    leaveBar(app)
    XCTAssertTrue(wait { self.inOrder(bar)[1].isSelected }, "the one opened last: \(names(bar))")
    app.typeKey(.rightArrow, modifierFlags: [.command, .option])
    XCTAssertTrue(wait { self.inOrder(bar)[2].isSelected }, "into the next workroom")
    app.typeKey(.rightArrow, modifierFlags: [.command, .option])
    XCTAssertTrue(wait { self.inOrder(bar)[0].isSelected }, "and round to the first")
  }

  /// A waiting terminal scrolled off the end shows a button there that goes to it, and the
  /// sidebar's None lists the bar's order.
  func testAWaitingTabOffTheEndAndTheSidebarsOrder() {
    let app = launch(
      frame: "{{0, 80}, {900, 560}}",
      ["-WorkroomUITestProgramStatus", "1", "-WorkroomUITestWorkroomCount", "5"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 8 }, names(bar))
    app.typeKey("8", modifierFlags: .command)
    XCTAssertTrue(wait { bar.element(boundBy: 7).isSelected })
    let edge = element(app, "terminal.tab.waitingEdge.leading")
    XCTAssertTrue(edge.waitForExistence(timeout: 5), "the waiting tab is off the leading end")
    element(app, "sidebar.open.groupBy").click()
    app.menuItems["None"].firstMatch.click()
    let rows = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'sidebar.open.tab.'"))
    /// Each tab's title and workroom, which both lists say first.
    func said(_ elements: [XCUIElement]) -> [String] {
      elements.map { $0.label.components(separatedBy: ", ").prefix(2).joined(separator: ", ") }
    }
    XCTAssertTrue(
      wait {
        let listed = rows.allElementsBoundByIndex.map { ($0, $0.frame.minY) }
          .sorted { $0.1 < $1.1 }.map(\.0)
        return listed.count == 8 && said(listed) == said(self.inOrder(bar))
      },
      "\(said(rows.allElementsBoundByIndex)) against \(names(bar))")
    shoot(app, "flat-waiting-and-sidebar")
    edge.click()
    XCTAssertTrue(wait { bar.element(boundBy: 1).isSelected }, names(bar))
  }

  /// Each pane of a split within a group has a button that takes it out, its terminal still open; a
  /// pane on its own has none.
  func testAPaneOfAGroupsSplitHasItsWayOut() {
    let app = launch(
      frame: "{{0, 40}, {1700, 900}}", ["-WorkroomUITestTerminalGroup", "1"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count >= 3 }, names(bar))
    guard let tab = inOrder(bar).first(where: { $0.label.contains(", Ops") }) else {
      return XCTFail(names(bar))
    }
    choose(tab)
    leaveBar(app)
    func members() -> [XCUIElement] { inOrder(bar).filter { $0.label.contains(", Ops") } }
    XCTAssertTrue(wait { members().contains { $0.isSelected } }, "in Ops: \(names(bar))")
    XCTAssertEqual(members().count, 2, names(bar))
    let remove = app.buttons.matching(identifier: "pane.toolbar.removeFromSplit")
    let split = app.buttons.matching(identifier: "pane.toolbar.splitRight")
    XCTAssertTrue(wait { split.count == 1 })
    XCTAssertEqual(remove.count, 0, "nothing to leave")
    let count = bar.count

    split.firstMatch.click()
    XCTAssertTrue(wait { remove.count == 2 && bar.count == count + 1 }, names(bar))
    XCTAssertEqual(members().count, 3, "the new one is in Ops: \(names(bar))")
    shoot(app, "group-own-split")

    remove.element(boundBy: 0).click()
    XCTAssertTrue(wait { remove.count == 0 && split.count == 1 }, "shown on its own")
    XCTAssertEqual(bar.count, count + 1, "and nothing closed: \(names(bar))")
  }

  /// A standalone terminal's tab dragged from the bar into the Open Tabs view lifts its row there: let
  /// go at the last row's lower edge it goes after it, in both lists, and joins nothing.
  func testAStandaloneTabReordersItsRowInTheSidebar() throws {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestStandaloneTerminals", "1", "-WorkroomUITestTerminalGroup", "1",
        "-WorkroomUITestSecondTerminalGroup", "1",
      ])
    let alone = "sidebar.open.workroom.standalone:00000000-0000-0000-0000-000000000651"
    let bar = tabs(app)
    XCTAssertTrue(element(app, alone).waitForExistence(timeout: 10))
    XCTAssertTrue(wait { self.inOrder(bar).contains { $0.label.contains(", Dev") } }, names(bar))
    /// The rows of the Open Tabs view, top to bottom.
    func rows() -> [String] {
      var seen = Set<String>()
      return app.descendants(matching: .any).matching(
        NSPredicate(format: "identifier BEGINSWITH 'sidebar.open.workroom.'")
      ).allElementsBoundByIndex.map { ($0.identifier, $0.frame) }.filter { $0.1.height > 0 }
        .sorted { $0.1.minY < $1.1.minY }.map(\.0).filter { seen.insert($0).inserted }
    }
    func isAlone(_ tab: XCUIElement) -> Bool {
      !tab.label.contains(", Ops") && !tab.label.contains(", Dev")
        && !tab.label.contains("UITestProject")
    }
    let own = try XCTUnwrap(inOrder(bar).first(where: isAlone), names(bar))
    let before = rows()
    XCTAssertNotEqual(before.last, alone)
    let last = element(app, try XCTUnwrap(before.last))
    own.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
      forDuration: 0.4,
      thenDragTo: last.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
      withVelocity: .slow, thenHoldForDuration: 0.5)
    leaveBar(app)
    XCTAssertTrue(wait { rows() == before.filter { $0 != alone } + [alone] }, "\(rows())")
    XCTAssertTrue(
      wait { self.inOrder(bar).last.map(isAlone) == true }, "and the bar follows: \(names(bar))")
  }

  /// In the sidebar's None, a tab let go on the middle of another workroom's row moves there.
  func testARowDroppedOnAnotherWorkroomsRowMovesThere() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      ["-WorkroomUITestWorkroomCount", "2", "-WorkroomUITestTerminalTabs", "2"])
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 3 }, names(bar))
    element(app, "sidebar.open.groupBy").click()
    app.menuItems["None"].firstMatch.click()
    let rows = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'sidebar.open.tab.'"))
    XCTAssertTrue(wait { rows.count == 3 }, "\(rows.count)")
    // The list animates from one grouping to the other.
    Thread.sleep(forTimeInterval: 1)
    // Its workroom is last in its label, after its title, which has the folder it is in.
    let place = ", UITestProject / uitest-room-2"
    XCTAssertTrue(bar.element(boundBy: 2).label.contains(place), names(bar))
    let last = rows.element(boundBy: 2).coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
    let second = rows.element(boundBy: 1).coordinate(
      withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
    last.click(forDuration: 0.4, thenDragTo: second, withVelocity: .slow, thenHoldForDuration: 0.6)
    XCTAssertTrue(
      wait {
        bar.allElementsBoundByIndex.allSatisfy {
          $0.label.contains(", UITestProject / uitest-room") && !$0.label.contains(place)
        }
      }, names(bar))
    XCTAssertEqual(bar.count, 3, names(bar))
  }

  /// The grouped look, for comparison with the shots above.
  func testGroupedTabsForComparison() {
    let app = launch(flat: false, frame: "{{0, 40}, {1500, 800}}", many)
    let workrooms = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'workroom.tab.'"))
    XCTAssertTrue(wait { workrooms.count == 5 }, "a tab per workroom: \(workrooms.count)")
    XCTAssertTrue(wait { self.tabs(app).count == 11 }, "and one's strip: \(names(tabs(app)))")
    shoot(app, "grouped")
  }
}
