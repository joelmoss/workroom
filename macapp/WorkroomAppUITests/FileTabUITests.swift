import AppKit
import XCTest

/// File tabs on the text engine (#895): the whole file shows, past the 5,000 lines they used to
/// cut at; View ▸ Zoom In, Zoom Out and Actual Size (and ⌘+ typed as ⇧⌘=) zoom the focused file
/// tab; View ▸ Soft Wrap wraps it or not; ⌘↑ and ⌘↓ go to its start and end; and Settings ▸
/// Editor's controls are there and restore.
/// Run in the VM, this class only (`make app-uitest-vm`).
///
/// Zoom and wrap are read from the text view's frame, the document the scroll view shows: a larger
/// font makes all 5,100 lines taller, and wrap off makes the document as wide as the seeded file's
/// widest line, far wider than the window.
final class FileTabUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  /// Tokens the fixture seeds into the `Gemfile` (`UITestFixture.seededFileContent`).
  private let headMarker = "UITEST_FILE_MARKER"
  private let tailMarker = "UITEST_FILE_TAIL"

  private func launchedApp() -> XCUIApplication {
    let app = XCUIApplication()
    launch(app)
    return app
  }

  private func launch(_ app: XCUIApplication) {
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launchArguments += ["-WorkroomUITestInspectorSection", "changes"]
    app.launch()
    app.activate()
  }

  private func element(_ app: XCUIApplication, id: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: id).firstMatch
  }

  /// Opens the seeded `Gemfile` from its Changes row's Open File, and returns its text view.
  private func openGemfile(_ app: XCUIApplication) -> XCUIElement {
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
    text.click()  // focus the file tab's text
    return text
  }

  private func viewMenuItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
    app.menuBars.menuBarItems["View"].menuItems[title]
  }

  /// Opens View, reads whether `title` is enabled, and closes the menu again.
  private func isEnabled(_ app: XCUIApplication, _ title: String) -> Bool {
    app.menuBars.menuBarItems["View"].click()
    let item = viewMenuItem(app, title)
    XCTAssertTrue(item.waitForExistence(timeout: 5), "View has no \(title)")
    let enabled = item.isEnabled
    app.typeKey(.escape, modifierFlags: [])
    return enabled
  }

  private func choose(_ app: XCUIApplication, _ title: String) {
    app.menuBars.menuBarItems["View"].click()
    let item = viewMenuItem(app, title)
    XCTAssertTrue(item.waitForExistence(timeout: 5), "View has no \(title)")
    item.click()
  }

  /// Waits until `condition` holds of the text view's frame.
  private func waitForFrame(
    _ text: XCUIElement, _ message: String, _ condition: (CGRect) -> Bool
  ) {
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      if condition(text.frame) { return }
      usleep(150_000)
    }
    XCTFail("\(message); the text view's frame is \(text.frame)")
  }

  func testTheWholeFileShows() {
    let app = launchedApp()
    _ = openGemfile(app)
    let tail = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", tailMarker))
      .firstMatch
    XCTAssertTrue(
      tail.waitForExistence(timeout: 10), "the file's last line, past 5,000 lines, is shown")
  }

  func testZoomStepsTheFocusedFileTabAndActualSizeReturnsIt() {
    let app = launchedApp()
    let text = openGemfile(app)
    let height = text.frame.height
    XCTAssertFalse(isEnabled(app, "Actual Size"), "at its own size, Actual Size is off")

    choose(app, "Zoom In")
    waitForFrame(text, "Zoom In makes every line taller") { $0.height > height * 1.03 }
    let zoomed = text.frame.height
    XCTAssertTrue(isEnabled(app, "Actual Size"))

    // ⌘+, typed as ⇧⌘= on this layout, zooms in too, and so does ⌘= without ⇧.
    app.typeKey("=", modifierFlags: [.command, .shift])
    waitForFrame(text, "⌘+ zooms in again") { $0.height > zoomed * 1.03 }
    let zoomedTwice = text.frame.height
    app.typeKey("=", modifierFlags: .command)
    waitForFrame(text, "⌘= zooms in again") { $0.height > zoomedTwice * 1.03 }

    choose(app, "Actual Size")
    waitForFrame(text, "Actual Size returns the text to its size") {
      abs($0.height - height) < height * 0.01
    }
    choose(app, "Zoom Out")
    waitForFrame(text, "Zoom Out makes every line shorter") { $0.height < height * 0.97 }
    choose(app, "Actual Size")
  }

  func testSoftWrapTogglesForTheFocusedFileTab() {
    let app = launchedApp()
    let text = openGemfile(app)
    let window = app.windows.firstMatch.frame
    XCTAssertLessThan(text.frame.width, window.width, "wrapped by default: as wide as the tab")

    choose(app, "Soft Wrap")
    waitForFrame(text, "unwrapped, the widest line sets the width") { $0.width > window.width }

    choose(app, "Soft Wrap")
    waitForFrame(text, "wrapped again") { $0.width < window.width }
  }

  /// A terminal focused: there is no file tab to zoom, so the items are off and ⌘+, ⌘- and ⌘0
  /// stay the terminal's.
  func testZoomIsOffWithATerminalFocused() {
    let app = launchedApp()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    XCTAssertFalse(isEnabled(app, "Zoom In"))
    XCTAssertFalse(isEnabled(app, "Soft Wrap"))
  }

  /// ⌘↓ and ⌘↑ move a file tab's caret to the file's end and start. Go ▸ Scroll to Bottom and
  /// Scroll to Top, a terminal's, took those keys before and left the caret where it was. Where the
  /// caret went is read from what ⇧⌘↑ or ⇧⌘↓ then selects, copied: from the file's end or start,
  /// that is the whole file, both markers; from anywhere else, one marker or nothing.
  ///
  /// Only keys after the first click: a click inside a selection can start a drag of it.
  func testCommandArrowsMoveTheCaretToTheFileEnds() {
    let app = launchedApp()
    _ = openGemfile(app)

    // The click leaves the caret mid-file: ⇧⌘↑ selects from it to the start, not the end.
    let fromClick = copied(app) { app.typeKey(.upArrow, modifierFlags: [.command, .shift]) }
    XCTAssertTrue(fromClick.contains(headMarker), "⇧⌘↑ selects to the file's start")
    XCTAssertFalse(fromClick.contains(tailMarker), "the click puts the caret mid-file")

    // Taken by the menu, ⌘↓ would leave that selection, which ⇧⌘↑ doesn't change.
    app.typeKey(.downArrow, modifierFlags: .command)
    let fromEnd = copied(app) { app.typeKey(.upArrow, modifierFlags: [.command, .shift]) }
    XCTAssertTrue(
      fromEnd.contains(headMarker) && fromEnd.contains(tailMarker),
      "⌘↓ moves the caret to the file's end, so ⇧⌘↑ selects all of it; copied "
        + "\(fromEnd.count) characters, to \(fromEnd.suffix(40).debugDescription)")

    // Taken by the menu, ⌘↑ would leave the whole file selected from its end, and ⇧⌘↓ would
    // shrink that to nothing.
    app.typeKey(.upArrow, modifierFlags: .command)
    let fromStart = copied(app) { app.typeKey(.downArrow, modifierFlags: [.command, .shift]) }
    XCTAssertTrue(
      fromStart.contains(headMarker) && fromStart.contains(tailMarker),
      "⌘↑ moves the caret to the file's start, so ⇧⌘↓ selects all of it; copied "
        + "\(fromStart.count) characters, from \(fromStart.prefix(40).debugDescription)")
  }

  /// Typing edits the file tab (#896): its chip's file icon gives way to the unsaved dot,
  /// File ▸ Save turns on, and ⌘S saves it, which takes the dot away and turns Save off again.
  func testTypingMarksTheTabUnsavedAndCommandSSavesIt() {
    let app = launchedApp()
    let text = openGemfile(app)
    // The chip is one accessibility element: its label carries the dot's "Unsaved changes".
    let dot = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@", "Unsaved changes")).firstMatch
    XCTAssertFalse(dot.exists, "a file just opened has no unsaved changes")
    XCTAssertFalse(isFileMenuItemEnabled(app, "Save"), "nothing to save yet")

    app.typeKey(.upArrow, modifierFlags: .command)
    app.typeText("# edited ")
    XCTAssertTrue(dot.waitForExistence(timeout: 5), "an edit shows the unsaved dot")
    XCTAssertTrue(
      app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "# edited "))
        .firstMatch.exists, "the text view shows the edit")
    XCTAssertTrue(isFileMenuItemEnabled(app, "Save"))

    app.typeKey("s", modifierFlags: .command)
    let gone = NSPredicate(format: "exists == false")
    let saved = expectation(for: gone, evaluatedWith: dot)
    wait(for: [saved], timeout: 10)
    XCTAssertFalse(isFileMenuItemEnabled(app, "Save"), "saved: nothing left to save")
    _ = text
  }

  /// Text typed while Find is closed is searched when ⌘F opens it (#896): Find takes the buffer as
  /// it is now, not as it was when the tab was focused.
  func testFindSearchesTextTypedBeforeItOpened() {
    let app = launchedApp()
    _ = openGemfile(app)
    app.typeKey(.upArrow, modifierFlags: .command)
    app.typeText("zqxj ")
    app.typeKey("f", modifierFlags: .command)
    let field = app.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Find"))
      .firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 5), "⌘F opens the file tab's Find")
    field.typeText("zqxj")
    XCTAssertTrue(
      app.staticTexts["1/1"].waitForExistence(timeout: 5), "Find finds the text typed before it")
  }

  /// File ▸ Save is off with a terminal focused: it saves file tabs only.
  func testSaveIsOffWithATerminalFocused() {
    let app = launchedApp()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    XCTAssertFalse(isFileMenuItemEnabled(app, "Save"))
  }

  /// Opens File, reads whether `title` is enabled, and closes the menu again.
  /// An edit, then the file changed by another program (the fixture's, on the first edit), shows
  /// the changed-on-disk banner (#897) with its tab's warning glyph. Compare opens one diff tab,
  /// and choosing again focuses it; Reload takes the file, closes Compare and clears the banner.
  func testAFileChangedOnDiskWhileEditedShowsTheBannerUntilReload() {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestChangeOnDisk", "1"]
    launch(app)
    _ = openGemfile(app)
    app.typeKey(.upArrow, modifierFlags: .command)
    app.typeText("# mine ")

    let banner = element(app, id: "file.disk.changed")
    XCTAssertTrue(
      banner.waitForExistence(timeout: 15), "the file changed on disk: the banner shows")
    let message = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "label CONTAINS %@ OR value CONTAINS %@", "Another program changed this file",
        "Another program changed this file")
    ).firstMatch
    XCTAssertTrue(message.exists, "the banner says what happened")
    let chip = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@", "Unsaved changes, Changed on disk"))
      .firstMatch
    XCTAssertTrue(chip.exists, "the tab says it too")
    element(app, id: "file.disk.compare").click()
    let compareTitle = NSPredicate(format: "label CONTAINS %@", "Gemfile: Disk ↔ Unsaved")
    let compare = app.descendants(matching: .any).matching(compareTitle)
    XCTAssertTrue(compare.firstMatch.waitForExistence(timeout: 10), "Compare opens its tab")

    // Back to the file tab, whose banner is still there, and Reload.
    let fileChip = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label BEGINSWITH %@", "Gemfile, Unsaved")).firstMatch
    XCTAssertTrue(fileChip.waitForExistence(timeout: 5))
    fileChip.click()
    XCTAssertTrue(element(app, id: "file.disk.reload").waitForExistence(timeout: 5))
    element(app, id: "file.disk.reload").click()

    let gone = NSPredicate(format: "exists == false")
    wait(
      for: [
        expectation(for: gone, evaluatedWith: banner),
        expectation(for: gone, evaluatedWith: compare.firstMatch),
      ], timeout: 10)
    XCTAssertTrue(
      app.textViews.matching(
        NSPredicate(format: "value BEGINSWITH %@", "# UITEST_CHANGED_ON_DISK")
      ).firstMatch.waitForExistence(timeout: 5), "Reload shows the file as it is on disk")
  }

  /// A launch that finds a backup of the Gemfile, as one after a crash would (#899), opens it in
  /// a tab of its own with the backed-up text, unsaved; ⌘Z takes it back to the file.
  func testABackedUpFileComesBackUnsavedAndUndoTakesItBackToTheFile() {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestSeedBackup", "1"]
    launch(app)
    let restored = app.textViews.matching(
      NSPredicate(format: "value BEGINSWITH %@", "# UITEST_BACKED_UP")
    ).firstMatch
    XCTAssertTrue(restored.waitForExistence(timeout: 15), "the backed-up text is back in a tab")
    let unsaved = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@", "Unsaved changes")).firstMatch
    XCTAssertTrue(unsaved.exists, "and unsaved")

    restored.click()
    app.typeKey("z", modifierFlags: .command)
    let file = app.textViews.matching(
      NSPredicate(format: "value BEGINSWITH %@ AND value CONTAINS %@", "#", headMarker)
    ).firstMatch
    let gone = NSPredicate(format: "exists == false")
    wait(
      for: [
        expectation(for: gone, evaluatedWith: restored),
        expectation(for: gone, evaluatedWith: unsaved),
      ], timeout: 10)
    XCTAssertTrue(file.exists, "the file's own text")
  }

  /// A file deleted while edited shows the deleted-on-disk banner (#897), whose Save creates it
  /// again: the banner and the unsaved mark go.
  func testAFileDeletedWhileEditedShowsTheBannerAndSaveCreatesItAgain() {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestDeleteOnDisk", "1"]
    launch(app)
    _ = openGemfile(app)
    app.typeKey(.upArrow, modifierFlags: .command)
    app.typeText("# mine ")

    let banner = element(app, id: "file.disk.deleted")
    XCTAssertTrue(banner.waitForExistence(timeout: 15), "the file went: the banner shows")
    let message = app.descendants(matching: .any).matching(
      NSPredicate(
        format: "label CONTAINS %@ OR value CONTAINS %@", "Save to create it again",
        "Save to create it again")
    ).firstMatch
    XCTAssertTrue(message.exists, "the banner says what to do")
    let chip = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@", "Deleted on disk")).firstMatch
    XCTAssertTrue(chip.exists, "the tab says it too")
    XCTAssertTrue(element(app, id: "file.disk.closeTab").exists)

    let save = element(app, id: "file.disk.save")
    XCTAssertTrue(save.isEnabled)
    save.click()
    let gone = NSPredicate(format: "exists == false")
    let unsaved = app.descendants(matching: .any)
      .matching(NSPredicate(format: "label CONTAINS %@", "Unsaved changes")).firstMatch
    wait(
      for: [
        expectation(for: gone, evaluatedWith: banner),
        expectation(for: gone, evaluatedWith: unsaved),
      ], timeout: 10)
  }

  /// Keep Mine clears the banner and keeps the edit, still unsaved (#897).
  func testKeepMineKeepsTheEditAndClearsTheBanner() {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestChangeOnDisk", "1"]
    launch(app)
    _ = openGemfile(app)
    app.typeKey(.upArrow, modifierFlags: .command)
    app.typeText("# mine ")
    let banner = element(app, id: "file.disk.changed")
    XCTAssertTrue(banner.waitForExistence(timeout: 15))
    element(app, id: "file.disk.keepMine").click()
    wait(
      for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: banner)],
      timeout: 10)
    XCTAssertTrue(
      app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "# mine "))
        .firstMatch.exists, "the edit stays")
    XCTAssertTrue(
      app.descendants(matching: .any)
        .matching(NSPredicate(format: "label CONTAINS %@", "Unsaved changes")).firstMatch.exists,
      "still unsaved")
  }

  private func isFileMenuItemEnabled(_ app: XCUIApplication, _ title: String) -> Bool {
    app.menuBars.menuBarItems["File"].click()
    let item = app.menuBars.menuBarItems["File"].menuItems[title]
    XCTAssertTrue(item.waitForExistence(timeout: 5), "File has no \(title)")
    let enabled = item.isEnabled
    app.typeKey(.escape, modifierFlags: [])
    return enabled
  }

  /// What `select` selects, copied with ⌘C: "" when nothing reaches the pasteboard.
  private func copied(_ app: XCUIApplication, select: () -> Void) -> String {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    select()
    app.typeKey("c", modifierFlags: .command)
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      if let string = pasteboard.string(forType: .string) { return string }
      usleep(100_000)
    }
    return ""
  }

  func testEditorSettingsChangeAndRestore() {
    let app = launchedApp()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    let appMenu = app.menuBarItems.element(boundBy: 1)
    XCTAssertTrue(appMenu.waitForExistence(timeout: 10), "no app menu")
    appMenu.click()
    app.menuItems["Settings…"].click()
    let pane = element(app, id: "settingsPane.editor")
    XCTAssertTrue(pane.waitForExistence(timeout: 10), "the Settings sidebar has no Editor row")
    pane.click()
    XCTAssertTrue(element(app, id: "settings.editor.preview").waitForExistence(timeout: 5))

    let font = app.popUpButtons["settings.control.editorFontFamily"]
    XCTAssertTrue(font.waitForExistence(timeout: 5))
    XCTAssertEqual(
      font.value as? String, "JetBrains Mono (Built-in)",
      "the editor's own font, not the terminal's")
    XCTAssertTrue(app.sliders["settings.control.editorLineHeight"].exists, "no Line height")
    let shape = app.popUpButtons["settings.control.editorCaretShape"]
    XCTAssertTrue(shape.exists, "no cursor Shape")
    XCTAssertEqual(shape.value as? String, "Bar")
    XCTAssertTrue(app.switches["settings.control.editorCaretBlinks"].exists, "no Blink")

    let restore = app.buttons["settings.control.editorRestoreDefaults"]
    XCTAssertFalse(restore.isEnabled, "nothing to restore at the defaults")
    shape.click()
    app.menuItems["Block"].click()
    XCTAssertTrue(restore.waitForEnabled(), "a cursor change can be restored")
    restore.click()
    XCTAssertTrue(restore.waitForEnabled(false), "restored to the defaults")
    XCTAssertEqual(shape.value as? String, "Bar")
    // A grouped Form's toggle is a switch.
    let wrap = app.switches["settings.control.editorSoftWrap"]
    XCTAssertTrue(wrap.waitForExistence(timeout: 5))
    wrap.click()
    XCTAssertTrue(restore.waitForEnabled(), "a change can be restored")
    restore.click()
    XCTAssertTrue(restore.waitForEnabled(false), "restored to the defaults")
  }
}

extension XCUIElement {
  /// Waits until the element is enabled, or isn't.
  fileprivate func waitForEnabled(_ enabled: Bool = true, timeout: TimeInterval = 5) -> Bool {
    let predicate = NSPredicate(format: "isEnabled == %@", NSNumber(value: enabled))
    return XCTWaiter().wait(
      for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout)
      == .completed
  }
}
