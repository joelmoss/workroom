import XCTest

/// Find in Workroom (⇧⌘F, #904): the box searches the text of a real git repository through a
/// scratch daemon (`app.useScratchDaemon()`), narrows as you type, switches Match Case from its key,
/// searches ignored files only when asked, filters by file, previews the match, opens a result at
/// its line, steps to the next result with ⌥⌘G, and brings its search back with ⇧⌘F. The fixture's
/// `uitest-find` workroom is the repository (`UITestFixture.findInWorkroom`).
/// Run in the VM, this class only (`make app-uitest-vm`).
final class FindInWorkroomUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  /// In lower case, so it only matches with Match Case off, and so the selection a result leaves
  /// in its file tab (the file's own upper-case text) differs from it.
  private let query = "find_in_workroom_needle"

  private func launchedApp(frame: String) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launchArguments += ["-WorkroomUITestFindInWorkroom", "1"]
    app.launchArguments += ["-WorkroomUITestWindowFrame", frame]
    app.useScratchDaemon()
    app.launch()
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

    app.showProjectsView()
    let row = element(app, id: "sidebar.workroom.uitest-find")
    XCTAssertTrue(row.waitForExistence(timeout: 10), "the Find in Workroom workroom is listed")
    row.click()
    return app
  }

  private func element(_ app: XCUIApplication, id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  private func matches(_ app: XCUIApplication) -> XCUIElementQuery {
    app.descendants(matching: .any).matching(identifier: "findInWorkroom.match")
  }

  /// Polls until `count` results show, then asserts it.
  private func expectMatches(
    _ app: XCUIApplication, _ count: Int, _ message: String, file: StaticString = #filePath,
    line: UInt = #line
  ) {
    let query = matches(app)
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline, query.count != count { usleep(200_000) }
    XCTAssertEqual(query.count, count, message, file: file, line: line)
  }

  /// Waits until Edit ▸ Find in Workroom… is on for the selected workroom, then chooses it.
  private func openFromMenu(_ app: XCUIApplication) -> XCUIElement {
    let edit = app.menuBars.menuBarItems["Edit"]
    let item = edit.menuItems["Find in Workroom…"]
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
      edit.click()
      if item.waitForExistence(timeout: 3), item.isEnabled {
        item.click()
        break
      }
      app.typeKey(.escape, modifierFlags: [])
      usleep(300_000)
    }
    let field = element(app, id: "findInWorkroom.field")
    XCTAssertTrue(field.waitForExistence(timeout: 5), "the Find in Workroom box opens")
    return field
  }

  /// Replaces the text of a field of the box.
  private func replace(_ field: XCUIElement, with text: String, in app: XCUIApplication) {
    field.click()
    app.typeKey("a", modifierFlags: .command)
    app.typeKey(.delete, modifierFlags: [])
    if !text.isEmpty { app.typeText(text) }
  }

  private func attach(_ app: XCUIApplication, _ name: String) {
    let shot = XCTAttachment(screenshot: app.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  private func expectCaret(_ app: XCUIApplication, _ value: String, _ message: String) {
    let caret = element(app, id: "fileTab.caret")
    XCTAssertTrue(caret.waitForExistence(timeout: 10), "the file tab reports its caret")
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline, (caret.value as? String) != value { usleep(200_000) }
    XCTAssertEqual(caret.value as? String, value, message)
  }

  func testSearchFilterPreviewOpenAndStep() {
    let app = launchedApp(frame: "{{40, 40}, {1600, 1000}}")
    let field = openFromMenu(app)
    let box = element(app, id: "findInWorkroom.box")
    XCTAssertTrue(box.exists, "the box is identified")
    XCTAssertLessThanOrEqual(box.frame.width, 761, "the box starts at most 760 wide")

    element(app, id: "findInWorkroom.wholeWord").hover()
    // Capture the settled toolbar hover fill, not the first frame of its 120 ms fade.
    usleep(200_000)
    attach(app, "Find in Workroom, empty query and Whole Word hover")

    // Live search over tracked and untracked files; the ignored .env is left out.
    app.typeText(query)
    expectMatches(app, 2, "needle.rb and other.rb match; the ignored .env doesn't")
    let envFile = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier == 'findInWorkroom.file' AND label BEGINSWITH '.env'"))
    XCTAssertFalse(envFile.firstMatch.exists, "ignored files aren't searched unless asked")
    let preview = element(app, id: "findInWorkroom.preview")
    XCTAssertTrue(preview.waitForExistence(timeout: 5), "a tall window previews the match")
    XCTAssertTrue(preview.label.contains("line"), "the preview names its line: \(preview.label)")

    // ⌥⌘C turns Match Case on: the lower-case query no longer matches. A click turns it off.
    let matchCase = element(app, id: "findInWorkroom.caseSensitive")
    app.typeKey("c", modifierFlags: [.command, .option])
    expectMatches(app, 0, "with Match Case on, the lower-case query matches nothing")
    XCTAssertTrue(field.exists, "⌥⌘C switches the option and leaves the box open")
    attach(app, "Find in Workroom, Match Case on")
    matchCase.click()
    expectMatches(app, 2, "with Match Case off again, both files match")

    // A longer query narrows the results.
    replace(field, with: query + " = 1", in: app)
    expectMatches(app, 1, "only needle.rb holds the longer query")

    // Include ignored files finds the .env.
    let includeIgnored = element(app, id: "findInWorkroom.includeIgnored")
    includeIgnored.click()
    replace(field, with: "needle=", in: app)
    expectMatches(app, 1, "only the ignored .env holds needle=")
    XCTAssertTrue(
      envFile.firstMatch.waitForExistence(timeout: 5), "the .env is searched when asked")
    includeIgnored.click()

    // Tab reaches the file filter.
    replace(field, with: query, in: app)
    expectMatches(app, 2, "both files match again")
    app.typeKey(.tab, modifierFlags: [])
    app.typeText("lib/")
    expectMatches(app, 1, "lib/ keeps only other.rb")
    replace(element(app, id: "findInWorkroom.globs"), with: "", in: app)
    expectMatches(app, 2, "an empty filter searches every file")
    let before = box.frame
    let grip = element(app, id: "findInWorkroom.resize")
    let corner = grip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    corner.click(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: 90, dy: 100)))
    XCTAssertGreaterThan(box.frame.width, before.width + 100)
    XCTAssertGreaterThan(box.frame.height, before.height + 60)
    XCTAssertEqual(box.frame.midX, before.midX, accuracy: 2)
    let resized = box.frame.size
    attach(app, "Find in Workroom, large window")

    // Opening a result closes the box and selects the match at its line.
    let needle = matches(app).matching(NSPredicate(format: "label CONTAINS 'NEEDLE = 1'"))
      .firstMatch
    XCTAssertTrue(needle.exists, "needle.rb's match is listed")
    needle.click()
    XCTAssertTrue(box.waitForNonExistence(timeout: 5), "opening a result closes the box")
    expectCaret(app, "3:3", "the caret is on the match: line 3, column 3")

    // ⌥⌘G opens the next result, other.rb's, in path order.
    app.typeKey("g", modifierFlags: [.command, .option])
    expectCaret(app, "1:1", "Next Find in Workroom Result opens other.rb at its match")

    // ⇧⌘F brings the last search back. The match selected in the file tab, in the file's own
    // upper case, doesn't replace the remembered query.
    app.typeKey("f", modifierFlags: [.command, .shift])
    XCTAssertTrue(field.waitForExistence(timeout: 5), "⇧⌘F opens the box again")
    XCTAssertEqual(field.value as? String, query, "the box keeps its query")
    expectMatches(app, 2, "the box keeps its results")
    XCTAssertEqual(box.frame.size, resized, "the window keeps the chosen box size")
    app.typeKey("f", modifierFlags: [.command, .shift])
    XCTAssertTrue(box.waitForNonExistence(timeout: 5), "⇧⌘F again closes the box")
  }

  /// In the smallest window the preview is left out and the list fits.
  func testSmallWindowHidesThePreview() {
    let app = launchedApp(frame: "{{40, 40}, {900, 560}}")
    app.typeKey("f", modifierFlags: [.command, .shift])
    XCTAssertTrue(element(app, id: "findInWorkroom.field").waitForExistence(timeout: 5))
    app.typeText(query)
    expectMatches(app, 2, "both files match")
    XCTAssertFalse(
      element(app, id: "findInWorkroom.preview").exists, "a short window shows no preview")
    let box = element(app, id: "findInWorkroom.box")
    let window = app.windows.firstMatch
    XCTAssertLessThanOrEqual(
      box.frame.maxY, window.frame.maxY, "the box fits inside the window")
    attach(app, "Find in Workroom, small window")
    let file = element(app, id: "findInWorkroom.file")
    file.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).click()
    expectMatches(app, 1, "collapsing a file leaves the other result visible")
    XCTAssertTrue(box.exists, "the disclosure arrow doesn't open a file")
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(box.waitForNonExistence(timeout: 5), "Esc closes the box")
  }
}
