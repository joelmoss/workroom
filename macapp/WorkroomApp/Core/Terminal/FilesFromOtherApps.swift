import AppKit
import OSLog

/// Opening a file from another app (#949, ADR 0092): a file on this Mac that Finder, `open` or
/// another app hands to Workroom, with no pane calling. Each opens a normal file tab by
/// `OpenByPath`'s rule, which brings Workroom to the front:
///
/// - **Owner.** A file in a known root or workroom opens where that target is shown (ADR 0091).
/// - **Adopter.** Any other file belongs to the frontmost window's selected target, as if that
///   window had called, when the target is on this Mac.
/// - **Somewhere.** With no such target, a new standalone terminal holds it: in the frontmost
///   window, or in a new window when none is open.
///
/// Files handed over at launch wait until the projects are listed and the saved windows are back,
/// so they open where they belong and no extra window opens for them. Several open one after
/// another, in the order given, so the last one ends up in front.
@MainActor
final class FilesFromOtherApps {
  static let shared = FilesFromOtherApps()

  var projectStore: ProjectStore = .shared
  /// The Workroom window in front, else any. A seam for tests.
  var frontWindow: () -> (any FileAdoptingWindow)? = {
    WindowRegistry.shared.frontStore ?? WindowRegistry.shared.allStores.first
  }
  /// Opens one file by `OpenByPath`'s rule, then says whether it found somewhere. A seam for tests.
  var open: (OpenByPath.Opening, @escaping (Bool) -> Void) -> Void = { opening, done in
    OpenByPath.shared.open(opening) { done($0 != nil) }
  }
  /// Opens a new window and runs the closure with it once it is up; false when it can't yet. A
  /// seam for tests.
  var newWindow: (@escaping (any FileAdoptingWindow) -> Void) -> Bool = { body in
    OpenByPath.shared.inNewWindow { body($0) }
  }

  private var queue: [String] = []
  private var waiting = false
  private var opening = false

  nonisolated static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "files-from-other-apps")

  /// Another app handed Workroom `urls`. Folders and anything not a file are left out.
  func receive(_ urls: [URL]) {
    queue += urls.filter { $0.isFileURL && !$0.hasDirectoryPath }.map(\.path)
    guard !queue.isEmpty, !waiting else { return }
    waiting = true
    projectStore.whenProjectsPublished { [weak self] in
      self?.projectStore.whenSessionRestored {
        self?.waiting = false
        self?.openNext()
      }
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
    open(Self.opening(path, adopter: front.flatMap(Self.adopter))) { [weak self] opened in
      guard !opened, let self else { return done() }
      // No owner and no adopter, or nowhere to show the owner: a standalone terminal holds it.
      self.inStandaloneTerminal(path, front: front, done: done)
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
    if !newWindow(openThere) {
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

/// A window a file from another app can open in: its selected target, and a new standalone
/// terminal for a file with nowhere else to go.
@MainActor
protocol FileAdoptingWindow: TerminalRequestHolder {
  var selectedTarget: TerminalTarget? { get }
  func newStandaloneTerminal()
}

extension AppStore: FileAdoptingWindow {}
