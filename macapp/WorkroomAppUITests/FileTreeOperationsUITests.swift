import XCTest

/// New File, Rename and Move to Bin from the Files tree's menu (#902), end to end in the real
/// window, on a repository the fixture's standalone terminal makes under a fresh `mktemp -d`, so
/// nothing of the developer's is read or written. Move to Bin goes to the fixture's own Bin
/// (`UITestFixture.fixtureBinURL`), never the Mac's Trash.
final class FileTreeOperationsUITests: XCTestCase {
  private var app: XCUIApplication!

  /// The fixture's first standalone terminal (`UITestFixture.standaloneTerminalIDs`).
  private let standalone = "standalone:00000000-0000-0000-0000-000000000651"

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  private func element(_ id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  private func row(_ kind: String, endingWith suffix: String) -> XCUIElement {
    app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "files.\(kind).", suffix)
    ).firstMatch
  }

  private func poll(timeout: TimeInterval = 20, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }
    return condition()
  }

  private func run(_ line: String) {
    app.typeText(line)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    app.typeText("\r")
  }

  /// Picks `item` from `row`'s menu.
  private func choose(_ item: String, on row: XCUIElement) {
    row.rightClick()
    let entry = app.menuItems[item]
    XCTAssertTrue(entry.waitForExistence(timeout: 5), "the menu offers \(item)")
    XCTAssertTrue(entry.isEnabled, "\(item) is on")
    entry.click()
  }

  /// Types `name` into the tree's name field and presses Return.
  private func enterName(_ name: String, replacing: Bool) {
    let field = element("files.nameField")
    XCTAssertTrue(field.waitForExistence(timeout: 5), "the name row")
    if replacing { field.typeKey("a", modifierFlags: .command) }
    field.typeText(name)
    field.typeText("\r")
  }

  func testNewFileRenameAndMoveToBin() {
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestStandaloneTerminals", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))

    let terminal = element("sidebar.open.workroom.\(standalone)")
    XCTAssertTrue(terminal.waitForExistence(timeout: 20), "the fixture's standalone terminal")
    terminal.click()
    XCTAssertTrue(element("terminal.statusBar.cwd").waitForExistence(timeout: 30))
    let files = element("inspector.header.Files")
    for _ in 0..<2 where !files.exists {
      element("activitySection.files").click()
      if files.waitForExistence(timeout: 3) { break }
    }
    XCTAssertTrue(files.waitForExistence(timeout: 10), "Files shows")

    run(
      "d=$(mktemp -d) && mkdir -p \"$d/wr902/src\" && echo hi > \"$d/wr902/src/hello.txt\""
        + " && cd \"$d/wr902\" && git init -q && git add -A && cd src")
    let hello = row("file", endingWith: "src/hello.txt")
    XCTAssertTrue(hello.waitForExistence(timeout: 30), "Files lists the repository's file")

    // New File beside hello.txt: it shows in the tree and opens in a tab.
    choose("New File", on: hello)
    enterName("made.rb", replacing: false)
    let made = row("file", endingWith: "src/made.rb")
    XCTAssertTrue(made.waitForExistence(timeout: 15), "the new file is listed")
    XCTAssertTrue(
      poll {
        self.app.descendants(matching: .any).matching(
          NSPredicate(format: "label CONTAINS %@", "made.rb")
        ).count > 1
      }, "and open in a tab")

    // A taken name stays in the row, with the reason under it.
    choose("New File", on: hello)
    enterName("hello.txt", replacing: false)
    let error = element("files.nameError")
    XCTAssertTrue(error.waitForExistence(timeout: 10), "a taken name says so")
    element("files.nameField").typeKey(.escape, modifierFlags: [])
    XCTAssertTrue(poll(timeout: 5) { !self.element("files.nameField").exists }, "Esc cancels")

    // Rename: the name is replaced, and the old row goes.
    choose("Rename", on: made)
    enterName("renamed.py", replacing: true)
    XCTAssertTrue(
      row("file", endingWith: "src/renamed.py").waitForExistence(timeout: 15), "renamed")
    XCTAssertTrue(poll { !made.exists }, "the old name is gone")

    // Move to Bin: asks nothing, and the row goes.
    choose("Move to Bin", on: row("file", endingWith: "src/renamed.py"))
    XCTAssertTrue(
      poll { !self.row("file", endingWith: "src/renamed.py").exists }, "moved to the Bin")
    XCTAssertFalse(app.sheets.firstMatch.exists, "without a question")
    XCTAssertTrue(hello.exists, "and nothing else")
  }
}
