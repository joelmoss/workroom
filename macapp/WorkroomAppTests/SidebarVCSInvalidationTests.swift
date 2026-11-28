import AppKit
import DaemonConnection
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// What a VCS change re-runs, and what a row shows of a folder going, a rename or a failed creation,
/// on `SidebarInvalidationTestCase`'s scaffold.
@MainActor
final class SidebarVCSInvalidationTests: SidebarInvalidationTestCase {
  // MARK: VCS

  func testAVCSChangeReRunsNoRow() async throws {
    let f = try fixture()
    defer { close(f) }
    f.store.vcsStatus.workroomStatuses[f.rootA] = WorkroomStatus(dirty: false)
    try await render(f)
    f.store.vcsStatus.mergeLocalStatus(WorkroomStatus(dirty: true), into: f.rootA)
    try await render(f)

    SidebarRowPasses.reset()
    f.store.vcsStatus.mergeLocalStatus(WorkroomStatus(dirty: false), into: f.rootA)
    try await render(f)

    XCTAssertEqual(f.store.vcsStatus.workroomStatuses[f.rootA]?.dirty, false, "the change landed")
    XCTAssertEqual(SidebarRowPasses.total, 0, "a VCS change must re-run no row")
  }

  /// A root's branch resolving repaints its label, tooltip and spoken label, which read it
  /// themselves, and re-runs no row.
  func testARootBranchResolvingReRunsNoRow() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    f.store.vcsStatus.rootRefs[f.b.id] = RootRef(branch: "main", kind: .branch)
    try await render(f)

    SidebarRowPasses.reset()
    f.store.vcsStatus.rootRefs[f.a.id] = RootRef(branch: "feature", kind: .branch)
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.total, 0, "a root's branch resolving must re-run no row")
    XCTAssertGreaterThan(SidebarRowPasses.rootLabel, 0, "the root's label reads it, so it re-runs")
  }

  // MARK: What a row shows (positives)

  // Each makes the change a row shows twice and measures the second, as the negatives do, so a gate
  // that drops a field from its `==` fails here rather than passing on a first update.

  /// The filesystem can't be observed, so a project's folder going shows on its root row when the
  /// app next reloads its list, which republishes it unchanged; and its coming back the same way.
  func testARootFolderGoingShowsOnItsRowAtTheNextReload() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    XCTAssertEqual(SidebarRowPasses.folderMissing[f.rootA], false)

    try FileManager.default.removeItem(atPath: f.a.path)
    f.store.projectStore.projects = f.store.projectStore.projects
    try await render(f)
    XCTAssertEqual(
      SidebarRowPasses.folderMissing[f.rootA], true, "A's root row shows its folder gone")

    SidebarRowPasses.reset()
    try FileManager.default.createDirectory(atPath: f.a.path, withIntermediateDirectories: true)
    f.store.projectStore.projects = f.store.projectStore.projects
    try await render(f)

    XCTAssertEqual(
      SidebarRowPasses.folderMissing[f.rootA], false, "A's root row shows its folder back")
    XCTAssertNil(SidebarRowPasses.byRow[f.rootB], "B's folder never went")
  }

  /// A root's metadata watcher firing re-checks that root alone, so its folder going shows on its
  /// row before the next reload, and no other row re-runs.
  func testARootFolderGoingShowsOnItsRowWhenItsWatcherFires() async throws {
    let f = try fixture()
    defer { close(f) }
    try await render(f)
    try FileManager.default.removeItem(atPath: f.a.path)
    f.store.projectStore.recheckMissingRoot(projectID: f.a.id)
    try await render(f)
    XCTAssertEqual(
      SidebarRowPasses.folderMissing[f.rootA], true, "A's root row shows its folder gone")

    SidebarRowPasses.reset()
    try FileManager.default.createDirectory(atPath: f.a.path, withIntermediateDirectories: true)
    try FileManager.default.removeItem(atPath: f.b.path)
    f.store.projectStore.recheckMissingRoot(projectID: f.a.id)
    try await render(f)

    XCTAssertEqual(
      SidebarRowPasses.folderMissing[f.rootA], false, "A's root row shows its folder back")
    XCTAssertNil(SidebarRowPasses.byRow[f.rootB], "only A's root was re-checked")
    XCTAssertFalse(f.store.projectStore.missingRoots.contains(f.b.id))
  }

  /// A workroom's folder going reaches its row as the list's `DirectoryMissing` warning.
  func testAWorkroomFolderGoingShowsOnItsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    let wid = SidebarID.workroom(project: f.a.path, name: "w")
    let workroom = try XCTUnwrap(f.a.workrooms.first)
    let gone = Warning(
      kind: "DirectoryMissing", message: "directory not found", path: workroom.path, vcs: nil)
    func publish(warnings: [Warning]) {
      f.store.projectStore.projects[0] = Project(
        path: f.a.path, vcs: f.a.vcs,
        workrooms: [
          Workroom(
            name: workroom.name, path: workroom.path, vcsName: workroom.vcsName,
            warnings: warnings)
        ])
    }
    try await render(f)
    publish(warnings: [gone])
    try await render(f)
    publish(warnings: [])
    try await render(f)
    XCTAssertEqual(SidebarRowPasses.folderMissing[wid], false)

    SidebarRowPasses.reset()
    publish(warnings: [gone])
    try await render(f)

    XCTAssertEqual(SidebarRowPasses.folderMissing[wid], true, "the row shows its folder gone")
  }

  /// A workroom's label and name are on its row.
  func testALabelAndARenameReRunTheWorkroomsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    let workroom = try XCTUnwrap(f.a.workrooms.first)
    func publish(name: String, label: String?) {
      f.store.projectStore.projects[0] = Project(
        path: f.a.path, vcs: f.a.vcs,
        workrooms: [
          Workroom(
            name: name, path: workroom.path, vcsName: workroom.vcsName, warnings: [],
            label: label)
        ])
    }
    let wid = SidebarID.workroom(project: f.a.path, name: "w")
    try await render(f)
    publish(name: "w", label: "One")
    try await render(f)

    SidebarRowPasses.reset()
    publish(name: "w", label: "Two")
    try await render(f)
    XCTAssertEqual(SidebarRowPasses.workroomTitles[wid], "Two", "the row shows its new label")

    SidebarRowPasses.reset()
    publish(name: "w2", label: nil)
    try await render(f)
    let renamed = SidebarID.workroom(project: f.a.path, name: "w2")
    XCTAssertEqual(SidebarRowPasses.workroomTitles[renamed], "w2", "the row shows its new name")
  }

  /// A create's failure shows on its workroom's row, in the step circle that observes its run.
  func testACreationFailingShowsOnItsWorkroomsRow() async throws {
    let f = try fixture()
    defer { close(f) }
    let lifecycle = f.store.lifecycle
    let wid = TargetID.workroom(project: f.a.path, name: "w")
    func attach() -> CreationRun {
      let run = CreationRun(project: f.a, kind: nil, splitAnchor: nil, previousSelection: nil)
      lifecycle.creationRuns[run.id] = run
      lifecycle.creationRunForTarget[wid] = run.id
      return run
    }
    defer {
      lifecycle.creationRunForTarget[wid] = nil
      lifecycle.creationRuns = [:]
    }
    try await render(f)
    let first = attach()
    try await render(f)
    first.fail(.failedBeforeWorkroom(message: "first"))
    try await render(f)
    let second = attach()
    try await render(f)
    XCTAssertEqual(SidebarRowPasses.createSteps[second.id], "progress")

    SidebarRowPasses.reset()
    second.fail(.failedBeforeWorkroom(message: "second"))
    try await render(f)

    XCTAssertEqual(
      SidebarRowPasses.createSteps[second.id], "failed", "the row shows its create failed")
  }
}
