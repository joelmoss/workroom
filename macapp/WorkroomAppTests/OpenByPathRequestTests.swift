import AppKit
import DaemonConnection
import WorkroomDomain
import XCTest

@testable import Workroom

/// What the app does with a `workroom open` (#906): only the Mac the daemon named acts; the file
/// opens beside the caller's pane when the caller's target owns it, as a tab or a split; the app
/// reports opened, focused or why not; and a `--wait` is reported closed, with whether the file
/// was saved, once no tab shows its buffer.
@MainActor
final class OpenByPathRequestTests: XCTestCase {
  private let caller = UUID(uuidString: "5A1E0F7E-0D6C-4C9F-9C3E-2B7F1D0A8E11")!
  private let workroomID = TargetID.workroom(project: "/p", name: "a")

  private var target: TerminalTarget {
    TerminalTarget(id: workroomID, title: "a", path: "/w/a", isMissing: false)
  }

  /// A holder of tabs showing `target`.
  private final class Holder: TerminalRequestHolder {
    let terminals: TerminalPanes
    let target: TerminalTarget
    var isKeyHolder = true

    init(target: TerminalTarget) {
      self.target = target
      terminals = TerminalPanes()
      terminals.makeView = { _, cwd, command in
        GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
      }
      terminals.recordUnrecognizedTool = { _ in }
      terminals.recency = SwitcherRecency()
    }

    func terminalTarget(forID targetID: TerminalTarget.ID) -> TerminalTarget? {
      targetID == target.id ? target : nil
    }
    func isShowingTarget(_ targetID: TerminalTarget.ID) -> Bool { targetID == target.id }
    func showRequestedSession(
      _ session: UUID, label: String?, caller: TerminalTab.ID, in target: TerminalTarget,
      split edge: PaneEdge?, unplaced: @escaping () -> Void
    ) {}
    func closeRequestedTab(_ tabID: TerminalTab.ID, in target: TerminalTarget) {}
  }

  private var reports: [(String, FileOpenReport)] = []

  private func opener(_ holders: [Holder], thisMac: String = "laptop") -> OpenByPath {
    let opener = OpenByPath()
    opener.holders = { holders }
    opener.thisMac = { thisMac }
    opener.documents = FileDocuments()
    opener.report = { [weak self] _, id, report in self?.reports.append((id, report)) }
    return opener
  }

  private func request(
    _ path: String, id: String = "r1", line: Int? = nil, split: TerminalOpenRequest.Split? = nil,
    wait: Bool = false, newFile: Bool = false, by: UUID?, hostname: String? = "laptop"
  ) -> FileOpenRequest {
    FileOpenRequest(
      request: id, path: path, line: line, column: nil, split: split, wait: wait,
      newFile: newFile, by: by, workroom: workroomID.encoded, hostname: hostname)
  }

  private func fileTabs(_ holder: Holder) -> [TerminalTab] {
    holder.terminals.tabs(for: target).filter {
      if case .file = $0.content { return true }
      return false
    }
  }

  func testAnotherMacsOpenDoesNothingHere() {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    opener([holder], thisMac: "studio").handle(request("/w/a/x.rb", by: caller), from: .local)
    XCTAssertTrue(fileTabs(holder).isEmpty)
    XCTAssertTrue(reports.isEmpty)
  }

  /// A file in the caller's working tree opens beside its pane, named by its path there, at its
  /// line; asked again, the same tab is focused.
  func testAFileInTheCallersTreeOpensThenIsFocused() throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    opener.handle(request("/w/a/lib/x.rb", line: 4, by: caller), from: .local)
    let tab = try XCTUnwrap(fileTabs(holder).first)
    guard case .file(let file) = tab.content else { return XCTFail("not a file tab") }
    XCTAssertEqual(file.path, "lib/x.rb")
    XCTAssertFalse(file.isPreview)
    XCTAssertEqual(tab.fileReveal?.line, 4)
    XCTAssertEqual(reports.map(\.1), [.opened(workroom: target.sessionWorkroomKey)])

    opener.handle(request("/w/a/lib/x.rb", id: "r2", by: caller), from: .local)
    XCTAssertEqual(fileTabs(holder).count, 1)
    XCTAssertEqual(reports.last?.0, "r2")
    XCTAssertEqual(reports.last?.1, .focused(workroom: target.sessionWorkroomKey))
  }

  /// A file outside every working tree opens by its path, in the caller's target.
  func testAFileOutsideEveryTreeOpensByPathInTheCallersTarget() throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    opener([holder]).handle(request("/etc/hosts", by: caller), from: .local)
    guard case .file(let file)? = fileTabs(holder).first?.content else {
      return XCTFail("no file tab")
    }
    XCTAssertTrue(file.byPath)
    XCTAssertEqual(file.absolutePath, "/etc/hosts")
  }

  /// `--split right` opens beside the caller's pane, in the same split group.
  func testASplitOpensBesideTheCaller() throws {
    let holder = Holder(target: target)
    let callerTab = holder.terminals.addTab(for: target, sessionID: caller)
    opener([holder]).handle(request("/w/a/x.rb", split: .right, by: caller), from: .local)
    let fileTab = try XCTUnwrap(fileTabs(holder).first)
    let groups = holder.terminals.visibleTabIDs(for: target)
    XCTAssertTrue(groups.contains(callerTab.id) && groups.contains(fileTab.id))
  }

  /// From no pane, a path no target holds has nowhere to open.
  func testFromNoPaneAPathInNoTargetFailsAsNoTarget() {
    let holder = Holder(target: target)
    opener([holder]).handle(request("/etc/hosts", by: nil), from: .local)
    XCTAssertTrue(fileTabs(holder).isEmpty)
    guard case .failed(let kind, _)? = reports.first?.1 else { return XCTFail("no failure") }
    XCTAssertEqual(kind, "NoTarget")
  }

  /// A new file's buffer starts empty and clean, and nothing is written until it is saved.
  func testANewFileStartsAsAnEmptyCleanBuffer() throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    opener.handle(request("/w/a/new.md", newFile: true, by: caller), from: .local)
    guard case .file(let file)? = fileTabs(holder).first?.content else {
      return XCTFail("no file tab")
    }
    let document = try XCTUnwrap(
      opener.documents.existing(FileDocuments.Key(file: file, in: target)))
    XCTAssertTrue(document.isNewFile)
    XCTAssertFalse(opener.documents.isDirty(FileDocuments.Key(file: file, in: target)))
  }

  /// `--wait` is reported closed once no tab shows the file, unsaved here.
  func testAWaitIsReportedClosedOnceNoTabShowsTheFile() throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    opener.handle(request("/w/a/x.rb", wait: true, by: caller), from: .local)
    opener.checkWaits()
    XCTAssertEqual(reports.count, 1, "reported closed while its tab still shows it")
    let tab = try XCTUnwrap(fileTabs(holder).first)
    holder.terminals.closeTab(tab.id, for: target)
    opener.checkWaits()
    XCTAssertEqual(reports.last?.1, .closed(saved: false))
    opener.checkWaits()
    XCTAssertEqual(reports.count, 2, "a wait was reported twice")
  }
}
