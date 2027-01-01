import AppKit
import DaemonConnection
import Defaults
import SwiftUI
import WorkroomDomain
import XCTest

@testable import Workroom

/// Flat tabs (#1005): their own order, what it does as tabs open, close, split and move, where closing
/// one lands, and its place in the saved layout.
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
    store.tabGrouping = TabGroupingSetting(groupsByWorkroom: !flat)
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

  /// Value: protects=a new tab goes after its target's last, wherever that was moved to, or at the end
  /// for a target with none, whatever its name (#1005); fails_when=a tab lands elsewhere;
  /// seam=AppStore.flatTabs over real panes.
  func testANewTabGoesAfterItsTargetsLastOrAtTheEnd() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    XCTAssertEqual(shown(store), [a1, a2, b1])
    move(a1, to: 2, in: store)
    XCTAssertEqual(shown(store), [a2, b1, a1])
    // The last in its strip, which the move left alone.
    let a3 = try open(one, in: store)
    let c1 = try open(other, in: store)
    XCTAssertEqual(shown(store), [a2, a3, b1, a1, c1])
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

  /// Value: protects=showing two workrooms side by side, and ending that, moves no tab along the bar;
  /// fails_when=their tabs are pulled together; seam=AppStore.workroomSplitGroups.
  func testAWorkroomSplitMovesNoTab() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let c1 = try open(other, in: store)
    let b1 = try open(two, in: store)
    let a2 = try open(one, in: store)
    XCTAssertEqual(shown(store), [a1, a2, c1, b1])
    XCTAssertTrue(store.insertWorkroomSplit(two, beside: one, edge: .right))
    XCTAssertEqual(shown(store), [a1, a2, c1, b1])
    store.removeWorkroomSplitMember(two)
    XCTAssertEqual(shown(store), [a1, a2, c1, b1])
  }

  /// Value: protects=a run tab's restart keeps its place in the bar, away from its workroom's others
  /// too, though it is a close and an open; fails_when=it goes beside one of them; seam=respawnRunTab.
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

    move(again.id, to: 2, in: store)
    let third = store.terminals.respawnRunTab(
      replacing: again.id, for: a, command: "true", cwd: "/p/one", focus: false)
    XCTAssertEqual(shown(store), [a2, b1, third.id])
  }

  /// Value: protects=a tab moves anywhere along the bar, in among another workroom's too, and stays
  /// whose it is; the sidebar and the strips keep their own order, and rearranging those, or a look
  /// at grouped tabs, leaves the bar as the user put it; fails_when=a workroom's tabs are pulled
  /// together, a tab changes hands, or a move in one list reorders the other;
  /// seam=AppStore.moveFlatTab, moveWorkroomTabs, TerminalPanes.moveTab.
  func testATabGoesAnywhereAndStaysWhoseItIs() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let b2 = try open(two, in: store)
    let a = try target(one, in: store)
    let b = try target(two, in: store)
    func workrooms() -> [SidebarID] { store.openTabsLayout(grouping: .workroom).rows.map(\.sid) }

    move(b2, to: 1, in: store)
    XCTAssertEqual(shown(store), [a1, b2, a2, b1])
    move(a1, to: 3, in: store)
    XCTAssertEqual(shown(store), [b2, a2, b1, a1])
    store.stepFlatTab(.tab(a1), forward: true)
    XCTAssertEqual(shown(store), [b2, a2, b1, a1], "no further than the end")
    store.stepFlatTab(.tab(a1), forward: false)
    XCTAssertEqual(shown(store), [b2, a2, a1, b1])
    XCTAssertEqual([a1, a2].map { store.terminals.targetID(ofTab: $0) }, [a.id, a.id])
    XCTAssertEqual([b1, b2].map { store.terminals.targetID(ofTab: $0) }, [b.id, b.id])
    XCTAssertEqual(workrooms(), [one, two], "as they were")
    XCTAssertEqual(store.terminals.displayedTabIDs(for: a), [a1, a2])
    XCTAssertEqual(store.terminals.displayedTabIDs(for: b), [b1, b2])

    store.moveWorkroomTabs([two], to: .before(one))
    XCTAssertEqual(workrooms(), [two, one])
    store.tabGrouping.groupsByWorkroom = true
    store.terminals.moveTab(a1, toIndex: 1, for: a)
    store.tabGrouping.groupsByWorkroom = false
    XCTAssertEqual(shown(store), [b2, a2, a1, b1])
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

  /// A terminal split's tab moves along the bar alone, and the panes stay split.
  func testASplitsTabMovesAloneAndTheSplitStays() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .right, for: a)
    let a2 = try XCTUnwrap(store.terminals.focusedTabID(forTargetID: a.id))
    let a3 = try open(one, in: store)
    let b1 = try open(two, in: store)
    move(a1, to: 3, in: store)
    XCTAssertEqual(shown(store), [a2, a3, b1, a1])
    XCTAssertEqual(store.terminals.split(containing: a1, for: a)?.tabIDs, [a1, a2])
  }

  /// Value: protects=a split's new tab goes beside the one split, on the side asked for, though
  /// another of the same split has been moved away; fails_when=it goes beside that one;
  /// seam=TerminalPanes.Event.tabOpened.
  func testASplitToTheLeftGoesBeforeTheTabItSplit() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a = try target(one, in: store)
    store.terminals.splitTab(a1, on: .right, for: a)
    let a2 = try XCTUnwrap(focused(store))
    let b1 = try open(two, in: store)
    move(a1, to: 2, in: store)
    XCTAssertEqual(shown(store), [a2, b1, a1])
    store.terminals.splitTab(a2, on: .left, for: a)
    let left = try XCTUnwrap(store.terminals.focusedTabID(forTargetID: a.id))
    XCTAssertEqual(shown(store), [left, a2, b1, a1])
  }

  /// Value: protects=a file opened from a terminal, and a `workroom new --split`, go beside that
  /// terminal's tab, though others of its workroom follow it or stand elsewhere; fails_when=the tab's
  /// place is taken while it is still last in its strip; seam=openFileByPath and openSplit over
  /// TerminalPanes.Event.tabOpened.
  func testWhatATerminalOpensGoesBesideIt() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let a = try target(one, in: store)
    func file(_ path: String, on edge: PaneEdge?) -> TerminalTab.ID {
      store.terminals.openFileByPath(
        FileDescriptor(path: path, isPreview: false), beside: a1, on: edge, focus: false,
        reveal: nil, for: a
      ).tab
    }
    let tab = file("A.md", on: nil)
    XCTAssertEqual(shown(store), [a1, tab, a2, b1])
    XCTAssertEqual(store.terminals.displayedTabIDs(for: a), [a1, tab, a2])

    move(a1, to: 3, in: store)
    let left = file("B.md", on: .left)
    XCTAssertEqual(shown(store), [tab, a2, b1, left, a1])
    let above = try XCTUnwrap(
      store.terminals.openSplit(sessionID: UUID(), beside: a1, on: .top, for: a))
    XCTAssertEqual(shown(store), [tab, a2, b1, left, above.id, a1])
  }

  /// Value: protects=the order the user gave the sidebar and the strips, which the bar doesn't have,
  /// when a terminal is split or dropped in the sidebar; fails_when=placing that one tab in the bar
  /// puts every list back in the bar's order; seam=AppStore.placeFlatTab.
  func testPlacingANewTabLeavesTheSidebarsOrder() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    let b2 = try open(two, in: store)
    store.newStandaloneTerminal()
    let s = try XCTUnwrap(focused(store))
    let alone = try XCTUnwrap(store.selectedTargetID)
    let b = try target(two, in: store)
    store.moveWorkroomTabs([two], to: .before(one))
    store.terminals.moveTab(b2, toIndex: 0, for: b)
    func workrooms() -> [SidebarID] { store.displayedWorkroomTargets().map(\.sid) }

    store.terminals.splitTab(s, on: .right, for: try target(alone, in: store))
    let split = try XCTUnwrap(focused(store))
    XCTAssertEqual(shown(store), [a1, a2, b1, b2, s, split])
    XCTAssertEqual(Array(workrooms().prefix(3)), [two, one, alone])
    XCTAssertEqual(store.terminals.displayedTabIDs(for: b), [b2, b1])

    let moved = await store.dropTerminals(
      .terminal(a1, of: one), on: .terminalRow(b1, in: two))
    XCTAssertTrue(moved)
    XCTAssertEqual(store.terminals.displayedTabIDs(for: b), [b2, a1, b1], "where it was let go")
    XCTAssertEqual(shown(store), [a2, a1, b1, b2, s, split])
    XCTAssertEqual(Array(workrooms().prefix(3)), [two, one, alone])
  }

  /// A workroom that went to another window and is dragged back goes last, where the drop's mark is,
  /// not where its tabs stood before.
  func testAWorkroomBackFromAnotherWindowGoesLast() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    move(b1, to: 1, in: store)
    let elsewhere = makeStore(terminalsSection: store.terminalsSection)
    store.moveWorkroom(one, to: elsewhere)
    XCTAssertEqual(shown(store), [b1])
    XCTAssertEqual(shown(elsewhere), [a1, a2])
    elsewhere.moveWorkroom(one, to: store)
    XCTAssertEqual(shown(store), [b1, a1, a2])
  }

  /// A standalone terminal split in two has the new one's tab beside it, not at the end.
  func testASplitStandaloneTerminalsTabIsBesideIt() throws {
    let store = makeStore()
    store.newStandaloneTerminal()
    let first = try XCTUnwrap(focused(store))
    let alone = try target(try XCTUnwrap(store.selectedTargetID), in: store)
    let b1 = try open(two, in: store)
    store.terminals.splitTab(first, on: .right, for: alone)
    let right = try XCTUnwrap(focused(store))
    XCTAssertEqual(shown(store), [first, right, b1])
    store.terminals.splitTab(first, on: .left, for: alone)
    XCTAssertEqual(shown(store), [try XCTUnwrap(focused(store)), first, right, b1])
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
    move(b1, to: 1, in: store)
    XCTAssertEqual(titles(store), ["a2", "b1", "a1"])

    let grouped = try relaunch(store, flat: false)
    XCTAssertEqual(titles(grouped), ["a2", "b1", "a1"], "kept while grouped")
    let again = try relaunch(grouped)
    XCTAssertEqual(titles(again), ["a2", "b1", "a1"])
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

  /// Value: protects=places for tabs that aren't in the file, or named twice, are dropped and one the
  /// order misses is still shown; fails_when=a gap, a duplicate or a missing tab;
  /// seam=WindowSession.sanitized.
  func testABadSavedOrderLosesNoTabAndShowsNoneTwice() throws {
    let store = makeStore()
    try name(try open(one, in: store), "a1", of: one, in: store)
    try name(try open(two, in: store), "b1", of: two, in: store)
    var session = store.captureWindowSession()
    let saved = try XCTUnwrap(session.flatTabs)
    XCTAssertEqual(saved.count, 2)
    let gone = FlatTabReference(target: "wr|/p|gone", key: saved[0].key)
    session.flatTabs = [gone, saved[1], saved[1]]
    let workrooms = try XCTUnwrap(session.workroomTabOrder)
    session.workroomTabOrder = ["wr|/p|gone", workrooms[1], workrooms[1]]
    let file = SessionFile(savedAt: Date(), windows: [session]).sanitized().file
    XCTAssertEqual(file.windows.first?.flatTabs, [saved[1]])
    XCTAssertEqual(file.windows.first?.workroomTabOrder, [workrooms[1]])
    let next = makeStore()
    next.pendingSessionRestore = file.windows.first
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    XCTAssertEqual(titles(next), ["b1", "a1"])
  }

  /// Value: protects=a remote workroom's tabs keep their places among the others while they wait to be
  /// restored, through other tabs opening, and are saved in them, though another Mac gave its host's
  /// copy other keys and another order, and closed one; fails_when=they go to the end, or take each
  /// other's places; seam=deferredTargetSessions and restoreTabs, as `applyHostLayout` calls them;
  /// no_claim=the host fetch itself (`HostLayoutSyncTests`).
  func testAWorkroomRestoredLateTakesItsPlace() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let a3 = try open(one, in: store)
    let b1 = try open(two, in: store)
    for (tab, name) in [(a1, "a1"), (a2, "a2"), (a3, "a3")] {
      try self.name(tab, name, of: one, in: store)
    }
    try name(b1, "b1", of: two, in: store)
    move(b1, to: 2, in: store)
    let id = try target(one, in: store).id

    let next = makeStore()
    var remote = workroom("/p", "one")
    remote.host = HostDescriptor(
      provisioner: RemoteWorkrooms.provisioner, id: UUID(), workroomID: UUID())
    next.projectStore.projects = [
      Project(path: "/p", vcs: "git", workrooms: [remote, workroom("/p", "two")])
    ]
    next.pendingSessionRestore = store.captureWindowSession()
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    XCTAssertEqual(titles(next), ["b1"])
    // Something else happens while it waits.
    try name(try open(two, in: next), "b2", of: two, in: next)
    XCTAssertEqual(
      next.captureWindowSession().flatTabs?.map(\.target),
      [one, one, two, two, one].compactMap(\.targetID?.encoded))

    var held = try XCTUnwrap(next.deferredTargetSessions.removeValue(forKey: id), "it waits")
    for index in held.tabs.indices { held.tabs[index].terminal?.sessionID = UUID().uuidString }
    var theirs = held
    theirs.tabs = [held.tabs[2], held.tabs[1]]
    for index in theirs.tabs.indices { theirs.tabs[index].key = "theirs \(index)" }
    next.restoreTabs(theirs, for: try target(one, in: next), replacing: held)
    XCTAssertEqual(titles(next), ["a2", "b1", "b2", "a3"])
  }

  /// Value: protects=a remote workroom still waiting for its host when the user first turns flat tabs
  /// on keeps its place among the others; fails_when=its tabs go to the end, and are saved there;
  /// seam=startedFlatTabOrder and takeDeferredSession.
  func testAWorkroomWaitingAsFlatTabsAreFirstShownTakesItsPlace() throws {
    let store = makeStore(flat: false)
    try name(try open(one, in: store), "a1", of: one, in: store)
    try name(try open(two, in: store), "b1", of: two, in: store)
    let id = try target(one, in: store).id

    let next = makeStore(flat: false)
    var remote = workroom("/p", "one")
    remote.host = HostDescriptor(
      provisioner: RemoteWorkrooms.provisioner, id: UUID(), workroomID: UUID())
    next.projectStore.projects = [
      Project(path: "/p", vcs: "git", workrooms: [remote, workroom("/p", "two")])
    ]
    next.pendingSessionRestore = store.captureWindowSession()
    XCTAssertNil(next.pendingSessionRestore?.flatTabs, "it has shown none")
    next.restorePersistedSessionIfPending(in: next.projectStore.projects)
    next.tabGrouping.groupsByWorkroom = false
    XCTAssertEqual(titles(next), ["b1"])

    var held = try XCTUnwrap(next.takeDeferredSession(for: id), "it waits")
    for index in held.tabs.indices { held.tabs[index].terminal?.sessionID = UUID().uuidString }
    next.restoreTabs(held, for: try target(one, in: next))
    XCTAssertEqual(titles(next), ["a1", "b1"])
    XCTAssertEqual(
      next.captureWindowSession().flatTabs?.map(\.target),
      [one, two].compactMap(\.targetID?.encoded))
  }

  /// Value: protects=a workroom waiting to be restored keeps its place in the sidebar and the grouped
  /// tabs, after the one it followed, through other workrooms opening and moving; fails_when=it comes
  /// back last; seam=AppStore.workroomTabOrder(showing:).
  func testAWaitingWorkroomKeepsItsPlaceAmongTheGroupedTabs() throws {
    let store = makeStore(flat: false)
    let a = try target(one, in: store)
    let held = TargetSession(
      targetID: a.id.encoded,
      tabs: [
        TabSession(
          key: "k1", kind: TabSession.terminalKind,
          terminal: TerminalPayload(defaultTitle: "k1", sessionID: UUID().uuidString))
      ])
    store.deferredTargetSessions[a.id] = held
    store.arrangeWorkroomTabs([two, one].compactMap(\.targetID))
    try open(two, in: store)
    try open(other, in: store)
    store.moveWorkroomTabs([two], to: .after(other))
    XCTAssertEqual(
      store.captureWindowSession().workroomTabOrder,
      [other, two, one].compactMap(\.targetID?.encoded), "after the one it was after")
    try open(root, in: store)
    _ = store.takeDeferredSession(for: a.id)
    store.restoreTabs(held, for: a)
    XCTAssertEqual(store.displayedWorkroomTargets().map(\.sid), [other, two, one, root])
  }

  /// Value: protects=the tab on screen of a remote workroom, whose tabs come after its host answers,
  /// counts as the last used; fails_when=a close elsewhere goes past it;
  /// seam=restorePersistedSessionIfPending over a workroom that waits for its host; no_claim=the host
  /// fetch.
  func testAWorkroomRestoredLateIsLastUsed() throws {
    let store = makeStore()
    try open(two, in: store)
    try open(one, in: store)
    let id = try target(one, in: store).id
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

    next.selectedTargetID = one
    next.restoreTabs(held, for: try target(one, in: next))
    let shown = try XCTUnwrap(next.terminals.focusedTabID(forTargetID: id))
    XCTAssertEqual(next.terminals.recency.panes.ids.first, shown)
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

  /// The tabs share the row's room equally, between a least and a most width, and overflow it only
  /// once they are at their least.
  func testTabsShareTheRoomAndOverflowOnlyAtTheirLeast() {
    let widths = TabStripMetrics.flatTabWidths
    func width(_ room: CGFloat, _ count: Int) -> CGFloat {
      TabStripMetrics.flatTabWidth(room: room, count: count, spacing: 4)
    }
    XCTAssertEqual(width(1200, 2), widths.upperBound)
    XCTAssertEqual(width(1200, 40), widths.lowerBound)
    XCTAssertEqual(width(0, 3), widths.lowerBound, "not measured yet")
    for available in stride(from: CGFloat(400), through: 2000, by: 7) {
      let room = TabStripOverflow.room(
        add: 80, available: available, leadingInset: 8, inlineAddLead: 8)
      for count in 1...20 {
        let tab = width(room, count)
        let run = CGFloat(count) * tab + 4 * CGFloat(count - 1)
        let overflows = TabStripOverflow.pinsControls(
          runWidth: run, add: 80, available: available, leadingInset: 8, inlineAddLead: 8)
        XCTAssertTrue(
          !overflows || tab == widths.lowerBound, "\(count) tabs of \(tab) in \(available)")
        // What is left over is less than a point for each tab.
        if tab < widths.upperBound {
          XCTAssertLessThan(room - run, CGFloat(count))
        }
      }
    }
  }

  // MARK: Splits

  /// The two kinds of split are told apart, and a tab let go between theirs changes neither.
  func testBothKindsOfSplitAreToldApart() throws {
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

    move(c1, to: 1, in: store)
    XCTAssertEqual(shown(store), [a1, c1, a2, b1])
    XCTAssertEqual(store.flatTabSplits(store.flatTabs()), splits)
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

  /// ⌥⌘1–9 and the next workroom count workrooms in the sidebar's order, whatever the bar's, and land
  /// on the tab each last had in front.
  func testWorkroomShortcutsGoByTheSidebarsOrder() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let b1 = try open(two, in: store)
    XCTAssertEqual(store.displayedWorkroomTargets().map(\.sid), [one, two])
    move(b1, to: 0, in: store)
    XCTAssertEqual(store.displayedWorkroomTargets().map(\.sid), [one, two])
    XCTAssertTrue(store.focusWorkroomTab(at: 0))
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
    move(b1, to: 0, in: store)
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

  /// A terminal moved to another workroom or group, by Move to… say, keeps its place in the bar.
  func testATerminalThatChangesHandsKeepsItsPlace() async throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    let a2 = try open(one, in: store)
    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let g1 = try XCTUnwrap(shown(store).last)
    let b1 = try open(two, in: store)
    let g2 = try open(ops, in: store)
    XCTAssertEqual(shown(store), [a1, a2, g1, g2, b1])

    let joined = await store.dropPane(a1, of: try target(one, in: store), on: .target(ops))
    XCTAssertTrue(joined)
    XCTAssertEqual(store.terminals.targetID(ofTab: a1), ops.targetID)
    XCTAssertEqual(shown(store), [a1, a2, g1, g2, b1])
    let back = await store.dropPane(g2, of: try target(ops, in: store), on: .target(one))
    XCTAssertTrue(back)
    XCTAssertEqual(shown(store), [a1, a2, g1, g2, b1], "a workroom's too")
    XCTAssertEqual(try shown(relaunch(store)).count, 5)
  }

  /// Value: protects=grouping terminals, in the sidebar, moves no tab along the bar, whatever lies
  /// between them; fails_when=the group's tabs are pulled together;
  /// seam=AppStore.dropTerminals to replaceTarget.
  func testGroupingTerminalsMovesNoTab() async throws {
    let store = makeStore()
    let tabs = try (0..<3).map { _ in
      store.newStandaloneTerminal()
      return try XCTUnwrap(focused(store))
    }
    func sid(_ tab: TerminalTab.ID) throws -> SidebarID {
      try XCTUnwrap(store.flatTabs().first { $0.tabID == tab }).sid
    }
    store.askGroupName = { _ in "Pair" }
    _ = await store.dropTerminals(
      .terminal(tabs[2], of: try sid(tabs[2])), on: .target(try sid(tabs[0])))
    await store.terminalsSection.regroupsSettled()
    XCTAssertEqual(try sid(tabs[2]), try sid(tabs[0]))
    XCTAssertEqual(shown(store), tabs)

    let ops = try XCTUnwrap(store.newTerminalGroup(named: "Ops"))
    let last = try XCTUnwrap(focused(store))
    let merged = await store.dropTerminals(.entry(ops), on: .target(try sid(tabs[0])))
    XCTAssertTrue(merged)
    XCTAssertEqual(try sid(last), try sid(tabs[0]))
    XCTAssertEqual(shown(store), tabs + [last])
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
    let moved = await store.dropTerminals(
      .terminal(b1, of: two), on: .tab(left, in: one, after: false))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [b1, left, a1, a2])
  }

  /// Value: protects=a Quick Terminal pane let go on a flat tab goes to its workroom, not the selected
  /// one, is refused where that workroom can't take it, and a tab scrolled out of sight takes nothing;
  /// fails_when=it falls through to the selected workroom; seam=quickTerminalPaneDestination over a
  /// plain view for the bar's row.
  func testAQuickTerminalPaneGoesToTheFlatTabItIsDroppedOn() throws {
    let store = makeStore()
    let b1 = try open(two, in: store)
    store.newStandaloneTerminal()
    let s = try XCTUnwrap(focused(store))
    let a1 = try open(one, in: store)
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
      .tab(b1): CGRect(x: 0, y: 8, width: 80, height: 24),
      .tab(s): CGRect(x: 84, y: 8, width: 80, height: 24),
      .tab(a1): CGRect(x: 400, y: 8, width: 80, height: 24),
    ]
    XCTAssertEqual(store.selectedTargetID, one)
    XCTAssertEqual(store.quickTerminalPaneDestination(at: CGPoint(x: 110, y: 180)), two)
    XCTAssertNil(
      store.quickTerminalPaneDestination(at: CGPoint(x: 200, y: 180)), "it holds one terminal")
    XCTAssertEqual(
      store.quickTerminalPaneDestination(at: CGPoint(x: 290, y: 180)), one, "on no tab")
    XCTAssertNil(store.flatTabTarget(at: CGPoint(x: 520, y: 180)), "out of sight")
    XCTAssertNil(store.flatTabTarget(at: CGPoint(x: 110, y: 120)), "below them")
  }

  /// Value: protects=a terminal dragged from its pane or the sidebar can be let go anywhere among the
  /// flat tabs, where its tab goes, and stays whose it is; fails_when=it joins the tab it is let go
  /// on, a drag of the row's own tabs takes it for a drop zone, or a tab out of sight does;
  /// seam=flatTabDropZone over TerminalDragSession.
  func testATerminalFromElsewhereLandsAmongTheFlatTabs() async throws {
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
      .tab(b1): frame(84, 80), .tab(s): frame(168, 60), .tab(c1): frame(400, 80),
    ]
    let zones = [try XCTUnwrap(store.flatTabDropZone(in: window))]
    let session = store.terminalDrag
    defer { session.cancel() }
    func at(_ x: CGFloat, y: CGFloat = 180) -> PaneDropZone? {
      session.zone(at: CGPoint(x: 100 + x, y: y))
    }

    session.begin(.terminal(a1, of: one), from: .paneTabs, zones: zones)
    XCTAssertEqual(at(90), .flatTabGap(before: .tab(b1)))
    XCTAssertEqual(at(160), .flatTabGap(before: .tab(s)), "past its middle")
    XCTAssertEqual(at(190), .flatTabGap(before: .tab(s)))
    XCTAssertEqual(at(260), .flatTabGap(before: .tab(c1)), "before the first out of sight")
    // Just off the tabs, or a pane let go there would leave its split.
    XCTAssertEqual(at(190, y: 199), .flatTabGap(before: .tab(s)), "above them")
    XCTAssertEqual(
      at(190, y: 201 - WorkroomTitlebar.height), .flatTabGap(before: .tab(s)), "below them")
    XCTAssertNil(at(190, y: 199 - WorkroomTitlebar.height), "under the title bar")
    XCTAssertEqual(at(1), .flatTabGap(before: .tab(b1)), "left of them")
    XCTAssertNil(
      store.terminalDrop(.terminal(a1, of: one), on: try XCTUnwrap(at(90))), "there already")
    let own = CGPoint(x: 190, y: 180)
    XCTAssertTrue(session.refuses(at: own), "so the pane does nothing else there")
    XCTAssertTrue(session.isOverOwnPlace(at: own), "and the pointer says no refusal")
    var moved = await store.dropTerminals(
      .terminal(a1, of: one), on: try XCTUnwrap(at(190)))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [b1, a1, s, c1])
    XCTAssertEqual(store.terminals.targetID(ofTab: a1), one.targetID)

    session.begin(.entry(alone), from: .sidebar, zones: zones)
    moved = await store.dropTerminals(.entry(alone), on: try XCTUnwrap(at(90)))
    XCTAssertTrue(moved, "a standalone terminal's row")
    XCTAssertEqual(shown(store), [s, b1, a1, c1])

    // A diff belongs to its workroom, and stays there.
    let diff = store.terminals.openDiffPreview(
      DiffDescriptor(path: "A.md", change: .modified, source: .gitWorktree, isPreview: false),
      for: try target(one, in: store))
    moved = await store.dropTerminals(.terminal(diff, of: one), on: .flatTabGap(before: nil))
    XCTAssertTrue(moved)
    XCTAssertEqual(shown(store), [s, b1, a1, c1, diff])
    XCTAssertEqual(store.terminals.targetID(ofTab: diff), one.targetID)

    session.begin(.terminal(b1, of: two), from: .flatTabs, zones: zones)
    XCTAssertNil(at(198), "a flat tab goes by the bar's own rules")
    XCTAssertNil(at(260))

    // With the tabs hidden the bar still takes the pane, so that it stays in its split, and nothing
    // moves.
    store.flatTabFrames = [:]
    session.begin(
      .terminal(a1, of: one), from: .paneTabs,
      zones: [try XCTUnwrap(store.flatTabDropZone(in: window))])
    XCTAssertTrue(session.refuses(at: own))
    moved = await store.dropTerminals(.terminal(a1, of: one), on: try XCTUnwrap(at(190)))
    XCTAssertFalse(moved)
    XCTAssertEqual(shown(store), [s, b1, a1, c1, diff])
  }

  /// Value: protects=with grouped tabs, the pointer shows no refusal for a pane over its own
  /// workroom's tab, or a standalone terminal's beside its own, and does where the pane can't go;
  /// fails_when=its own place reads as refused, or a real refusal doesn't;
  /// seam=TerminalDragSession.isOverOwnPlace.
  func testAPaneOverItsOwnPlaceIsNotRefused() throws {
    let store = makeStore(flat: false)
    let a1 = try open(one, in: store)
    let diff = store.terminals.openDiffPreview(
      DiffDescriptor(path: "A.md", change: .modified, source: .gitWorktree, isPreview: false),
      for: try target(one, in: store))
    try open(two, in: store)
    store.newStandaloneTerminal()
    let s = try XCTUnwrap(store.terminals.focusedTabID(forTargetID: try alone(in: store)))
    let standalone = try XCTUnwrap(store.selectedTargetID)
    let rects = [one, two, standalone].enumerated().map {
      (sid: $1, rect: CGRect(x: CGFloat($0) * 100, y: 0, width: 80, height: 40))
    }
    let zones =
      rects.map {
        TerminalDragSession.Zone(zone: .target($0.sid), rect: $0.rect, isTitleBarTab: true)
      } + [
        .init(
          zone: .titleBarGap(before: nil), rect: CGRect(x: 0, y: 0, width: 400, height: 40),
          titleBarTabs: rects)
      ]
    let session = store.terminalDrag
    defer { session.cancel() }
    func check(
      _ tab: TerminalTab.ID, of sid: SidebarID, at x: CGFloat, own: Bool, line: UInt = #line
    ) {
      session.begin(.terminal(tab, of: sid), from: .paneTabs, zones: zones)
      let point = CGPoint(x: x, y: 20)
      XCTAssertTrue(session.refuses(at: point), line: line)
      XCTAssertEqual(session.isOverOwnPlace(at: point), own, line: line)
    }
    check(a1, of: one, at: 40, own: true)
    check(s, of: standalone, at: 290, own: true)
    check(diff, of: one, at: 140, own: false)
    check(diff, of: one, at: 290, own: false)
  }

  private func alone(in store: AppStore) throws -> TerminalTarget.ID {
    try target(try XCTUnwrap(store.selectedTargetID), in: store).id
  }

  /// A standalone terminal's row stands for its terminal, and says when that is popped out, though a
  /// diff's tab was moved before it.
  func testAStandaloneTerminalsRowIsItsTerminalWhateverComesFirst() throws {
    let store = makeStore()
    store.newStandaloneTerminal()
    let terminal = try XCTUnwrap(focused(store))
    let sid = try XCTUnwrap(store.selectedTargetID)
    let diff = store.terminals.openDiffPreview(
      DiffDescriptor(path: "A.md", change: .modified, source: .gitWorktree, isPreview: false),
      for: try target(sid, in: store))
    let alone = try target(sid, in: store)
    store.terminals.moveTab(diff, toIndex: 0, for: alone)
    XCTAssertEqual(store.terminals.allTabs(for: alone).map(\.id), [diff, terminal])
    XCTAssertEqual(store.standaloneTerminal(sid)?.tab.id, terminal)

    XCTAssertFalse(store.workroomTabPresentation(sid: sid, target: alone).isPoppedOut)
    // With nothing to open its window.
    store.terminals.onEvent = nil
    store.terminals.detachPane(terminal, for: alone, at: .zero)
    XCTAssertTrue(store.workroomTabPresentation(sid: sid, target: alone).isPoppedOut)
  }

  /// A standalone terminal's tab is all of its target, as a grouped tab is, so the sidebar lifts its
  /// target's row; a group's tab, and one with a file beside it, are not.
  func testWhatADragFromTheBarIsAllOf() throws {
    let store = makeStore()
    let a1 = try open(one, in: store)
    store.newStandaloneTerminal()
    let alone = try XCTUnwrap(store.selectedTargetID)
    let tab = try XCTUnwrap(focused(store))
    XCTAssertEqual(store.wholeFlatTab(.terminal(tab, of: alone)), alone)
    XCTAssertNil(store.wholeFlatTab(.terminal(a1, of: one)))
    _ = store.terminals.addTab(for: try target(alone, in: store))
    XCTAssertNil(store.wholeFlatTab(.terminal(tab, of: alone)))
  }

  // MARK: The sidebar

  /// The Open Tabs view's None is the bar's order, a reorder in either shows in both, and a lifted
  /// row's gap goes anywhere, as its tab does.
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
    XCTAssertEqual(reflow.order, [items[2], items[0], items[1]], "past another workroom's")
    store.moveFlatTab(
      try XCTUnwrap(store.flatTabSlot(of: reflow.dragged)),
      toIndex: try XCTUnwrap(reflow.movedIndex))
    XCTAssertEqual(shown(store), [a2, b1, a1])
    XCTAssertEqual(listed(), shown(store))
    XCTAssertEqual(store.terminals.targetID(ofTab: a2), try target(one, in: store).id)

    // A standalone terminal's own row, up past two others.
    store.newStandaloneTerminal()
    let s = try XCTUnwrap(shown(store).last)
    let all = SidebarOpenList.items(of: store.openTabsLayout(grouping: .ungrouped))
    var up = try XCTUnwrap(OpenRowReflow(items: all, dragged: all[3], isFlat: true))
    up.pointer(at: 8, pitch: 10)
    XCTAssertEqual(up.order, [all[0], all[3], all[1], all[2]], "past the first row's middle")
    XCTAssertEqual(up.liftedY(for: 25, pitch: 10), 15, "the row slid down, where it was measured")
    store.moveFlatTab(
      try XCTUnwrap(store.flatTabSlot(of: up.dragged)), toIndex: try XCTUnwrap(up.movedIndex))
    XCTAssertEqual(shown(store), [a2, s, b1, a1])
    // A row down past the next one's middle.
    let rows = SidebarOpenList.items(of: store.openTabsLayout(grouping: .ungrouped))
    var down = try XCTUnwrap(OpenRowReflow(items: rows, dragged: rows[0], isFlat: true))
    down.pointer(at: 18, pitch: 10)
    XCTAssertEqual(down.order, [rows[1], rows[0], rows[2], rows[3]])
    store.moveFlatTab(
      try XCTUnwrap(store.flatTabSlot(of: down.dragged)), toIndex: try XCTUnwrap(down.movedIndex))
    XCTAssertEqual(shown(store), [s, a2, b1, a1])

    XCTAssertFalse(store.openTabsLayout(grouping: .workroom).isFlat)
    store.tabGrouping.groupsByWorkroom = true
    XCTAssertFalse(store.openTabsLayout(grouping: .ungrouped).isFlat)
  }

  /// Value: protects=VoiceOver's Move Up and Move Down step a row past the one beside it in each
  /// grouping, a workroom staying under its project's heading, and leave the bar alone but in None;
  /// fails_when=a row jumps two, leaves its project, or moves a flat tab; seam=AppStore.stepOpenRow.
  func testARowStepsPastTheOneBesideIt() throws {
    let store = makeStore()
    for sid in [one, other, two] { try open(sid, in: store) }
    store.newStandaloneTerminal()
    let alone = try XCTUnwrap(store.selectedTargetID)
    let bar = shown(store)
    func rows(_ grouping: OpenTabsGrouping) -> [SidebarID] {
      store.openTabsLayout(grouping: grouping).rows.map(\.sid)
    }
    store.stepOpenRow(two, forward: false, grouping: .workroom)
    XCTAssertEqual(rows(.workroom), [one, two, other, alone])
    store.stepOpenRow(two, forward: true, grouping: .workroom)
    XCTAssertEqual(rows(.workroom), [one, other, two, alone])
    store.stepOpenRow(alone, forward: true, grouping: .workroom)
    XCTAssertEqual(rows(.workroom), [one, other, two, alone], "the last")

    XCTAssertEqual(rows(.projectWorkroom), [one, two, other, alone])
    store.stepOpenRow(two, forward: false, grouping: .projectWorkroom)
    XCTAssertEqual(rows(.projectWorkroom), [two, one, other, alone])
    store.stepOpenRow(two, forward: false, grouping: .projectWorkroom)
    XCTAssertEqual(rows(.projectWorkroom), [two, one, other, alone], "its project's first")
    store.stepOpenRow(alone, forward: false, grouping: .projectWorkroom)
    XCTAssertEqual(rows(.projectWorkroom), [two, one, alone, other], "past a project")
    XCTAssertEqual(shown(store), bar)

    store.stepOpenRow(alone, forward: false, grouping: .ungrouped)
    XCTAssertEqual(shown(store), [bar[0], bar[1], bar[3], bar[2]], "None is the bar's")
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
    XCTAssertTrue(try decide { $0.set(true, forKey: "onboarding.hasCompleted") }, "old wizard")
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
