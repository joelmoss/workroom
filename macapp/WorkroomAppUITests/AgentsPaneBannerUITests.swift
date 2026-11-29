import XCTest

/// A pane's request banner (#771), over the fixture's coding agents (`-WorkroomUITestAgents 1`)
/// with the fixture workroom's first terminal showing the one waiting for permission
/// (`-WorkroomUITestAgentsPane 1`, `UITestFixture.attachAgentPane`), with no daemon. Answering it
/// does what the daemon would: the request goes, and the banner with it. Run in a VM
/// (`make app-uitest-vm`).
final class AgentsPaneBannerUITests: XCTestCase {
  private var app: XCUIApplication!

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  private func launch(lab: Bool = true) {
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-WorkroomUITestAgentsLab", lab ? "1" : "0"]
    app.launchArguments += ["-WorkroomUITestAgents", "1"]
    app.launchArguments += ["-WorkroomUITestAgentsPane", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    app.activate()
    XCTAssertTrue(element("terminal.surface").waitForExistence(timeout: 20))
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private func poll(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }

  /// The banner says what is asked, in words VoiceOver reads, with Always allow's scope beside
  /// its button and the whole request behind its disclosure.
  func testTheBannerShowsTheRequestWithItsAnswers() {
    launch()
    let banner = element("pane.requestBanner")
    XCTAssertTrue(banner.waitForExistence(timeout: 5), "a held request shows in its pane")
    XCTAssertTrue(banner.label.contains("Wants to Bash: npm test"), banner.label)
    for answer in ["Allow", "Always Allow", "Deny"] {
      XCTAssertTrue(element("pane.requestBanner.answer.\(answer)").exists, answer)
    }
    let scope = element("pane.requestBanner.alwaysScope")
    XCTAssertTrue(scope.exists)
    XCTAssertTrue(scope.label.contains("Bash(npm test:*)"), scope.label)
    element("pane.requestBanner.disclosure").click()
    XCTAssertTrue(element("pane.requestBanner.detail").waitForExistence(timeout: 3))
  }

  /// Answering from the banner removes it.
  func testAnsweringFromTheBannerRemovesIt() {
    launch()
    let banner = element("pane.requestBanner")
    XCTAssertTrue(banner.waitForExistence(timeout: 5))
    element("pane.requestBanner.answer.Deny").click()
    XCTAssertTrue(poll { !banner.exists }, "the request has gone, and its banner with it")
  }

  /// With Settings ▸ Labs ▸ Agents off, no pane shows a banner.
  func testWithTheLabOffThereIsNoBanner() {
    launch(lab: false)
    XCTAssertFalse(element("pane.requestBanner").waitForExistence(timeout: 3))
  }
}
