import Defaults
import XCTest

@testable import Workroom

/// Settings ▸ Labs ▸ Agents (#754): the one gate every part of the feature checks. Each test runs on
/// a key in a throwaway suite, so it never writes the app's own `agentsLab`, which parallel test
/// workers share.
@MainActor
final class AgentsLabTests: XCTestCase {
  private var suiteName = ""
  private var suite: UserDefaults!
  private var key: Defaults.Key<Bool>!

  override func setUp() {
    super.setUp()
    suiteName = "AgentsLabTests.\(UUID().uuidString)"
    suite = UserDefaults(suiteName: suiteName)
    key = Defaults.Key<Bool>("agentsLab", default: false, suite: suite)
  }

  override func tearDown() {
    suite.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  func testTheAppKeyIsOffByDefault() {
    XCTAssertFalse(Defaults.Keys.agentsLab.defaultValue)
    XCTAssertEqual(Defaults.Keys.agentsLab.name, "agentsLab")
    XCTAssertTrue(Defaults.Keys.agentsLab.suite === UserDefaults.app, "declared suite: .app")
  }

  func testOffUntilTurnedOn() {
    XCTAssertFalse(AgentsLab(key: key).isOn)
  }

  func testTheSwitchFlipsIsOnAndTellsItsUpdates() async {
    let lab = AgentsLab(key: key)
    var updates = lab.updates().makeAsyncIterator()
    let first = await updates.next()
    XCTAssertEqual(first, false, "the stream starts with the value now")

    lab.set(true)
    XCTAssertTrue(lab.isOn, "on at once, as the switch is clicked")
    XCTAssertTrue(Defaults[key], "and stored")
    let on = await updates.next()
    XCTAssertEqual(on, true)

    lab.set(false)
    XCTAssertFalse(lab.isOn)
    let off = await updates.next()
    XCTAssertEqual(off, false)
  }

  /// A write that doesn't go through the switch, as the UI-test fixture's at launch, still reaches
  /// `isOn`.
  func testAWriteFromElsewhereReachesIsOn() async {
    let lab = AgentsLab(key: key)
    var updates = lab.updates().makeAsyncIterator()
    _ = await updates.next()

    Defaults[key] = true
    let on = await updates.next()
    XCTAssertEqual(on, true)
    XCTAssertTrue(lab.isOn)
  }

  /// Setting it to what it is already is no change: subscribers see each change once.
  func testTheSameValueIsNoChange() async {
    let lab = AgentsLab(key: key)
    var updates = lab.updates().makeAsyncIterator()
    _ = await updates.next()

    lab.set(false)
    lab.set(true)
    let next = await updates.next()
    XCTAssertEqual(next, true, "the repeated off sent nothing")
  }
}
