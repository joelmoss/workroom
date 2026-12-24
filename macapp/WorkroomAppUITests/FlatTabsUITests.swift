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

  /// The tabs left to right. A query lists those that follow a name after all the others.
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
    XCTAssertTrue(element(app, "flatTab.group.Ops").waitForExistence(timeout: 10))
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

  /// Folding a workroom scrolled to, and its menu's Expand, leave the bar where it is, though the tab
  /// with the keyboard is out of sight.
  func testExpandingAFoldedNameStaysThere() {
    let app = launch(frame: "{{0, 80}, {900, 560}}", many)
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 15 }, names(bar))
    let plus = element(app, "TitleBar.NewTerminal")
    let window = app.windows.firstMatch.frame
    let first = inOrder(bar)[1]
    first.hover()
    Thread.sleep(forTimeInterval: 0.5)
    first.scroll(byDeltaX: -4000, deltaY: 0)
    let name = element(app, "flatTab.group.uitest-room-5")
    settle(name)
    func isShown() -> Bool {
      name.frame.minX > window.minX + 90 && name.frame.maxX <= plus.frame.minX
    }
    XCTAssertTrue(wait { isShown() }, "\(name.frame)")
    name.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    XCTAssertTrue(wait { name.value as? String == "collapsed" }, "it folds")
    // Longer than the fold, and any scroll after it, take.
    Thread.sleep(forTimeInterval: 1.5)
    XCTAssertTrue(isShown(), "folding stays there: \(name.frame)")
    name.rightClick()
    let expand = app.menuItems["Expand"].firstMatch
    XCTAssertTrue(expand.waitForExistence(timeout: 5), "its menu")
    expand.click()
    XCTAssertTrue(wait { name.value as? String == "expanded" }, "it unfolds")
    Thread.sleep(forTimeInterval: 1.5)
    XCTAssertTrue(isShown(), "expanding stays there: \(name.frame)")
    shoot(app, "expanded-in-place")
  }

  /// A tab dragged along the bar onto another group's tabs joins it, onto a folded group's name too,
  /// and clear of every group goes alone.
  func testATabDraggedIntoAndOutOfAGroup() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      ["-WorkroomUITestTerminalGroup", "1", "-WorkroomUITestSecondTerminalGroup", "1"])
    let bar = tabs(app)
    let ops = element(app, "flatTab.group.Ops")
    let dev = element(app, "flatTab.group.Dev")
    XCTAssertTrue(ops.waitForExistence(timeout: 10))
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

    ops.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    leaveBar(app)
    XCTAssertTrue(wait { ops.value as? String == "collapsed" }, names(bar))
    settle(ops)
    drag(
      inOrder(bar).last ?? last,
      to: ops.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
    XCTAssertTrue(wait { ops.label.contains("2 tabs") }, "onto the folded name: \(ops.label)")

    // A group on another, by its name: one group.
    XCTAssertTrue(wait { members("Dev").count == 1 }, names(bar))
    settle(dev)
    let into = members("Ops")
    drag(dev, to: into[0].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
    XCTAssertTrue(wait { !dev.exists && members("Ops").count == 3 }, "merged: \(names(bar))")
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
    let pair = element(app, "flatTab.group.Pair")
    XCTAssertTrue(pair.waitForExistence(timeout: 10), names(bar))
    XCTAssertTrue(wait { pair.label.contains("2 tabs") }, pair.label)
    shoot(app, "groups-named")
  }

  /// A workroom's name folds its tabs away, says how many there are, and drags the workroom.
  func testAWorkroomFoldsByItsNameAndMovesWhole() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestWorkroomCount", "3", "-WorkroomUITestTerminalTabs", "3",
        "-WorkroomUITestStandaloneTerminals", "1", "-WorkroomUITestAppearance", "dark",
      ])
    let bar = tabs(app)
    let first = element(app, "flatTab.group.uitest-room")
    let second = element(app, "flatTab.group.uitest-room-2")
    XCTAssertTrue(first.waitForExistence(timeout: 10))
    XCTAssertTrue(wait { bar.count == 6 }, names(bar))
    XCTAssertTrue(first.label.contains("workroom, 3 tabs"), first.label)
    XCTAssertTrue(first.label.contains("dirty"), "its uncommitted changes: \(first.label)")
    XCTAssertEqual(first.value as? String, "expanded")
    shoot(app, "workrooms-unfolded")

    func click(_ name: XCUIElement) {
      name.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
      leaveBar(app)
    }
    click(second)
    XCTAssertTrue(wait { bar.count == 5 && second.value as? String == "collapsed" }, names(bar))
    click(first)
    XCTAssertTrue(wait { bar.count == 2 && first.isSelected }, names(bar))
    XCTAssertTrue(first.label.contains("showing"), first.label)
    shoot(app, "workrooms-folded")

    XCTAssertLessThan(first.frame.minX, second.frame.minX)
    first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click(
      forDuration: 0.3,
      thenDragTo: second.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 0.3)
    leaveBar(app)
    XCTAssertTrue(wait { first.frame.minX > second.frame.minX }, "it moved past the other")
    click(first)
    XCTAssertTrue(wait { bar.count == 5 }, names(bar))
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
    let toggle = element(app, "settings.control.showGroupedTabs")
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    XCTAssertEqual("\(toggle.value ?? "")", "1", "on is one row")
    toggle.click()
    let workroomTabs = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'workroom.tab.'"))
    XCTAssertTrue(wait { workroomTabs.count > 0 }, "grouped tabs are back")
    XCTAssertTrue(wait { bar.count > 0 && !isFlat() }, "and the strips: \(names(bar))")
    toggle.click()
    XCTAssertTrue(wait { workroomTabs.count == 0 && isFlat() }, "and flat ones again")

    // Without its folder a tab is only as wide as its program, and is still called the same.
    let first = bar.element(boundBy: 0)
    let (width, label) = (first.frame.width, first.label)
    let folders = element(app, "settings.control.showTabFolders")
    folders.click()
    XCTAssertTrue(wait { first.frame.width < width - 20 }, "\(first.frame.width) of \(width)")
    XCTAssertEqual(first.label, label)
    let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    shot.name = "flat-no-folders"
    shot.lifetime = .keepAlways
    add(shot)
    folders.click()
    XCTAssertTrue(wait { first.frame.width == width })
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

  /// A terminal group's name folds its tabs away and shows them again, says which one has the
  /// keyboard while it is folded over it, and drags the group; going to a tab folded away unfolds it.
  func testATerminalGroupFoldsByItsNameAndMovesWhole() throws {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestTerminalGroup", "1", "-WorkroomUITestSecondTerminalGroup", "1",
        // A tray stands out most in the dark.
        "-WorkroomUITestAppearance", "dark",
      ])
    let bar = tabs(app)
    let ops = element(app, "flatTab.group.Ops")
    let dev = element(app, "flatTab.group.Dev")
    XCTAssertTrue(ops.waitForExistence(timeout: 10))
    // Ops has two terminals and Dev one; the rest are the workroom's.
    XCTAssertTrue(wait { bar.count >= 4 }, names(bar))
    let count = bar.count
    XCTAssertEqual(ops.value as? String, "expanded")
    XCTAssertTrue(ops.label.contains("2 tabs"), ops.label)
    shoot(app, "groups-unfolded")

    // ⌘1–9 count every tab, so the group's own places come from the bar before it folds.
    let inOps = (inOrder(bar).firstIndex { $0.label.contains(", Ops") } ?? 0) + 1
    func click(_ name: XCUIElement) {
      name.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
      leaveBar(app)
    }
    // From the workroom, so that folding hides no selection.
    let inWorkroom = bar.allElementsBoundByIndex.first {
      !$0.label.contains(", Ops") && !$0.label.contains(", Dev")
    }
    choose(inWorkroom ?? bar.element(boundBy: 0))
    leaveBar(app)
    click(ops)
    XCTAssertTrue(wait { bar.count == count - 2 }, names(bar))
    XCTAssertEqual(ops.value as? String, "collapsed")
    click(dev)
    XCTAssertTrue(wait { bar.count == count - 3 }, names(bar))
    shoot(app, "groups-folded")

    app.typeKey("\(inOps)", modifierFlags: .command)
    XCTAssertTrue(wait { bar.count == count - 1 }, "going there unfolds it: \(names(bar))")
    XCTAssertEqual(dev.value as? String, "collapsed", "and only it")
    click(ops)
    XCTAssertTrue(wait { ops.isSelected && ops.label.contains("showing") }, ops.label)
    shoot(app, "groups-folded-selected")

    // Its name drags it, folded, past the other group.
    let opsFirst = ops.frame.minX < dev.frame.minX
    let from = opsFirst ? ops : dev
    let past = opsFirst ? dev : ops
    from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click(
      forDuration: 0.3,
      thenDragTo: past.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 0.3)
    leaveBar(app)
    XCTAssertTrue(wait { (ops.frame.minX < dev.frame.minX) != opsFirst }, "the two changed places")
    XCTAssertEqual(bar.count, count - 3, "still folded: \(names(bar))")

    // Unfolded, a drag of its name takes its tabs with it, and its menu names it.
    click(ops)
    XCTAssertTrue(wait { bar.count == count - 1 }, names(bar))
    ops.rightClick()
    XCTAssertTrue(app.menuItems["Collapse"].firstMatch.waitForExistence(timeout: 5))
    shoot(app, "groups-menu")
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(app.menuItems["Collapse"].firstMatch.waitForNonExistence(timeout: 5))
    // To the start of the workroom before it, clear of its middle, which would take the terminals.
    let first = inOrder(bar)[0]
    XCTAssertFalse(first.label.contains(", Ops"), "not first yet: \(names(bar))")
    ops.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click(
      forDuration: 0.3,
      thenDragTo: element(app, "flatTab.group.uitest-room").coordinate(
        withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)),
      withVelocity: .slow, thenHoldForDuration: 0.3)
    leaveBar(app)
    XCTAssertTrue(
      wait { self.inOrder(bar).prefix(2).allSatisfy { $0.label.contains(", Ops") } },
      "both first in the bar: \(names(bar))")
    shoot(app, "groups-moved")
    // Away from the group, whose tabs still show: nothing about it looks selected.
    func isAway(_ tab: XCUIElement) -> Bool {
      !tab.label.contains(", Ops") && !tab.label.contains(", Dev")
    }
    choose(try XCTUnwrap(inOrder(bar).first(where: isAway)))
    leaveBar(app)
    XCTAssertTrue(
      wait {
        self.inOrder(bar).filter(\.isSelected).map(isAway) == [true]
      },
      names(bar))
    shoot(app, "groups-idle")
  }

  /// Settings ▸ Appearance ▸ Collapse workrooms and groups you're not in: turning it on folds them
  /// at once, and from then on one unfolds as you go to it and folds as you leave.
  func testGroupsYouAreNotInCollapseWithTheSettingOn() {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestTerminalGroup", "1", "-WorkroomUITestSecondTerminalGroup", "1",
        "-WorkroomUITestAppearance", "dark",
      ])
    let ops = element(app, "flatTab.group.Ops")
    let dev = element(app, "flatTab.group.Dev")
    XCTAssertTrue(ops.waitForExistence(timeout: 10))
    func state(_ group: XCUIElement) -> String? { group.value as? String }
    XCTAssertEqual(state(ops), "expanded")
    let places = inOrder(tabs(app)).map(\.label)
    let inOps = (places.firstIndex { $0.contains(", Ops") } ?? 0) + 1
    let inDev = (places.firstIndex { $0.contains(", Dev") } ?? 0) + 1

    app.typeKey(",", modifierFlags: .command)
    let appearance = app.descendants(matching: .any).matching(
      NSPredicate(format: "label == 'Appearance' OR value == 'Appearance'")
    ).firstMatch
    XCTAssertTrue(appearance.waitForExistence(timeout: 10))
    appearance.click()
    let toggle = element(app, "settings.control.collapseIdleTerminalGroups")
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    XCTAssertTrue(toggle.isEnabled)
    toggle.click()
    XCTAssertTrue(wait { state(ops) == "collapsed" && state(dev) == "collapsed" })
    let settings = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    settings.name = "groups-setting"
    settings.lifetime = .keepAlways
    add(settings)

    // With a tab per workroom it does nothing, so it shows off and disabled, and keeps the choice.
    func isOn(_ toggle: XCUIElement) -> Bool { "\(toggle.value ?? "")" == "1" }
    let grouping = element(app, "settings.control.showGroupedTabs")
    XCTAssertTrue(isOn(toggle))
    grouping.click()
    XCTAssertTrue(wait { !toggle.isEnabled && !isOn(toggle) })
    let disabled = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    disabled.name = "groups-disabled"
    disabled.lifetime = .keepAlways
    add(disabled)
    grouping.click()
    XCTAssertTrue(wait { toggle.isEnabled && isOn(toggle) }, "the choice is back")
    XCTAssertTrue(wait { state(ops) == "collapsed" && state(dev) == "collapsed" })
    app.typeKey("w", modifierFlags: .command)

    app.typeKey("\(inOps)", modifierFlags: .command)
    XCTAssertTrue(wait { state(ops) == "expanded" && state(dev) == "collapsed" }, "in Ops")
    XCTAssertEqual(
      state(element(app, "flatTab.group.uitest-room")), "collapsed", "the workroom too")
    shoot(app, "groups-auto")
    app.typeKey("\(inDev)", modifierFlags: .command)
    XCTAssertTrue(wait { state(ops) == "collapsed" && state(dev) == "expanded" }, "in Dev")
  }

  /// In the smallest window a group folds and unfolds in view.
  func testAGroupInTheSmallestWindow() {
    let app = launch(
      frame: "{{0, 80}, {900, 560}}", ["-WorkroomUITestTerminalGroup", "1"] + many)
    let bar = tabs(app)
    XCTAssertTrue(wait { bar.count == 17 }, names(bar))
    // Back round from the first tab till one of the group's has the keyboard.
    app.typeKey("1", modifierFlags: .command)
    let ops = element(app, "flatTab.group.Ops")
    let plus = element(app, "TitleBar.NewTerminal")
    let selected = bar.matching(NSPredicate(format: "selected == YES")).firstMatch
    XCTAssertTrue(wait { selected.exists }, names(bar))
    for _ in 0..<17 where !selected.label.contains(", Ops") {
      let label = selected.label
      app.typeKey(.leftArrow, modifierFlags: [.command, .option])
      _ = wait(2) { selected.label != label }
    }
    XCTAssertTrue(selected.label.contains(", Ops"), names(bar))
    XCTAssertTrue(wait { selected.frame.maxX <= plus.frame.minX }, "it is in view")
    // The other of its two, so that its name comes into view with it.
    app.typeKey(.leftArrow, modifierFlags: [.command, .option])
    settle(ops)
    shoot(app, "groups-small")
    ops.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    leaveBar(app)
    XCTAssertTrue(wait { bar.count == 15 && ops.isSelected }, names(bar))
    settle(ops)
    XCTAssertLessThanOrEqual(ops.frame.maxX, plus.frame.minX, "its name is in view")
    XCTAssertTrue(ops.isHittable)
    shoot(app, "groups-small-folded")
  }

  /// Side by side with a workroom, a group's name says so.
  func testAGroupInAWorkroomSplit() {
    let app = launch(
      frame: "{{0, 40}, {1700, 900}}", ["-WorkroomUITestTerminalGroup", "1"])
    let ops = element(app, "flatTab.group.Ops")
    XCTAssertTrue(ops.waitForExistence(timeout: 10))
    // Onto the right half of the panes on screen.
    let window = app.windows.firstMatch
    let pane = element(app, "terminal.pane.titlebar")
    XCTAssertTrue(pane.waitForExistence(timeout: 5))
    let point = window.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(
        dx: pane.frame.maxX - 30 - window.frame.minX, dy: window.frame.height / 2))
    ops.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click(
      forDuration: 0.3, thenDragTo: point, withVelocity: .slow, thenHoldForDuration: 0.6)
    leaveBar(app)
    XCTAssertTrue(wait { ops.label.contains("in a workroom split") }, ops.label)
    shoot(app, "groups-split")
  }

  /// Each pane of a split within a group has a button that takes it out, its terminal still open; a
  /// pane on its own has none.
  func testAPaneOfAGroupsSplitHasItsWayOut() {
    let app = launch(
      frame: "{{0, 40}, {1700, 900}}", ["-WorkroomUITestTerminalGroup", "1"])
    let bar = tabs(app)
    XCTAssertTrue(element(app, "flatTab.group.Ops").waitForExistence(timeout: 10))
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

  /// A group's name, and a standalone terminal's tab, dragged from the bar into the Open Tabs view
  /// lift their row there: let go at the last row's lower edge they go after it, in both lists, and
  /// join nothing.
  func testANameAndAStandaloneTabReorderTheirRowsInTheSidebar() throws {
    let app = launch(
      frame: "{{0, 40}, {1500, 800}}",
      [
        "-WorkroomUITestStandaloneTerminals", "1", "-WorkroomUITestTerminalGroup", "1",
        "-WorkroomUITestSecondTerminalGroup", "1",
      ])
    let alone = "sidebar.open.workroom.standalone:00000000-0000-0000-0000-000000000651"
    let ops = "sidebar.open.workroom.group:00000000-0000-0000-0000-000000000658"
    let bar = tabs(app)
    XCTAssertTrue(element(app, alone).waitForExistence(timeout: 10))
    XCTAssertTrue(element(app, "flatTab.group.Dev").waitForExistence(timeout: 5))
    /// The rows of the Open Tabs view, top to bottom.
    func rows() -> [String] {
      var seen = Set<String>()
      return app.descendants(matching: .any).matching(
        NSPredicate(format: "identifier BEGINSWITH 'sidebar.open.workroom.'")
      ).allElementsBoundByIndex.map { ($0.identifier, $0.frame) }.filter { $0.1.height > 0 }
        .sorted { $0.1.minY < $1.1.minY }.map(\.0).filter { seen.insert($0).inserted }
    }
    func drop(_ dragged: XCUIElement, afterLastOf order: [String]) throws {
      let last = element(app, try XCTUnwrap(order.last))
      dragged.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click(
        forDuration: 0.4,
        thenDragTo: last.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
        withVelocity: .slow, thenHoldForDuration: 0.5)
      leaveBar(app)
    }

    var before = rows()
    XCTAssertNotEqual(before.last, ops)
    try drop(element(app, "flatTab.group.Ops"), afterLastOf: before)
    XCTAssertTrue(wait { rows() == before.filter { $0 != ops } + [ops] }, "\(rows())")

    let own = try XCTUnwrap(
      inOrder(bar).first {
        !$0.label.contains(", Ops") && !$0.label.contains(", Dev")
          && !$0.label.contains("UITestProject")
      }, names(bar))
    before = rows()
    try drop(own, afterLastOf: before)
    XCTAssertTrue(wait { rows() == before.filter { $0 != alone } + [alone] }, "\(rows())")
    let tail = inOrder(bar).suffix(3).map { $0.label.contains(", Ops") }
    XCTAssertEqual(tail, [true, true, false], "and the bar follows: \(names(bar))")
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
    XCTAssertFalse(element(app, "flatTab.group.uitest-room").exists, "no names in one row")
    shoot(app, "grouped")
  }
}
