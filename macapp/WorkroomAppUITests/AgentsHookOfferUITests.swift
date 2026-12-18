import XCTest

/// The Agents tab's offer of Workroom's coding agent hooks (#768), with the lab on
/// and no coding agents, so it shows in the tab's empty state. The fixture fakes `workroom
/// agent-hooks` (`FixtureAgentHooks`), so Install installs nothing anywhere. Run in a VM (`make
/// app-uitest-vm`).
final class AgentsHookOfferUITests: XCTestCase {
  private var app: XCUIApplication!

  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }

  override func tearDown() {
    app?.terminate()
    super.tearDown()
  }

  /// Launches the fixture with the lab on and opens the Agents tab (⇧⌘A).
  private func openTab() {
    app = XCUIApplication()
    app.launchArguments += ["-WorkroomUITestFixture", "1"]
    app.launchArguments += ["-WorkroomUITestNoRunCommand", "1"]
    app.launchArguments += ["-WorkroomUITestAgentsLab", "1"]
    app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    app.activate()
    XCTAssertTrue(element("terminal.surface").waitForExistence(timeout: 20))
    app.typeKey("a", modifierFlags: [.command, .shift])
    XCTAssertTrue(element("agents.tab").waitForExistence(timeout: 5), "⇧⌘A opens the tab")
    XCTAssertTrue(element("agents.empty").waitForExistence(timeout: 5))
    // The empty state's wrapped text once made the tab outgrow its window.
    let window = app.windows.firstMatch.frame
    XCTAssertTrue(
      poll { window.insetBy(dx: -1, dy: -1).contains(self.element("agents.tab").frame) },
      "the tab \(element("agents.tab").frame) overflows its window \(window)")
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  /// What a text says: on macOS a SwiftUI `Text` carries its words as its value, its label empty.
  private func words(_ text: XCUIElement) -> String {
    if let value = text.value as? String, !value.isEmpty { return value }
    return text.label
  }

  private func poll(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
  }

  /// The offer shows; Install replaces it with what came of it, Codex's one-time review included;
  /// closing that leaves no offer behind.
  func testInstallReplacesTheOfferWithWhatCameOfIt() {
    openTab()
    let offer = element("agents.hookOffer")
    XCTAssertTrue(offer.waitForExistence(timeout: 5), "offered")
    let text = offer.descendants(matching: .any)["agents.hookOffer.text"]
    XCTAssertEqual(
      words(text),
      "Install Workroom's hooks to see what Claude Code, Codex, Pi and Oh My Pi are doing. "
        + "In Workroom, Oh My Pi waits for the full batch before starting subagents. "
        + "In other terminals, the extension keeps the current Pi or Oh My Pi transcript open "
        + "read-only so you don't resume it twice.")

    element("agents.hookOffer.install").click()
    let done = element("agents.hookOffer.done")
    XCTAssertTrue(done.waitForExistence(timeout: 5), "installed")
    XCTAssertFalse(offer.exists, "the offer goes")
    let said = words(done.descendants(matching: .any)["agents.hookOffer.text"])
    XCTAssertTrue(said.contains("Installed for Claude Code, Codex, Pi and Oh My Pi."), said)
    XCTAssertTrue(said.contains("/hooks"), "Codex's review is said: \(said)")

    element("agents.hookOffer.close").click()
    XCTAssertTrue(poll { !done.exists }, "closed")
    XCTAssertFalse(element("agents.hookOffer").exists, "and not offered again")
  }

  /// × dismisses the offer.
  func testDismissHidesTheOffer() {
    openTab()
    let offer = element("agents.hookOffer")
    XCTAssertTrue(offer.waitForExistence(timeout: 5))
    element("agents.hookOffer.dismiss").click()
    XCTAssertTrue(poll { !offer.exists }, "dismissed")
    XCTAssertTrue(element("agents.empty").exists, "the empty state stays")
  }
}
