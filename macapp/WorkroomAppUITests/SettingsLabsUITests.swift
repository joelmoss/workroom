import XCTest

/// Settings ▸ Labs (#754): the pane is in the sidebar, its Agents switch is off by default, and
/// clicking it turns it on. Every fixture launch pins the switch off unless it passes
/// `-WorkroomUITestAgentsLab 1`, so a run that fails part way leaves the next launch off. Run in the
/// VM, this class only (`make app-uitest-vm`).
final class SettingsLabsUITests: XCTestCase {
  override func setUpWithError() throws { continueAfterFailure = false }

  private func launchedApp(labOn: Bool = false) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    if labOn { app.launchArguments += ["-WorkroomUITestAgentsLab", "1"] }
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    app.activate()
    return app
  }

  /// Settings via the app menu, then its Labs pane; returns the Agents switch.
  private func agentsSwitch(_ app: XCUIApplication) -> XCUIElement {
    let appMenu = app.menuBarItems.element(boundBy: 1)
    XCTAssertTrue(appMenu.waitForExistence(timeout: 10), "app menu should exist")
    appMenu.click()
    let settings = app.menuItems["Settings…"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5), "Settings… menu item should exist")
    settings.click()
    let pane = app.descendants(matching: .any).matching(identifier: "settingsPane.labs").firstMatch
    XCTAssertTrue(pane.waitForExistence(timeout: 10), "the Labs row should exist")
    pane.click()
    // A grouped Form draws its Toggle as a switch.
    let toggle = app.switches["settings.control.agentsLab"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 5), "Labs shows the Agents switch")
    return toggle
  }

  private func isOn(_ toggle: XCUIElement) -> Bool {
    ["1", "true"].contains("\(toggle.value ?? "")")
  }

  /// Polls until `condition` holds, for up to `timeout` seconds.
  private func poll(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }
    return condition()
  }

  private func attachWindow(_ app: XCUIApplication, named name: String) {
    let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
    shot.name = name
    shot.lifetime = .keepAlways
    add(shot)
  }

  func testTheAgentsSwitchIsOffByDefaultAndTurnsOn() throws {
    let app = launchedApp()
    let toggle = agentsSwitch(app)
    XCTAssertFalse(isOn(toggle), "off by default")
    XCTAssertTrue(
      app.staticTexts["settings.labs.header"].exists, "the pane says its features are experimental")
    XCTAssertTrue(
      app.staticTexts["settings.control.agentsLabNote"].exists,
      "the row says what turning it on does")
    attachWindow(app, named: "Labs, Agents off")

    toggle.click()
    XCTAssertTrue(poll(timeout: 5) { self.isOn(toggle) }, "the switch turns on")
    attachWindow(app, named: "Labs, Agents on")

    toggle.click()
    XCTAssertTrue(poll(timeout: 5) { !self.isOn(toggle) }, "and off again")
    app.terminate()
  }

  /// The fixture seam later steps' UI tests use: the launch flag turns the lab on.
  func testTheFixtureFlagTurnsTheLabOn() throws {
    let app = launchedApp(labOn: true)
    XCTAssertTrue(isOn(agentsSwitch(app)), "on for this launch")
    app.terminate()
  }
}
