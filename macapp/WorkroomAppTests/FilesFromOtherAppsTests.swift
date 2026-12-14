import AppKit
import Combine
import WorkroomDomain
import XCTest

@testable import Workroom

/// Opening a file from another app (#949, ADR 0092): files wait until a window can take them,
/// open one after another in the order given, are adopted by the frontmost window's selected
/// target on this Mac, and with no owner open beside a new standalone terminal.
@MainActor
final class FilesFromOtherAppsTests: XCTestCase {
  /// A window: its selected target, and the standalone terminals it was asked for.
  private final class Window: FileAdoptingWindow {
    let terminals = TerminalPanes()
    var hostWindow: NSWindow? { nil }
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
  private var windowTicks = PassthroughSubject<Void, Never>()
  private var shownWaits: [() -> Void] = []

  /// Files from other apps, opening through a fake that finds somewhere only for an adopted file,
  /// as `OpenByPath` does for a file in no working tree.
  private func files(
    front: @escaping () -> Window?, newWindow: Window? = nil, onboarding: Bool = false,
    windowShows: Bool = true
  ) -> FilesFromOtherApps {
    let files = FilesFromOtherApps()
    files.projectStore = projectStore
    files.frontWindow = front
    files.open = { [weak self] opening, done in
      self?.opened.append(opening)
      done(opening.adopter != nil ? .opened : .noOwner)
    }
    files.newWindow = { body, _ in
      guard let newWindow else { return false }
      body(newWindow)
      return true
    }
    files.onboardingShows = { onboarding }
    files.windowsChanged = { [windowTicks] in windowTicks.eraseToAnyPublisher() }
    files.whenShown = { [weak self] _, body in
      if windowShows { body() } else { self?.shownWaits.append(body) }
    }
    return files
  }

  private func files(front: Window?, newWindow: Window? = nil) -> FilesFromOtherApps {
    files(front: { front }, newWindow: newWindow)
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

  /// A project list that never comes (a broken config) holds files only until the timeout.
  func testFilesOpenWithoutAProjectListAfterTheTimeout() async throws {
    let files = files(front: Window(selected: local))
    files.projectsTimeout = .milliseconds(20)
    files.receive([URL(fileURLWithPath: "/tmp/a.txt")])
    XCTAssertTrue(opened.isEmpty)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(opened.map(\.path), ["/tmp/a.txt"])
  }

  /// Content put in a window before it shows never appears in it: files wait for the window.
  func testFilesWaitForTheFrontWindowToShow() async {
    await published()
    let files = files(front: { Window(selected: self.local) }, windowShows: false)
    files.receive([URL(fileURLWithPath: "/tmp/a.txt")])
    XCTAssertTrue(opened.isEmpty, "opened into a window not on screen yet")
    XCTAssertEqual(shownWaits.count, 1)
    shownWaits.removeFirst()()
    XCTAssertEqual(opened.map(\.path), ["/tmp/a.txt"])
  }

  /// During first-run onboarding there's no main window: files wait for the one it opens.
  func testFilesWaitOutOnboardingForTheMainWindow() async {
    await published()
    var front: Window?
    let files = files(front: { front }, onboarding: true)
    files.receive([URL(fileURLWithPath: "/tmp/a.txt")])
    XCTAssertTrue(opened.isEmpty, "a file was dropped while onboarding showed")

    windowTicks.send()
    XCTAssertTrue(opened.isEmpty, "a tick with no main window yet")
    front = Window(selected: local)
    windowTicks.send()
    XCTAssertEqual(opened.map(\.path), ["/tmp/a.txt"])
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

  /// A new window that never comes up moves the queue on: the next file still opens.
  func testANewWindowThatNeverComesUpMovesTheQueueOn() async {
    await published()
    let files = files(front: nil)
    files.newWindow = { _, failed in
      failed()
      return true
    }
    files.receive([URL(fileURLWithPath: "/tmp/a.txt"), URL(fileURLWithPath: "/tmp/b.txt")])
    XCTAssertEqual(opened.map(\.path), ["/tmp/a.txt", "/tmp/b.txt"])
  }

  /// A file that has an owner but nowhere to show it gets no standalone terminal: the owner would
  /// be picked again, and the terminal left behind.
  func testAnOwnerThatCantBeShownMakesNoStandaloneTerminal() async {
    await published()
    let window = Window(selected: nil)
    let files = files(front: window)
    files.open = { [weak self] opening, done in
      self?.opened.append(opening)
      done(.nowhereToShow)
    }
    files.receive([URL(fileURLWithPath: "/w/a/x.rb")])
    XCTAssertEqual(opened.count, 1)
    XCTAssertEqual(window.standalones, 0)
  }

  /// A file a working tree holds opens once, with no standalone terminal.
  func testAFileWithAnOwnerOpensOnce() async {
    await published()
    let window = Window(selected: nil)
    let files = files(front: window)
    files.open = { [weak self] opening, done in
      self?.opened.append(opening)
      done(.opened)
    }
    files.receive([URL(fileURLWithPath: "/w/a/x.rb")])
    XCTAssertEqual(opened.count, 1)
    XCTAssertEqual(window.standalones, 0)
  }
}
