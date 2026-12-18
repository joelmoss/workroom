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
    var hostWindow: NSWindow? = NSWindow()
    var requests: [(directory: String, executable: String?, owner: TerminalTarget?)] = []
    var accepts = true

    func openLocalTerminal(in directory: String, executable: String?, owner: TerminalTarget?)
      -> Bool
    {
      guard accepts else { return false }
      requests.append((directory, executable, owner))
      return true
    }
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
  private var failures: [String] = []
  private let script = LocalFiles.ExternalItem.executable(
    path: "/real/demo", editable: true, identity: LocalFiles.FileIdentity(stat()))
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
    files.inspect = { _, _, done in done(.file) }
    files.destination = { _, done in done(.failure(.noOwner)) }
    files.choose = { _, _ in
      XCTFail("Unexpected run prompt")
      return .cancel
    }
    files.showFailure = { [weak self] in self?.failures.append($0) }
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

  func testOnlyLocalFoldersOpenTerminalsAndIgnoreTheRemoteSelection() async {
    await published()
    var remote = local
    remote.remoteHost = UUID()
    let window = Window(selected: remote)
    let files = files(front: window)
    files.inspect = { path, _, done in done(.directory(path)) }
    files.receive([
      URL(fileURLWithPath: "/tmp/folder/", isDirectory: true),
      URL(string: "https://example.com/a.txt")!,
      URL(string: "file://elsewhere/tmp/remote")!,
      URL(string: "file://localhost/tmp/second")!,
    ])
    XCTAssertTrue(opened.isEmpty)
    XCTAssertEqual(window.requests.map(\.directory), ["/tmp/folder", "/tmp/second"])
    XCTAssertTrue(window.requests.allSatisfy { $0.owner == nil && $0.executable == nil })
    XCTAssertEqual(window.standalones, 0, "no extra shell beside the requested terminal")
  }

  func testMixedRequestsWaitForApprovalDestinationAndFreshInspection() async throws {
    await published()
    let front = Window(selected: local)
    let owner = Window(selected: nil)
    let files = files(front: front)
    var inspect: ((LocalFiles.ExternalItem) -> Void)?
    var destination: ((FilesFromOtherApps.Destination) -> Void)?
    var events: [String] = []
    files.inspect = { path, fresh, done in
      events.append(fresh ? "recheck \(path)" : path)
      inspect = done
    }
    files.choose = { path, editable in
      XCTAssertTrue(editable)
      events.append("approve \(path)")
      return .run
    }
    files.destination = { directory, done in
      events.append("locate \(directory)")
      destination = done
    }
    files.receive([URL(fileURLWithPath: "/link"), URL(fileURLWithPath: "/notes")])
    XCTAssertEqual(events, ["/link"])
    try XCTUnwrap(inspect)(script)
    files.receive([URL(fileURLWithPath: "/folder")])
    XCTAssertEqual(events, ["/link", "approve /real/demo", "locate /real"])
    try XCTUnwrap(destination)(.success((owner, local)))
    XCTAssertEqual(events.last, "recheck /link")
    XCTAssertTrue(owner.requests.isEmpty)
    try XCTUnwrap(inspect)(script)
    XCTAssertEqual(owner.requests.first?.executable, "/real/demo")
    XCTAssertEqual(owner.requests.first?.owner?.id, local.id)
    XCTAssertEqual(events.last, "/notes")
    try XCTUnwrap(inspect)(.file)
    XCTAssertEqual(opened.map(\.path), ["/notes"])
    XCTAssertEqual(events.last, "/folder")
    try XCTUnwrap(inspect)(.directory("/folder"))
    try XCTUnwrap(destination)(.failure(.noOwner))
    try XCTUnwrap(inspect)(.directory("/folder"))
    XCTAssertEqual(front.requests.map(\.directory), ["/folder"])
    XCTAssertTrue(failures.isEmpty)
  }

  func testApprovalIsPerOpenAndEditUsesOriginalLinkWithoutRunning() async {
    await published()
    let window = Window(selected: local)
    let files = files(front: window)
    files.inspect = { [script] _, _, done in done(script) }
    var choices: [FilesFromOtherApps.Choice] = [.cancel, .edit, .run, .cancel]
    files.choose = { _, _ in choices.removeFirst() }
    let url = URL(fileURLWithPath: "/link")
    files.receive([url, url, url, url])
    XCTAssertTrue(choices.isEmpty)
    XCTAssertEqual(opened.map(\.path), ["/link"])
    XCTAssertEqual(window.requests.compactMap(\.executable), ["/real/demo"])
    XCTAssertEqual(window.standalones, 0)
    XCTAssertTrue(failures.isEmpty)
  }

  func testChangedProgramRetargetedFolderAndFailedInspectionsNeverLaunch() async {
    await published()
    let window = Window(selected: local)
    let files = files(front: window)
    var replacement = stat()
    replacement.st_ino = 1
    files.choose = { _, _ in .run }
    files.inspect = { [script] path, fresh, done in
      switch path {
      case "/program":
        done(
          fresh
            ? .executable(
              path: "/real/demo", editable: true,
              identity: LocalFiles.FileIdentity(replacement)) : script)
      case "/gone": done(fresh ? .unavailable : script)
      case "/folder": done(.directory(fresh ? "/other" : "/real"))
      case "/unsafe": done(.unsafePath)
      case "/missing": done(.unavailable)
      default: done(.file)
      }
    }
    files.receive(
      ["/program", "/gone", "/folder", "/unsafe", "/missing", "/notes"].map {
        URL(fileURLWithPath: $0)
      })
    XCTAssertTrue(window.requests.isEmpty)
    XCTAssertEqual(failures.count, 5)
    XCTAssertEqual(opened.map(\.path), ["/notes"])
  }

  func testFailedPlacementDoesNotRetryAndAdvancesTheQueue() async {
    await published()
    let window = Window(selected: local)
    let files = files(front: window)
    files.inspect = { [script] path, _, done in done(path == "/notes" ? .file : script) }
    files.choose = { _, _ in .run }
    var attempts = 0
    files.destination = { [local] _, done in
      attempts += 1
      switch attempts {
      case 1: done(.failure(.nowhereToShow))
      case 2:
        window.accepts = false
        done(.success((window, local)))
      default:
        window.hostWindow = nil
        window.accepts = true
        done(.success((window, local)))
      }
    }
    let url = URL(fileURLWithPath: "/link")
    files.receive([url, url, url, URL(fileURLWithPath: "/notes")])
    XCTAssertEqual(attempts, 3)
    XCTAssertEqual(failures.count, 3)
    XCTAssertTrue(window.requests.isEmpty)
    XCTAssertEqual(opened.map(\.path), ["/notes"])
  }

  func testNoWindowTimeoutAndRefusalThenSuccessfulStandalone() async {
    await published()
    let window = Window(selected: nil)
    let files = files(front: nil)
    files.inspect = { path, _, done in done(.directory(path)) }
    var attempts = 0
    files.newWindow = { body, failed in
      attempts += 1
      if attempts == 1 { return false }
      if attempts == 2 { failed() } else { body(window) }
      return true
    }
    files.receive(["/first", "/second", "/third"].map { URL(fileURLWithPath: $0) })
    XCTAssertEqual(failures.count, 2)
    XCTAssertEqual(window.requests.map(\.directory), ["/third"])
    XCTAssertNil(window.requests.first?.owner)
    XCTAssertEqual(window.standalones, 0)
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
