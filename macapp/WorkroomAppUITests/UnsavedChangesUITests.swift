import XCTest

/// Unsaved changes beyond one file tab (#898): the workroom's title-bar chip and its Open view row
/// show the unsaved dot while a file in it is dirty, and closing the workroom asks one sheet,
/// Save All & Close, Discard & Close or Cancel, in place of its "Close ‘x’?" confirm.
/// Run in the VM, this class only (`make app-uitest-vm`).
final class UnsavedChangesUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  /// A token the fixture seeds into the `Gemfile` (`UITestFixture.seededFileContent`).
  private let headMarker = "UITEST_FILE_MARKER"

  private func launchedApp() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launchArguments += ["-WorkroomUITestInspectorSection", "changes"]
    app.launch()
    app.activate()
    return app
  }

  private func element(_ app: XCUIApplication, id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// Opens the seeded `Gemfile` from its Changes row's Open File and types into it.
  private func editGemfile(_ app: XCUIApplication) {
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let changesTab = element(app, id: "activitySection.changes")
    if changesTab.waitForExistence(timeout: 10), !changesTab.isSelected { changesTab.click() }
    let row = element(app, id: "changes.file.Gemfile")
    XCTAssertTrue(row.waitForExistence(timeout: 10), "the Gemfile row should render")
    row.rightClick()
    let openFile = app.menuItems["Open File"]
    XCTAssertTrue(openFile.waitForExistence(timeout: 6), "the context menu offers Open File")
    openFile.click()
    let text = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", headMarker))
      .firstMatch
    XCTAssertTrue(text.waitForExistence(timeout: 10), "the file tab shows the Gemfile")
    text.click()
    app.typeKey(.upArrow, modifierFlags: .command)
    app.typeText("# edited ")
  }

  /// The workroom chip whose spoken label carries the unsaved dot's: the chip is one
  /// accessibility element.
  private func unsavedChip(_ app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "workroom.tab.",
        "unsaved changes in 1 file")
    ).firstMatch
  }

  /// Clicks Close on the context menu just opened: the hittable one, never File ▸ Close, which
  /// closes the window.
  private func chooseClose(_ app: XCUIApplication) {
    let close = app.waitForHittableMenuItem(titled: "Close")
    XCTAssertNotNil(close, "the chip's menu offers Close")
    close?.click()
  }

  private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval = 10) {
    let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
    wait(for: [gone], timeout: timeout)
  }

  /// An edit puts the unsaved dot on the workroom's chip and on its row in the Open view.
  func testTheChipAndTheOpenRowShowTheUnsavedDot() {
    let app = launchedApp()
    XCTAssertFalse(unsavedChip(app).exists, "nothing is unsaved yet")
    editGemfile(app)
    XCTAssertTrue(unsavedChip(app).waitForExistence(timeout: 5), "the chip shows the dot")

    let open = element(app, id: "sidebar.view.open")
    XCTAssertTrue(open.waitForExistence(timeout: 5), "the sidebar switcher's Open tab")
    open.click()
    let rowDot = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "sidebar.open.unsaved.")
    ).firstMatch
    XCTAssertTrue(rowDot.waitForExistence(timeout: 5), "the workroom's Open row shows the dot")
    XCTAssertEqual(rowDot.label, "Unsaved changes in 1 file")

    app.typeKey("s", modifierFlags: .command)
    waitUntilGone(rowDot)
    XCTAssertFalse(unsavedChip(app).exists, "saved: the chip's dot goes too")
  }

  /// Closing a workroom with an unsaved file asks one sheet. Cancel keeps it all; Save All & Close
  /// saves the file and closes the workroom's tabs.
  func testClosingAWorkroomAsksTheUnsavedChangesSheet() {
    let app = launchedApp()
    editGemfile(app)
    XCTAssertTrue(unsavedChip(app).waitForExistence(timeout: 5))
    // By its identifier from here on: saving takes the dot out of its label.
    let chip = element(app, id: unsavedChip(app).identifier)

    chip.rightClick()
    chooseClose(app)
    let saveAll = app.buttons["Save All & Close"]
    XCTAssertTrue(saveAll.waitForExistence(timeout: 5), "the unsaved changes sheet asks")
    XCTAssertTrue(app.buttons["Discard & Close"].exists)
    let row = app.descendants(matching: .any).matching(
      NSPredicate(format: "label == %@", "Gemfile, Gemfile")
    ).firstMatch
    XCTAssertTrue(row.exists, "it lists the file, by name and path")
    app.buttons["Cancel"].firstMatch.click()
    waitUntilGone(saveAll)
    XCTAssertTrue(unsavedChip(app).exists, "Cancel keeps the workroom open, unsaved")

    chip.rightClick()
    chooseClose(app)
    XCTAssertTrue(saveAll.waitForExistence(timeout: 5))
    saveAll.click()
    waitUntilGone(chip)
    XCTAssertFalse(
      app.textViews.matching(NSPredicate(format: "value CONTAINS %@", headMarker)).firstMatch
        .exists, "the workroom's file tab closed")
  }
}
