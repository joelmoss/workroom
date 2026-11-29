import XCTest

/// With Settings ▸ Labs ▸ Agents on (#754, #761), the sidebar's switcher has a third tab, Agents.
/// Its view's Overview row opens the Agents tab in the main area, and ⌘[ from it goes back to the
/// terminal the window showed before. Run in a VM (`make app-uitest-vm`).
final class AgentsSidebarUITests: XCTestCase {
  private var app: XCUIApplication!

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-WorkroomUITestAgentsLab", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private var surface: XCUIElement { element("terminal.surface") }

  /// The switcher's Agents tab shows the Agents view and leaves the main area on its terminal;
  /// Overview opens the Agents tab; ⌘[ goes back to the terminal.
  func testOverviewOpensTheAgentsTabAndBackReturnsToTheTerminal() {
    app.activate()
    XCTAssertTrue(surface.waitForExistence(timeout: 20), "the fixture shows a terminal")

    let agents = element("sidebar.view.agents")
    XCTAssertTrue(agents.waitForExistence(timeout: 10), "the switcher has the Agents tab")
    agents.click()

    let overview = element("sidebar.agents.overview")
    XCTAssertTrue(overview.waitForExistence(timeout: 5), "the Agents view heads with Overview")
    XCTAssertTrue(surface.exists, "choosing the view leaves the main area alone")

    overview.click()
    XCTAssertTrue(element("agents.tab").waitForExistence(timeout: 5), "Overview opens the tab")
    XCTAssertFalse(surface.exists, "the tab replaces the terminal in the main area")

    app.typeKey("[", modifierFlags: .command)
    XCTAssertTrue(surface.waitForExistence(timeout: 5), "⌘[ goes back to the terminal")
    XCTAssertFalse(element("agents.tab").exists)
  }

  /// ⇧⌘A opens the tab and shows the sidebar's Agents view from anywhere.
  func testShiftCommandAOpensTheAgentsTab() {
    app.activate()
    XCTAssertTrue(surface.waitForExistence(timeout: 20))
    app.typeKey("a", modifierFlags: [.command, .shift])
    XCTAssertTrue(element("agents.tab").waitForExistence(timeout: 5))
    XCTAssertTrue(element("sidebar.agents.overview").waitForExistence(timeout: 5))
  }
}
