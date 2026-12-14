import AppKit
import Combine
import OSLog

/// Opening a file from another app (#949, ADR 0092): a file on this Mac that Finder, `open` or
/// another app hands to Workroom, with no pane calling. Each opens a normal file tab by
/// `OpenByPath`'s rule, which brings Workroom to the front:
///
/// - **Owner.** A file in a known root or workroom opens where that target is shown, else in a new
///   window for it (ADR 0091).
/// - **Adopter.** Any other file belongs to the frontmost window's selected target, as if that
///   window had called, when the target is on this Mac.
/// - **Somewhere.** A file nothing owns or adopts opens beside a new standalone terminal: in the
///   frontmost window, or in a new window when none is open.
///
/// Files wait until a window can take them (`whenReady`): the project list (or a timeout), the end
/// of the saved session's restore however it ended, a main window rather than onboarding's, and
/// that window on screen, since content put in a window before it shows never appears. Several
/// open one after another, in the order given, so the last one ends up in front.
@MainActor
final class FilesFromOtherApps {
  static let shared = FilesFromOtherApps()

  /// How an open went, as `FilesFromOtherApps` acts on it.
  enum Outcome {
    case opened
    /// No target owns it and nothing adopted it.
    case noOwner
    /// Its owner couldn't be shown.
    case nowhereToShow
  }

  var projectStore: ProjectStore = .shared
  /// The Workroom window in front, else any open one; never one already closed. A seam for tests.
  var frontWindow: () -> (any FileAdoptingWindow)? = {
    let registry = WindowRegistry.shared
    let open = registry.allStores.filter { $0.hostWindow != nil }
    if let front = registry.frontStore, open.contains(where: { $0 === front }) { return front }
    return open.first
  }
  /// Opens one file by `OpenByPath`'s rule. A seam for tests.
  var open: (OpenByPath.Opening, @escaping (Outcome) -> Void) -> Void = { opening, done in
    OpenByPath.shared.open(reporting: opening) { result in
      switch result {
      case .success: done(.opened)
      case .failure(.noOwner): done(.noOwner)
      case .failure(.nowhereToShow): done(.nowhereToShow)
      }
    }
  }
  /// Opens a new window and runs the closure with it once it is up; false when it can't yet. A
  /// seam for tests.
  var newWindow: (@escaping (any FileAdoptingWindow) -> Void, @escaping () -> Void) -> Bool = {
    body, failed in
    OpenByPath.shared.inNewWindow({ body($0) }, failed: failed)
  }
  /// Whether the first-run onboarding window shows, with no main window yet. A seam for tests.
  var onboardingShows: () -> Bool = {
    NSApp.windows.contains {
      $0.isVisible && $0.identifier?.rawValue.contains(OnboardingWindow.sceneID) == true
    }
  }
  /// Ticks as windows come and go. A seam for tests.
  var windowsChanged: () -> AnyPublisher<Void, Never> = {
    WindowRegistry.shared.$windowsChanged.dropFirst().map { _ in () }.eraseToAnyPublisher()
  }
  /// Runs the closure once the window is on screen. A seam for tests.
  var whenShown: (NSWindow?, @escaping () -> Void) -> Void = { window, body in
    OpenByPath.whenShown(window, body)
  }
  /// How long the first project list is waited for before files open without it.
  var projectsTimeout: Duration = .seconds(30)

  private var queue: [String] = []
  private var waiting = false
  private var opening = false
  private var windowWatch: AnyCancellable?

  nonisolated static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "files-from-other-apps")

  /// Another app handed Workroom `urls`. Folders and anything not a file are left out.
  func receive(_ urls: [URL]) {
    queue += urls.filter { $0.isFileURL && !$0.hasDirectoryPath }.map(\.path)
    guard !queue.isEmpty, !waiting, !opening else { return }
    waiting = true
    whenReady { [weak self] in
      self?.waiting = false
      self?.openNext()
    }
  }

  /// Runs `body` once a window can take a file: see the type's comment. Each wait is bounded but
  /// onboarding's, which lasts as long as the user takes over it.
  private func whenReady(_ body: @escaping () -> Void) {
    final class Listed { var done = false }
    let listed = Listed()
    let afterList = { [weak self] in
      guard !listed.done, let self else { return }
      listed.done = true
      self.projectStore.whenSessionRestoreEnded { [weak self] in self?.whenAWindowCanTakeIt(body) }
    }
    projectStore.whenProjectsPublished(afterList)
    Task { [projectsTimeout] in
      try? await Task.sleep(for: projectsTimeout)
      if !listed.done { Self.logger.error("no project list in time; opening files without it") }
      afterList()
    }
  }

  /// A main window on screen, or none at all (one opens for the file). While onboarding shows
  /// instead, the files wait for the main window it opens when it's done.
  private func whenAWindowCanTakeIt(_ body: @escaping () -> Void) {
    if let front = frontWindow() { return whenShown(front.hostWindow, body) }
    guard onboardingShows() else { return body() }
    windowWatch = windowsChanged().sink { [weak self] in
      guard let self, self.frontWindow() != nil else { return }
      self.windowWatch = nil
      self.whenAWindowCanTakeIt(body)
    }
  }

  /// Opens the first file waiting, then the next once it has.
  private func openNext() {
    guard !opening, !queue.isEmpty else { return }
    opening = true
    let path = queue.removeFirst()
    openOne(path) { [weak self] in
      self?.opening = false
      self?.openNext()
    }
  }

  private func openOne(_ path: String, done: @escaping () -> Void) {
    let front = frontWindow()
    open(Self.opening(path, adopter: front.flatMap(Self.adopter))) { [weak self] outcome in
      switch outcome {
      case .opened:
        done()
      case .nowhereToShow:
        // A standalone terminal would only be left behind: the owner would be picked again.
        Self.logger.error("nowhere to show the owner of \(path, privacy: .private)")
        done()
      case .noOwner:
        guard let self else { return done() }
        self.inStandaloneTerminal(path, front: front, done: done)
      }
    }
  }

  /// A new standalone terminal in `front`, or in a new window when there is none, then `path`'s
  /// tab beside it.
  private func inStandaloneTerminal(
    _ path: String, front: (any FileAdoptingWindow)?, done: @escaping () -> Void
  ) {
    let openThere = { [weak self] (window: any FileAdoptingWindow) in
      window.newStandaloneTerminal()
      guard let self, let adopter = Self.adopter(in: window) else {
        Self.logger.error("no standalone terminal to open \(path, privacy: .private) in")
        return done()
      }
      self.open(Self.opening(path, adopter: adopter)) { _ in done() }
    }
    if let front { return openThere(front) }
    let asked = newWindow(openThere) {
      Self.logger.error("no window came up to open \(path, privacy: .private) in")
      done()
    }
    if !asked {
      Self.logger.error("no window to open \(path, privacy: .private) in")
      done()
    }
  }

  /// `window`'s selected target, when it is on this Mac: a file of this Mac can't open in a
  /// host's.
  static func adopter(in window: any FileAdoptingWindow) -> OpenByPath.Opening.Adopter? {
    guard let target = window.selectedTarget, target.hostID == .local else { return nil }
    return .init(holder: window, target: target)
  }

  static func opening(_ path: String, adopter: OpenByPath.Opening.Adopter?) -> OpenByPath.Opening {
    OpenByPath.Opening(
      path: path, line: nil, column: nil, host: .local, caller: nil, split: nil, focus: true,
      raise: true, newFile: false, adopter: adopter)
  }
}

/// A window a file from another app can open in: its own window, its selected target, and a new
/// standalone terminal for a file with nowhere else to go.
@MainActor
protocol FileAdoptingWindow: TerminalRequestHolder {
  var hostWindow: NSWindow? { get }
  var selectedTarget: TerminalTarget? { get }
  func newStandaloneTerminal()
}

extension AppStore: FileAdoptingWindow {}
