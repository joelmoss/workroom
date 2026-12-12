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
    view.onEvent?(.cmdClickFile(words, cwd: nil))
    if let task = OpenByPath.shared.localClick, task != before { await task.value }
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
    XCTAssertEqual(file.absolutePath, outside.path)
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

  func testTreeRelativeLeavesGitOut() async {
    XCTAssertEqual(OpenByPath.treeRelative(root.path, in: target), "")
    XCTAssertEqual(OpenByPath.treeRelative(root.path + "/lib", in: target), "lib")
    XCTAssertNil(OpenByPath.treeRelative(root.path + "/.git/hooks", in: target))
    XCTAssertNil(OpenByPath.treeRelative(root.path + "-other/lib", in: target))
  }
}
