import AppKit
import DaemonConnection
import Defaults
import SwiftUI
import WorkroomDomain
import XCTest

@testable import Workroom

/// Flat tabs (#1005): the order they share with the grouped bar and the sidebar, what it does as tabs
/// open, close, split and move, where closing one lands, and its place in the saved layout.
@MainActor
final class FlatTabsTests: XCTestCase {
  private let one = SidebarID.workroom(project: "/p", name: "one")
  private let two = SidebarID.workroom(project: "/p", name: "two")
  private let other = SidebarID.workroom(project: "/q", name: "other")
  private let twin = SidebarID.workroom(project: "/q", name: "one")
  private let root = SidebarID.root(project: "/p")

  private func workroom(_ project: String, _ name: String) -> Workroom {
    Workroom(name: name, path: "\(project)/\(name)", vcsName: "workroom/\(name)", warnings: [])
  }

  private func makeStore(flat: Bool = true, terminalsSection: TerminalsSection = TerminalsSection())
    -> AppStore
  {
    let projects = ProjectStore()
    projects.projects = [
      Project(path: "/p", vcs: "git", workrooms: ["one", "two"].map { workroom("/p", $0) }),
      Project(path: "/q", vcs: "git", workrooms: ["other", "one"].map { workroom("/q", $0) }),
    ]
    let store = AppStore(projectStore: projects, terminalsSection: terminalsSection)
    makeInert(store)
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.recordUnrecognizedTool = { _ in }
    store.terminals.recency = SwitcherRecency()
    store.tabGrouping = TabGroupingSetting(groupsByWorkroom: !flat, collapsesIdleGroups: false)
    store.workroomTabOrder = []
    store.workroomPaneSpace = CGRect(x: 0, y: 0, width: 1400, height: 800)
    return store
  }

  private func target(_ sid: SidebarID, in store: AppStore) throws -> TerminalTarget {
    try XCTUnwrap(store.target(for: sid))
  }

  /// Selects `sid` and opens a terminal in it.
  @discardableResult
  private func open(_ sid: SidebarID, in store: AppStore) throws -> TerminalTab.ID {
    store.selectWorkroomTab(sid)
    return store.terminals.addTab(for: try target(sid, in: store)).id
  }

  private func shown(_ store: AppStore) -> [TerminalTab.ID] { store.flatTabs().compactMap(\.tabID) }

  private func move(_ tab: TerminalTab.ID, to index: Int, in store: AppStore) {
    store.moveFlatTab(.tab(tab), toIndex: index)
  }

  /// Moves all of `sid`'s tabs one place along the bar, as a drag of its name does.
  private func step(_ sid: SidebarID, forward: Bool, in store: AppStore) throws {
    store.stepFlatTab(.group(try target(sid, in: store).id), forward: forward)
  }

  private func focused(_ store: AppStore) -> TerminalTab.ID? {
    guard case .tab(let id) = store.selectedFlatTab else { return nil }
    return id
  }

  /// `store`'s session restored into a new window, as a relaunch does, each tab by the title it was
  /// given.
  private func relaunch(_ store: AppStore, flat: Bool = true) throws -> AppStore {
    let data = try JSONEncoder().encode(
      SessionFile(savedAt: Date(), windows: [store.captureWindowSession()]))
    let file = try JSONDecoder().decode(SessionFile.self, from: data).sanitized().file
    let next = makeStore(flat: flat, terminalsSection: store.terminalsSection)
    next.pendingSessionRestore = try XCTUnwrap(file.windows.first)
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    return next
  }

  private func name(_ tab: TerminalTab.ID, _ name: String, of sid: SidebarID, in store: AppStore)
    throws
  {
    store.terminals.setUserTitle(name, forTab: tab, in: try target(sid, in: store))
  }

  private func titles(_ store: AppStore) -> [String] {
    store.flatTabs().compactMap { item in
      item.tabID.flatMap { store.terminals.tab($0, for: item.target)?.title }
    }
  }

  // MARK: Order

  /// Value: protects=a new tab goes after its target's last, or at the end for a target with none,
  /// whatever its name (#1005); fails_when=a tab lands elsewhere;
  /// seam=AppStore.flatTabs over real panes.
  func testANewTabGoesAfterItsTargetsLastOrAtTheEnd() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    XCTAssertEqual(shown(store), [a1, a2, b1])
    move(a1, to: 2, in: store)
    XCTAssertEqual(shown(store), [a2, a1, b1], "no further than its workroom's end")
    let a3 = try open(one, in: store)
    let c1 = try open(other, in: store)
    XCTAssertEqual(shown(store), [a2, a1, a3, b1, c1])
  }

  /// Value: protects=a split's new pane sits beside the tab it was split from, not after its
  /// target's last tab; fails_when=it joins the end; seam=TerminalPanes.insertID.
  func testASplitSitsBesideItsTabAndClosingANeighbourMovesNothing() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .right, for: a)
    let split = try XCTUnwrap(store.terminals.focusedTabID(forTargetID: a.id))
    XCTAssertEqual(shown(store), [a1, split, a2, b1])

    // The split ends where it stands.
    store.terminals.extractFromSplit(split, for: a)
    XCTAssertEqual(shown(store), [a1, split, a2, b1])
    // A middle tab's going leaves the rest in place.
    store.terminals.closeTab(split, for: a)
    XCTAssertEqual(shown(store), [a1, a2, b1])
  }

  /// Value: protects=grouping two workrooms in a split pulls their tabs into one run with nothing
  /// between them, and ending it leaves them there; fails_when=a stranger stays inside the run, or
  /// tabs jump back; seam=AppStore.workroomSplitGroups.
  func testAWorkroomSplitGathersItsTabsAndLeavesThemThereWhenItEnds() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let c1 = try open(other, in: store)
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    XCTAssertEqual(shown(store), [a1, a2, c1, b1])
    XCTAssertTrue(store.insertWorkroomSplit(two, beside: one, edge: .right))
    XCTAssertEqual(shown(store), [a1, a2, b1, c1])
    store.removeWorkroomSplitMember(two)
    XCTAssertEqual(shown(store), [a1, a2, b1, c1])
  }

  /// Value: protects=a run tab's restart keeps its place among its workroom's tabs, though it is a
  /// close and an open; fails_when=it goes after its target's last; seam=respawnRunTab.
  func testARestartedRunTabKeepsItsPlace() throws {
    let store = makeStore()
    let a = try target(one, in: store)
    store.selectWorkroomTab(one)
    let run = store.terminals.addRunTab(for: a, command: "true", cwd: "/p/one").id
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    XCTAssertEqual(shown(store), [run, a2, b1])
    let again = store.terminals.respawnRunTab(
      replacing: run, for: a, command: "true", cwd: "/p/one", focus: false)
    XCTAssertEqual(shown(store), [again.id, a2, b1])
  }

  /// Value: protects=the bar, the grouped bar, the strips and the sidebar show one order, whichever
  /// is rearranged, and a drag along the bar never changes whose a tab is; fails_when=one keeps an
  /// order of its own; seam=AppStore.arrangeFlatTabs, moveWorkroomTab, TerminalPanes.moveTab.
  func testEveryListOfTabsKeepsOneOrder() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let a = try target(one, in: store)
    func sidebar() -> [TerminalTab.ID] {
      store.openTabsLayout(grouping: .workroom).rows.flatMap { row in
        store.terminals.tabs(for: row.target).map(\.id)
      }
    }
    move(a2, to: 0, in: store)
    try step(two, forward: false, in: store)
    XCTAssertEqual(shown(store), [b1, a2, a1])
    XCTAssertEqual(sidebar(), shown(store))
    XCTAssertEqual(store.displayedWorkroomTargets().map(\.sid), [two, one])
    XCTAssertEqual(store.terminals.displayedTabIDs(for: a), [a2, a1])
    XCTAssertEqual(store.terminals.targetID(ofTab: b1), two.targetID)

    // Rearranged from the grouped bar, a strip and the sidebar.
    store.tabGrouping.groupsByWorkroom = true
    store.moveWorkroomTab(two, toIndex: 1)
    let a3 = try open(one, in: store)
    store.terminals.moveTab(a3, toIndex: 0, for: a)
    store.tabGrouping.groupsByWorkroom = false
    XCTAssertEqual(shown(store), [a3, a2, a1, b1])
    store.moveWorkroomTabs([two], to: .before(one))
    XCTAssertEqual(shown(store), [b1, a3, a2, a1])
    XCTAssertEqual(sidebar(), shown(store))
  }

  /// A workroom opened later goes last, though its name sorts before the others', and standalone
  /// terminals keep the order they were opened in.
  func testWhatOpensLaterGoesLast() throws {
    let store = makeStore()
    let b1 = try open(two, in: store)
    let a1 = try open(one, in: store)
    let alone = try (0..<4).map { _ in
      store.newStandaloneTerminal()
      return try XCTUnwrap(focused(store))
    }
    XCTAssertEqual(shown(store), [b1, a1] + alone)
  }

  /// A tab dragged out of a terminal split takes the split along, so a drag never breaks one.
  func testDraggingASplitMemberMovesTheWholeSplit() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .right, for: a)
    let a2 = try XCTUnwrap(store.terminals.focusedTabID(forTargetID: a.id))
    let a3 = try open(one, in: store)
    let b1 = try open(two, in: store)
    move(a1, to: 2, in: store)
    XCTAssertEqual(shown(store), [a3, a1, a2, b1])
    move(a2, to: 0, in: store)
    XCTAssertEqual(shown(store), [a1, a2, a3, b1])
    move(a1, to: 3, in: store)
    XCTAssertEqual(shown(store), [a3, a1, a2, b1], "no further than its workroom's end")
  }

  // MARK: A workroom being created

  /// Value: protects=a workroom being created holds a place its first terminal takes, through the
  /// run's end and its pane's change of name; fails_when=the terminal goes to the end;
  /// seam=WorkroomLifecycle runs over AppStore.replacePane.
  func testACreatingWorkroomsPlaceholderGivesWayToItsFirstTerminal() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let run = CreationRun(
      project: try XCTUnwrap(store.projectStore.project(at: "/p")), kind: nil, splitAnchor: nil,
      previousSelection: nil)
    store.lifecycle.register(run)
    XCTAssertEqual(store.flatTabs().map(\.tabID), [a1, nil])
    let b1 = try open(other, in: store)
    XCTAssertEqual(store.flatTabs().map(\.tabID), [a1, nil, b1])

    await store.lifecycle.nameCreationRun(run, "two") {}
    XCTAssertEqual(store.flatTabs().map(\.tabID), [a1, nil, b1], "named, in place")
    XCTAssertEqual(store.flatTabs()[1].sid, two)

    store.lifecycle.discardCreationRun(run)
    let made = try open(two, in: store)
    XCTAssertEqual(shown(store), [a1, made, b1])
  }

  // MARK: Choosing

  /// Value: protects=⌘1–9 pick by place in the flat bar, across workrooms, as one history step;
  /// fails_when=they index the selected workroom's tabs, or a step in between is recorded;
  /// seam=AppStore.focusTerminalTab.
  func testFocusTerminalTabGoesByPlaceInTheBarInOneHistoryStep() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    XCTAssertEqual(shown(store), [a1, a2, b1])

    store.focusTerminalTab(at: 0)
    XCTAssertEqual(store.selectedTargetID, one)
    XCTAssertEqual(focused(store), a1)
    store.navigateBack()
    XCTAssertEqual(focused(store), b1, "one step: a2, workroom one's last tab, was never shown")
    store.focusTerminalTab(at: 1)
    XCTAssertEqual(focused(store), a2)
    store.focusTerminalTab(at: 9)
    XCTAssertEqual(focused(store), a2, "no tab there")
    XCTAssertEqual(store.positionedTabIDs(for: try target(two, in: store)), [a1, a2, b1])

    store.tabGrouping.groupsByWorkroom = true
    store.focusTerminalTab(at: 0)
    XCTAssertEqual(focused(store), a1, "grouped: the selected workroom's first")
    store.selectWorkroomTab(two)
    store.focusTerminalTab(at: 1)
    XCTAssertEqual(focused(store), b1, "grouped: it has no second")
  }

  // MARK: Closing

  /// Value: protects=closing a tab goes to the one last used anywhere in the window, where going
  /// back to a workroom counts as using its tab; fails_when=it goes to C, the last tab that took
  /// focus for the first time; seam=AppStore.recordShownTab and flatCloseSuccessor.
  func testClosingATabGoesToTheOneLastUsedInTheWindow() throws {
    let store = makeStore()
    let a = try open(one, in: store)
    let b = try open(two, in: store)
    _ = try open(other, in: store)
    store.selectWorkroomTab(one)
    store.selectWorkroomTab(two)
    store.terminals.closeTab(b, for: try target(two, in: store))
    XCTAssertEqual(store.selectedTargetID, one)
    XCTAssertEqual(focused(store), a)
  }

  /// Value: protects=picking another workroom's second tab doesn't count as using its first, and a
  /// workroom left by a close doesn't either; fails_when=closing lands on a tab nobody went to;
  /// seam=AppStore.applyLocation's arrivingTab, closeTab's notify.
  func testClosingSkipsTabsTheUserOnlyPassedThrough() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let c = try open(other, in: store)
    let b = try open(two, in: store)
    // Straight to a1: a2, workroom one's focused tab, was not used on the way.
    store.focusTerminalTab(at: 0)
    XCTAssertEqual(focused(store), a1)
    store.terminals.closeTab(a1, for: try target(one, in: store))
    XCTAssertEqual(focused(store), b, "not a2, though it is in the closed tab's own workroom")
    // Nor did closing a1 use a2, which its workroom now shows.
    store.terminals.closeTab(b, for: try target(two, in: store))
    XCTAssertEqual(focused(store), c)
    store.terminals.closeTab(c, for: try target(other, in: store))
    XCTAssertEqual(focused(store), a2)
  }

  /// Value: protects=closing a split's tab stays in the split; fails_when=it goes to a tab in
  /// another workroom used since; seam=flatCloseSuccessor.
  func testClosingASplitMemberStaysInTheSplit() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .right, for: a)
    let a2 = try XCTUnwrap(store.terminals.focusedTabID(forTargetID: a.id))
    _ = try open(two, in: store)
    store.selectWorkroomTab(one)
    store.terminals.closeTab(a2, for: a)
    XCTAssertEqual(store.selectedTargetID, one)
    XCTAssertEqual(focused(store), a1)
  }

  /// Value: protects=closing a workroom split member's last tab goes to the tab last used, not to
  /// the member beside it; fails_when=the split's own tidy-up moves the selection first;
  /// seam=.tabsRemoved's order.
  func testClosingASplitWorkroomsLastTabGoesToTheOneLastUsed() throws {
    let store = makeStore()
    _ = try open(one, in: store)
    let b = try open(two, in: store)
    XCTAssertTrue(store.insertWorkroomSplit(two, beside: one, edge: .right))
    let c = try open(other, in: store)
    store.selectWorkroomTab(two)
    store.terminals.closeTab(b, for: try target(two, in: store))
    XCTAssertEqual(store.selectedTargetID, other)
    XCTAssertEqual(focused(store), c)
    XCTAssertTrue(store.workroomSplits.isEmpty)
  }

  /// Splitting a standalone terminal shows two side by side, and closing one of them stays with the
  /// other, unlike a workroom's last tab.
  func testClosingHalfOfASplitStandaloneTerminalStaysWithTheOther() throws {
    let store = makeStore()
    store.newStandaloneTerminal()
    let a = try XCTUnwrap(focused(store))
    let first = try XCTUnwrap(store.selectedTargetID)
    store.terminals.splitTab(a, on: .right, for: try target(first, in: store))
    let b = try XCTUnwrap(focused(store))
    let second = try XCTUnwrap(store.selectedTargetID)
    XCTAssertNotEqual(first, second)
    try open(other, in: store)
    store.selectWorkroomTab(second)
    store.terminals.closeTab(b, for: try target(second, in: store))
    XCTAssertEqual(store.selectedTargetID, first)
    XCTAssertEqual(focused(store), a)
  }

  /// A diff open in a standalone terminal splits into a second view of itself, as anywhere, and
  /// makes no terminal.
  func testSplittingADiffInAStandaloneTerminalShowsItTwice() throws {
    let store = makeStore()
    store.newStandaloneTerminal()
    let sid = try XCTUnwrap(store.selectedTargetID)
    let alone = try target(sid, in: store)
    let rows = store.terminalsSection.entries.count
    let diff = store.terminals.openDiffPreview(
      DiffDescriptor(path: "A.md", change: .modified, source: .gitWorktree, isPreview: false),
      for: alone)
    store.terminals.splitTab(diff, on: .right, for: alone)
    XCTAssertEqual(store.terminalsSection.entries.count, rows, "no other terminal")
    XCTAssertEqual(store.selectedTargetID, sid)
    let shown = try XCTUnwrap(focused(store))
    XCTAssertNotEqual(shown, diff)
    guard case .diff(let second)? = store.terminals.tab(shown, for: alone)?.content else {
      return XCTFail("not a diff")
    }
    XCTAssertEqual(second.path, "A.md")
    XCTAssertEqual(store.terminals.split(containing: diff, for: alone)?.tabIDs, [diff, shown])
  }

  /// What was opened beside a standalone terminal stays reachable once the terminal has closed, and
  /// its row goes with the last of it.
  func testADiffOutlivesTheStandaloneTerminalItWasOpenedBeside() throws {
    let store = makeStore()
    store.newStandaloneTerminal()
    let terminal = try XCTUnwrap(focused(store))
    let sid = try XCTUnwrap(store.selectedTargetID)
    let alone = try target(sid, in: store)
    let diff = store.terminals.openDiffPreview(
      DiffDescriptor(path: "A.md", change: .modified, source: .gitWorktree, isPreview: false),
      for: alone)
    store.terminals.closeTab(terminal, for: alone)
    XCTAssertEqual(shown(store), [diff])
    XCTAssertEqual(focused(store), diff)
    store.terminals.closeTab(diff, for: alone)
    XCTAssertEqual(shown(store), [])
    XCTAssertFalse(store.terminalsSection.contains(alone.id))
  }

  /// Closing the last tab of all leaves nothing selected, and closing one in the background moves
  /// nothing.
  func testClosingInTheBackgroundOrTheVeryLastTab() throws {
    let store = makeStore()
    let a = try open(one, in: store)
    let b = try open(two, in: store)
    store.terminals.closeTab(a, for: try target(one, in: store))
    XCTAssertEqual(focused(store), b)
    store.terminals.closeTab(b, for: try target(two, in: store))
    XCTAssertNil(store.selectedTargetID)
    XCTAssertEqual(shown(store), [])
  }

  /// Value: protects=a tab closed in a workroom the user isn't in leaves the next one there unused,
  /// so ⌃Tab still goes to the tab used before; fails_when=ⓧ on a background tab makes its neighbour
  /// the last used, and ⌃Tab does nothing; seam=closeDestination and QuickSwitcher.
  func testClosingInTheBackgroundCountsNothingAsUsed() throws {
    let store = makeStore()
    let b1 = try open(two, in: store)
    let b2 = try open(two, in: store)
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let recency = store.terminals.recency
    store.terminals.closeTab(b2, for: try target(two, in: store))
    XCTAssertEqual(
      QuickSwitcher.paneSlots(in: store, recency: recency).map(\.tab.id), [a2, a1, b1])
    XCTAssertTrue(QuickSwitcher.step(.panes, reverse: false, in: store, recency: recency))
    XCTAssertEqual(focused(store), a1)
  }

  /// Value: protects=⌃Tab from a workroom still being created goes to the tab used last, though it is
  /// the only one, and its menu item is on then and off on that tab, with nowhere else to go;
  /// fails_when=the tab is skipped, or an item that does nothing takes the terminal's key;
  /// seam=QuickSwitcher over a CreationRun.
  func testLastUsedPaneWithAWorkroomBeingCreated() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let run = CreationRun(
      project: try XCTUnwrap(store.projectStore.project(at: "/p")), kind: nil, splitAnchor: nil,
      previousSelection: nil)
    store.lifecycle.register(run)
    XCTAssertEqual(store.flatTabs().count, 2)
    XCTAssertFalse(QuickSwitcher.canSwitchFlatPanes(in: store))
    let recency = store.terminals.recency
    XCTAssertFalse(QuickSwitcher.step(.panes, reverse: false, in: store, recency: recency))

    store.selectedTargetID = store.lifecycle.paneID(of: run)
    XCTAssertTrue(QuickSwitcher.canSwitchFlatPanes(in: store))
    XCTAssertTrue(QuickSwitcher.step(.panes, reverse: false, in: store, recency: recency))
    XCTAssertEqual(focused(store), a1)
  }

  /// Value: protects=Find closes with the file it was on when the close goes to another workroom's
  /// file; fails_when=it stays open there with the old search; seam=TerminalPanes.closeTab and
  /// AppStore.contentFind.
  func testClosingAFileClosesItsFind() throws {
    let store = makeStore()
    store.selectWorkroomTab(two)
    store.openFilePersistent(path: "B.md")
    let kept = focused(store)
    store.selectWorkroomTab(one)
    store.openFilePersistent(path: "A.md")
    let closing = try XCTUnwrap(focused(store))
    store.startFindInFocusedPane()
    XCTAssertTrue(store.contentFind.isOpen)
    store.terminals.closeTab(closing, for: try target(one, in: store))
    XCTAssertEqual(focused(store), kept)
    XCTAssertFalse(store.contentFind.isOpen)
  }

  /// Value: protects=Close Others keeps the user on the tab they kept, and closes only its own
  /// workroom's; fails_when=a victim's close carries the window off to another workroom;
  /// seam=TabCloseFlow over closeTab.
  func testCloseOthersStaysOnTheKeptTab() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b = try open(two, in: store)
    _ = try open(one, in: store)
    store.requestCloseOtherTerminalTabs(a1, for: try target(one, in: store))
    XCTAssertEqual(shown(store), [a1, b])
    XCTAssertEqual(focused(store), a1)
  }

  /// With grouped tabs, a close stays in its workroom, as it always has.
  func testGroupedTabsCloseWithinTheirWorkroom() throws {
    let store = makeStore(flat: false)
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    _ = try open(two, in: store)
    store.selectWorkroomTab(one)
    store.terminals.closeTab(a2, for: try target(one, in: store))
    XCTAssertEqual(store.selectedTargetID, one)
    XCTAssertEqual(focused(store), a1)
  }

  // MARK: Saving

  /// Value: protects=the window's order survives a relaunch, in either mode, though every
  /// tab comes back with a new id; fails_when=it is saved by tab id, or dropped while grouped;
  /// seam=captureWindowSession through SessionFile to restorePersistedSessionIfPending.
  func testTheOrderSurvivesARelaunchAndTheSetting() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    try name(a1, "a1", of: one, in: store)
    try name(a2, "a2", of: one, in: store)
    try name(b1, "b1", of: two, in: store)
    move(a2, to: 0, in: store)
    try step(two, forward: false, in: store)

    let grouped = try relaunch(store, flat: false)
    XCTAssertEqual(titles(grouped), ["b1", "a2", "a1"], "kept while grouped")
    let again = try relaunch(grouped)
    XCTAssertEqual(titles(again), ["b1", "a2", "a1"])
    XCTAssertTrue(Set(shown(again)).isDisjoint(with: [a1, a2, b1]), "with new ids")
  }

  /// A layout an older build saved, with no order of its own, takes the app's last one, not the
  /// order its targets happen to be saved in.
  func testALayoutWithNoOrderTakesTheAppsLast() throws {
    let store = makeStore(flat: false)
    try name(try open(one, in: store), "a1", of: one, in: store)
    try name(try open(two, in: store), "b1", of: two, in: store)
    var session = store.captureWindowSession()
    session.workroomTabOrder = nil
    let next = makeStore()
    next.workroomTabOrder = [two, one].compactMap(\.targetID)
    next.pendingSessionRestore = session
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    XCTAssertEqual(titles(next), ["b1", "a1"])
  }

  /// Value: protects=places for workrooms that aren't in the file, or named twice, are dropped and
  /// one the order misses is still shown; fails_when=a gap, a duplicate or a missing tab;
  /// seam=WindowSession.sanitized.
  func testABadSavedOrderLosesNoTabAndShowsNoneTwice() throws {
    let store = makeStore()
    try name(try open(one, in: store), "a1", of: one, in: store)
    try name(try open(two, in: store), "b1", of: two, in: store)
    var session = store.captureWindowSession()
    let saved = try XCTUnwrap(session.workroomTabOrder)
    XCTAssertEqual(saved.count, 2)
    session.workroomTabOrder = ["wr|/p|gone", saved[1], saved[1]]
    let file = SessionFile(savedAt: Date(), windows: [session]).sanitized().file
    XCTAssertEqual(file.windows.first?.workroomTabOrder, [saved[1]])
    let next = makeStore()
    next.pendingSessionRestore = file.windows.first
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    XCTAssertEqual(titles(next), ["b1", "a1"])
  }

  /// Value: protects=a remote workroom keeps its place while its tabs wait to be restored, through
  /// other tabs opening and being rearranged, and is saved in it; fails_when=it goes to the end;
  /// seam=deferredTargetSessions and restoreTabs, as `applyHostLayout` calls them; no_claim=the
  /// host fetch itself (`HostLayoutSyncTests`).
  func testAWorkroomRestoredLateTakesItsPlace() throws {
    let store = makeStore()
    let a = try target(one, in: store)
    let held = TargetSession(
      targetID: a.id.encoded,
      tabs: ["k1", "k2"].map {
        TabSession(
          key: $0, kind: TabSession.terminalKind,
          terminal: TerminalPayload(defaultTitle: $0, sessionID: UUID().uuidString))
      })
    store.deferredTargetSessions[a.id] = held
    store.arrangeWorkroomTabs([two, one].compactMap(\.targetID))
    try open(two, in: store)
    // Something else happens while it waits.
    try open(other, in: store)
    try step(two, forward: true, in: store)
    XCTAssertEqual(store.flatTabs().map(\.sid), [other, two])
    XCTAssertEqual(
      store.captureWindowSession().workroomTabOrder,
      [other, two, one].compactMap(\.targetID?.encoded), "after the one it was after")
    try open(root, in: store)

    store.deferredTargetSessions[a.id] = nil
    store.restoreTabs(held, for: a)
    XCTAssertEqual(store.flatTabs().map(\.sid), [other, two, one, one, root])
  }

  /// Value: protects=a remote workroom, whose tabs come after its host answers, is still folded then,
  /// and its tab on screen counts as the last used; fails_when=the fold is dropped with it not back
  /// yet, or a close elsewhere goes past it; seam=restorePersistedSessionIfPending over a workroom
  /// that waits for its host; no_claim=the host fetch.
  func testAWorkroomRestoredLateKeepsItsFoldAndIsLastUsed() throws {
    let store = makeStore()
    try open(two, in: store)
    try open(one, in: store)
    let id = try target(one, in: store).id
    store.foldFlatGroup(id)
    let session = store.captureWindowSession()

    let next = makeStore()
    var remote = workroom("/p", "one")
    remote.host = HostDescriptor(
      provisioner: RemoteWorkrooms.provisioner, id: UUID(), workroomID: UUID())
    next.projectStore.projects = [
      Project(path: "/p", vcs: "git", workrooms: [remote, workroom("/p", "two")])
    ]
    next.pendingSessionRestore = session
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    let held = try XCTUnwrap(next.deferredTargetSessions.removeValue(forKey: id), "it waits")
    XCTAssertEqual(next.foldedFlatGroups, [id])

    next.selectedTargetID = one
    next.restoreTabs(held, for: try target(one, in: next))
    let shown = try XCTUnwrap(next.terminals.focusedTabID(forTargetID: id))
    XCTAssertEqual(next.terminals.recency.panes.ids.first, shown)
  }

  /// A remote workroom left while it still waits for its host folds as any other does, so its tabs
  /// come back folded.
  func testAWorkroomLeftBeforeItsHostAnswersFolds() throws {
    let store = makeStore()
    defer { store.tabGrouping.collapsesIdleGroups = false }
    store.tabGrouping.collapsesIdleGroups = true
    try open(two, in: store)
    let id = try target(one, in: store).id
    store.deferredTargetSessions[id] = TargetSession(targetID: id.encoded, tabs: [])
    store.selectedTargetID = one
    XCTAssertFalse(store.foldedFlatGroups.contains(id))
    store.selectedTargetID = two
    XCTAssertTrue(store.foldedFlatGroups.contains(id))
  }

  // MARK: Names

  /// Tabs are named as everywhere else: a workroom's by its project and name, a root's by its
  /// project.
  func testTabsSayTheirProjectAndWorkroom() throws {
    let store = makeStore()
    for sid in [one, two, twin, root] { try open(sid, in: store) }
    store.vcsStatus.rootRefs["/p"] = RootRef(branch: "main", kind: .branch)
    store.newStandaloneTerminal()
    let contexts = store.flatTabContexts(store.flatTabs())
    XCTAssertEqual(contexts[one]?.spoken, "p / one")
    XCTAssertEqual(contexts[twin]?.spoken, "q / one")
    XCTAssertEqual(contexts[two]?.spoken, "p / two")
    XCTAssertEqual(contexts[root]?.spoken, "p", "its project, whatever branch it is on")
    XCTAssertEqual(contexts.count, 4, "a standalone terminal's tab says only its title")
  }

  /// With its folder hidden, a terminal's tab says its program alone, but a command still says what
  /// it is about.
  func testATitleWithoutItsFolder() {
    XCTAssertEqual(TerminalTitle(name: "zsh", folder: "~/dev").withoutFolder.text, "zsh")
    let command = TerminalTitle(name: "claude", folder: "bin/dev", isCommand: true)
    XCTAssertEqual(command.withoutFolder, command)
  }

  /// The names narrow together as tabs crowd, to a floor, and never past their usual size.
  func testNamesGiveWayAsTabsCrowdButNeverToNothing() {
    let roomy = TabStripMetrics.flatChipTitleCap(available: 1200, count: 2)
    XCTAssertEqual(roomy, TabStripMetrics.maxChipTitle)
    let some = TabStripMetrics.flatChipTitleCap(available: 1200, count: 6)
    let crowded = TabStripMetrics.flatChipTitleCap(available: 600, count: 15)
    XCTAssertLessThan(some, roomy)
    XCTAssertLessThan(crowded, some)
    XCTAssertGreaterThan(crowded, 60)
    XCTAssertEqual(
      crowded, TabStripMetrics.flatChipTitleCap(available: 600, count: 40), "a floor")
    XCTAssertEqual(
      TabStripMetrics.flatChipTitleCap(available: 0, count: 3), TabStripMetrics.maxChipTitle,
      "not measured yet")
  }

  // MARK: Splits

  /// The two kinds of split are told apart, and a drop along the bar keeps both together.
  func testBothKindsOfSplitAreToldApartAndStayTogether() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let c1 = try open(other, in: store)
    store.terminals.splitTab(a1, on: .right, for: try target(one, in: store))
    let a2 = try XCTUnwrap(shown(store).first { ![a1, b1, c1].contains($0) })
    XCTAssertTrue(store.insertWorkroomSplit(two, beside: one, edge: .right))

    let splits = store.flatTabSplits(store.flatTabs())
    XCTAssertEqual(Set(splits.workroom.keys), [.tab(a1), .tab(a2), .tab(b1)])
    XCTAssertEqual(Set(splits.terminal.keys), [.tab(a1), .tab(a2)])
    XCTAssertEqual(splits.spoken(.tab(a1)), "in a split of 2 tabs, in a workroom split")
    XCTAssertNil(splits.spoken(.tab(c1)))

    try step(other, forward: false, in: store)
    XCTAssertEqual(shown(store), [c1, a1, a2, b1], "not inside the split")
    try step(two, forward: false, in: store)
    XCTAssertEqual(shown(store), [a1, a2, b1, c1], "all of it, in pane order")
    XCTAssertEqual(try shown(relaunch(store)).count, 4)
  }

  /// A tab let go on another workroom's panes shows the two side by side, itself in front, and is
  /// still its own workroom's: one step back undoes the visit.
  func testATabDroppedOnAnotherWorkroomsPanesSplitsTheTwo() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let item = try XCTUnwrap(store.flatTabs().first { $0.tabID == a1 })
    store.splitWorkroom(
      droppingFlatTab: item, beside: two, edge: .left,
      destinationRect: CGRect(x: 0, y: 0, width: 1400, height: 800))

    XCTAssertEqual(store.visibleWorkroomSplit?.tabIDs, [one, two])
    XCTAssertEqual(focused(store), a1)
    XCTAssertEqual(store.terminals.targetID(ofTab: a1), try target(one, in: store).id)
    XCTAssertEqual(shown(store), [a1, a2, b1])
    store.navigateBack()
    XCTAssertEqual(focused(store), b1)
  }

  // MARK: The other shortcuts

  func testNextAndPreviousTabGoThroughEveryWorkroomAndWrap() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    XCTAssertEqual(shown(store), [a1, a2, b1])
    store.selectFlatTab(store.flatTabs()[0])
    for expected in [a2, b1, a1] {
      XCTAssertTrue(store.cycleTerminalTab(forward: true))
      XCTAssertEqual(focused(store), expected)
    }
    XCTAssertTrue(store.cycleTerminalTab(forward: false))
    XCTAssertEqual(focused(store), b1)
  }

  /// ⌥⌘1–9 and the next workroom count workrooms by their first tab in the bar, and land on the tab
  /// each last had in front.
  func testWorkroomShortcutsGoByTheFirstTabOfEach() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    XCTAssertEqual(store.displayedWorkroomTargets().map(\.sid), [one, two])
    try step(two, forward: false, in: store)
    XCTAssertEqual(store.displayedWorkroomTargets().map(\.sid), [two, one])
    XCTAssertTrue(store.focusWorkroomTab(at: 1))
    XCTAssertEqual(focused(store), a2, "not \(a1), its first")
    XCTAssertTrue(store.cycleWorkroomTab(forward: true))
    XCTAssertEqual(focused(store), b1)
  }

  /// The brief's A, B, C, A, B: ⌃⇥ goes back to A, whichever workroom it is in.
  func testLastUsedPaneGoesThroughEveryWorkroomsTabs() throws {
    let store = makeStore()
    let a = try open(one, in: store)
    let b = try open(two, in: store)
    let c = try open(other, in: store)
    store.selectWorkroomTab(one)
    store.selectWorkroomTab(two)
    let recency = store.terminals.recency
    XCTAssertEqual(QuickSwitcher.paneSlots(in: store, recency: recency).map(\.tab.id), [b, a, c])
    XCTAssertEqual(
      QuickSwitcher.paneSlots(in: store, recency: recency).map(\.place),
      ["p / two", "p / one", "q / other"])
    XCTAssertTrue(QuickSwitcher.step(.panes, reverse: false, in: store, recency: recency))
    XCTAssertEqual(focused(store), a)
    XCTAssertTrue(QuickSwitcher.step(.panes, reverse: false, in: store, recency: recency))
    XCTAssertEqual(focused(store), b, "and back")

    store.tabGrouping.groupsByWorkroom = true
    XCTAssertEqual(
      QuickSwitcher.paneSlots(in: store, recency: recency).map(\.tab.id), [b],
      "grouped, its own workroom's alone")
  }

  /// "tab N" in a typing marker and Go ▸ Terminal Tab both say what ⌘N goes to.
  func testNumbersAndMenuNamesFollowTheBar() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    try step(two, forward: false, in: store)
    XCTAssertEqual([b1, a1].map { store.flatTabNumber(ofTab: $0) }, [1, 2])
    try name(a1, "server", of: one, in: store)
    XCTAssertEqual(store.positionedTabTitles([a1, nil]), ["server in p / one", "New Workroom"])
    store.tabGrouping.groupsByWorkroom = true
    XCTAssertNil(store.flatTabNumber(ofTab: b1), "its strip's place")
    XCTAssertEqual(store.positionedTabTitles([a1]), ["server"])
  }

  /// Close Others and Close All say whose tabs they close.
  func testBulkClosesNameTheirWorkroom() throws {
    let store = makeStore()
    try open(one, in: store)
    try open(twin, in: store)
    XCTAssertEqual(store.tabScopeName(for: try target(one, in: store)), "p / one")
    store.tabGrouping.groupsByWorkroom = true
    XCTAssertNil(store.tabScopeName(for: try target(one, in: store)))
  }

  // MARK: Groups

  /// Every target's tabs follow its name but a standalone terminal's, which has none.
  func testEveryTargetButAStandaloneTerminalGroupsItsTabs() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let r1 = try open(root, in: store)
    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let g1 = try XCTUnwrap(shown(store).last)
    store.newStandaloneTerminal()
    let s1 = try XCTUnwrap(shown(store).last)
    XCTAssertEqual(shown(store), [a1, r1, g1, s1])
    let splits = store.flatTabSplits(store.flatTabs())
    XCTAssertEqual(
      splits.group,
      [
        .tab(a1): try target(one, in: store).id, .tab(r1): try target(root, in: store).id,
        .tab(g1): try target(ops, in: store).id,
      ])

    // It goes past whole groups, never into one.
    _ = try open(one, in: store)
    move(s1, to: 1, in: store)
    XCTAssertEqual(shown(store).firstIndex(of: s1), 0)
  }

  /// A group's tabs stand together whatever else opens, and a terminal that joins goes after them:
  /// one from before the group would otherwise bring all of it over.
  func testAGroupsTabsStayTogetherAndATerminalJoinsAtTheirEnd() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let g1 = try XCTUnwrap(shown(store).last)
    let b1 = try open(two, in: store)
    let g2 = try open(ops, in: store)
    XCTAssertEqual(shown(store), [a1, a2, g1, g2, b1])

    move(g1, to: 4, in: store)
    XCTAssertEqual(shown(store), [a1, a2, g2, g1, b1], "no further than its group's end")
    move(a2, to: 3, in: store)
    XCTAssertEqual(shown(store), [a1, a2, g2, g1, b1], "nor out of its workroom")

    let joined = await store.dropPane(a1, of: try target(one, in: store), on: .target(ops))
    XCTAssertTrue(joined)
    XCTAssertEqual(shown(store), [a2, g2, g1, a1, b1])
    let back = await store.dropPane(g2, of: try target(ops, in: store), on: .target(one))
    XCTAssertTrue(back)
    XCTAssertEqual(shown(store), [a2, g2, g1, a1, b1], "a workroom's too")
    XCTAssertEqual(try shown(relaunch(store)).count, 5)
  }

  /// A tab dragged along the bar into another group goes in where it was let go; out of its group it
  /// is a standalone terminal there. The terminal is the same one, and a relaunch keeps its place.
  func testATabDraggedAlongTheBarChangesGroupOrGoesAlone() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let g1 = try XCTUnwrap(shown(store).last)
    let g2 = try open(ops, in: store)
    let b1 = try open(two, in: store)
    let opsID = try target(ops, in: store).id
    func item(_ tab: TerminalTab.ID) throws -> FlatTabItem {
      try XCTUnwrap(store.flatTabs().first { $0.tabID == tab })
    }

    func land(_ tab: TerminalTab.ID, _ landing: FlatTabReorder.Landing) async throws -> Bool {
      await store.landFlatTab(.tab(.tab(tab)), of: try item(tab), landing)
    }

    var moved = try await land(a1, .join(opsID, before: .tab(g2)))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [a2, g1, a1, g2, b1])
    XCTAssertEqual(try item(a1).target.id, opsID)

    moved = try await land(a1, .between(index: 0, after: nil, before: .tab(a2)))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [a1, a2, g1, g2, b1])
    XCTAssertTrue(try item(a1).target.id.isStandaloneTerminal)

    // Its workroom's only tab: the workroom leaves the bar, and the tab takes the place it was in.
    moved = try await land(a2, .between(index: 2, after: .tab(a1), before: .tab(g1)))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [a1, a2, g1, g2, b1])

    XCTAssertFalse(
      store.canLandFlatTab(.tab(.tab(g1)), of: try item(g1), .join(opsID, before: nil)),
      "it is there already")

    // On a standalone terminal's tab, a group of the two, once it is named; not named, nothing.
    store.askGroupName = { _ in nil }
    moved = try await land(a1, .onto(.tab(.tab(a2))))
    XCTAssertFalse(moved)
    XCTAssertTrue(try item(a1).target.id.isStandaloneTerminal)
    store.askGroupName = { _ in "Pair" }
    moved = try await land(a1, .onto(.tab(.tab(a2))))
    XCTAssertTrue(moved)
    // Queued once it is named.
    await store.terminalsSection.regroupsSettled()
    XCTAssertEqual(shown(store), [a2, a1, g1, g2, b1], "the one let go joins second")
    let pair = try item(a1).target
    XCTAssertEqual(pair.title, "Pair")
    XCTAssertEqual(try item(a2).target.id, pair.id)

    // A group on a group: one, with the name of the one it was let go on. A workroom joins nothing.
    let workroom = try item(b1)
    XCTAssertFalse(
      store.canLandFlatTab(.group(workroom.target.id), of: workroom, .onto(.group(opsID))))
    moved = await store.landFlatTab(.group(pair.id), of: try item(a2), .onto(.group(opsID)))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [g1, g2, a2, a1, b1])
    XCTAssertEqual(try item(a1).target.title, "Ops")
  }

  /// Value: protects=a group made or added to by a drop stays where it was dropped, whatever tabs lie
  /// between the two; fails_when=it goes to the place of the one dragged;
  /// seam=AppStore.landFlatTab to replaceTarget.
  func testAGroupStaysWhereItIsDroppedWithTabsBetween() async throws {
    let store = makeStore()
    let tabs = try (0..<3).map { _ in
      store.newStandaloneTerminal()
      return try XCTUnwrap(focused(store))
    }
    XCTAssertEqual(shown(store), tabs)
    func item(_ tab: TerminalTab.ID) throws -> FlatTabItem {
      try XCTUnwrap(store.flatTabs().first { $0.tabID == tab })
    }
    store.askGroupName = { _ in "Pair" }
    _ = await store.landFlatTab(
      .tab(.tab(tabs[2])), of: try item(tabs[2]), .onto(.tab(.tab(tabs[0]))))
    await store.terminalsSection.regroupsSettled()
    XCTAssertEqual(shown(store), [tabs[0], tabs[2], tabs[1]])

    _ = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let ops = try item(try XCTUnwrap(focused(store)))
    let pair = try item(tabs[0]).target.id
    store.arrangeFlatTabs([tabs[0], tabs[2], tabs[1], try XCTUnwrap(ops.tabID)].map { .tab($0) })
    let merged = await store.landFlatTab(.group(ops.target.id), of: ops, .onto(.group(pair)))
    XCTAssertTrue(merged)
    XCTAssertEqual(shown(store), [tabs[0], tabs[2], ops.tabID, tabs[1]])
  }

  /// The same dragged the other way: the group is where the later one was, not where the drag began.
  func testAGroupStaysWhereItIsDroppedFromBeforeIt() async throws {
    let store = makeStore()
    let tabs = try (0..<3).map { _ in
      store.newStandaloneTerminal()
      return try XCTUnwrap(focused(store))
    }
    func item(_ tab: TerminalTab.ID) throws -> FlatTabItem {
      try XCTUnwrap(store.flatTabs().first { $0.tabID == tab })
    }
    store.askGroupName = { _ in "Pair" }
    _ = await store.landFlatTab(
      .tab(.tab(tabs[0])), of: try item(tabs[0]), .onto(.tab(.tab(tabs[2]))))
    await store.terminalsSection.regroupsSettled()
    XCTAssertEqual(shown(store), [tabs[1], tabs[2], tabs[0]])

    _ = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let ops = try XCTUnwrap(focused(store))
    let pair = try item(tabs[2])
    store.arrangeFlatTabs([tabs[2], tabs[0], tabs[1], ops].map { .tab($0) })
    let merged = await store.landFlatTab(
      .group(pair.target.id), of: pair, .onto(.group(try item(ops).target.id)))
    XCTAssertTrue(merged)
    XCTAssertEqual(shown(store), [tabs[1], ops, tabs[2], tabs[0]])
  }

  /// A tab let go before a split made to the left goes before it: the split's tabs lie the other way
  /// round in the layout from how they show.
  func testATabGoesBeforeASplitMadeToTheLeft() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .left, for: a)
    let left = try XCTUnwrap(focused(store))
    let b1 = try open(two, in: store)
    XCTAssertEqual(shown(store), [left, a1, a2, b1])
    let item = try XCTUnwrap(store.flatTabs().last)
    let moved = await store.landFlatTab(
      .tab(.tab(b1)), of: item, .join(a.id, before: .tab(left)))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [b1, left, a1, a2])
  }

  /// Value: protects=a Quick Terminal pane let go on a flat tab or a name goes to its workroom, not
  /// the selected one, and one scrolled out of sight takes nothing; fails_when=only the grouped bar's
  /// tabs are looked at; seam=quickTerminalPaneDestination over a plain view for the bar's row.
  func testAQuickTerminalPaneGoesToTheFlatTabItIsDroppedOn() throws {
    let store = makeStore()
    let b1 = try open(two, in: store)
    try open(one, in: store)
    let window = NSWindow(
      contentRect: NSRect(x: 100, y: 100, width: 300, height: 100), styleMask: [.borderless],
      backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let clip = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    clip.clipsToBounds = true
    window.contentView = clip
    let row = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
    clip.addSubview(row)
    store.flatTabRun = row
    store.flatTabFrames = [
      .group(try target(two, in: store).id): CGRect(x: 0, y: 8, width: 80, height: 24),
      .tab(.tab(b1)): CGRect(x: 84, y: 8, width: 80, height: 24),
      .group(try target(other, in: store).id): CGRect(x: 400, y: 8, width: 80, height: 24),
    ]
    XCTAssertEqual(store.quickTerminalPaneDestination(at: CGPoint(x: 110, y: 180)), two, "its name")
    XCTAssertEqual(store.quickTerminalPaneDestination(at: CGPoint(x: 200, y: 180)), two, "its tab")
    XCTAssertNil(store.flatTabTarget(at: CGPoint(x: 520, y: 180)), "out of sight")
    XCTAssertNil(store.flatTabTarget(at: CGPoint(x: 110, y: 120)), "below them")
  }

  /// Value: protects=a terminal dragged from its pane or the sidebar can be let go anywhere among the
  /// flat tabs, as on grouped ones; fails_when=the row is no drop zone, a drag of its own tabs takes
  /// it for one, or a tab out of sight does; seam=flatTabDropZones over TerminalDragSession.
  func testATerminalFromElsewhereLandsAmongTheFlatTabs() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    store.newStandaloneTerminal()
    let s = try XCTUnwrap(focused(store))
    let alone = try XCTUnwrap(store.selectedTargetID)
    let c1 = try open(other, in: store)
    let window = NSWindow(
      contentRect: NSRect(x: 100, y: 100, width: 300, height: 100), styleMask: [.borderless],
      backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let clip = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    clip.clipsToBounds = true
    window.contentView = clip
    let row = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 100))
    clip.addSubview(row)
    store.flatTabRun = row
    func frame(_ x: CGFloat, _ width: CGFloat) -> CGRect {
      CGRect(x: x, y: 8, width: width, height: 24)
    }
    store.flatTabFrames = [
      .group(try target(two, in: store).id): frame(0, 80), .tab(.tab(b1)): frame(84, 80),
      .tab(.tab(s)): frame(168, 60), .group(try target(other, in: store).id): frame(400, 80),
      .tab(.tab(c1)): frame(484, 80),
    ]
    let zones = store.flatTabDropZones(in: window)
    let session = store.terminalDrag
    defer { session.cancel() }
    func at(_ x: CGFloat) -> PaneDropZone? { session.zone(at: CGPoint(x: 100 + x, y: 180)) }

    session.begin(.terminal(a1, of: one), from: .paneTabs, zones: zones)
    XCTAssertEqual(at(40), .target(two), "a name")
    XCTAssertEqual(at(90), .tab(b1, in: two, after: false))
    XCTAssertEqual(at(160), .tab(b1, in: two, after: true))
    XCTAssertEqual(at(198), .target(alone), "a standalone terminal")
    XCTAssertEqual(at(166), .titleBarGap(before: alone))
    XCTAssertEqual(at(260), .titleBarGap(before: other), "before the first out of sight")
    XCTAssertTrue(store.canDropTerminals(.terminal(a1, of: one), on: try XCTUnwrap(at(90))))

    // A diff stays in its workroom: refused on a tab, not passed through to undo its split.
    let diff = store.terminals.openDiffPreview(
      DiffDescriptor(path: "A.md", change: .modified, source: .gitWorktree, isPreview: false),
      for: try target(one, in: store))
    session.begin(.terminal(diff, of: one), from: .paneTabs, zones: zones)
    XCTAssertTrue(session.refuses(at: CGPoint(x: 190, y: 180)))

    session.begin(.entry(alone), from: .sidebar, zones: zones)
    XCTAssertEqual(at(10), .target(two), "all of a name, not only a row's middle")
    session.begin(.terminal(b1, of: two), from: .flatTabs, zones: zones)
    XCTAssertNil(at(198), "a flat tab goes by the bar's own rules")
    XCTAssertNil(at(260))
  }

  /// A standalone terminal's tabs, a second one beside it included, step along the bar together.
  func testAStandaloneTerminalWithTwoTabsMovesPastAWorkroom() throws {
    let store = makeStore()
    store.newStandaloneTerminal()
    let s = try XCTUnwrap(focused(store))
    let alone = try XCTUnwrap(store.selectedTargetID)
    let file = store.terminals.addTab(for: try target(alone, in: store)).id
    let b1 = try open(two, in: store)
    XCTAssertEqual(shown(store), [s, file, b1])
    store.stepFlatTab(.tab(.tab(file)), forward: true)
    XCTAssertEqual(shown(store), [b1, s, file])
  }

  /// Moving a workroom's only terminal passes through no other group: one folded by hand stays so,
  /// and the one it goes to unfolds, even when that was the one last used.
  func testMovingAnOnlyTerminalLeavesOtherFoldsAlone() async throws {
    let store = makeStore()
    try open(other, in: store)
    try open(two, in: store)
    let a1 = try open(one, in: store)
    let (twoID, otherID) = (try target(two, in: store).id, try target(other, in: store).id)
    store.toggleFlatGroup(twoID)
    store.toggleFlatGroup(otherID)
    func join(_ tab: TerminalTab.ID, _ id: TargetID) async throws -> Bool {
      let item = try XCTUnwrap(store.flatTabs().first { $0.tabID == tab })
      return await store.landFlatTab(.tab(.tab(tab)), of: item, .join(id, before: nil))
    }
    var moved = try await join(a1, otherID)
    XCTAssertTrue(moved)
    XCTAssertEqual(focused(store), a1)
    XCTAssertEqual(store.foldedFlatGroups, [twoID])

    let a2 = try open(one, in: store)
    store.toggleFlatGroup(otherID)
    moved = try await join(a2, otherID)
    XCTAssertTrue(moved)
    XCTAssertEqual(store.selectedTargetID, other)
    XCTAssertEqual(store.foldedFlatGroups, [twoID])
  }

  /// With Collapse workrooms and groups you're not in on, a group made of two terminals that aren't
  /// on screen is folded from the start.
  func testAGroupMadeOffScreenIsFolded() async throws {
    let store = makeStore()
    defer { store.tabGrouping.collapsesIdleGroups = false }
    store.tabGrouping.collapsesIdleGroups = true
    let tabs = try (0..<2).map { _ in
      store.newStandaloneTerminal()
      return try XCTUnwrap(focused(store))
    }
    try open(one, in: store)
    store.askGroupName = { _ in "Pair" }
    let dragged = try XCTUnwrap(store.flatTabs().first { $0.tabID == tabs[1] })
    _ = await store.landFlatTab(.tab(.tab(tabs[1])), of: dragged, .onto(.tab(.tab(tabs[0]))))
    await store.terminalsSection.regroupsSettled()
    let pair = try XCTUnwrap(store.flatTabs().first { $0.tabID == tabs[0] }).target.id
    XCTAssertTrue(pair.groupsFlatTabs)
    XCTAssertEqual(store.foldedFlatGroups, [pair])
  }

  /// A name and a standalone terminal's tab are all of their target, as grouped tabs are, so the
  /// sidebar lifts their target's row; a group's tab, and one with a file beside it, are not.
  func testWhatADragFromTheBarIsAllOf() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    store.newStandaloneTerminal()
    let alone = try XCTUnwrap(store.selectedTargetID)
    let tab = try XCTUnwrap(focused(store))
    XCTAssertEqual(store.wholeFlatTab(.entry(one)), one)
    XCTAssertEqual(OpenRowLift.item(for: .entry(one), from: .flatTabs), .workroom(one))
    XCTAssertEqual(store.wholeFlatTab(.terminal(tab, of: alone)), alone)
    XCTAssertNil(store.wholeFlatTab(.terminal(a1, of: one)))
    _ = store.terminals.addTab(for: try target(alone, in: store))
    XCTAssertNil(store.wholeFlatTab(.terminal(tab, of: alone)))
  }

  /// Folding is by hand; going to a group unfolds it, and one folded while it is on screen stays so
  /// as you move among its terminals, until the window next goes to it.
  func testGoingToAFoldedGroupUnfoldsIt() throws {
    let store = makeStore()
    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let g1 = try XCTUnwrap(shown(store).last)
    let g2 = try open(ops, in: store)
    let a1 = try open(one, in: store)
    let id = try target(ops, in: store).id
    func isFolded() -> Bool {
      store.flatTabSplits(store.flatTabs()).cell(of: .tab(g1)) == .group(id)
    }
    XCTAssertFalse(isFolded(), "a group starts unfolded")

    store.toggleFlatGroup(id)
    XCTAssertTrue(isFolded())
    XCTAssertEqual(store.flatTabNumber(ofTab: a1), 3, "⌘1–9 count the tabs folded away")
    XCTAssertTrue(try isFoldedAfterRelaunch(store, id))

    // ⌘2, a tab folded away.
    store.selectFlatTab(store.flatTabs()[1])
    XCTAssertEqual(focused(store), g2)
    XCTAssertFalse(isFolded(), "going there unfolds it")

    store.toggleFlatGroup(id)
    store.selectFlatTab(store.flatTabs()[0])
    XCTAssertEqual(focused(store), g1)
    XCTAssertTrue(isFolded(), "it was folded while on screen")
    XCTAssertTrue(try isFoldedAfterRelaunch(store, id), "with the selection inside it")
    store.selectWorkroomTab(one)
    XCTAssertTrue(isFolded(), "leaving it changes nothing")
    store.selectWorkroomTab(ops)
    XCTAssertFalse(isFolded())
  }

  /// A click on a folded name goes to its first tab, whichever it last had in front, and shows them
  /// all, in the group the user is in already too; a click on an unfolded one only folds it.
  func testClickingAFoldedNameGoesToItsFirstTab() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let id = try target(one, in: store).id
    store.clickFlatGroup(id)
    XCTAssertEqual(store.foldedFlatGroups, [id])
    XCTAssertEqual(focused(store), b1)
    store.clickFlatGroup(id)
    XCTAssertEqual(focused(store), a1, "not a2, its last")
    XCTAssertEqual(store.foldedFlatGroups, [])

    store.selectFlatTab(store.flatTabs()[1])
    store.clickFlatGroup(id)
    store.clickFlatGroup(id)
    XCTAssertEqual(store.foldedFlatGroups, [])
    XCTAssertEqual(focused(store), a1, "in it already, too")
  }

  /// A workroom folds by its name as a terminal group does, and going to it unfolds it.
  func testAWorkroomFoldsAndUnfoldsAsAGroupDoes() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let id = try target(one, in: store).id
    store.toggleFlatGroup(id)
    let splits = store.flatTabSplits(store.flatTabs())
    XCTAssertEqual(
      [a1, a2, b1].map { splits.cell(of: .tab($0)) },
      [
        .group(id), .group(id), .tab(.tab(b1)),
      ])
    XCTAssertTrue(try isFoldedAfterRelaunch(store, id))
    store.focusTerminalTab(at: 0)
    XCTAssertEqual(focused(store), a1)
    XCTAssertEqual(store.foldedFlatGroups, [])
  }

  /// With Collapse workrooms and groups you're not in on, each folds as the window leaves it, one
  /// opened by hand to look inside stays open until then, and turning it on folds the rest at once.
  func testLeavingAGroupFoldsItWithTheSettingOn() throws {
    let store = makeStore()
    // It saves itself as it changes.
    defer { store.tabGrouping.collapsesIdleGroups = false }
    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let dev = try XCTUnwrap(store.newTerminalGroup(named: "Dev"))
    let (opsID, devID) = (try target(ops, in: store).id, try target(dev, in: store).id)
    let oneID = try target(one, in: store).id
    store.newStandaloneTerminal()
    try open(one, in: store)
    store.selectWorkroomTab(dev)
    XCTAssertEqual(store.foldedFlatGroups, [], "off, leaving folds nothing")

    store.tabGrouping.collapsesIdleGroups = true
    store.foldIdleFlatGroups()
    XCTAssertEqual(
      store.foldedFlatGroups, [opsID, oneID],
      "not the one selected, nor a standalone terminal, which has no name to fold behind")
    store.selectWorkroomTab(one)
    XCTAssertEqual(store.foldedFlatGroups, [opsID, devID])

    store.toggleFlatGroup(opsID)
    XCTAssertEqual(store.foldedFlatGroups, [devID], "opened to look inside")
    store.selectWorkroomTab(ops)
    store.selectWorkroomTab(dev)
    XCTAssertEqual(store.foldedFlatGroups, [oneID, opsID])

    // A folded group whose last tab closes leaves no fold behind.
    let folded = try target(ops, in: store)
    for tab in store.terminals.tabs(for: folded) { store.terminals.closeTab(tab.id, for: folded) }
    XCTAssertEqual(store.foldedFlatGroups, [oneID])
  }

  /// Side by side, workrooms stay unfolded together while the keyboard goes between them, and fold
  /// together as the window leaves both, or as the split ends for the one it takes away.
  func testWorkroomsSideBySideStayUnfoldedTogether() throws {
    let store = makeStore()
    defer { store.tabGrouping.collapsesIdleGroups = false }
    for sid in [one, two, other] { try open(sid, in: store) }
    let (oneID, twoID) = (try target(one, in: store).id, try target(two, in: store).id)
    let otherID = try target(other, in: store).id
    store.selectWorkroomTab(one)
    store.tabGrouping.collapsesIdleGroups = true
    store.foldIdleFlatGroups()
    XCTAssertEqual(store.foldedFlatGroups, [twoID, otherID])

    XCTAssertTrue(store.insertWorkroomSplit(two, beside: one, edge: .right))
    XCTAssertEqual(store.foldedFlatGroups, [otherID], "the split brought it on screen")
    store.selectWorkroomTab(one)
    store.selectWorkroomTab(two)
    XCTAssertEqual(store.foldedFlatGroups, [otherID], "both are still on screen")
    store.foldIdleFlatGroups()
    XCTAssertEqual(store.foldedFlatGroups, [otherID], "nor does turning the setting on fold one")

    store.selectWorkroomTab(other)
    XCTAssertEqual(store.foldedFlatGroups, [oneID, twoID], "left together")
    store.selectWorkroomTab(one)
    XCTAssertEqual(store.foldedFlatGroups, [otherID], "back together")

    store.removeWorkroomSplitMember(two)
    let selected = try XCTUnwrap(store.selectedTargetID?.targetID)
    XCTAssertEqual(
      store.foldedFlatGroups, Set([oneID, twoID, otherID]).subtracting([selected]),
      "only the one still on screen shows its tabs")
  }

  /// The hand on a folded group counts this window's waiting terminals, so it goes to one of them,
  /// however long the same group's have waited in another window.
  func testAFoldedGroupsHandGoesToThisWindowsTerminal() throws {
    let section = TerminalsSection()
    let elsewhere = makeStore(terminalsSection: section)
    let here = makeStore(terminalsSection: section)
    let ops = try XCTUnwrap(elsewhere.newTerminalGroup(named: "Ops"))
    let id = try target(ops, in: elsewhere).id
    let older = try XCTUnwrap(shown(elsewhere).last)
    let mine = try open(ops, in: here)
    try open(one, in: here)
    let away = try open(one, in: elsewhere)
    func wait(_ tab: TerminalTab.ID, in store: AppStore, since: UInt64) {
      store.terminals.seedProgramStatusForFixture(
        tab: tab, target: id,
        records: [
          ProgramStatusRecord(
            id: "", state: .blocked, kind: .permission, message: "Apply?", episode: 1,
            changedAt: since)
        ])
    }
    wait(older, in: elsewhere, since: 1_000)
    wait(mine, in: here, since: 2_000_000)
    XCTAssertEqual(elsewhere.terminals.blockedTabs(forTargetID: id).map(\.tab), [older])
    XCTAssertEqual(here.terminals.blockedTabs(forTargetID: id).map(\.tab), [mine])

    here.toggleFlatGroup(id)
    here.showWaiting(inFlatGroup: id)
    XCTAssertEqual(focused(here), mine)
    XCTAssertFalse(here.foldedFlatGroups.contains(id), "going there unfolds it")
    XCTAssertEqual(focused(elsewhere), away, "the other window stays where it was")
  }

  private func isFoldedAfterRelaunch(_ store: AppStore, _ id: TargetID) throws -> Bool {
    let next = makeStore(terminalsSection: store.terminalsSection)
    let data = try JSONEncoder().encode(
      SessionFile(savedAt: Date(), windows: [store.captureWindowSession()]))
    let file = try JSONDecoder().decode(SessionFile.self, from: data).sanitized().file
    next.pendingSessionRestore = try XCTUnwrap(file.windows.first)
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    XCTAssertEqual(next.flatTabs().count, store.flatTabs().count)
    return next.foldedFlatGroups == [id]
  }

  // MARK: The sidebar

  /// The Open Tabs view's None is the bar's order, a reorder in either shows in both, and a lifted
  /// row's gap goes only where the bar lets its tab.
  func testTheSidebarsNoneListsTheBarsOrder() throws {
    let store = makeStore()
    let b1 = try open(two, in: store)
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    func listed() -> [TerminalTab.ID] {
      SidebarOpenList.items(of: store.openTabsLayout(grouping: .ungrouped)).compactMap {
        if case .tab(let id, _) = $0 { id } else { nil }
      }
    }
    XCTAssertEqual(listed(), [b1, a1, a2])

    // Row three's drag up, as the list takes it.
    let layout = store.openTabsLayout(grouping: .ungrouped)
    XCTAssertTrue(layout.isFlat)
    let items = SidebarOpenList.items(of: layout)
    var reflow = try XCTUnwrap(
      OpenRowReflow(items: items, dragged: .tab(a2, in: one), isFlat: true))
    XCTAssertNil(reflow.liftedY(for: 15, pitch: 10), "its own workroom's row only reorders")
    reflow.pointer(at: 2, pitch: 10)
    XCTAssertEqual(reflow.order, [items[0], items[2], items[1]], "not past its workroom's start")
    XCTAssertEqual(reflow.movedFlatIndex, 1)
    store.moveFlatTab(
      try XCTUnwrap(store.flatTabSlot(of: reflow.dragged)),
      toIndex: try XCTUnwrap(reflow.movedFlatIndex))
    XCTAssertEqual(shown(store), [b1, a2, a1])
    XCTAssertEqual(listed(), shown(store))
    XCTAssertEqual(store.terminals.targetID(ofTab: a2), try target(one, in: store).id)

    // A standalone terminal goes between whole workrooms: past two's row, and either side of one's
    // two rows by which half of them it is over.
    store.newStandaloneTerminal()
    let s1 = try XCTUnwrap(shown(store).last)
    let all = SidebarOpenList.items(of: store.openTabsLayout(grouping: .ungrouped))
    var alone = try XCTUnwrap(OpenRowReflow(items: all, dragged: all[3], isFlat: true))
    alone.pointer(at: 18, pitch: 10)
    XCTAssertEqual(alone.order, [all[0], all[3], all[1], all[2]])
    XCTAssertEqual(alone.liftedY(for: 25, pitch: 10), 15, "one's first row, where it was measured")
    alone.pointer(at: 32, pitch: 10)
    XCTAssertEqual(alone.order, all, "past the middle of the two")
    alone.pointer(at: 18, pitch: 10)
    store.moveFlatTab(.tab(s1), toIndex: try XCTUnwrap(alone.movedFlatIndex))
    XCTAssertEqual(shown(store), [b1, s1, a2, a1])

    XCTAssertFalse(store.openTabsLayout(grouping: .workroom).isFlat)
    store.tabGrouping.groupsByWorkroom = true
    XCTAssertFalse(store.openTabsLayout(grouping: .ungrouped).isFlat)
  }

  /// Let go on the middle of another workroom's row in None, a tab moves there, just before that one;
  /// nearer the row's edges it only reorders.
  func testOntoARowOfNoneMovesTheTerminalAndBetweenRowsReorders() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let items = SidebarOpenList.items(of: store.openTabsLayout(grouping: .ungrouped))
    var reflow = try XCTUnwrap(
      OpenRowReflow(items: items, dragged: .tab(a1, in: one), isFlat: true))
    // b1's row, the last of three: 20 to 30.
    XCTAssertEqual(reflow.liftedY(for: 25, pitch: 10), 25, "its middle is onto it")
    XCTAssertNil(reflow.liftedY(for: 21, pitch: 10), "its top edge: a gap")
    XCTAssertNil(reflow.liftedY(for: 29, pitch: 10), "its bottom edge: a gap")
    reflow.pointer(at: 25, pitch: 10, holds: true)
    XCTAssertNil(reflow.movedIndex, "no gap opens under it")

    let moved = await store.dropTerminals(
      .terminal(a1, of: one), on: .terminalRow(b1, in: two))
    XCTAssertTrue(moved)
    XCTAssertEqual(store.terminals.targetID(ofTab: a1), try target(two, in: store).id)
    XCTAssertEqual(shown(store), [a2, a1, b1])
  }

  // MARK: The setting

  /// Value: protects=a new install starts flat, one that has run before keeps grouped tabs, and
  /// neither is asked twice; fails_when=an update flips an existing install, or a later launch a
  /// new one; seam=TabGroupingSetting.decideAtLaunch over a throwaway suite.
  func testANewInstallStartsFlatAndAnExistingOneStaysGrouped() throws {
    let key = Defaults.Keys.groupTabsByWorkroom.name
    func decide(_ prepare: (UserDefaults) -> Void = { _ in }) throws -> Bool {
      let name = "FlatTabsTests.\(UUID().uuidString)"
      let suite = try XCTUnwrap(UserDefaults(suiteName: name))
      defer { suite.removePersistentDomain(forName: name) }
      prepare(suite)
      TabGroupingSetting.decideAtLaunch(in: suite)
      let first = suite.bool(forKey: key)
      // The launch leaves its traces, and the next one decides nothing.
      suite.set("1.0.0", forKey: Defaults.Keys.lastSeenVersion.name)
      TabGroupingSetting.decideAtLaunch(in: suite)
      XCTAssertEqual(suite.bool(forKey: key), first, "decided once")
      return first
    }
    XCTAssertFalse(try decide(), "new")
    XCTAssertTrue(try decide { $0.set(true, forKey: Defaults.Keys.hasCompletedOnboarding.name) })
    XCTAssertTrue(try decide { $0.set("1.2.3", forKey: Defaults.Keys.lastSeenVersion.name) })
    XCTAssertTrue(
      try decide { $0.set("{{0, 0}, {900, 560}}", forKey: Defaults.Keys.mainWindowFrame.name) })
    XCTAssertFalse(try decide { $0.set(false, forKey: key) }, "chosen by the user")
  }

  /// Value: protects=the setting swaps the strip and the bar live, keeping every tab, split and
  /// focus; fails_when=a strip stays with flat tabs on, or a toggle rebuilds the panes;
  /// seam=AppStore.showsTabStrips and TerminalPanes state.
  func testTheSettingSwitchesLiveAndKeepsTheTabsAndSplits() throws {
    let store = makeStore(flat: false)
    let a1 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .right, for: a)
    let surface = store.terminals.surface(of: a1)
    let split = store.terminals.splits(for: a)
    XCTAssertTrue(store.showsTabStrips)
    for grouped in [false, true, false] {
      store.tabGrouping.groupsByWorkroom = grouped
      XCTAssertEqual(store.showsTabStrips, grouped)
      XCTAssertEqual(store.terminals.splits(for: a), split)
      XCTAssertTrue(store.terminals.surface(of: a1) === surface)
    }
  }

  // MARK: Rendering

  /// Every tab's menu says whose tabs it closes, and is made each time the tab is drawn; the menu bar
  /// names every tab. Neither re-runs as another terminal's title changes, at a spinner's rate.
  func testTheMenusFollowNoOtherTerminalsTitle() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    store.newStandaloneTerminal()
    let alone = try XCTUnwrap(store.selectedTargetID)
    let busy = try XCTUnwrap(focused(store))
    let workroom = try target(one, in: store)
    let reran = expectation(description: "re-run")
    reran.isInverted = true
    withObservationTracking {
      XCTAssertNotNil(store.tabScopeName(for: workroom))
      XCTAssertEqual(store.positionedTabTitles([a1, busy]).count, 2)
    } onChange: {
      reran.fulfill()
    }
    try name(busy, "busy", of: alone, in: store)
    XCTAssertEqual(store.positionedTabTitles([busy]), ["busy"])
    wait(for: [reran], timeout: 0.1)
  }

  /// Value: protects=a working terminal's titles and progress re-run its own tab, never the bar
  /// (ADR 0018); fails_when=the bar reads a tab's record; seam=FlatTabBar hosted over AppStore.
  func testABusyTerminalDoesNotReRunTheBar() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    try open(two, in: store)
    // Selected, and titled by its terminal, as no workroom is.
    store.newStandaloneTerminal()
    let alone = try XCTUnwrap(focused(store))
    let surfaces = try [a1, alone].map { try XCTUnwrap(store.terminals.surface(of: $0)) }
    let (window, view) = hostInWindow(
      FlatTabBar(paneDrag: .constant(nil), localize: { _ in nil }, dropTarget: { _ in nil })
        .environmentObject(store)
        .environmentObject(store.projectStore)
        .environmentObject(store.runCommand)
        .environmentObject(store.notifications)
        .environmentObject(store.vcsStatus)
        .themeTokensRoot()
        .frame(width: 900, height: 40),
      size: NSSize(width: 900, height: 40))
    defer { window.close() }
    try await render(view)
    XCTAssertGreaterThan(FlatTabBar.bodyPasses, 0, "the bar rendered")
    FlatTabBar.bodyPasses = 0

    for surface in surfaces { try await agentStartsWorking(on: surface) }
    try await render(view)
    XCTAssertTrue(store.terminals.isRunning(forTargetID: try target(one, in: store).id))
    XCTAssertEqual(FlatTabBar.bodyPasses, 0, "a terminal's progress re-ran the whole bar")

    try open(two, in: store)
    try await render(view)
    XCTAssertGreaterThan(FlatTabBar.bodyPasses, 0, "a new tab does re-run it")

    // What a drop under the buttons goes by (`FlatTabReorder.reach`).
    for _ in 0..<12 { store.newStandaloneTerminal() }
    try await render(view)
    let row = try XCTUnwrap(store.flatTabRun)
    XCTAssertGreaterThan(row.bounds.width, 900, "more tabs than fit")
    let buttons = try XCTUnwrap(store.flatTabButtons).bounds.width
    XCTAssertGreaterThan(buttons, 50)
    XCTAssertLessThanOrEqual(store.flatTabsShown.width, 900 - buttons, "less what is under them")
    XCTAssertGreaterThan(store.flatTabsShown.width, 500)
  }
}
