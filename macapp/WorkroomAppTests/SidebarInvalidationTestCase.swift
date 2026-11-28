import AppKit
import DaemonConnection
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// The sidebar's rows are built by adapters behind equality gates, and what changes often (VCS
/// status, selection, the drag, the run, a host's status) is read in leaves of their own. These
/// count, by row, which row bodies a change re-runs: the change a row shows re-runs that row, and
/// one it doesn't show re-runs none.
///
/// Each negative test makes its change twice and measures the second: measured in this harness,
/// the first update of a view type in the process re-runs its body whatever its inputs
/// (`AdapterGateInvalidationTests`).
@MainActor
class SidebarInvalidationTestCase: XCTestCase {
  /// The real sidebar under a holder of the drag state, as `SidebarColumn` holds it.
  struct DragHost: View {
    /// The drag state's binding, as its last pass handed it to the sidebar.
    static var drag: Binding<WorkroomPaneDrag?>?
    /// The binding of state the host reads and the sidebar doesn't, as `RootView` and a column
    /// resize hold theirs.
    static var unrelated: Binding<Int>?
    /// The passes of this body, so a test sees its change re-ran the host.
    static var passes = 0
    static let token = UUID()
    @State private var drag: WorkroomPaneDrag?
    @State private var unrelated = 0

    var body: some View {
      let _ = {
        Self.drag = $drag
        Self.unrelated = $unrelated
        Self.passes += 1
      }()
      // Read, so a write re-runs this body.
      let _ = unrelated
      ProjectSidebar(
        drag: SidebarDragPlumbing(
          token: Self.token, drag: $drag, localize: { _ in nil }, dropTarget: { _ in nil })
      )
      .equatable()
    }
  }

  struct Fixture {
    let store: AppStore
    /// Project A, with one workroom; project B, with none.
    let a: Project
    let b: Project
    /// The tab in A's root.
    let surfaceA: GhosttySurfaceView
    let tabA: TerminalTab.ID
    let window: NSWindow
    let view: NSView
    /// The fixture's folders, removed when it closes.
    let folder: URL

    var rootA: SidebarID { .root(project: a.path) }
    var rootB: SidebarID { .root(project: b.path) }
    /// With `fixture(section: true)`: a standalone terminal's row and a named group's row, each
    /// with one terminal, in the Terminals section.
    var standalone: SidebarID? = nil
    var group: SidebarID? = nil
  }

  /// Real folders, so the targets open terminals and can run a command. With `section`, the
  /// Terminals section lists a standalone terminal and a named group too, each holding one terminal.
  /// The sidebar shows `view`: the Projects view's rows unless a test asks for the Open Tabs view's.
  func fixture(section: Bool = false, view: SidebarView = .projects) throws -> Fixture {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("sidebar-invalidation-\(UUID().uuidString)")
    let paths = ["a", "b", "a/w"].map { root.appendingPathComponent($0).path }
    for path in paths {
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
    let store = AppStore()
    makeInert(store)
    store.projectStore.projects = [
      Project(
        path: paths[0], vcs: "git",
        workrooms: [Workroom(name: "w", path: paths[2], vcsName: "w", warnings: [])]),
      Project(path: paths[1], vcs: "git", workrooms: []),
    ]
    store.collapsedProjects = []
    let a = store.projectStore.projects[0]
    let b = store.projectStore.projects[1]
    let tabA = store.terminals.addTab(for: a.rootTarget)
    let surfaceA = try XCTUnwrap(store.terminals.surface(tabA))
    let tabAID = tabA.id
    _ = store.terminals.addTab(for: b.rootTarget)
    var standalone: SidebarID?
    var group: SidebarID?
    if section {
      store.newStandaloneTerminal()
      standalone = store.selectedTargetID
      group = store.newTerminalGroup(named: "Servers")
      store.selectedTargetID = nil
      store.selectionStatusTask?.cancel()
    }
    store.sidebarView = view

    DragHost.drag = nil
    DragHost.unrelated = nil
    let (window, hosting) = hostInWindow(
      DragHost()
        .environmentObject(store)
        .environmentObject(store.runCommand)
        .environmentObject(store.projectStore)
        .environmentObject(store.vcsStatus)
        .environmentObject(store.lifecycle)
        .environmentObject(store.notifications)
        .environmentObject(store.modals)
        .themeTokensRoot()
        .frame(width: 300, height: 700),
      size: NSSize(width: 300, height: 700))
    return Fixture(
      store: store, a: a, b: b, surfaceA: surfaceA, tabA: tabAID, window: window, view: hosting,
      folder: root, standalone: standalone, group: group)
  }

  /// The surface of the one terminal in `sid`, a Terminals-section row of the fixture.
  func surface(of sid: SidebarID?, _ f: Fixture) throws -> GhosttySurfaceView {
    let target = try XCTUnwrap(sid.flatMap { f.store.target(for: $0) })
    let tab = try XCTUnwrap(f.store.terminals.tabs(for: target).first)
    return try XCTUnwrap(f.store.terminals.surface(tab))
  }

  func close(_ f: Fixture) {
    f.window.close()
    DragHost.drag = nil
    DragHost.unrelated = nil
    try? FileManager.default.removeItem(at: f.folder)
    Task { await f.store.terminals.reapAll() }
  }

  /// Lets SwiftUI run any update the change scheduled.
  func render(_ f: Fixture) async throws { try await render(f.view) }

  /// The native Lists the sidebar hosts now.
  func tables(_ f: Fixture) -> [NSTableView] {
    func tables(_ view: NSView) -> [NSTableView] {
      if let table = view as? NSTableView { return [table] }
      return view.subviews.flatMap { tables($0) }
    }
    return tables(f.view)
  }

  /// The rows of the List the sidebar shows, the Projects view's unless a test switches it (ADR
  /// 0083). The switcher sits above it, not in it, so it isn't counted.
  func listRows(_ f: Fixture) throws -> Int {
    let lists = tables(f)
    XCTAssertEqual(lists.count, 1, "one native List: the view the switcher shows")
    return lists.first?.numberOfRows ?? 0
  }
}
