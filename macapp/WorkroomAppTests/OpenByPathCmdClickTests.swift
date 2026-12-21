import XCTest

@testable import Workroom

/// ⌘-clicking a path in a pane on this Mac (#906): a file opens in a normal file tab at its
/// position, never in an editor; one a file tab can't show opens in its default app; a folder in
/// the pane's working tree is revealed in Files, any other in Finder; nothing there does nothing.
@MainActor
final class OpenByPathCmdClickTests: XCTestCase {
  private var root: URL!
  private var target: TerminalTarget!
  private var panes: TerminalPanes!
  private var view: GhosttySurfaceView!
  private var defaultApp: [String] = []
  private var finder: [String] = []
  private var savedHolders: (() -> [any TerminalRequestHolder])!

  override func setUp() async throws {
    let fm = FileManager.default
    root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try fm.createDirectory(
      at: root.appendingPathComponent("lib"), withIntermediateDirectories: true)
    try Data("one\ntwo\nthree\n".utf8).write(to: root.appendingPathComponent("lib/user.rb"))
    try Data([0x00, 0x01, 0x02]).write(to: root.appendingPathComponent("logo.png"))
    target = TerminalTarget(
      id: .workroom(project: "/p", name: "local"), title: "local", path: root.path,
      isMissing: false)
    panes = TerminalPanes()
    panes.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    panes.recordUnrecognizedTool = { _ in }
    let tab = panes.addTab(for: target)
    view = try XCTUnwrap(panes.view(forTab: tab.id, inTarget: target.id))

    let opener = OpenByPath.shared
    savedHolders = opener.holders
    opener.holders = { [] }
    opener.openInDefaultApp = { [weak self] in self?.defaultApp.append($0.path) }
    opener.revealInFinder = { [weak self] in self?.finder.append($0.path) }
  }

  override func tearDown() async throws {
    let opener = OpenByPath.shared
    opener.holders = savedHolders
    opener.openInDefaultApp = { NSWorkspace.shared.open($0) }
    opener.revealInFinder = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    try? FileManager.default.removeItem(at: root)
  }

  /// ⌘-clicks `words`, then waits for the click, whose file is told off the main actor.
  private func click(_ words: [String]) async {
    let before = OpenByPath.shared.localClick
    view.onEvent?(.cmdClickFile(words, cwd: view.lastKnownCwd))
    if let task = OpenByPath.shared.localClick, task != before { await task.value }
    await OpenByPath.shared.resolving?.value
  }

  private var fileTabs: [TerminalTab] {
    panes.tabs(for: target).filter {
      if case .file = $0.content { return true }
      return false
    }
  }

  func testAFileOpensInANormalTabAtItsPosition() async throws {
    await click(["lib/user.rb:2:3"])
    let tab = try XCTUnwrap(fileTabs.first)
    guard case .file(let file) = tab.content else { return XCTFail("not a file tab") }
    XCTAssertEqual(file.path, "lib/user.rb")
    XCTAssertFalse(file.isPreview, "a ⌘-clicked file opened as a preview")
    XCTAssertFalse(file.byPath)
    XCTAssertEqual(tab.fileReveal?.line, 2)
    XCTAssertEqual(tab.fileReveal?.column, 3)
    XCTAssertEqual(defaultApp, [])
  }

  func testProgramLinksUseTheLaunchFolderUntilTheShellReportsAnother() async throws {
    let root = try XCTUnwrap(self.root)
    let folder = root.appendingPathComponent("lib")
    func focusedPath() -> String? {
      guard case .file(let file)? = panes.focusedTab(for: target)?.content else { return nil }
      return file.path
    }
    let tab = panes.addRunTab(for: target, command: "./tool", cwd: folder.path)
    view = try XCTUnwrap(panes.surface(tab))
    XCTAssertEqual(view.resolveCmdHoverFile?("user.rb"), true)
    XCTAssertEqual(view.resolveCmdHoverFile?("logo.png"), false)

    // Both folders have a report. A relative link must not open the project's copy.
    for directory in [folder, root] {
      try Data("report\n".utf8).write(to: directory.appendingPathComponent("report.txt"))
    }
    await click(["report.txt:2"])
    XCTAssertEqual(focusedPath(), "lib/report.txt")

    let link = try XCTUnwrap(URL(string: "user.rb"))
    XCTAssertEqual(view.onOpenURL?(link), true)
    await OpenByPath.shared.localClick?.value
    await OpenByPath.shared.resolving?.value
    XCTAssertEqual(focusedPath(), "lib/user.rb")

    view.handlePwd(root.path)
    XCTAssertEqual(view.resolveCmdHoverFile?("user.rb"), false)
    await click(["report.txt"])
    XCTAssertEqual(focusedPath(), "report.txt")
  }

  /// A second click on the same file focuses its tab rather than opening another.
  func testASecondClickFocusesTheSameTab() async {
    await click(["lib/user.rb"])
    await click(["lib/user.rb:3"])
    XCTAssertEqual(fileTabs.count, 1)
    XCTAssertEqual(fileTabs.first?.fileReveal?.line, 3)
  }

  func testAFileATabCantShowOpensInItsDefaultApp() async {
    await click(["logo.png"])
    XCTAssertEqual(fileTabs.count, 0)
    XCTAssertEqual(defaultApp, [root.appendingPathComponent("logo.png").path])
  }

  /// An image file a tab can show (#1017) opens in a file tab, not its default app, even when
  /// reached through a link; one over the size limit still goes to its default app.
  func testAnImageOpensInAFileTab() async throws {
    try FileDocumentImageTests.png(width: 4, height: 4)
      .write(to: root.appendingPathComponent("shot.png"))
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("alias.png"),
      withDestinationURL: root.appendingPathComponent("shot.png"))
    let huge = root.appendingPathComponent("huge.png")
    var big = FileDocumentImageTests.png(width: 4, height: 4)
    big.append(Data(count: FileContentLoader.maxBytes))
    try big.write(to: huge)
    await click(["shot.png"])
    await click(["alias.png"])
    await click(["huge.png"])
    XCTAssertFalse(fileTabs.isEmpty)
    XCTAssertEqual(defaultApp, [huge.path])
    XCTAssertTrue(fileTabs.contains { $0.filePath == "shot.png" })
    XCTAssertTrue(fileTabs.contains { $0.filePath == "alias.png" })
  }

  private func finderAlias(_ name: String, to path: String) throws {
    let bookmark = try root.appendingPathComponent(path).bookmarkData(
      options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
    try URL.writeBookmarkData(bookmark, to: root.appendingPathComponent(name))
  }

  func testFinderAliasesOpenTheInspectedTargetAndKeepThePosition() async throws {
    try FileDocumentImageTests.png(width: 4, height: 3)
      .write(to: root.appendingPathComponent("shot.png"))
    try finderAlias("picture", to: "shot.png")
    try finderAlias("source", to: "lib/user.rb")
    await click(["picture"])
    XCTAssertEqual(fileTabs.first?.filePath, "shot.png")
    await click(["source:2:3"])
    let source = try XCTUnwrap(fileTabs.first { $0.filePath == "lib/user.rb" })
    XCTAssertEqual(source.fileReveal?.line, 2)
    XCTAssertEqual(source.fileReveal?.column, 3)
    XCTAssertEqual(defaultApp, [])
    XCTAssertEqual(finder, [])
  }

  func testAnAliasToAnUnshowableImageUsesItsTargetsApp() async throws {
    try finderAlias("image", to: "logo.png")
    await click(["image"])
    XCTAssertTrue(fileTabs.isEmpty)
    XCTAssertEqual(defaultApp, [root.appendingPathComponent("logo.png").path])
    XCTAssertEqual(finder, [])
  }

  func testAnInertLookingFinderAliasCannotLaunchAScript() async throws {
    try Data([0]).write(to: root.appendingPathComponent("run.command"))
    try finderAlias("picture.png", to: "run.command")
    await click(["picture.png"])
    XCTAssertTrue(fileTabs.isEmpty)
    XCTAssertEqual(defaultApp, [])
    XCTAssertEqual(finder, [root.appendingPathComponent("picture.png").path])
  }

  /// What a terminal printed is never run: an executable or a file whose app runs it is shown in
  /// Finder instead of opened.
  func testAFileThatWouldRunCodeShowsInFinder() async throws {
    let script = root.appendingPathComponent("run.command")
    try Data([0x00]).write(to: script)
    let binary = root.appendingPathComponent("tool")
    try Data([0xCF, 0xFA, 0xED, 0xFE, 0x00]).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    await click(["run.command"])
    await click(["tool"])
    XCTAssertEqual(defaultApp, [])
    XCTAssertEqual(finder, [script.path, binary.path])
  }

  /// A link with an inert name that leads to a script is judged by what it leads to.
  func testALinkIsJudgedByWhatItLeadsTo() async throws {
    let script = root.appendingPathComponent("run.command")
    try Data([0x00]).write(to: script)
    let link = root.appendingPathComponent("logo2.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: script)
    XCTAssertNil(LocalFiles.inertFile(link))
    XCTAssertTrue(LocalFiles.runsCode(link))
    await click(["logo2.png"])
    XCTAssertEqual(defaultApp, [])
    XCTAssertEqual(finder, [link.path])
    // An image is inert; a package and an unknown binary are not.
    XCTAssertEqual(
      LocalFiles.inertFile(root.appendingPathComponent("logo.png"))?.path,
      root.appendingPathComponent("logo.png").path)
    let pkg = root.appendingPathComponent("a.pkg")
    try Data([0x00]).write(to: pkg)
    XCTAssertTrue(LocalFiles.runsCode(pkg))
    let blob = root.appendingPathComponent("data.bin")
    try Data([0x00]).write(to: blob)
    XCTAssertNil(LocalFiles.inertFile(blob))
    XCTAssertFalse(LocalFiles.runsCode(blob))
  }

  /// A file outside every working tree opens by its path, in the pane's target.
  func testAFileOutsideTheTreeOpensByItsPath() async throws {
    let outside = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString).txt").resolvingSymlinksInPath()
    try Data("x\n".utf8).write(to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    await click([outside.path])
    guard case .file(let file)? = fileTabs.first?.content else { return XCTFail("no file tab") }
    XCTAssertTrue(file.byPath)
    XCTAssertEqual(file.absolutePath, Self.real(outside.path))
  }

  /// A folder outside the working tree shows in Finder; nothing there does nothing.
  func testAFolderOutsideTheTreeShowsInFinderAndNothingDoesNothing() async {
    let parent = root.deletingLastPathComponent().path
    await click([parent])
    XCTAssertEqual(finder, [parent])
    await click(["lib/nowhere.rb"])
    XCTAssertEqual(fileTabs.count, 0)
    XCTAssertEqual(defaultApp, [])
  }

  /// Ownership weighs where things really are: a project added by a path through a link owns the
  /// files under where it leads, and a link in a tree that leads out of it opens by where it
  /// leads, which a file tab (reading within its root) can read.
  func testOwnershipWeighsRealPaths() throws {
    let fm = FileManager.default
    let alias = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try fm.createSymbolicLink(at: alias, withDestinationURL: root)
    let outside = root.deletingLastPathComponent().appendingPathComponent(
      "\(UUID().uuidString).yml")
    try Data("x: 1\n".utf8).write(to: outside)
    defer {
      try? fm.removeItem(at: alias)
      try? fm.removeItem(at: outside)
    }
    let link = root.appendingPathComponent("lib/app.yml")
    try fm.createSymbolicLink(at: link, withDestinationURL: outside)
    let candidates = [OpenByPathOwner.Candidate(id: target.id, folder: alias.path, root: nil)]
    let owner = { (path: String) in
      OpenByPath.shared.owner(
        of: .init(
          path: path, host: .local, caller: nil, split: nil, focus: false, raise: false,
          newFile: false),
        among: candidates,
        resolved: {
          var read = OpenByPath.Resolved.read(path: path)
          read.folders = [alias.path: Self.real(alias.path) ?? alias.path]
          return read
        }())
    }
    let user = try XCTUnwrap(owner(root.appendingPathComponent("lib/user.rb").path))
    XCTAssertEqual(user.0, target.id)
    XCTAssertEqual(user.1.path, "lib/user.rb")
    XCTAssertFalse(user.1.byPath)
    // Unowned and from no pane: nowhere, rather than a tab that can't read its file.
    XCTAssertNil(owner(link.path))
    let read = OpenByPath.Resolved.read(path: link.path)
    XCTAssertEqual(read.real, Self.real(outside.path))
    // A link that stays in the tree is the tree's own file, by the name the Files tree gives it.
    let inner = root.appendingPathComponent("lib/alias.rb")
    try fm.createSymbolicLink(
      at: inner, withDestinationURL: root.appendingPathComponent("lib/user.rb"))
    let aliased = try XCTUnwrap(owner(inner.path))
    XCTAssertEqual(aliased.0, target.id)
    XCTAssertEqual(aliased.1.path, "lib/alias.rb")
    XCTAssertFalse(aliased.1.byPath)
  }

  /// One file reached two ways (`/var/…` and `/private/var/…`) is one tab, as `workroom open`,
  /// whose daemon sends the real path, would find it.
  func testAFileReachedTwoWaysIsOneTab() async throws {
    let outside = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString).txt")
    try Data("x\n".utf8).write(to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    let real = try XCTUnwrap(Self.real(outside.path))
    XCTAssertNotEqual(outside.path, real, "the temporary folder is reached through a link")
    await click([outside.path])
    await click([real])
    XCTAssertEqual(fileTabs.count, 1)
  }

  /// `path` with every link followed, as the disk has it (`/var` is `/private/var`).
  private static func real(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  /// ⌘-clicking a link in the tree that leads out of it opens the file it leads to, by its path.
  func testAClickedLinkOutOfTheTreeOpensWhereItLeads() async throws {
    let outside = root.deletingLastPathComponent().appendingPathComponent(
      "\(UUID().uuidString).yml")
    try Data("x: 1\n".utf8).write(to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("lib/app.yml"), withDestinationURL: outside)
    await click(["lib/app.yml:1"])
    guard case .file(let file)? = fileTabs.first?.content else { return XCTFail("no file tab") }
    XCTAssertTrue(file.byPath)
    XCTAssertEqual(file.absolutePath, Self.real(outside.path))
  }

  /// A `..` after a link is resolved on the disk, as the shell that printed it would read it:
  /// `lib/linked/../note.txt` is the note beside where `linked` leads, not `lib/note.txt`.
  func testADotDotAfterALinkIsResolvedOnTheDisk() async throws {
    let fm = FileManager.default
    let elsewhere = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(
      at: elsewhere.appendingPathComponent("sub"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: elsewhere) }
    try Data("there\n".utf8).write(to: elsewhere.appendingPathComponent("note.txt"))
    try Data("here\n".utf8).write(to: root.appendingPathComponent("lib/note.txt"))
    try fm.createSymbolicLink(
      at: root.appendingPathComponent("lib/linked"),
      withDestinationURL: elsewhere.appendingPathComponent("sub"))
    await click([root.path + "/lib/linked/../note.txt"])
    guard case .file(let file)? = fileTabs.first?.content else { return XCTFail("no file tab") }
    XCTAssertTrue(file.byPath)
    XCTAssertEqual(file.absolutePath, Self.real(elsewhere.appendingPathComponent("note.txt").path))
  }

  func testTreeRelativeLeavesGitOut() async {
    XCTAssertEqual(OpenByPath.treeRelative(root.path, in: target), "")
    XCTAssertEqual(OpenByPath.treeRelative(root.path + "/lib", in: target), "lib")
    XCTAssertNil(OpenByPath.treeRelative(root.path + "/.git/hooks", in: target))
    XCTAssertNil(OpenByPath.treeRelative(root.path + "-other/lib", in: target))
  }
}
