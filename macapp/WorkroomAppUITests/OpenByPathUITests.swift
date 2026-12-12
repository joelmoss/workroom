import AppKit
import XCTest

/// Editing a file from its diff, and what a file tab shows for a file it can't (#906): a diff's
/// Edit File opens the file itself in a normal file tab; a binary file's tab says why it shows
/// nothing, and offers Open with Default App and Reveal in Finder on this Mac.
/// Run in the VM, this class only (`make app-uitest-vm`).
final class OpenByPathUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  /// The token the fixture seeds into the `Gemfile` (`UITestFixture.seededFileContent`).
  private let gemfileMarker = "UITEST_FILE_MARKER"

  private func launchedApp() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launchArguments += ["-WorkroomUITestInspectorSection", "changes"]
    app.launchArguments += ["-WorkroomUITestBinaryFile", "1"]
    app.launch()
    app.activate()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    return app
  }

  private func element(_ app: XCUIApplication, id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// Opens `path`'s diff from its Changes row, then its Edit File in the pane's title bar.
  private func editFromDiff(_ app: XCUIApplication, path: String) {
    let changesTab = element(app, id: "activitySection.changes")
    if changesTab.waitForExistence(timeout: 10), !changesTab.isSelected { changesTab.click() }
    let row = element(app, id: "changes.file.\(path)")
    XCTAssertTrue(row.waitForExistence(timeout: 10), "Changes lists \(path)")
    XCTAssertTrue(row.isHittable, "\(path)'s row is in view")
    row.click()
    let edit = element(app, id: "pane.toolbar.editFile")
    XCTAssertTrue(edit.waitForExistence(timeout: 10), "a diff offers Edit File")
    XCTAssertTrue(edit.isEnabled, "Edit File is enabled for a file that is there")
    edit.click()
  }

  /// Edit File opens the working file in a file tab, beside the diff, showing its text.
  func testEditFileOpensTheFileItself() {
    let app = launchedApp()
    editFromDiff(app, path: "Gemfile")
    let text = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", gemfileMarker))
      .firstMatch
    XCTAssertTrue(text.waitForExistence(timeout: 10), "Edit File showed the Gemfile's text")
  }

  /// A binary file's tab names why it shows nothing, and offers this Mac's apps.
  func testABinaryFilesTabOffersItsActions() {
    let app = launchedApp()
    editFromDiff(app, path: "binary.bin")
    let detail = app.staticTexts["Workroom can't show binary files."]
    XCTAssertTrue(detail.waitForExistence(timeout: 10), "the placeholder says why")
    let openDefault = element(app, id: "file.unshowable.openDefault")
    let reveal = element(app, id: "file.unshowable.revealInFinder")
    XCTAssertTrue(openDefault.waitForExistence(timeout: 5), "Open with Default App is offered")
    XCTAssertTrue(reveal.exists, "Reveal in Finder is offered")
    // Off while the file is checked for whether it would run; a plain binary file then can open.
    let enabled = expectation(
      for: NSPredicate(format: "isEnabled == true"), evaluatedWith: openDefault)
    wait(for: [enabled], timeout: 10)
    XCTAssertTrue(reveal.isEnabled)
    XCTAssertFalse(
      app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "your editor")).firstMatch
        .exists, "the old Open-in-your-editor copy is gone")
  }
}
