import WorkroomDomain
import XCTest

@testable import Workroom

/// The workroom pane title bar's trailing-control matrix (issue #139), kept pure and tested away from
/// SwiftUI for the same reason `WorkroomSplitTitlePresentation` is: the rules are easy to state and easy
/// to get subtly wrong in a view body, and a view can't be instantiated in a unit test.
final class WorkroomPaneToolbarPresentationTests: XCTestCase {
  private func controls(
    opensTerminals: Bool = true, projectPath: String? = "/a",
    multi: Bool = false, isCreating: Bool = false
  ) -> WorkroomPaneToolbarPresentation.Controls {
    WorkroomPaneToolbarPresentation.controls(
      opensTerminals: opensTerminals, projectPath: projectPath, multi: multi, isCreating: isCreating
    )
  }

  func testSoloWorkroomShowsRunAndCloseAll() {
    XCTAssertEqual(
      controls(),
      .init(run: true, closeAll: true, removeFromSplit: false))
  }

  /// Run does **not** depend on a command being configured — that's the point. The button is always there
  /// for a present target, and pressing it with nothing set opens Project Settings with the warning, as
  /// ⌘R does. A configured command isn't an input here at all, which is what makes that unforgettable.
  func testRunIsNotGatedOnAConfiguredCommand() {
    // There is no `hasRunCommand` parameter to pass — the only inputs that can hide Run are a missing
    // directory, a target with no owning project, and an in-flight create.
    XCTAssertTrue(controls().run)
    XCTAssertFalse(controls(opensTerminals: false).run)
    XCTAssertFalse(controls(projectPath: nil).run)
  }

  /// A workroom whose setup script is still writing its worktree hides Run (issue #171). Not cosmetic:
  /// `startRunCommand` refuses a creating workroom (issue #167), so the button was live, pressable and
  /// silent. Invisible until issue #171 put the focused create inside its pane, where it now sits under
  /// a full title bar for the whole script.
  func testAnInFlightCreateHidesRun() {
    let c = controls(multi: true, isCreating: true)
    XCTAssertFalse(c.run)
    XCTAssertTrue(c.closeAll)
    XCTAssertTrue(c.removeFromSplit, "the ✕ still gets you out of the split mid-create")
  }

  func testMissingDirectoryHidesEverythingButTheWayOut() {
    let c = controls(opensTerminals: false, multi: true)
    XCTAssertFalse(c.run)
    // Close-all STAYS. Tabs live in `TerminalPanes`, not on disk, so a workroom whose directory
    // vanished keeps the terminals it had open — and a missing target withholds `WorkroomTerminalsView`,
    // taking the tab strip, the chip menu and File ▸ Close All Tabs with it. This button is the only
    // bulk-close those retained sessions have left.
    XCTAssertTrue(c.closeAll)
    // The ✕ stays: popping it out of the split is the only way to get rid of a "Directory not found" pane.
    XCTAssertTrue(c.removeFromSplit)
  }

  /// "Close all tabs in this workroom" moved here from the terminal tab strip's toolbar when issue #150
  /// emptied it. Every workroom and root has it: it needs no owning project (it acts on this
  /// target's tabs) or directory, because tabs live in `TerminalPanes`.
  ///
  /// The missing case is the load-bearing one. A missing target withholds `WorkroomTerminalsView`, so
  /// its tab strip, its chip context menu and its `focusedSceneValue(\.hasTerminal)` all go with it —
  /// leaving File ▸ Close All Tabs disabled and this button the only way to close sessions the
  /// vanished directory stranded.
  func testAWorkroomAlwaysHasCloseAll() {
    XCTAssertTrue(controls().closeAll)
    XCTAssertTrue(controls(projectPath: nil).closeAll)
    XCTAssertTrue(controls(multi: true).closeAll)
    XCTAssertTrue(controls(opensTerminals: false).closeAll)
  }

  /// A terminal group's tab names it and closes all of it, so on its own it has no title bar, and in
  /// a split only the way out.
  func testATerminalGroupHasATitleBarOnlyInASplitAndNoCloseAll() {
    let group = SidebarID.terminalGroup(UUID())
    XCTAssertFalse(WorkroomSplitTitlePresentation.showsTitleBar(sid: group, multi: false))
    XCTAssertTrue(WorkroomSplitTitlePresentation.showsTitleBar(sid: group, multi: true))
    let workroom = SidebarID.workroom(project: "/a", name: "one")
    XCTAssertTrue(WorkroomSplitTitlePresentation.showsTitleBar(sid: workroom, multi: false))
    XCTAssertEqual(
      WorkroomPaneToolbarPresentation.controls(
        opensTerminals: true, projectPath: nil, isWorkroom: false, multi: true, isCreating: false),
      .init(run: false, closeAll: false, removeFromSplit: true))
  }

  /// The ✕ is the one control that is genuinely split-only: a solo pane has no group to leave. It is
  /// independent of everything else.
  func testRemoveFromSplitTracksMembershipOnly() {
    XCTAssertTrue(controls(multi: true).removeFromSplit)
    XCTAssertFalse(controls(multi: false).removeFromSplit)
  }
}
