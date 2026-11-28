import AppKit
import DaemonConnection
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// The first part of the tests on `SidebarInvalidationTestCase`'s scaffold: what a terminal, the
/// run, the selection, the theme, the drag and the holder re-run. `SidebarVCSInvalidationTests` and
/// `SidebarRowInvalidationTests` have the rest, so the three run on separate parallel workers.
@MainActor
final class SidebarInvalidationTests: SidebarInvalidationTestCase {
  // MARK: Terminals

  /// A's agent stopping changes what A's root row shows (its spinner), and nothing of any other.
  func testAnAgentInOneTargetReRunsOnlyThatTargetsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    XCTAssertGreaterThan(SidebarRowPasses.total, 0, "the fixture must render actual rows")
    try await agentStartsWorking(on: f.surfaceA)
    try await render(f)
    XCTAssertTrue(f.store.terminals.isRunning(forTargetID: f.a.rootTarget.id))

    SidebarRowPasses.reset()
    f.surfaceA.handleProgressReport(false)
    try await render(f)

    XCTAssertFalse(
      f.store.terminals.isRunning(forTargetID: f.a.rootTarget.id), "the change landed")
    XCTAssertEqual(
      Set(SidebarRowPasses.byRow.keys), [f.rootA], "only A's root row shows A's agent")
  }

  /// The subtree is its own view, so it still lists one List row per terminal (issue #30).
  func testAnExpandedSubtreeListsOneRowPerTerminal() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    // Projects A and B, A's root and workroom, B's root.
    XCTAssertEqual(try listRows(f), 5)

    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    try await render(f)

    XCTAssertEqual(try listRows(f), 7, "A's root lists its two terminals")
    XCTAssertGreaterThan(SidebarRowPasses.terminal, 0, "the terminal rows drew")
  }

  /// A host's status publishing re-runs no row: the terminal rows' tooltip line is the only thing
  /// it can change, and the tooltip reads it itself. That tooltip has no positive half here:
  /// SwiftUI builds a modifier that only adds a tooltip when the tooltip is asked for, which no
  /// test window does, so its body never runs in this harness.
  func testAHostStatusPublishReRunsNoRow() async throws {
    let f = try fixture()
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    try await render(f)
    XCTAssertGreaterThan(SidebarRowPasses.terminal, 0, "the fixture must render terminal rows")
    ProgramStatusMonitor.shared.objectWillChange.send()
    try await render(f)

    SidebarRowPasses.reset()
    ProgramStatusMonitor.shared.objectWillChange.send()
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.total, 0, "a host status publish must re-run no row")
  }

  // MARK: The run

  func testARunStartingReRunsNoRow() async throws {
    let f = try fixture()
    defer {
      close(f)
      f.store.runCommands.setRunConfig(.empty, forProject: f.a.path)
    }
    f.store.runCommands.setRunConfig(
      RunConfig(command: "npm run dev", autoRun: false), forProject: f.a.path)
    let target = f.a.rootTarget
    try await render(f)
    f.store.runCommand.runStates[target.id] = .running(tab: f.tabA, interrupted: false)
    try await render(f)
    f.store.runCommand.runStates[target.id] = nil
    try await render(f)

    SidebarRowPasses.reset()
    f.store.runCommand.runStates[target.id] = .running(tab: f.tabA, interrupted: false)
    try await render(f)

    XCTAssertTrue(f.store.runCommand.isRunCommandRunning(for: target.id), "the run started")
    XCTAssertEqual(SidebarRowPasses.total, 0, "a run starting must re-run no row")
    XCTAssertGreaterThan(
      SidebarRowPasses.runButton, 0, "the run button decides it shows, so it re-runs")
  }

  // MARK: Selection

  func testSelectionReRunsNoRow() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    f.store.selectedTargetID = f.rootB
    // The selection's status probe runs against the fixture's folders; it measures nothing here.
    f.store.selectionStatusTask?.cancel()
    try await render(f)

    SidebarRowPasses.reset()
    f.store.selectedTargetID = f.rootA
    f.store.selectionStatusTask?.cancel()
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.total, 0, "a selection must re-run no row")
    XCTAssertGreaterThan(
      SidebarRowPasses.background, 0, "the row backgrounds read the selection, so they re-run")
  }

  // MARK: The theme

  /// A theme switch repaints an expanded terminal row's background: its subtree reads the theme
  /// from the environment, so the switch re-runs it although its `==` leaves the theme out.
  func testAThemeSwitchRepaintsAnExpandedTerminalRow() async throws {
    let saved = (light: Defaults[.lightTheme], dark: Defaults[.darkTheme])
    defer { ThemeService.shared.apply(light: saved.light, dark: saved.dark) }
    ThemeService.shared.applyFamily(ThemeCatalog.defaultFamily)
    let original = ThemeService.shared.tokens.hover
    let other = try XCTUnwrap(
      ThemeCatalog.families.first { family in
        ThemeService.shared.applyFamily(family)
        defer { ThemeService.shared.applyFamily(ThemeCatalog.defaultFamily) }
        return ThemeService.shared.tokens.hover != original
      },
      "the catalog needs a family with another hover colour")

    let f = try fixture()
    defer { close(f) }
    _ = f.store.terminals.addTab(for: f.a.rootTarget)
    f.store.toggleTerminals(for: f.a.rootTarget.id)
    // The selected target's focused terminal draws the theme's hover colour.
    f.store.selectedTargetID = f.rootA
    f.store.selectionStatusTask?.cancel()
    try await render(f)
    let focused = try XCTUnwrap(f.store.terminals.focusedTab(for: f.a.rootTarget)?.id)
    XCTAssertEqual(SidebarRowPasses.terminalFills[focused], original)

    ThemeService.shared.applyFamily(other)
    let switched = ThemeService.shared.tokens.hover
    try await render(f)
    settle(f.view, seconds: 2) { SidebarRowPasses.terminalFills[focused] == switched }
    XCTAssertEqual(SidebarRowPasses.terminalFills[focused], switched, "the row repaints")

    ThemeService.shared.applyFamily(ThemeCatalog.defaultFamily)
    try await render(f)
    settle(f.view, seconds: 2) { SidebarRowPasses.terminalFills[focused] == original }
    XCTAssertEqual(
      SidebarRowPasses.terminalFills[focused], original, "the row repaints on a second switch")
  }

  // MARK: The drag

  func testADragTickReRunsNoRow() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    let drag = try XCTUnwrap(DragHost.drag, "the host must hand over its drag state")
    drag.wrappedValue = WorkroomPaneDrag(sid: f.rootA, location: CGPoint(x: 10, y: 10))
    try await render(f)

    SidebarRowPasses.reset()
    drag.wrappedValue = WorkroomPaneDrag(sid: f.rootA, location: CGPoint(x: 20, y: 10))
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.total, 0, "a drag tick must re-run no row")
    XCTAssertGreaterThan(SidebarRowPasses.dragDim, 0, "the rows' dim reads the drag, so it re-runs")
  }

  // MARK: The holder

  /// A pass of the view holding the sidebar (a `RootView` pass, a column resize) re-runs no tree:
  /// the sidebar's gate compares its drag plumbing, which that pass leaves equal.
  func testAPassOfTheHolderReRunsNoTree() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    let unrelated = try XCTUnwrap(DragHost.unrelated, "the host must hand over its own state")
    unrelated.wrappedValue += 1
    try await render(f)

    SidebarRowPasses.reset()
    DragHost.passes = 0
    unrelated.wrappedValue += 1
    try await render(f)

    XCTAssertGreaterThan(DragHost.passes, 0, "the change re-ran the holder")
    XCTAssertEqual(SidebarRowPasses.tree, 0, "a pass of the holder must re-run no tree")
    XCTAssertEqual(SidebarRowPasses.total, 0, "a pass of the holder must re-run no row")
  }
}
