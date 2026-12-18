import AppKit
import Combine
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
    opener.projectStores = { [] }
    opener.newWindowOpener = { nil }
    opener.thisMac = { thisMac }
    opener.documents = FileDocuments()
    opener.report = { [weak self] _, id, report in self?.reports.append((id, report)) }
    return opener
  }

  private func request(
    _ path: String, id: String = "r1", line: Int? = nil, split: TerminalOpenRequest.Split? = nil,
    wait: Bool = false, newFile: Bool = false, by: UUID?, hostname: String? = "laptop",
    app: String? = nil
  ) -> FileOpenRequest {
    FileOpenRequest(
      request: id, path: path, line: line, column: nil, split: split, wait: wait,
      newFile: newFile, by: by, workroom: workroomID.encoded, hostname: hostname, app: app)
  }

  /// `request` handled, once what it weighs on this Mac is read off the main actor.
  private func handle(_ opener: OpenByPath, _ request: FileOpenRequest) async {
    opener.handle(request, from: .local)
    await opener.resolving?.value
  }

  private func fileTabs(_ holder: Holder) -> [TerminalTab] {
    holder.terminals.tabs(for: target).filter {
      if case .file = $0.content { return true }
      return false
    }
  }

  /// A caller whose pane closed while the disk was read is no caller: the file opens by the owner
  /// rule alone, not beside a pane that is gone.
  func testACallerWhosePaneClosedMeanwhileIsDropped() throws {
    let holder = Holder(target: target)
    let tab = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    let pane = try XCTUnwrap(opener.callerPane(of: caller))
    let opening = OpenByPath.Opening(
      path: "/w/a/x.rb", host: .local, caller: pane, split: nil, focus: false, raise: false,
      newFile: false)
    var click = opening
    click.isClick = true
    XCTAssertNotNil(opening.withoutGoneCaller()?.caller)
    holder.terminals.closeTab(tab.id, for: target)
    XCTAssertNotNil(opening.withoutGoneCaller())
    XCTAssertNil(opening.withoutGoneCaller()?.caller)
    // A ⌘-click means its pane: with the pane gone, it opens nothing.
    XCTAssertNil(click.withoutGoneCaller())
  }

  /// On a host, whose daemon says where the file really is: a link the tree holds opens by its own
  /// name there, one leading out of the tree by where it leads.
  func testOnAHostALinkOpensByTheTreesNameOrWhereItLeads() {
    let host = HostID.remote(UUID())
    let candidates = [OpenByPathOwner.Candidate(id: workroomID, folder: "/w/a", root: nil)]
    func owner(_ path: String, real: String?) -> (TerminalTarget.ID, FileDescriptor)? {
      OpenByPath().owner(
        of: .init(
          path: path, host: host, caller: nil, split: nil, focus: false, raise: false,
          newFile: false, real: real),
        among: candidates, resolved: nil)
    }
    let inside = owner("/w/a/lib/alias.rb", real: "/w/a/lib/user.rb")
    XCTAssertEqual(inside?.0, workroomID)
    XCTAssertEqual(inside?.1.path, "lib/alias.rb")
    XCTAssertEqual(inside?.1.byPath, false)
    let out = owner("/w/a/config/app.yml", real: "/etc/app.yml")
    XCTAssertNil(out, "from no pane, a file in no target opens nowhere")
    // Where it leads is weighed for its owner: a target there owns it, by its name there.
    let elsewhere = TargetID.standalone(UUID())
    let led = OpenByPath().owner(
      of: .init(
        path: "/w/a/config/app.yml", host: host, caller: nil, split: nil, focus: false,
        raise: false, newFile: false, real: "/etc/app.yml"),
      among: candidates + [.init(id: elsewhere, folder: "/etc", root: nil)], resolved: nil)
    XCTAssertEqual(led?.0, elsewhere)
    XCTAssertEqual(led?.1.path, "app.yml")
    // A name in another case is no link: it is the disk's name, one buffer with the tree's.
    XCTAssertEqual(owner("/w/a/lib/User.rb", real: "/w/a/lib/user.rb")?.1.path, "lib/user.rb")
    // A link into a nested target is that target's file.
    let nested = TargetID.workroom(project: "/p", name: "inner")
    let deeper = OpenByPath().owner(
      of: .init(
        path: "/w/a/lib/a.rb", host: host, caller: nil, split: nil, focus: false, raise: false,
        newFile: false, real: "/w/a/inner/lib/a.rb"),
      among: candidates + [.init(id: nested, folder: "/w/a/inner", root: nil)], resolved: nil)
    XCTAssertEqual(deeper?.0, nested)
    XCTAssertEqual(deeper?.1.path, "lib/a.rb")
  }

  func testAnotherMacsOpenDoesNothingHere() async {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    await handle(opener([holder], thisMac: "studio"), request("/w/a/x.rb", by: caller))
    XCTAssertTrue(fileTabs(holder).isEmpty)
    XCTAssertTrue(reports.isEmpty)
  }

  /// With two apps on this Mac (Release beside Nightly), only the one the daemon names acts.
  func testAnotherAppsOpenOnThisMacDoesNothingHere() async {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    opener.thisApp = { "com.example.release" }
    await handle(opener, request("/w/a/x.rb", by: caller, app: "com.example.nightly"))
    XCTAssertTrue(fileTabs(holder).isEmpty)
    XCTAssertTrue(reports.isEmpty)
    await handle(opener, request("/w/a/x.rb", by: caller, app: "com.example.release"))
    XCTAssertEqual(fileTabs(holder).count, 1)
  }

  /// A file in the caller's working tree opens beside its pane, named by its path there, at its
  /// line; asked again, the same tab is focused.
  func testAFileInTheCallersTreeOpensThenIsFocused() async throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    await handle(opener, request("/w/a/lib/x.rb", line: 4, by: caller))
    let tab = try XCTUnwrap(fileTabs(holder).first)
    guard case .file(let file) = tab.content else { return XCTFail("not a file tab") }
    XCTAssertEqual(file.path, "lib/x.rb")
    XCTAssertFalse(file.isPreview)
    XCTAssertEqual(tab.fileReveal?.line, 4)
    XCTAssertEqual(reports.map(\.1), [.opened(workroom: target.sessionWorkroomKey)])

    await handle(opener, request("/w/a/lib/x.rb", id: "r2", by: caller))
    XCTAssertEqual(fileTabs(holder).count, 1)
    XCTAssertEqual(reports.last?.0, "r2")
    XCTAssertEqual(reports.last?.1, .focused(workroom: target.sessionWorkroomKey))
  }

  /// A file outside every working tree opens by its path, in the caller's target.
  func testAFileOutsideEveryTreeOpensByPathInTheCallersTarget() async throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    await handle(opener([holder]), request("/etc/hosts", by: caller))
    guard case .file(let file)? = fileTabs(holder).first?.content else {
      return XCTFail("no file tab")
    }
    XCTAssertTrue(file.byPath)
    XCTAssertEqual(file.absolutePath, "/private/etc/hosts", "named by where it really is")
  }

  /// `--split right` opens beside the caller's pane, in the same split group.
  func testASplitOpensBesideTheCaller() async throws {
    let holder = Holder(target: target)
    let callerTab = holder.terminals.addTab(for: target, sessionID: caller)
    await handle(opener([holder]), request("/w/a/x.rb", split: .right, by: caller))
    let fileTab = try XCTUnwrap(fileTabs(holder).first)
    let groups = holder.terminals.visibleTabIDs(for: target)
    XCTAssertTrue(groups.contains(callerTab.id) && groups.contains(fileTab.id))
  }

  /// From no pane, a path no target holds has nowhere to open.
  func testFromNoPaneAPathInNoTargetFailsAsNoTarget() async {
    let holder = Holder(target: target)
    await handle(opener([holder]), request("/etc/hosts", by: nil))
    XCTAssertTrue(fileTabs(holder).isEmpty)
    guard case .failed(let kind, _)? = reports.first?.1 else { return XCTFail("no failure") }
    XCTAssertEqual(kind, "NoTarget")
  }

  /// From a pane no window here shows, it is NoTarget too, not an internal error.
  func testFromAPaneNotShownHereAPathInNoTargetFailsAsNoTarget() async {
    let holder = Holder(target: target)
    await handle(opener([holder]), request("/etc/hosts", by: UUID()))
    guard case .failed(let kind, _)? = reports.first?.1 else { return XCTFail("no failure") }
    XCTAssertEqual(kind, "NoTarget")
  }

  /// A new file's buffer starts empty and clean, and nothing is written until it is saved.
  func testANewFileStartsAsAnEmptyCleanBuffer() async throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    await handle(opener, request("/w/a/new.md", newFile: true, by: caller))
    guard case .file(let file)? = fileTabs(holder).first?.content else {
      return XCTFail("no file tab")
    }
    let document = try XCTUnwrap(
      opener.documents.existing(FileDocuments.Key(file: file, in: target)))
    XCTAssertTrue(document.isNewFile)
    XCTAssertFalse(opener.documents.isDirty(FileDocuments.Key(file: file, in: target)))
    // Clean, it can still be saved: its save creates the (empty) file, as File ▸ Save offers.
    XCTAssertTrue(document.hasSomethingToSave)
  }

  /// `--wait` is reported closed once no tab shows the file, unsaved here.
  func testAWaitIsReportedClosedOnceNoTabShowsTheFile() async throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    await handle(opener, request("/w/a/x.rb", wait: true, by: caller))
    opener.checkWaits()
    XCTAssertEqual(reports.count, 1, "reported closed while its tab still shows it")
    let tab = try XCTUnwrap(fileTabs(holder).first)
    holder.terminals.closeTab(tab.id, for: target)
    opener.checkWaits()
    XCTAssertEqual(reports.last?.1, .closed(saved: false))
    opener.checkWaits()
    XCTAssertEqual(reports.count, 2, "a wait was reported twice")
  }

  /// A Files rename of the file a `--wait` waits on keeps the wait going at its new path, until
  /// its tab closes (Codex on #945).
  func testAWaitFollowsARenameOfItsFile() async throws {
    let holder = Holder(target: target)
    _ = holder.terminals.addTab(for: target, sessionID: caller)
    let opener = opener([holder])
    await handle(opener, request("/w/a/x.rb", wait: true, by: caller))
    let tab = try XCTUnwrap(fileTabs(holder).first)
    guard case .file(let file) = tab.content else { return XCTFail("not a file tab") }
    let old = FileDocuments.Key(file: file, in: target)
    let new = FileDocuments.Key(directory: old.directory, path: "y.rb", location: old.location)
    holder.terminals.retargetFile(forTab: tab.id, in: target, to: "y.rb")
    opener.moved([(old, new)])
    opener.checkWaits()
    XCTAssertEqual(reports.count, 1, "reported closed though its tab shows it renamed")
    holder.terminals.closeTab(tab.id, for: target)
    opener.checkWaits()
    XCTAssertEqual(reports.last?.1, .closed(saved: false))
  }

  // MARK: A file from another app (#949, ADR 0092)

  /// With no pane calling, a file in no working tree opens by its path in the adopting target,
  /// where it would otherwise open nowhere.
  func testAFileFromAnotherAppOpensInItsAdopter() async throws {
    let holder = Holder(target: target)
    let opener = opener([holder])
    var opening = FilesFromOtherApps.opening(
      "/etc/hosts", adopter: .init(holder: holder, target: target))
    var landed: OpenByPath.Opened?
    opener.open(opening) { landed = $0 }
    await opener.resolving?.value
    XCTAssertEqual(landed?.target.id, target.id)
    guard case .file(let file)? = fileTabs(holder).first?.content else {
      return XCTFail("no file tab")
    }
    XCTAssertTrue(file.byPath)
    XCTAssertFalse(file.isPreview)

    // Without the adopter, as from no pane, it opens nowhere.
    opening.adopter = nil
    var nowhere: OpenByPath.Opened? = landed
    opener.open(opening) { nowhere = $0 }
    await opener.resolving?.value
    XCTAssertNil(nowhere)
  }

  /// With every window closed, the app's own project list still names a file's owner, so it opens
  /// in a new window for its workroom rather than as nobody's (#949).
  func testWithNoWindowTheProjectListStillNamesTheOwner() {
    let projects = ProjectStore()
    projects.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [Workroom(name: "a", path: "/w/a", vcsName: "a", warnings: [])])
    ]
    let opener = opener([])
    opener.projectStores = { [projects] }
    let opening = FilesFromOtherApps.opening("/w/a/lib/x.rb", adopter: nil)
    let candidates = opener.candidates(for: opening)
    XCTAssertTrue(candidates.contains { $0.folder == "/w/a" })
    XCTAssertEqual(
      opener.owner(of: opening, among: candidates, resolved: nil)?.1.path, "lib/x.rb")
  }

  /// The working tree that holds a file owns it, adopter or not: one buffer per file.
  func testAWorkingTreeOwnsAFileBeforeTheAdopter() {
    let adopting = TerminalTarget(
      id: .standalone(UUID()), title: "Terminal", path: "/Users/me", isMissing: false)
    let holder = Holder(target: adopting)
    let opening = FilesFromOtherApps.opening(
      "/w/a/lib/x.rb", adopter: .init(holder: holder, target: adopting))
    let opener = opener([])
    let candidates = opener.candidates(for: opening)
    XCTAssertEqual(candidates.map(\.id), [adopting.id], "the adopter's target is weighed")
    let owner = opener.owner(
      of: opening,
      among: candidates + [.init(id: workroomID, folder: "/w/a", root: nil)], resolved: nil)
    XCTAssertEqual(owner?.0, workroomID)
    XCTAssertEqual(owner?.1.path, "lib/x.rb")
  }

  // MARK: A terminal from another app

  private func scratchFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: folder) }
    let path = try XCTUnwrap(OpenByPath.Resolved.realPath(folder.path))
    return URL(fileURLWithPath: path, isDirectory: true)
  }

  /// Visible to `isShowingTarget`, but never key or registered with the app's window registry.
  private func terminalWindow(_ projects: ProjectStore, showing sid: SidebarID? = nil) -> AppStore {
    let store = AppStore(projectStore: projects)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    addTeardownBlock { @MainActor in window.close() }
    store.hostWindow = window
    store.selectedTargetID = sid
    showTestWindow(window)
    return store
  }

  private func destination(_ directory: String, using opener: OpenByPath) async throws
    -> Result<(AppStore, TerminalTarget), OpenByPath.Failure>
  {
    let finished = expectation(description: "terminal destination for \(directory)")
    var result: Result<(AppStore, TerminalTarget), OpenByPath.Failure>?
    opener.localTerminalDestination(for: directory) {
      result = $0
      finished.fulfill()
    }
    await fulfillment(of: [finished], timeout: 5)
    return try XCTUnwrap(result)
  }

  /// The project was added through a symlink. The incoming directory is already resolved.
  func testLocalTerminalFindsTheExactRootAndDeepestWorkroomInTheirWindows() async throws {
    let base = try scratchFolder()
    let tree = base.appendingPathComponent("tree")
    let link = base.appendingPathComponent("link")
    try FileManager.default.createDirectory(
      at: tree.appendingPathComponent("inner/src"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tree)
    let projects = ProjectStore()
    projects.projects = [
      Project(
        path: link.path, vcs: "git",
        workrooms: [
          Workroom(name: "inner", path: "\(link.path)/inner", vcsName: "inner", warnings: [])
        ])
    ]
    let root = terminalWindow(projects, showing: .root(project: link.path))
    let inner = terminalWindow(projects, showing: .workroom(project: link.path, name: "inner"))
    let opener = opener([])
    opener.holders = { [inner, root] }

    let (window, target) = try await destination(tree.path, using: opener).get()
    XCTAssertTrue(window === root)
    XCTAssertEqual(target.id, .root(project: link.path))
    for path in ["\(tree.path)/inner", "\(tree.path)/inner/src"] {
      let (window, target) = try await destination(path, using: opener).get()
      XCTAssertTrue(window === inner)
      XCTAssertEqual(target.id, .workroom(project: link.path, name: "inner"))
    }
    XCTAssertTrue(root.terminals.activeTargetIDs.isEmpty)
    XCTAssertTrue(inner.terminals.activeTargetIDs.isEmpty)
  }

  /// Neither a common prefix nor an unreachable host's identical path gives a local folder an owner.
  func testLocalTerminalRejectsAPrefixCollisionAndAnUnavailableRemoteAlias() async throws {
    let base = try scratchFolder()
    for folder in ["tree", "tree-other", "remote"] {
      try FileManager.default.createDirectory(
        at: base.appendingPathComponent(folder), withIntermediateDirectories: false)
    }
    let remote = Workroom(
      name: "r", path: "\(base.path)/remote", vcsName: "r", warnings: [],
      host: HostDescriptor(provisioner: "another.build", id: UUID()))
    let project = Project(path: "\(base.path)/tree", vcs: "git", workrooms: [remote])
    let projects = ProjectStore()
    projects.projects = [project]
    let window = terminalWindow(projects, showing: .root(project: project.path))
    let opener = opener([])
    opener.holders = { [window] }
    for path in ["\(base.path)/tree-other", remote.path] {
      guard case .failure(.noOwner) = try await destination(path, using: opener) else {
        return XCTFail("the selected project or a remote workroom claimed \(path)")
      }
    }
  }

  func testLocalTerminalWithNoOpenWindowUsesTheProjectListAndOneNewWindow() async throws {
    let tree = try scratchFolder()
    let projects = ProjectStore()
    projects.projects = [Project(path: tree.path, vcs: "git", workrooms: [])]
    let opener = opener([])
    opener.projectStores = { [projects] }
    guard case .failure(.nowhereToShow) = try await destination(tree.path, using: opener) else {
      return XCTFail("an owner that cannot be shown must not fall back to a standalone")
    }

    let changes = PassthroughSubject<Void, Never>()
    var windows: [AppStore] = []
    opener.holders = { windows }
    opener.windowsChanged = { changes.eraseToAnyPublisher() }
    opener.newWindowOpener = {
      { _ in
        windows.append(self.terminalWindow(projects))
        changes.send()
      }
    }
    let (window, target) = try await destination(tree.path, using: opener).get()
    XCTAssertEqual(windows.count, 1)
    XCTAssertTrue(window === windows.first)
    XCTAssertEqual(target.id, .root(project: tree.path))
    XCTAssertTrue(window.terminals.activeTargetIDs.isEmpty)
  }
}
