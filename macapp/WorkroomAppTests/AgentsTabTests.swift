import AppKit
import DaemonConnection
import Defaults
import WorkroomDomain
import XCTest

@testable import Workroom

/// The Agents tab (#754): a tab like any other (`TabContent.agents`), one to a window, standalone
/// in the title bar when ⇧⌘A opens it, and there only while Settings ▸ Labs ▸ Agents is on. Each
/// test runs its lab on a key in a throwaway suite, so it never writes the app's own `agentsLab`,
/// which parallel test workers share, and its windows share a Terminals section of their own.
@MainActor
final class AgentsTabTests: XCTestCase {
  private var suiteName = ""
  private var suite: UserDefaults!
  private var lab: AgentsLab!
  private let projects = ProjectStore()
  private let section = TerminalsSection()
  private let registry = WindowRegistry()
  /// Windows the stores are hosted in, kept alive since a store holds its window weakly.
  private var windows: [NSWindow] = []

  override func setUp() {
    super.setUp()
    suiteName = "AgentsTabTests.\(UUID().uuidString)"
    suite = UserDefaults(suiteName: suiteName)
    lab = AgentsLab(key: Defaults.Key<Bool>("agentsLab", default: false, suite: suite))
    projects.projects = [project("/a"), project("/b")]
  }

  override func tearDown() {
    suite.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  private let a = SidebarID.workroom(project: "/a", name: "main")
  private let b = SidebarID.workroom(project: "/b", name: "main")

  private func store(labOn: Bool = true) -> AppStore {
    lab.set(labOn)
    let store = AppStore(
      projectStore: projects, terminalsSection: section, notifications: registry.notifications)
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.makeView = { _, cwd, command in
      GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.terminals.recordUnrecognizedTool = { _ in }
    store.terminals.recency = SwitcherRecency()
    store.terminals.sessionService = PersistentSessionService(
      probe: { .unhealthy(reason: "isolated") },
      retag: { _, _ in true })
    store.agentsLab = lab
    store.agentsDirectory = AgentsDirectory()
    let window = NSWindow()
    windows.append(window)
    store.hostWindow = window
    registry.register(window: window, store: store)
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

  /// The window's Agents tab's target and id.
  private func agentsTab(_ store: AppStore) throws -> (targetID: TargetID, tabID: UUID) {
    try XCTUnwrap(store.terminals.agentsTab)
  }

  // MARK: The gate

  /// Value: protects=with the lab off nothing of the Agents feature is in the window;
  /// fails_when=the switcher lists Agents, or ⇧⌘A opens a tab; seam=AppStore.showAgentsTab
  func testWithTheLabOffThereIsNoAgentsViewOrTab() {
    let store = store(labOn: false)
    XCTAssertEqual(store.availableSidebarViews, [.open, .projects])
    store.selectSidebarView(.agents)
    store.showSidebarView(.agents)
    XCTAssertEqual(store.sidebarView, .open, "no Agents view to show")

    addTerminal(store, a)
    store.showAgentsTab()
    XCTAssertEqual(store.selectedTargetID, a, "no Agents tab to show")
    XCTAssertNil(store.terminals.agentsTab)
    XCTAssertTrue(section.entries.isEmpty)
  }

  /// Value: protects=View ▸ Sidebar ▸ Agents (⌃⌘A) is the keyboard's way into the Agents view's
  /// list, where ↑ and ↓ open agent cards (#922 story 9), while a click on the switcher's tab
  /// leaves the keyboard where it is (story 41); fails_when=the menu item doesn't ask the list to
  /// take the keyboard, the tab's click does, or one request is taken twice;
  /// seam=AppStore.takeAgentsListKeyboardRequest
  func testTheAgentsMenuItemGivesTheAgentsListTheKeyboard() {
    let store = store()
    store.selectSidebarView(.agents)
    XCTAssertFalse(store.takeAgentsListKeyboardRequest(), "a tab's click leaves the keyboard")

    store.selectSidebarView(.open)
    store.showSidebarView(.agents)
    XCTAssertEqual(store.sidebarView, .agents)
    XCTAssertTrue(store.takeAgentsListKeyboardRequest(), "the menu item gives the list it")
    XCTAssertFalse(store.takeAgentsListKeyboardRequest(), "once")

    store.showSidebarView(.agents)
    XCTAssertTrue(store.takeAgentsListKeyboardRequest(), "with the view already shown too")

    store.showSidebarView(.projects)
    XCTAssertFalse(store.takeAgentsListKeyboardRequest(), "only Agents' item")
  }

  /// Value: protects=a keyboard request the Agents list can't take now (the sidebar can't show,
  /// or another view or a hidden sidebar replaced it first) doesn't linger, to steal a terminal's
  /// keyboard on a later click on the switcher's Agents tab; fails_when=the request outlives the
  /// list's not appearing; seam=AppStore.takeAgentsListKeyboardRequest
  func testAnAgentsKeyboardRequestTheListCantTakeDoesntLinger() {
    projects.projects = []
    let empty = store()
    empty.sidebarVisible = false
    empty.selectSidebarView(.open)
    empty.showSidebarView(.agents)
    XCTAssertFalse(empty.sidebarVisible, "nothing to list: the sidebar stays hidden")
    XCTAssertFalse(empty.takeAgentsListKeyboardRequest(), "no list to take it")

    projects.projects = [project("/a")]
    let store = store()
    store.showSidebarView(.agents)
    store.selectSidebarView(.open)
    XCTAssertFalse(store.takeAgentsListKeyboardRequest(), "another view replaced it")
    store.showSidebarView(.agents)
    store.sidebarVisible = false
    XCTAssertFalse(store.takeAgentsListKeyboardRequest(), "the sidebar was hidden")
  }

  /// Value: protects=turning the lab off closes the window's Agents tab wherever it is, its
  /// standalone row goes, and the Agents view gives way to Open Tabs; fails_when=the tab or its
  /// row outlives the lab; seam=AppStore.agentsLabDidChange
  func testTurningTheLabOffClosesTheTabAndItsRow() throws {
    let store = store()
    addTerminal(store, a)
    store.showAgentsTab()
    store.selectSidebarView(.agents)
    let id = try agentsTab(store).targetID

    lab.set(false)
    store.agentsLabDidChange()

    XCTAssertNil(store.terminals.agentsTab)
    XCTAssertFalse(section.contains(id), "its standalone row goes with it")
    XCTAssertEqual(store.sidebarView, .open)
    XCTAssertFalse(store.history.entries.contains { $0.target == id.sidebarID })
  }

  /// A window on another view keeps it.
  func testTurningTheLabOffKeepsAnotherView() {
    let store = store()
    store.selectSidebarView(.projects)
    lab.set(false)
    store.agentsLabDidChange()
    XCTAssertEqual(store.sidebarView, .projects)
  }

  // MARK: Opening it

  /// Value: protects=⇧⌘A with no Agents tab opens one standalone, selected and focused, listed
  /// first after the Quick Terminal, leaving the sidebar's view as it is; fails_when=it opens in
  /// the selected workroom, switches the sidebar, or lands anywhere else in the section;
  /// seam=AppStore.showAgentsTab
  func testShowingItWithNoneOpensOneStandalone() throws {
    let store = store()
    store.newStandaloneTerminal()
    addTerminal(store, a)
    store.selectSidebarView(.projects)

    store.showAgentsTab()

    let held = try agentsTab(store)
    XCTAssertTrue(held.targetID.isStandaloneTerminal, "standalone in the title bar")
    XCTAssertEqual(store.selectedTargetID, held.targetID.sidebarID)
    XCTAssertTrue(store.showsAgentsTab)
    XCTAssertEqual(
      section.entries.first?.targetID, held.targetID, "first, after the Quick Terminal")
    XCTAssertEqual(store.sidebarView, .projects, "the sidebar keeps its view")
    XCTAssertTrue(store.isAgentsStandalone(held.targetID))
    XCTAssertEqual(
      store.workroomTabPresentation(
        sid: try XCTUnwrap(held.targetID.sidebarID),
        target: try XCTUnwrap(store.terminalTarget(forID: held.targetID))
      ).glyph,
      AgentsIcon.systemImage)
  }

  /// Value: protects=⇧⌘A focuses the window's Agents tab wherever it is, and does nothing while it
  /// is already focused; fails_when=it opens a second, or records a history entry when nothing
  /// moved; seam=AppStore.showAgentsTab
  func testShowingItFocusesTheOneThereIsAndDoesNothingWhenFocused() throws {
    let store = store()
    addTerminal(store, a)
    store.terminals.addAgentsTab(for: try XCTUnwrap(store.target(for: a)))
    let tab = try agentsTab(store).tabID
    addTerminal(store, b)

    store.showAgentsTab()
    XCTAssertEqual(store.selectedTargetID, a)
    XCTAssertEqual(store.terminals.focusedTab(for: try XCTUnwrap(store.target(for: a)))?.id, tab)
    XCTAssertEqual(store.terminals.agentsTabs.count, 1, "no second Agents tab")

    let entries = store.history.entries
    store.showAgentsTab()
    XCTAssertEqual(store.history.entries, entries, "already focused: nothing happens")
    XCTAssertTrue(section.entries.isEmpty, "no standalone row was made")
  }

  /// Value: protects=Back and Forward treat the Agents tab as any other tab: a place in its
  /// target; fails_when=Back skips it or lands on the wrong tab; seam=AppStore.navigateBack
  func testBackReturnsToTheAgentsTabAsToAnyTab() throws {
    let store = store()
    addTerminal(store, a)
    store.showAgentsTab()
    let held = try agentsTab(store)
    addTerminal(store, b)

    store.navigateBack()
    XCTAssertEqual(store.selectedTargetID, held.targetID.sidebarID)
    XCTAssertTrue(store.showsAgentsTab)
    store.navigateBack()
    XCTAssertEqual(store.selectedTargetID, a)
  }

  /// Value: protects=a standalone Agents tab's row stays while the tab does and goes with it, and
  /// closing a window that holds one asks nothing; fails_when=the row is dropped as empty while
  /// the tab shows, outlives it, or the window asks about a terminal it doesn't hold;
  /// seam=TerminalPanes.terminalTitles / AppStore.windowClosePrompt
  func testItsRowCountsTheTabAndTheWindowAsksNothingOfIt() throws {
    let store = store()
    store.showAgentsTab()
    let held = try agentsTab(store)
    XCTAssertEqual(section.terminalNames(of: held.targetID), [TabContent.agentsTitle])
    XCTAssertNil(store.windowClosePrompt, "an Agents tab runs nothing")

    store.terminals.closeTab(
      held.tabID, for: try XCTUnwrap(store.terminalTarget(forID: held.targetID)))
    XCTAssertFalse(section.contains(held.targetID), "the row goes with its tab")
  }

  /// Value: protects=closing the Agents tab's title-bar tab closes it without asking, while a tab
  /// that also holds a terminal still asks; fails_when="Close ‘Agents’?" asks about terminals it
  /// doesn't have, or a terminal closes unasked; seam=AppStore.requestCloseWorkroom
  func testClosingItsTitleBarTabAsksNothingUnlessATerminalIsThere() throws {
    let store = store()
    store.showAgentsTab()
    let held = try agentsTab(store)
    let target = try XCTUnwrap(store.terminalTarget(forID: held.targetID))

    store.requestCloseWorkroom(target, name: TabContent.agentsTitle)
    XCTAssertNil(store.modals.pendingWorkroomClose, "nothing to ask about")
    XCTAssertNil(store.terminals.agentsTab, "it closed")

    addTerminal(store, a)
    let workroom = try XCTUnwrap(store.target(for: a))
    store.terminals.addAgentsTab(for: workroom)
    store.requestCloseWorkroom(workroom, name: "main")
    XCTAssertNotNil(store.modals.pendingWorkroomClose, "a terminal is there, so it asks")
  }

  /// Value: protects=the sidebar's Agents list keeps the past conversations the window's Agents tab
  /// last read once the tab closes, and a new tab starts from them; fails_when=closing the tab
  /// resets the list, so rows it found running come back in Ended; seam=AppStore.agentsPastSessions
  func testThePastConversationsOutliveTheTab() throws {
    let store = store()
    store.showAgentsTab()
    let past = store.agentsPastSessions
    XCTAssertTrue(
      past
        === store.terminals.tab(
          try agentsTab(store).tabID,
          for: try XCTUnwrap(store.terminalTarget(forID: try agentsTab(store).targetID))
        )?.content.agentsState?.past)

    store.closeCurrentTerminalTab()
    XCTAssertNil(store.terminals.agentsTab)
    XCTAssertTrue(store.agentsPastSessions === past, "kept once the tab closes")

    store.showAgentsTab()
    XCTAssertTrue(store.agentsPastSessions === past, "a new tab starts from them")
  }

  /// The Open picker (⌘O) lists a standalone Agents tab with the Agents glyph, not a terminal's.
  func testTheOpenPickerListsItWithTheAgentsGlyph() throws {
    let store = store()
    store.newStandaloneTerminal()
    store.showAgentsTab()
    let rows = OpenPickerModel.targets(from: projects.projects, terminals: section)
      .filter(\.isTerminal)
    XCTAssertEqual(rows.filter { $0.glyph == AgentsIcon.systemImage }.map(\.title), ["Agents"])
    XCTAssertEqual(
      rows.filter { $0.glyph == TerminalGroup.standaloneGlyph }.count, 1, "the terminal keeps its")
  }

  // MARK: Moving it

  /// Value: protects=the Agents tab moves as a terminal does, where a diff or a file stays its
  /// repository's; fails_when=Move to… refuses it, or lets a diff go; seam=paneMoveRefusal(ofTab:)
  func testItMovesWhereAContentTabDoesNot() throws {
    let store = store()
    addTerminal(store, a)
    let target = try XCTUnwrap(store.target(for: a))
    let agents = store.terminals.addAgentsTab(for: target).id
    let file = store.terminals.openContentPersistent(
      FileDescriptor(path: "README.md", isPreview: false), for: target)

    XCTAssertNil(store.paneMoveRefusal(ofTab: agents, in: target))
    XCTAssertEqual(store.paneMoveRefusal(ofTab: file, in: target), "Only a terminal moves.")
  }

  /// Value: protects=Move to… words its places for the Agents tab, not for a terminal, and a
  /// remote workroom's refusal says why the tab can't go there; fails_when=its menu says "this
  /// terminal" or "Standalone Terminal"; seam=PaneMove.choices / PaneMoveSubject
  func testMoveToWordsItsPlacesForTheAgentsTab() throws {
    let store = store()
    addTerminal(store, a)
    addTerminal(store, b)
    let target = try XCTUnwrap(store.target(for: a))
    let tab = store.terminals.addAgentsTab(for: target).id

    let choices = store.paneMoveChoices(tab, of: target, windows: [store], quickTerminal: nil)
      .flatMap(\.choices)
    XCTAssertEqual(choices.first?.title, "Standalone Tab")
    XCTAssertEqual(choices.first?.help, "A tab of its own, with its own row in Open Tabs")
    let other = try XCTUnwrap(
      choices.first { $0.title == store.title(for: b, separator: WorkroomLabel.separator) })
    XCTAssertTrue(other.enabled)
    XCTAssertEqual(other.help, "Move the Agents tab to \(other.title)")
    XCTAssertEqual(
      choices.first { $0.isCurrent && !$0.title.contains("Standalone") }?.help,
      "The Agents tab is here now")
    XCTAssertFalse(choices.contains { $0.help?.contains("terminal") == true })
    XCTAssertEqual(
      PaneMoveSubject.agents.remoteRefusal("box"),
      "box runs on a host and keeps its tabs there, so the Agents tab can't move into it.")
    XCTAssertEqual(
      PaneMoveSubject.terminal.remoteRefusal("box"),
      "box runs on a host, so a terminal on this Mac can't move into it.")
  }

  /// Value: protects=a window holds one Agents tab: moving one into a window that has one keeps
  /// the one that moved and closes the other; fails_when=the window ends with two, or the moved
  /// one closes; seam=PaneMove.move → TerminalPanes.adopt → .agentsTabArrived
  func testMovingOneIntoAWindowWithOneKeepsTheMovedOne() async throws {
    let from = store()
    addTerminal(from, a)
    let target = try XCTUnwrap(from.target(for: a))
    let moving = from.terminals.addAgentsTab(for: target).id
    let into = store()
    into.showAgentsTab()
    addTerminal(into, b)

    let moved = await PaneMove.move(
      moving, of: target, source: from.terminals, notifications: from.notifications, to: into,
      into: try XCTUnwrap(b.targetID))

    XCTAssertTrue(moved)
    XCTAssertNil(from.terminals.agentsTab)
    XCTAssertEqual(into.terminals.agentsTabs.map(\.tabID), [moving], "the moved one is kept")
  }

  /// Value: protects=Move to → Standalone and → New Terminal Group… take the Agents tab, which
  /// counts as the new row's tab; fails_when=either refuses it, or its row is dropped as empty;
  /// seam=AppStore.movePaneToStandalone / movePaneToNewGroup
  func testItMovesToStandaloneAndToANewGroup() async throws {
    let store = store()
    addTerminal(store, a)
    let target = try XCTUnwrap(store.target(for: a))
    let tab = store.terminals.addAgentsTab(for: target).id

    let standalone = await store.movePaneToStandalone(
      tab, of: target, source: store.terminals, notifications: store.notifications)
    XCTAssertTrue(standalone)
    let held = try agentsTab(store)
    XCTAssertEqual(held.tabID, tab)
    XCTAssertTrue(store.isAgentsStandalone(held.targetID))

    let from = try XCTUnwrap(store.terminalTarget(forID: held.targetID))
    let grouped = await store.movePaneToNewGroup(
      named: "Watch", tab, of: from, source: store.terminals, notifications: store.notifications)
    await section.regroupsSettled()
    XCTAssertTrue(grouped)
    let group = try agentsTab(store).targetID
    XCTAssertEqual(section.group(group)?.name, "Watch")
    XCTAssertEqual(section.terminalNames(of: group), [TabContent.agentsTitle])
    XCTAssertFalse(section.contains(held.targetID), "the standalone row it left goes")
  }

  /// Value: protects=⌘D on a standalone Agents tab opens a terminal beside it, and closing that
  /// terminal goes back to it; fails_when=the split is refused, makes a group, or the Agents tab is
  /// lost on the way back; seam=AppStore.splitStandalone
  func testSplittingItOpensATerminalBesideItAndClosingThatReturnsToIt() async throws {
    let store = store()
    store.showAgentsTab()
    let before = try agentsTab(store)
    let tab = before.tabID

    store.splitFocusedRight()
    await section.regroupsSettled()
    let beside = try XCTUnwrap(store.selectedTargetID)
    XCTAssertTrue(try XCTUnwrap(beside.targetID).isStandaloneTerminal, "no group")
    XCTAssertEqual(
      store.workroomSplits.map(\.tabIDs), [[try XCTUnwrap(before.targetID.sidebarID), beside]])
    XCTAssertEqual(try agentsTab(store).targetID, before.targetID)

    store.closeCurrentTerminalTab()
    await section.regroupsSettled()
    let back = try agentsTab(store)
    XCTAssertEqual(back.tabID, tab)
    XCTAssertEqual(store.selectedTargetID, back.targetID.sidebarID)
    XCTAssertTrue(store.workroomSplits.isEmpty)
  }

  /// Value: protects=a standalone Agents tab, which has no session, becomes a group in its place and
  /// goes back to standalone when it is that group's only one; fails_when=either is refused for the
  /// session it hasn't got, or the tab is lost; seam=TerminalsSection.convertToGroup / settleGroup
  func testItBecomesAGroupInPlaceAndGoesBack() async throws {
    let store = store()
    store.showAgentsTab()
    let before = try agentsTab(store)

    let made = await section.convertToGroup(before.targetID)
    let group = try XCTUnwrap(made)
    XCTAssertEqual(try agentsTab(store).tabID, before.tabID)
    XCTAssertEqual(try agentsTab(store).targetID, group)
    XCTAssertFalse(section.contains(before.targetID))

    section.settleGroup(group)
    await section.regroupsSettled()
    let back = try agentsTab(store)
    XCTAssertEqual(back.tabID, before.tabID)
    XCTAssertTrue(back.targetID.isStandaloneTerminal)
    XCTAssertFalse(section.contains(group))
  }

  /// Value: protects=a popped-out Agents tab is still its window's, so ⇧⌘A raises it there and
  /// opens no second; fails_when=the pop-out hides it from the window; seam=AppStore.showAgentsTab
  func testAPoppedOutAgentsTabIsStillTheWindowsOne() throws {
    let store = store()
    store.showAgentsTab()
    let held = try agentsTab(store)
    let target = try XCTUnwrap(store.terminalTarget(forID: held.targetID))
    store.terminals.detachPane(held.tabID, for: target, at: .zero)
    let paneWindow = try XCTUnwrap(store.detachedPanes.window(for: held.tabID))
    var raised: [NSWindow] = []
    store.raiseWindow = { raised.append($0) }

    store.showAgentsTab()
    XCTAssertEqual(store.terminals.agentsTabs.count, 1)
    XCTAssertEqual(raised, [paneWindow], "its own window comes forward")
  }

  /// Value: protects=the Quick Terminal panel holds one Agents tab, keeping the one moved in, and
  /// the lab going off closes it; fails_when=the panel ends with two, or keeps one with the lab off;
  /// seam=Move to → Quick Terminal / QuickTerminalHost.agentsLabDidChange
  func testThePanelHoldsOneAndTheLabClosesIt() async throws {
    let panel = makeQuickTerminalHost(
      notifications: registry.notifications,
      service: PersistentSessionService(
        probe: { .unhealthy(reason: "isolated") },
        retag: { _, _ in true }),
      section: section)
    panel.terminals.addAgentsTab(for: panel.target)
    let store = store()
    addTerminal(store, a)
    let target = try XCTUnwrap(store.target(for: a))
    let moving = store.terminals.addAgentsTab(for: target).id

    let groups = store.paneMoveChoices(moving, of: target, windows: [store], quickTerminal: panel)
    let choice = try XCTUnwrap(groups.first?.choices.first { $0.title == "Quick Terminal" })
    XCTAssertTrue(choice.enabled)
    choice.move()
    for _ in 0..<100 where panel.terminals.tab(moving, for: panel.target) == nil {
      await Task.yield()
    }
    XCTAssertEqual(panel.terminals.agentsTabs.map(\.tabID), [moving], "the moved one is kept")

    panel.agentsLabDidChange(false)
    XCTAssertTrue(panel.terminals.agentsTabs.isEmpty)
  }

  // MARK: Saving it

  /// Value: protects=an Agents tab is saved with its grouping and folded groups and comes back
  /// with them; fails_when=it is dropped from the session or restores as By status;
  /// seam=TabSession(key:tab:) / restoredContent
  func testItIsSavedAndRestoredWithItsLayout() throws {
    let state = AgentsTabState(grouping: .byProject, collapsed: ["status.idle"])
    let saved = try XCTUnwrap(TabSession(key: "k", tab: TerminalTab(content: .agents(state))))
    XCTAssertEqual(saved.kind, TabSession.agentsKind)
    XCTAssertTrue(saved.isWellFormed)

    let decoded = try JSONDecoder().decode(TabSession.self, from: JSONEncoder().encode(saved))
    let restored = try XCTUnwrap(decoded.restoredContent?.agentsState)
    XCTAssertEqual(restored.grouping, .byProject)
    XCTAssertEqual(restored.collapsed, ["status.idle"])
  }

  // MARK: Its badge

  /// The badge counts the coding agents waiting on the user: a held request or a waiting record.
  func testTheBadgeWordsItsCount() {
    XCTAssertEqual(AgentsNeedsYouBadge.help(1), "1 coding agent needs you")
    XCTAssertEqual(AgentsNeedsYouBadge.help(3), "3 coding agents need you")
    XCTAssertEqual(AgentsDirectory().needsYouCount, 0)
  }

  /// The attention dot: a request waits in a coding agent the directory knows.
  func testTheAgentsViewNeedsAttentionOnlyWhileTheLabIsOn() {
    let store = store()
    let monitor = ProgramStatusMonitor()
    let directory = store.agentsDirectory
    directory.monitor = monitor
    directory.listSessions = { _ in [] }
    directory.setActive(true)
    defer { directory.setActive(false) }
    XCTAssertFalse(store.sidebarViewNeedsAttention(.agents), "nothing waits")

    let waiting = UUID()
    monitor.seed(waiting, records: [AgentFixtures.record(.blocked, kind: .permission)])
    directory.apply(
      ProgramStatusMonitor.Change(host: .local, sessions: [waiting], isLaunchSnapshot: false))
    XCTAssertTrue(store.sidebarViewNeedsAttention(.agents), "a coding agent waits")

    lab.set(false)
    XCTAssertFalse(directory.sessions.isEmpty, "it still waits")
    XCTAssertFalse(store.sidebarViewNeedsAttention(.agents), "but the lab is off")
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
