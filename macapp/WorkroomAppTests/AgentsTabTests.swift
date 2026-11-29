import Defaults
import WorkroomDomain
import XCTest

@testable import Workroom

/// The sidebar's Agents view and the Agents tab (#754, #761): both exist only while Settings ▸
/// Labs ▸ Agents is on, the tab is a place in back/forward history, and turning the lab off takes
/// everything of it out of the window. Each test runs its lab on a key in a throwaway suite, so it
/// never writes the app's own `agentsLab`, which parallel test workers share.
@MainActor
final class AgentsTabTests: XCTestCase {
  private var suiteName = ""
  private var suite: UserDefaults!
  private var lab: AgentsLab!

  override func setUp() {
    super.setUp()
    suiteName = "AgentsTabTests.\(UUID().uuidString)"
    suite = UserDefaults(suiteName: suiteName)
    lab = AgentsLab(key: Defaults.Key<Bool>("agentsLab", default: false, suite: suite))
  }

  override func tearDown() {
    suite.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  private let a = SidebarID.workroom(project: "/a", name: "main")
  private let b = SidebarID.workroom(project: "/b", name: "main")

  private func store(labOn: Bool) -> AppStore {
    lab.set(labOn)
    let store = makeStore([project("/a"), project("/b")])
    store.agentsLab = lab
    store.agentsDirectory = AgentsDirectory()
    return store
  }

  private func project(_ path: String) -> Project {
    Project(
      path: path, vcs: "git",
      workrooms: [Workroom(name: "main", path: "\(path)/main", vcsName: "main", warnings: [])])
  }

  /// Select `sid` and open a terminal there, as ⌘T does.
  @discardableResult
  private func addTerminal(_ store: AppStore, _ sid: SidebarID) -> UUID {
    store.selectedTargetID = sid
    store.newTerminalInSelectedTarget()
    return store.terminals.focusedTab(for: store.target(for: sid)!)!.id
  }

  // MARK: The gate

  /// Value: protects=with the lab off nothing of the Agents feature is in the window; fails_when=the
  /// switcher lists Agents, the Agents view or tab can be shown, or a history entry for the tab is
  /// stepped to while off; seam=AppStore.availableSidebarViews / showAgentsTab / navigateBack
  func testWithTheLabOffThereIsNoAgentsViewOrTab() {
    let store = store(labOn: false)
    XCTAssertEqual(store.availableSidebarViews, [.open, .projects])

    store.selectSidebarView(.agents)
    store.showSidebarView(.agents)
    XCTAssertEqual(store.sidebarView, .open, "no Agents view to show")

    addTerminal(store, a)
    store.showAgentsTab()
    XCTAssertEqual(store.selectedTargetID, a, "no Agents tab to show")
    XCTAssertFalse(store.history.entries.contains(where: \.isAgentsTab))
    XCTAssertNil(store.liveSelection(.agents, in: store.projectStore.projects))
  }

  /// Value: protects=an Agents tab entry kept from while the lab was on (or restored) is skipped as
  /// a closed tab is; fails_when=Back lands on a tab that isn't there; seam=AppStore.navigateBack
  func testAnAgentsTabEntryIsSkippedWhileTheLabIsOff() {
    let store = store(labOn: true)
    addTerminal(store, a)
    store.showAgentsTab()
    addTerminal(store, b)
    XCTAssertEqual(store.history.entries.map(\.target), [a, .agents, b])

    // Off without the window being told (a launch restoring such a history, say).
    lab.set(false)
    store.navigateBack()
    XCTAssertEqual(store.selectedTargetID, a, "the Agents tab's entry is skipped")
  }

  /// Value: protects=turning the lab off empties the window of it at once: Agents view → Open Tabs,
  /// the tab → the place before it, and its entries out of the history; fails_when=the window is
  /// left on the tab or the Agents view, or Back still names the tab;
  /// seam=AppStore.agentsLabDidChange
  func testTurningTheLabOffGoesBackToThePlaceBeforeTheTab() {
    let store = store(labOn: true)
    let tab = addTerminal(store, a)
    store.showAgentsTab()
    XCTAssertEqual(store.sidebarView, .agents)

    lab.set(false)
    store.agentsLabDidChange()

    XCTAssertEqual(store.selectedTargetID, a)
    XCTAssertEqual(store.terminals.focusedTab(for: store.target(for: a)!)?.id, tab)
    XCTAssertEqual(store.sidebarView, .open)
    XCTAssertFalse(store.history.entries.contains(where: \.isAgentsTab))
  }

  /// With no place before the tab, the window shows nothing.
  func testTurningTheLabOffWithNothingBeforeTheTabSelectsNothing() {
    let store = store(labOn: true)
    store.showAgentsTab()
    lab.set(false)
    store.agentsLabDidChange()
    XCTAssertNil(store.selectedTargetID)
  }

  /// A window on another view keeps it.
  func testTurningTheLabOffKeepsAnotherView() {
    let store = store(labOn: true)
    store.selectSidebarView(.projects)
    lab.set(false)
    store.agentsLabDidChange()
    XCTAssertEqual(store.sidebarView, .projects)
  }

  // MARK: The tab

  /// Value: protects=the rail's Agents button opens the tab, and a second click goes back to the
  /// place before it; fails_when=the second click keeps the tab, or lands anywhere else;
  /// seam=AppStore.toggleAgentsTab; no_claim=the button's wiring (`AgentsTabUITests`)
  func testTheRailsToggleOpensTheTabThenGoesBackToThePlaceBeforeIt() {
    let store = store(labOn: true)
    let tab = addTerminal(store, a)

    store.toggleAgentsTab()
    XCTAssertTrue(store.showsAgentsTab, "the first click opens the tab")

    store.toggleAgentsTab()
    XCTAssertEqual(store.selectedTargetID, a, "the second goes back to the place before the tab")
    XCTAssertEqual(store.terminals.focusedTab(for: store.target(for: a)!)?.id, tab)
  }

  /// With no place before the tab, leaving it shows nothing.
  func testTheRailsToggleWithNothingBeforeTheTabSelectsNothing() {
    let store = store(labOn: true)
    store.toggleAgentsTab()
    store.toggleAgentsTab()
    XCTAssertNil(store.selectedTargetID)
  }

  /// Value: protects=⇧⌘A / Go ▸ Agents / Overview open the tab in the main area and show the
  /// sidebar's Agents view, while the switcher's tab alone leaves the main area as it is;
  /// fails_when=either does the other's job; seam=AppStore.showAgentsTab / selectSidebarView
  func testShowingTheTabShowsTheAgentsViewButTheViewAloneLeavesTheMainArea() {
    let store = store(labOn: true)
    XCTAssertEqual(store.availableSidebarViews, [.open, .projects, .agents])
    addTerminal(store, a)
    store.selectedProjectID = "/a"

    store.selectSidebarView(.agents)
    XCTAssertEqual(store.sidebarView, .agents)
    XCTAssertEqual(store.selectedTargetID, a, "the switcher's tab leaves the main area alone")

    store.selectSidebarView(.open)
    store.showAgentsTab()
    XCTAssertTrue(store.showsAgentsTab)
    XCTAssertEqual(store.sidebarView, .agents)
    XCTAssertTrue(store.history.current?.isAgentsTab == true)
    XCTAssertEqual(store.selectedProjectID, "/a", "the New-Workroom context project stays")
  }

  /// Value: protects=Back from a terminal returns to the Agents tab, and Back from the tab to the
  /// terminal before it; fails_when=the tab isn't a place in history, or replaying it records;
  /// seam=AppStore.navigateBack / navigateForward
  func testBackFromATerminalReturnsToTheTab() {
    let store = store(labOn: true)
    addTerminal(store, a)
    store.showAgentsTab()
    addTerminal(store, b)
    let count = store.history.entries.count

    store.navigateBack()
    XCTAssertTrue(store.showsAgentsTab)
    store.navigateBack()
    XCTAssertEqual(store.selectedTargetID, a)
    store.navigateForward()
    XCTAssertTrue(store.showsAgentsTab)
    store.navigateForward()
    XCTAssertEqual(store.selectedTargetID, b)
    XCTAssertEqual(store.history.entries.count, count, "replay records nothing")
  }

  /// Value: protects=the tab's scroll position is the window's, kept while a terminal is shown, so
  /// Back lands where it was; fails_when=leaving the tab or coming back resets it;
  /// seam=AppStore.agentsTabScrollPosition
  func testTheTabsScrollPositionSurvivesGoingBackToIt() {
    let store = store(labOn: true)
    addTerminal(store, a)
    store.showAgentsTab()
    let row = UUID()
    store.agentsTabScrollPosition.wrappedValue = row

    addTerminal(store, b)
    store.navigateBack()
    XCTAssertTrue(store.showsAgentsTab)
    XCTAssertEqual(store.agentsTabScrollPosition.wrappedValue, row)
  }

  /// Selecting a sidebar row leaves the tab, as selecting any other target does.
  func testSelectingARowLeavesTheTab() {
    let store = store(labOn: true)
    addTerminal(store, a)
    store.showAgentsTab()
    SidebarActions.live(store: store).select(a)
    XCTAssertEqual(store.selectedTargetID, a)
    XCTAssertFalse(store.showsAgentsTab)
  }

  /// Value: protects=the Agents tab is never a workroom split's member or anchor; fails_when=a
  /// drop or ⌥⌘O beside the tab makes a split holding `.agents`;
  /// seam=AppStore.insertWorkroomSplit / canOpenAsSplit
  func testTheTabIsNeverAWorkroomSplitsLeaf() {
    let store = store(labOn: true)
    addTerminal(store, a)
    addTerminal(store, b)
    store.showAgentsTab()

    XCTAssertFalse(store.canOpenAsSplit(a), "nothing to split beside")
    XCTAssertFalse(store.insertWorkroomSplit(a, beside: .agents, edge: .right))
    XCTAssertFalse(store.insertWorkroomSplit(.agents, beside: a, edge: .right))
    XCTAssertTrue(store.workroomSplits.isEmpty)
  }

  /// The attention dot: a request waits in a coding agent the directory knows.
  func testTheAgentsViewNeedsAttentionOnlyWhileTheLabIsOn() {
    let store = store(labOn: true)
    XCTAssertFalse(store.sidebarViewNeedsAttention(.agents))
    lab.set(false)
    XCTAssertFalse(store.sidebarViewNeedsAttention(.agents))
  }

  // MARK: Shortcuts

  /// Value: protects=with the lab off the Agents shortcuts are bound to nothing, so their keys reach
  /// the terminal and Settings hides them; on, they're ⇧⌘A and ⌃⌘A; fails_when=an off lab still
  /// matches or reserves the keys; seam=ShortcutTable(agentsLab:)
  func testTheAgentsShortcutsExistOnlyWithTheLab() throws {
    let off = ShortcutTable(overrides: [:], agentsLab: false)
    let on = ShortcutTable(overrides: [:], agentsLab: true)
    let tab = KeyChord.key("a", [.command, .shift])
    let view = KeyChord.key("a", [.command, .control])

    for action in [ShortcutAction.agentsTab, .showAgentsView] {
      XCTAssertNil(off.binding(for: action))
      XCTAssertFalse(off.isAvailable(action))
      XCTAssertTrue(on.isAvailable(action))
    }
    XCTAssertNil(off.match(tab))
    XCTAssertNil(off.match(view))
    XCTAssertFalse(off.isReserved(tab), "the terminal gets ⇧⌘A")
    XCTAssertTrue(off.isAvailable(.back), "other actions stay")

    XCTAssertEqual(on.match(tab), ShortcutMatch(.agentsTab))
    XCTAssertEqual(on.match(view), ShortcutMatch(.showAgentsView))
    XCTAssertTrue(on.isReserved(tab))
  }

  /// A change saved for an Agents shortcut stays saved while the lab is off, and comes back with it.
  func testTheRegistryFollowsTheLab() {
    let suite = UserDefaults(suiteName: "\(suiteName).shortcuts")!
    defer { suite.removePersistentDomain(forName: "\(suiteName).shortcuts") }
    let registry = Shortcuts(suite: suite, systemSettings: { [:] })
    XCTAssertNil(registry.table.binding(for: .agentsTab))

    registry.setAgentsLab(true)
    registry.set(.chord(.key("j", [.command, .shift])), for: .agentsTab)
    XCTAssertEqual(registry.table.chord(for: .agentsTab), .key("j", [.command, .shift]))

    registry.setAgentsLab(false)
    XCTAssertNil(registry.table.binding(for: .agentsTab))
    registry.setAgentsLab(true)
    XCTAssertEqual(registry.table.chord(for: .agentsTab), .key("j", [.command, .shift]))
  }
}
