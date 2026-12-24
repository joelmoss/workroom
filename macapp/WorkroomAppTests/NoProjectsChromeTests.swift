import AppKit
import Defaults
import SwiftUI
import WorkroomDomain
import XCTest

@testable import Workroom

/// The window chrome with no projects: the controls for what needs one (the sidebar, the pickers)
/// are gone, read from the real views hosted off screen, the way `CreationPaneAccessibilityTests`
/// reads the creation pane. The activity bar's panes follow the selection instead (#803).
@MainActor
final class NoProjectsChromeTests: XCTestCase {
  private static let projectControls = ["toolbar.toggleSidebar", "OpenWorkroom", "NewWorkroom"]
  private static let inspectorPanes = [
    "activitySection.details", "activitySection.changes", "activitySection.files",
  ]

  /// Value: protects=the activity bar shows Details, Changes and Files whenever the selection can
  /// be inspected, a terminal with no project included, and only its bottom cluster (appearance,
  /// theme and Settings among it) with nothing selected;
  /// fails_when=the panes key off the project list again, so a window of only terminals can't open
  /// its inspector; why_new=#803 activity bar; seam=ActivityBar hosted over AppStore;
  /// no_claim=the inspector column (`FollowedFolderInspectorUITests`)
  func testTheActivityBarPanesFollowWhatCanBeInspected() throws {
    let projects = ProjectStore()
    let section = TerminalsSection()
    let store = AppStore(projectStore: projects, terminalsSection: section)
    store.inspectorVisibleOverrideForTesting = false
    let nothing = identifiers(rendering: store)
    XCTAssertTrue(nothing.contains("activityBar.settings"), "the chrome rendered")
    // The appearance and theme buttons stay above Settings whatever the selection, so the Theme…
    // command (⇧⌘K) always has its anchor.
    for id in ["activityBar.appearance", "activityBar.theme"] {
      XCTAssertTrue(nothing.contains(id), "\(id) left the rail with nothing selected")
    }
    for id in Self.inspectorPanes {
      XCTAssertFalse(nothing.contains(id), "\(id) shows with nothing selected")
    }

    store.selectedTargetID = try XCTUnwrap(section.addStandalone().sidebarID)
    store.selectionStatusTask?.cancel()
    let terminal = identifiers(rendering: store)
    for id in Self.inspectorPanes {
      XCTAssertTrue(terminal.contains(id), "\(id) is missing for a terminal with no project")
    }
  }

  /// Value: protects=the rail carries Quick Terminal whatever the selection, and Agents only while
  /// its lab is on, selected while its tab shows, and never in the title bar; fails_when=Quick
  /// Terminal leaves the rail, Agents shows with the lab off or in the title bar, or its selected
  /// look doesn't follow the tab; why_new=Agents tops the rail; seam=the chrome hosted over
  /// AppStore, its lab on a throwaway suite; no_claim=what a click does (`AgentsTabUITests`,
  /// `QuickTerminalControllerTests`)
  func testTheRailCarriesQuickTerminalAndAgentsWhileItsLabIsOn() throws {
    let suiteName = "NoProjectsChromeTests.\(UUID().uuidString)"
    let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { suite.removePersistentDomain(forName: suiteName) }
    let lab = AgentsLab(key: Defaults.Key<Bool>("agentsLab", default: false, suite: suite))
    let store = AppStore(projectStore: ProjectStore(), terminalsSection: TerminalsSection())
    store.inspectorVisibleOverrideForTesting = false
    store.agentsLab = lab

    let off = identifiers(rendering: store)
    XCTAssertTrue(off.contains("activityBar.quickTerminal"), "Quick Terminal left the rail")
    XCTAssertFalse(off.contains("activityBar.agents"), "Agents shows with its lab off")

    lab.set(true)
    let on = identifiers(rendering: store)
    XCTAssertTrue(on.contains("activityBar.agents"), "Agents is missing with its lab on")
    XCTAssertFalse(on.contains("toolbar.agents"), "Agents is back in the title bar")
    XCTAssertTrue(on.contains("activityBar.quickTerminal"), "Quick Terminal left the rail")
    XCTAssertFalse(
      identifiers(rendering: store, selectedOnly: true).contains("activityBar.agents"),
      "Agents looks selected with its tab closed")

    store.showAgentsTab()
    XCTAssertTrue(
      identifiers(rendering: store, selectedOnly: true).contains("activityBar.agents"),
      "Agents doesn't look selected while its tab shows")
  }

  /// Value: protects=the divider under Agents shows only between it and the section buttons;
  /// fails_when=it is left orphaned with the lab off or nothing to inspect; why_new=Agents tops the
  /// rail over a divider; seam=ActivityBar.showsAgentsDivider, which the rail's body asks (the
  /// divider is hidden from accessibility, so the hosted tree can't show it); no_claim=its look
  func testTheAgentsDividerShowsOnlyBetweenAgentsAndTheSections() {
    XCTAssertTrue(ActivityBar.showsAgentsDivider(agents: true, sections: true))
    XCTAssertFalse(ActivityBar.showsAgentsDivider(agents: false, sections: true), "lab off")
    XCTAssertFalse(ActivityBar.showsAgentsDivider(agents: true, sections: false), "no sections")
  }

  /// Value: protects=with no projects the title bar's sidebar, Open and New Workroom buttons are
  /// hidden, and come back with a project; fails_when=any of them shows with no projects, or stays
  /// hidden with one; no_claim=the View menu (`ViewMenuShortcutsUITests`) and the sidebar shortcuts
  /// (`SharedPrefDefaultsTests`)
  func testTheProjectControlsShowOnlyWithAProject() throws {
    let store = AppStore()
    store.projectStore.projects = []
    let empty = identifiers(rendering: store)
    XCTAssertTrue(
      empty.contains("activityBar.settings"), "the chrome rendered, and the rail keeps Settings")
    for id in Self.projectControls {
      XCTAssertFalse(empty.contains(id), "\(id) shows with no projects")
    }

    store.projectStore.projects = [
      Project(path: "/private/var/tmp/wr-chrome-project", vcs: "git", workrooms: [])
    ]
    let withProject = identifiers(rendering: store)
    for id in Self.projectControls {
      XCTAssertTrue(withProject.contains(id), "\(id) is missing with a project")
    }
  }

  /// Value: protects=the title bar's empty space takes a terminal let go there with no tabs in it
  /// too, as while they are hidden; fails_when=the empty row has no height, so no drop is in it;
  /// seam=WorkroomTabBar hosted, whose row `ownTerminalDropZones` measures.
  func testTheTabRowKeepsItsHeightWithNoTabs() {
    let store = AppStore()
    store.projectStore.projects = []
    var height: CGFloat = 0
    _ = identifiers(rendering: store) { height = store.workroomTabRun?.bounds.height ?? 0 }
    XCTAssertGreaterThanOrEqual(height, TabStripMetrics.chipHeight)
  }

  /// Every accessibility identifier in the title bar's two halves, the workroom tab bar and the
  /// activity bar, hosted together off screen for `store`; with `selectedOnly`, only those of
  /// selected elements (the `.isSelected` trait `RailTabButton` takes from its selected look).
  /// `rendered` runs while it is still on screen.
  private func identifiers(
    rendering store: AppStore, selectedOnly: Bool = false, rendered: () -> Void = {}
  ) -> Set<String> {
    let root = HStack(spacing: 0) {
      LeadingTitlebarBar()
      WorkroomTabBar(
        openTabs: [], selectedID: nil, onSelect: { _ in }, chipPaneDrag: .constant(nil),
        localize: { _ in nil }, dropTarget: { _ in nil })
      TrailingTitlebarBar()
      ActivityBar()
    }
    .environmentObject(store)
    .environmentObject(Updater())
    .environmentObject(store.runCommand)
    .environmentObject(store.projectStore)
    .environmentObject(store.vcsStatus)
    .environmentObject(store.lifecycle)
    .environmentObject(store.notifications)
    .themeTokensRoot()
    let hosting = NSHostingView(rootView: root)
    hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
    let window = NSWindow(
      contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 400), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false  // ARC owns it; see PaneRenderingTests.host
    window.contentView = hosting
    showTestWindow(window)
    defer { window.close() }

    // SwiftUI builds its accessibility nodes only for an assistive client; this attribute, which
    // VoiceOver sets on an app, asks for them in process.
    Self.setEnhancedUserInterface(true)
    defer { Self.setEnhancedUserInterface(false) }
    var found = Set<String>()
    let deadline = Date().addingTimeInterval(3)
    while !found.contains("activityBar.settings"), Date() < deadline {
      hosting.layoutSubtreeIfNeeded()
      found = Self.identifiers(under: hosting)
      if !found.contains("activityBar.settings") {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
      }
    }
    rendered()
    return selectedOnly ? Self.identifiers(under: hosting, selectedOnly: true) : found
  }

  private static func setEnhancedUserInterface(_ on: Bool) {
    AXUIElementSetAttributeValue(
      AXUIElementCreateApplication(getpid()), "AXEnhancedUserInterface" as CFString,
      on as CFBoolean)
  }

  /// Every identifier at or under `node`. SwiftUI's nodes answer the NSAccessibility methods without
  /// declaring the protocol, hence `AnyObject`. With `selectedOnly`, only selected elements'.
  private static func identifiers(under node: AnyObject, selectedOnly: Bool = false) -> Set<String>
  {
    var found = Set<String>()
    if let id = node.accessibilityIdentifier?(), !id.isEmpty,
      !selectedOnly || node.isAccessibilitySelected?() == true
    {
      found.insert(id)
    }
    for child in node.accessibilityChildren?() ?? [] {
      found.formUnion(identifiers(under: child as AnyObject, selectedOnly: selectedOnly))
    }
    return found
  }
}
