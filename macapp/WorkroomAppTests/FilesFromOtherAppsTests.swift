import WorkroomDomain
import XCTest

@testable import Workroom

/// Opening a file from another app (#949, ADR 0092): files wait for the project list, open one
/// after another in the order given, are adopted by the frontmost window's selected target on this
/// Mac, and with nowhere else to go open beside a new standalone terminal.
@MainActor
final class FilesFromOtherAppsTests: XCTestCase {
  /// A window: its selected target, and the standalone terminals it was asked for.
  private final class Window: FileAdoptingWindow {
    let terminals = TerminalPanes()
    var selectedTarget: TerminalTarget?
    var standalones = 0

    init(selected: TerminalTarget?) { selectedTarget = selected }

    func newStandaloneTerminal() {
      standalones += 1
      selectedTarget = TerminalTarget(
        id: .standalone(UUID()), title: "Terminal", path: "/Users/me", isMissing: false)
    }
    func terminalTarget(forID targetID: TerminalTarget.ID) -> TerminalTarget? {
      targetID == selectedTarget?.id ? selectedTarget : nil
    }
    func isShowingTarget(_ targetID: TerminalTarget.ID) -> Bool { targetID == selectedTarget?.id }
    var isKeyHolder: Bool { true }
    func showRequestedSession(
      _ session: UUID, label: String?, caller: TerminalTab.ID, in target: TerminalTarget,
      split edge: PaneEdge?, unplaced: @escaping () -> Void
    ) {}
    func closeRequestedTab(_ tabID: TerminalTab.ID, in target: TerminalTarget) {}
  }

  private let local = TerminalTarget(
    id: .workroom(project: "/p", name: "a"), title: "a", path: "/w/a", isMissing: false)

  private var opened: [OpenByPath.Opening] = []
  private var projectStore = ProjectStore()

  /// Files from other apps, opening through a fake that finds somewhere only for an adopted file,
  /// as `OpenByPath` does for a file in no working tree.
  private func files(front: Window?, newWindow: Window? = nil) -> FilesFromOtherApps {
    let files = FilesFromOtherApps()
    files.projectStore = projectStore
    files.frontWindow = { front }
    files.open = { [weak self] opening, done in
      self?.opened.append(opening)
      done(opening.adopter != nil)
    }
    files.newWindow = { body in
      guard let newWindow else { return false }
      body(newWindow)
      return true
    }
    return files
  }

  /// The main actor's turn after the project list was published.
  private func published() async {
    projectStore.projects = []
    await Task.yield()
    await Task.yield()
  }

  func testFilesWaitForTheProjectListThenOpenInOrder() async {
    let window = Window(selected: local)
    let files = files(front: window)
    files.receive([URL(fileURLWithPath: "/tmp/a.txt"), URL(fileURLWithPath: "/tmp/b.txt")])
    XCTAssertTrue(opened.isEmpty, "nothing opens before the projects are listed")

    await published()
    XCTAssertEqual(opened.map(\.path), ["/tmp/a.txt", "/tmp/b.txt"])
    XCTAssertTrue(opened.allSatisfy { $0.focus && $0.raise && $0.caller == nil })
    XCTAssertEqual(opened.first?.adopter?.target.id, local.id)

    // Once listed, a file opens at once.
    files.receive([URL(fileURLWithPath: "/tmp/c.txt")])
    XCTAssertEqual(opened.last?.path, "/tmp/c.txt")
  }

  func testFoldersAndOtherURLsAreLeftOut() async {
    await published()
    let files = files(front: Window(selected: local))
    files.receive([
      URL(fileURLWithPath: "/tmp/folder/", isDirectory: true),
      URL(string: "https://example.com/a.txt")!,
    ])
    XCTAssertTrue(opened.isEmpty)
  }

  /// A remote workroom selected in front adopts nothing: a file of this Mac can't open in a
  /// host's target. It opens beside a new standalone terminal instead.
  func testARemoteSelectionAdoptsNothing() async {
    await published()
    var remote = TerminalTarget(
      id: .workroom(project: "/p", name: "r"), title: "r", path: "/home/me/r", isMissing: false)
    remote.remoteHost = UUID()
    let window = Window(selected: remote)
    files(front: window).receive([URL(fileURLWithPath: "/tmp/a.txt")])
    XCTAssertNil(opened.first?.adopter)
    XCTAssertEqual(window.standalones, 1)
    XCTAssertEqual(opened.last?.adopter?.target.id, window.selectedTarget?.id)
  }

  /// With nothing selected, the file opens beside a new standalone terminal in the front window.
  func testNoSelectionOpensBesideANewStandaloneTerminal() async {
    await published()
    let window = Window(selected: nil)
    files(front: window).receive([URL(fileURLWithPath: "/tmp/a.txt")])
    XCTAssertEqual(window.standalones, 1)
    XCTAssertEqual(opened.count, 2)
    XCTAssertEqual(opened.last?.adopter?.target.id, window.selectedTarget?.id)
  }

  /// With no window open, a new one opens, with a standalone terminal for the file.
  func testNoWindowOpensANewOneWithAStandaloneTerminal() async {
    await published()
    let window = Window(selected: nil)
    files(front: nil, newWindow: window).receive([URL(fileURLWithPath: "/tmp/a.txt")])
    XCTAssertEqual(window.standalones, 1)
    XCTAssertEqual(opened.last?.adopter?.target.id, window.selectedTarget?.id)
  }

  /// A file a working tree holds isn't adopted when its owner is found: only the owner rule's
  /// failure leads to a standalone terminal.
  func testAFileWithAnOwnerOpensOnce() async {
    await published()
    let window = Window(selected: nil)
    let files = files(front: window)
    files.open = { [weak self] opening, done in
      self?.opened.append(opening)
      done(true)
    }
    files.receive([URL(fileURLWithPath: "/w/a/x.rb")])
    XCTAssertEqual(opened.count, 1)
    XCTAssertEqual(window.standalones, 0)
  }
}
