import XCTest

/// Go to File (⌘P, #903): the box opens from the Go menu and from ⌘P, typing finds a file and
/// Return opens it in a file tab, `path:line` puts the caret on that line, and Esc closes the box.
/// The fixture workroom is no git repository, so `-WorkroomUITestGoToFile 1` gives it a listing of
/// its own (`UITestFixture.goToFile`).
/// Run in the VM, this class only (`make app-uitest-vm`).
final class GoToFileUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  /// A token the fixture seeds into the `Gemfile` (`UITestFixture.seededFileContent`).
  private let headMarker = "UITEST_FILE_MARKER"

  private func launchedApp() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launchArguments += ["-WorkroomUITestGoToFile", "1"]
    app.launch()
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    return app
  }

  private func element(_ app: XCUIApplication, id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// Waits until the fixture workroom is selected and Go ▸ Go to File… is on, then chooses it.
  private func openFromMenu(_ app: XCUIApplication) -> XCUIElement {
    let item = app.menuBars.menuBarItems["Go"].menuItems["Go to File…"]
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {
      app.menuBars.menuBarItems["Go"].click()
      if item.waitForExistence(timeout: 3), item.isEnabled {
        item.click()
        break
      }
      app.typeKey(.escape, modifierFlags: [])
      usleep(300_000)
    }
    let field = element(app, id: "goToFile.field")
    XCTAssertTrue(field.waitForExistence(timeout: 5), "the Go to File box opens")
    return field
  }

  func testTypingFindsAFileAndReturnOpensIt() {
    let app = launchedApp()
    let field = openFromMenu(app)
    app.typeText("modusr")
    let row = element(app, id: "goToFile.row")
    XCTAssertTrue(row.waitForExistence(timeout: 5), "a result shows")
    XCTAssertEqual(row.label, "user.rb, app/models/", "the best match reads name, then folder")

    app.typeKey(.delete, modifierFlags: .command)
    app.typeText("gemfile")
    let gemfile = app.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier == 'goToFile.row' AND label == 'Gemfile'"))
      .firstMatch
    XCTAssertTrue(gemfile.waitForExistence(timeout: 5), "the Gemfile matches")
    app.typeKey(.return, modifierFlags: [])

    XCTAssertTrue(field.waitForNonExistence(timeout: 5), "opening a file closes the box")
    let text = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", headMarker))
      .firstMatch
    XCTAssertTrue(text.waitForExistence(timeout: 10), "the Gemfile opens in a file tab")
  }

  func testAPathAndLineOpensTheFileAtThatLine() {
    let app = launchedApp()
    _ = openFromMenu(app)
    app.typeText("Gemfile:4000:3")
    XCTAssertTrue(element(app, id: "goToFile.row").waitForExistence(timeout: 5))
    app.typeKey(.return, modifierFlags: [])

    let caret = element(app, id: "fileTab.caret")
    XCTAssertTrue(caret.waitForExistence(timeout: 10), "the file tab reports its caret")
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline, (caret.value as? String) != "4000:3" { usleep(200_000) }
    XCTAssertEqual(caret.value as? String, "4000:3", "the caret is on line 4000, column 3")
  }

  func testCommandPTogglesTheBoxAndEscClosesIt() {
    let app = launchedApp()
    let field = openFromMenu(app)
    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(field.waitForNonExistence(timeout: 5), "Esc closes the box")

    app.typeKey("p", modifierFlags: .command)
    XCTAssertTrue(field.waitForExistence(timeout: 5), "⌘P opens the box")
    app.typeKey("p", modifierFlags: .command)
    XCTAssertTrue(field.waitForNonExistence(timeout: 5), "⌘P again closes it")
  }

  /// While the box is open, the app's shortcuts are held back: ⌘T opens no tab under it. Typing
  /// still reaches the field.
  func testShortcutsAreHeldBackWhileTheBoxIsOpen() {
    let app = launchedApp()
    let tabs = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier BEGINSWITH 'terminal.tab.' AND NOT (identifier BEGINSWITH "
          + "'terminal.tab.splitBracket') AND NOT (identifier BEGINSWITH 'terminal.tab.waitingEdge')"
      ))
    let field = openFromMenu(app)
    let before = tabs.count

    app.typeKey("t", modifierFlags: .command)
    usleep(500_000)
    XCTAssertEqual(tabs.count, before, "⌘T opens no tab while the box is open")
    XCTAssertTrue(field.exists, "the box stays open")
    app.typeText("gem")
    XCTAssertTrue(
      element(app, id: "goToFile.row").waitForExistence(timeout: 5), "typing still searches")

    app.typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    app.typeKey("t", modifierFlags: .command)
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, tabs.count == before { usleep(200_000) }
    XCTAssertEqual(tabs.count, before + 1, "with the box closed, ⌘T opens a tab")
  }
}
