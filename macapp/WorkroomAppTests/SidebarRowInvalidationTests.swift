import AppKit
import DaemonConnection
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// What a row shows (the rest of the positives), the Open Tabs view, the view switcher and the
/// Terminals section, on `SidebarInvalidationTestCase`'s scaffold.
@MainActor
final class SidebarRowInvalidationTests: SidebarInvalidationTestCase {
  /// A terminal starting to wait on the user is on its target's row.
  func testATerminalNeedingYouReRunsItsTargetsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    let monitor = ProgramStatusMonitor()
    f.store.terminals.programStatus = monitor
    let session = UUID()
    // A tab with a session follows its host's program status, as a daemon-backed tab does.
    _ = f.store.terminals.addTab(for: f.a.rootTarget, sessionID: session)
    let waiting = ProgramStatusRecord(id: "", state: .blocked, kind: .question, episode: 1)
    try await render(f)
    monitor.seed(session, records: [waiting])
    try await render(f)
    monitor.seed(session, records: [])
    try await render(f)

    SidebarRowPasses.reset()
    monitor.seed(session, records: [waiting])
    try await render(f)

    XCTAssertEqual(f.store.terminals.blockedTerminalCount(forTargetID: f.a.rootTarget.id), 1)
    XCTAssertEqual(
      Set(SidebarRowPasses.byRow.keys), [f.rootA], "only A's root row shows A's terminal waiting")
  }

  /// An unread notification repaints the unread dots, which read the notifications themselves, and
  /// re-runs no row.
  func testAnUnreadNotificationRepaintsTheDotsAndNoRow() async throws {
    let f = try fixture()
    defer { close(f) }
    func notify() {
      f.store.notifications.recordNotice(
        targetID: f.a.rootTarget.id, source: "test", title: "Done", body: nil)
    }
    try await render(f)
    notify()
    try await render(f)

    SidebarRowPasses.reset()
    notify()
    try await render(f)

    XCTAssertEqual(f.store.notifications.count(target: f.a.rootTarget.id), 2, "the change landed")
    XCTAssertGreaterThan(SidebarRowPasses.unreadDot, 0, "the dots read it, so they re-run")
    XCTAssertEqual(SidebarRowPasses.total, 0, "an unread notification must re-run no row")
  }

  /// A terminal's title is drawn by its row's title leaf, which reads it live.
  func testATerminalTitleChangeShowsOnItsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    try await render(f)
    f.surfaceA.handleTitleChange("one")
    try await render(f)

    SidebarRowPasses.reset()
    f.surfaceA.handleTitleChange("two")
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.terminalTitles[f.tabA], "two", "the row shows its new title")
  }

  /// A shell's `cd` (OSC 7) with no live title of its own moves its default title's folder, which
  /// shows on its row (#664 review).
  func testATerminalsFolderChangeShowsOnItsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    try await render(f)
    let folder = f.folder.appendingPathComponent("b").path

    f.surfaceA.handlePwd(folder)
    try await render(f)

    let title = try XCTUnwrap(SidebarRowPasses.terminalTitles[f.tabA])
    XCTAssertTrue(title.hasSuffix(" \(folder)"), "the row shows the new folder, not \(title)")
  }

  // MARK: Open Tabs view

  /// A standalone terminal's agent stopping changes what its Open row shows (its spinner), and
  /// nothing of any other Open row, the group's and the roots' beside it included (#819).
  func testAnAgentInAStandaloneTerminalReRunsOnlyItsOpenRow() async throws {
    let f = try fixture(section: true, view: .open)
    defer { close(f) }
    let sid = try XCTUnwrap(f.standalone)
    let surface = try surface(of: sid, f)
    try await render(f)
    try await agentStartsWorking(on: surface)
    try await render(f)
    let id = try XCTUnwrap(sid.targetID)
    XCTAssertTrue(f.store.terminals.isRunning(forTargetID: id))

    SidebarRowPasses.reset()
    surface.handleProgressReport(false)
    try await render(f)

    XCTAssertFalse(f.store.terminals.isRunning(forTargetID: id), "the change landed")
    XCTAssertEqual(
      Set(SidebarRowPasses.openRows.keys), [.workroom(sid)], "only its row shows its agent")
  }

  /// Value: protects=an Open tab row is a gated value view, so a change one tab shows (its agent
  /// stopping) re-runs that tab's row and its workroom's, and never the tab beside it (#819 review);
  /// fails_when=the tab rows have no equality gate, so any change to the list re-runs every one;
  /// seam=SidebarRowPasses.openRows
  func testAnAgentInOneTabReRunsOnlyThatTabsOpenRow() async throws {
    let f = try fixture(view: .open)
    defer { close(f) }
    let other = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.terminals.select(f.tabA, for: f.a.rootTarget)
    f.store.selectedTargetID = f.rootA
    f.store.selectionStatusTask?.cancel()
    try await render(f)
    XCTAssertEqual(
      Set(f.store.openTabsRows().first { $0.sid == f.rootA }?.tabs.map(\.id) ?? []),
      [f.tabA, other.id], "A's row is unfolded to its two tabs")
    // Twice, measuring the second: a view type's first update re-runs it whatever its inputs.
    try await agentStartsWorking(on: f.surfaceA)
    try await render(f)
    f.surfaceA.handleProgressReport(false)
    try await render(f)
    try await agentStartsWorking(on: f.surfaceA)
    try await render(f)

    SidebarRowPasses.reset()
    f.surfaceA.handleProgressReport(false)
    try await render(f)

    XCTAssertFalse(
      f.store.terminals.isRunning(forTargetID: f.a.rootTarget.id), "the change landed")
    XCTAssertEqual(
      Set(SidebarRowPasses.openRows.keys), [.workroom(f.rootA), .tab(f.tabA, in: f.rootA)],
      "only the working tab's row and its workroom's show it")
  }

  /// A group's Open row is hovered as a workroom's is: the pointer over it re-runs that row
  /// alone, which swaps its glyph for the fold chevron while it can fold.
  func testHoveringAGroupsOpenRowReRunsOnlyThatRow() async throws {
    // The rows first draw while the fixture hosts them, so the hook is set before it.
    var hovers: [OpenTabsItem: Binding<Bool>] = [:]
    ProjectSidebar.didRenderOpenHover = { item, binding in hovers[item] = binding }
    defer { ProjectSidebar.didRenderOpenHover = nil }
    let f = try fixture(section: true, view: .open)
    defer { close(f) }
    let group = try XCTUnwrap(f.group)
    try await render(f)
    let binding = try XCTUnwrap(hovers[.workroom(group)], "the group's row must register its hover")

    SidebarRowPasses.reset()
    binding.wrappedValue = true
    try await render(f)

    XCTAssertEqual(
      Set(SidebarRowPasses.openRows.keys), [.workroom(group)], "only the hovered row re-runs")
  }

  /// Value: protects=a lifted Open row's drag moves its ghost on every pointer move and re-runs
  /// no row until the gap moves (#819); fails_when=the list's drag state is written each tick, so
  /// every row's gate is asked on every move; seam=SidebarRowPasses.openRows, OpenRowLift.begin;
  /// no_claim=the ghost's panel (VM UI tests)
  func testAPointerMoveOfALiftedRowReRunsNoRowUntilTheGapMoves() async throws {
    let f = try fixture(view: .open)
    defer { close(f) }
    let other = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.selectedTargetID = f.rootA
    f.store.selectionStatusTask?.cancel()
    try await render(f)
    let items = SidebarOpenList.items(of: f.store.openTabsRows())
    let dragged = OpenTabsItem.tab(f.tabA, in: f.rootA)
    let slot = try XCTUnwrap(items.firstIndex(of: dragged))
    XCTAssertEqual(items[slot + 1], .tab(other.id, in: f.rootA), "A's two tabs are listed")
    let pitch = SidebarOpenList.rowPitch
    let lift = OpenRowLift.shared
    defer { lift.cancel() }
    lift.begin(
      try XCTUnwrap(OpenRowReflow(items: items, dragged: dragged)), in: f.store,
      geometry: .init(
        row: .zero, list: CGRect(x: 0, y: 0, width: 300, height: 1000), start: .zero,
        listTop: 1000, pitch: pitch))
    // The point `by` into list row `row`, on screen (y up).
    func point(_ row: Int, _ by: CGFloat) -> CGPoint {
      CGPoint(x: 50, y: 1000 - (CGFloat(row) + by) * pitch)
    }
    lift.move(to: point(slot, 0.2), holds: false)
    try await render(f)

    SidebarRowPasses.reset()
    lift.move(to: point(slot, 0.7), holds: false)
    try await render(f)
    XCTAssertTrue(SidebarRowPasses.openRows.isEmpty, "a move within the gap re-runs no row")

    lift.move(to: point(slot + 1, 0.8), holds: false)
    try await render(f)
    XCTAssertEqual(lift.reflow?.movedIndex, 1, "past the next tab's middle, the gap moves")

    // Sprung to the Projects view mid-drag, the list is gone: no gap, no reorder there.
    f.store.sidebarView = .projects
    XCTAssertFalse(lift.isOverList(point(slot + 1, 0.8)))
    XCTAssertEqual(lift.liftedPoint(point(slot, 0.5)), point(slot, 0.5), "its zones as measured")
  }

  /// Value: protects=the lifted row's ghost, in a hosting view of its own, has every object its
  /// row reads, for a workroom's row and a tab's; fails_when=lifting a row traps on a missing
  /// environment object; seam=SidebarOpenList.ghost; no_claim=how it looks (VM UI tests)
  func testALiftedRowsGhostDrawsWithItsOwnEnvironment() async throws {
    let f = try fixture(view: .open)
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    // Unfolded, so its tab rows are built.
    f.store.setOpenRow(f.rootA, folded: false)
    let row = try XCTUnwrap(f.store.openTabsRows().first { $0.sid == f.rootA })
    let tab = try XCTUnwrap(row.tabs.first)
    for ghost in [
      SidebarOpenList.ghost(
        of: SidebarOpenWorkroomRow(row: row.model, hovered: false, store: f.store), store: f.store),
      SidebarOpenList.ghost(
        of: SidebarOpenTabRow(row: tab.model, tab: tab.tab, hovered: false, store: f.store),
        store: f.store),
    ] {
      let (window, view) = hostInWindow(ghost, size: NSSize(width: 300, height: 60))
      try await render(view)
      XCTAssertGreaterThan(view.fittingSize.height, 0)
      window.close()
    }
  }

  // MARK: The view switcher

  /// Value: protects=the sidebar mounts only the view its switcher shows, so the hidden one's rows
  /// neither run nor stay on screen as drop zones (ADR 0083); fails_when=both Lists stay mounted,
  /// the Projects tree keeps running behind the Open Tabs view, or switching back loses a row;
  /// no_claim=the tabs' clicks (`SidebarViewSwitcherUITests`)
  func testTheSidebarMountsOnlyTheViewItShows() async throws {
    SidebarRowPasses.reset()
    let f = try fixture(section: true)
    defer { close(f) }
    try await render(f)
    XCTAssertEqual(try listRows(f), 5, "the Projects view: A, its root and workroom, B, its root")
    XCTAssertTrue(SidebarRowPasses.openRows.isEmpty, "no Open row behind it")

    f.store.sidebarView = .open
    try await settleSwitch(f)
    SidebarRowPasses.reset()
    f.store.collapsedProjects.insert(f.a.path)
    try await render(f)
    XCTAssertEqual(tables(f).count, 1, "the Open Tabs view's List alone")
    XCTAssertEqual(SidebarRowPasses.tree, 0, "a change to the hidden tree runs no tree")
    XCTAssertEqual(SidebarRowPasses.total, 0, "nor any of its rows")

    f.store.collapsedProjects = []
    f.store.sidebarView = .projects
    try await settleSwitch(f)
    XCTAssertEqual(try listRows(f), 5, "back, every project's rows are there")
  }

  /// Renders until the views' cross-fade has ended, so the view going has gone: both Lists stay
  /// mounted while it runs. Polled, not timed, so a busy runner only takes more passes.
  private func settleSwitch(_ f: Fixture) async throws {
    for _ in 0..<50 {
      try await render(f)
      if tables(f).count == 1 { return }
    }
    XCTFail("the view going is still mounted after 50 renders (over 15 s) of its cross-fade")
  }

  // MARK: Terminals section

  /// A group's row leaves out only the terminals listed under it, whose own rows show their
  /// marks: a terminal waiting in another window, listed nowhere here, still shows on it.
  func testAGroupsRowLeavesOutOnlyTheTerminalsListedUnderIt() throws {
    let store = AppStore()
    let sid = try XCTUnwrap(store.terminalsSection.addGroup(named: "Ops").sidebarID)
    let target = try XCTUnwrap(store.target(for: sid))
    let tab = store.terminals.addTab(for: target)
    store.terminals.seedProgramStatusForFixture(
      tab: tab.id, target: target.id,
      records: [ProgramStatusRecord(id: "", state: .blocked, kind: .permission, episode: 1)])

    XCTAssertEqual(store.sectionActivity(of: target.id).waiting, 1, "folded, it shows it")
    XCTAssertEqual(
      store.sectionActivity(of: target.id, excluding: store.terminals).waiting, 0,
      "listed under it here, its own row shows it")
    let otherWindow = AppStore(terminalsSection: store.terminalsSection)
    XCTAssertEqual(
      otherWindow.sectionActivity(of: target.id, excluding: otherWindow.terminals).waiting, 1,
      "in a window that lists none of the group's terminals, the row still shows it")
  }

  /// A root's or workroom's menu and VoiceOver offer Collapse while its terminals show and Expand
  /// while folded, and nothing without a subtree (fewer than two terminals).
  func testARootOrWorkroomRowOffersExpandOrCollapseOnlyWithASubtree() {
    XCTAssertEqual(
      SidebarSubtreeState(hasSubtree: true, expanded: true).foldItem?.title, "Collapse")
    XCTAssertEqual(SidebarSubtreeState(hasSubtree: true, expanded: false).foldItem?.title, "Expand")
    XCTAssertNil(SidebarSubtreeState(hasSubtree: false).foldItem, "no subtree, nothing to fold")
  }

  /// Selecting a standalone terminal repaints the backgrounds and re-runs no row.
  func testSelectingATerminalsSectionRowReRunsNoRow() async throws {
    let f = try fixture(section: true)
    defer { close(f) }
    try await render(f)
    f.store.selectedTargetID = f.group
    f.store.selectionStatusTask?.cancel()
    try await render(f)

    SidebarRowPasses.reset()
    f.store.selectedTargetID = f.standalone
    f.store.selectionStatusTask?.cancel()
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.total, 0, "a selection must re-run no row")
    XCTAssertGreaterThan(SidebarRowPasses.background, 0, "the backgrounds read the selection")
  }

  /// A terminal renamed (from its tab or its row, story 41) shows its name on its row.
  func testARenameShowsOnTheTerminalsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    try await render(f)

    f.store.terminals.setUserTitle("Build box", forTab: f.tabA, in: f.a.rootTarget)
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.terminalTitles[f.tabA], "Build box")
  }

  // MARK: Structure (control)

  /// The tree still reads its structure: collapsing a project re-runs its row and drops its
  /// children from the List, terminal rows and all.
  func testCollapsingAProjectStillRebuildsTheTree() async throws {
    let f = try fixture()
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    f.store.selectedTargetID = f.rootA
    f.store.selectionStatusTask?.cancel()
    try await render(f)
    XCTAssertEqual(try listRows(f), 7)

    SidebarRowPasses.reset()
    f.store.collapsedProjects.insert(f.a.path)
    try await render(f)

    XCTAssertEqual(try listRows(f), 3, "collapse removes A's root, its terminals and workroom")
    XCTAssertGreaterThan(
      SidebarRowPasses.byRow[.project(f.a.path)] ?? 0, 0, "A's row shows its chevron turn")
  }
}
