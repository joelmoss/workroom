import AppKit
import Combine
import DaemonConnection
import Foundation
import HostDrivers
import OSLog
import WorkroomDomain
import WorkroomVCS

/// Opening a file by path (#906, ADR 0091): `workroom open` and ⌘-clicking a path in a terminal.
/// Both open a normal file tab, never a preview, through one rule:
///
/// - **Owner.** The file belongs to the root or workroom whose working tree holds it
///   (`OpenByPathOwner`), and opens where that target is shown. A path in no working tree belongs
///   to the caller's target; from no pane, it opens nowhere (`NoTarget`).
/// - **Window.** Beside the caller's pane when the owner is the caller's target: a tab in its
///   strip, or a split beside it. Else the frontmost window showing the owner. Else a new window
///   for the owner (owner decision, 2026-12-12).
/// - **Focus.** The tab takes the keyboard only when the caller's pane had it, or for a ⌘-click;
///   Workroom comes to the front only for `--wait`.
///
/// A `workroom open` is answered with `file.report`: opened or focused, or why not, and with
/// `--wait` once no file tab shows the file's buffer, in any window.
@MainActor
final class OpenByPath {
  static let shared = OpenByPath()

  /// This Mac's name as its subscriptions give it to a daemon. A seam for tests.
  var thisMac: () -> String? = { SSHTransport.macHostname }
  /// Every holder of tabs: each window's store, then the Quick Terminal's. A seam for tests.
  var holders: () -> [any TerminalRequestHolder] = { TerminalRequests.shared.holders() }
  /// Tells `host`'s daemon how a request went. A seam for tests.
  var report: (HostID, String, FileOpenReport) -> Void = { host, id, report in
    Task {
      do {
        let connection = try await PaneTypingMonitor.shared.connect(host)
        try await connection.reportFileOpen(id, report)
      } catch {
        OpenByPath.logger.error(
          "open: report \(id, privacy: .public) failed: \(String(describing: error), privacy: .public)"
        )
      }
    }
  }
  /// How a new window opens, nil before the first window is up. A seam for tests.
  var newWindowOpener: () -> ((WindowSeed) -> Void)? = { WindowRegistry.shared.openWindow }
  /// Ticks as windows come and go. A seam for tests.
  var windowsChanged: () -> AnyPublisher<Void, Never> = {
    WindowRegistry.shared.$windowsChanged.dropFirst().map { _ in () }.eraseToAnyPublisher()
  }
  /// How often a `--wait` checks whether its file is still shown.
  var waitCheckInterval: Duration = .milliseconds(400)
  var documents: FileDocuments = .shared

  nonisolated static let logger = Logger(subsystem: "com.developwithstyle.workroom", category: "open-by-path")

  /// A pane the open came from: the tab, its target and its holder.
  struct Caller {
    let holder: any TerminalRequestHolder
    let target: TerminalTarget
    let tab: TerminalTab.ID
    /// Whether it had the keyboard: the focused tab of its target, in the key window.
    let hadFocus: Bool
  }

  /// One open, however it was asked for.
  struct Opening {
    /// Absolute, on `host`.
    var path: String
    var line: Int?
    var column: Int?
    var host: HostID
    var caller: Caller?
    var split: PaneEdge?
    var focus: Bool
    var raise: Bool
    var newFile: Bool
  }

  /// Where an open landed: its tab, its target and its holder, and whether the tab was there
  /// already.
  struct Opened {
    let holder: any TerminalRequestHolder
    let target: TerminalTarget
    let tab: TerminalTab.ID
    let existed: Bool
    let key: FileDocuments.Key
  }

  /// The `--wait`s under way: the buffer each waits on no tab showing, and its saves when it
  /// opened.
  private struct Waiting {
    let host: HostID
    let key: FileDocuments.Key
    let saves: Int
  }
  private var waiting: [String: Waiting] = [:]
  private var checking: Task<Void, Never>?
  private var newWindow: AnyCancellable?

  // MARK: workroom open

  /// One `file.opened` from `host`'s daemon. Only the Mac it names acts on it.
  func handle(_ request: FileOpenRequest, from host: HostID) {
    guard let asked = request.hostname, let me = thisMac(), asked == me else { return }
    let caller = request.by.flatMap { callerPane(of: $0) }
    let opening = Opening(
      path: request.path, line: request.line, column: request.column, host: host,
      caller: caller,
      split: request.split.map { $0 == .right ? .right : .bottom },
      focus: (caller?.hadFocus ?? false) || request.wait, raise: request.wait,
      newFile: request.newFile)
    let id = request.request
    open(opening) { [weak self] opened in
      guard let self else { return }
      guard let opened else {
        let message =
          request.by == nil
          ? "\(request.path) is in no project or workroom Workroom knows. Run `workroom open` from a Workroom terminal to open any file."
          : "There was nowhere to open \(request.path)."
        self.report(host, id, .failed(kind: request.by == nil ? "NoTarget" : "InternalError", message: message))
        return
      }
      let scope = opened.target.sessionWorkroomKey
      self.report(host, id, opened.existed ? .focused(workroom: scope) : .opened(workroom: scope))
      if request.wait { self.wait(id, on: opened.key, host: host) }
    }
  }

  /// `host`'s subscription ended: its daemon fails the waits it held, so they are forgotten here.
  func lost(_ host: HostID) {
    waiting = waiting.filter { $0.value.host != host }
  }

  /// The pane on this Mac whose tab shows `session`: the one on screen in the key window first,
  /// as `workroom new` chooses (`TerminalOpenRule`).
  func callerPane(of session: UUID) -> Caller? {
    let holders = holders()
    let placements = TerminalRequests.shared.placements(of: session, in: holders)
    guard
      let chosen = placements.first(where: { $0.onScreen && $0.key })
        ?? placements.first(where: \.onScreen) ?? placements.first,
      let target = holders[chosen.holder].terminalTarget(forID: chosen.target)
    else { return nil }
    let holder = holders[chosen.holder]
    let focused =
      chosen.key && chosen.onScreen && NSApp.isActive
      && holder.terminals.focusedTab(for: target)?.id == chosen.tab
    return Caller(holder: holder, target: target, tab: chosen.tab, hadFocus: focused)
  }

  // MARK: Opening

  /// Opens `opening` by the rule above, then calls `done` with where, or nil when there is
  /// nowhere: from no pane, a path in no target this Mac lists.
  func open(_ opening: Opening, done: @escaping (Opened?) -> Void) {
    guard let (ownerID, descriptor) = owner(of: opening) else { return done(nil) }
    let reveal = opening.line.map { FileReveal(line: $0, column: opening.column) }
    let show: (any TerminalRequestHolder, TerminalTarget, TerminalTab.ID?, PaneEdge?) -> Opened = {
      [documents] holder, target, anchor, edge in
      let key = FileDocuments.Key(file: descriptor, in: target)
      // A buffer already open for it (a new file not saved yet) keeps what it holds.
      if opening.newFile, documents.existing(key) == nil {
        documents.document(for: key).startAsNewFile()
      }
      let (tab, existed) = holder.terminals.openFileByPath(
        descriptor, beside: anchor, on: edge, focus: opening.focus, reveal: reveal, for: target)
      if opening.raise { Self.raise(holder) }
      return Opened(holder: holder, target: target, tab: tab, existed: existed, key: key)
    }
    if let caller = opening.caller, caller.target.id == ownerID {
      return done(show(caller.holder, caller.target, caller.tab, opening.split))
    }
    // The frontmost window showing the owner.
    let order = NSApp.orderedWindows
    let showing = holders().compactMap { holder -> (any TerminalRequestHolder, Int)? in
      guard holder.isShowingTarget(ownerID), let store = holder as? AppStore,
        let window = store.hostWindow
      else { return nil }
      return (holder, order.firstIndex(of: window) ?? .max)
    }
    if let (holder, _) = showing.min(by: { $0.1 < $1.1 }),
      let target = holder.terminalTarget(forID: ownerID)
    {
      return deferred(holder, target) { done(show(holder, target, nil, nil)) }
    }
    // A new window for the owner.
    guard let openWindow = newWindowOpener() else { return done(nil) }
    let before = Set(holders().compactMap { ($0 as? AppStore).map(ObjectIdentifier.init) })
    pendingWindows.append(
      PendingWindow(before: before) { [weak self] store in
        guard let target = store.terminalTarget(forID: ownerID),
          let sid = store.sidebarID(for: ownerID)
        else { return done(nil) }
        store.applyLocation(target: sid, tab: nil, recordHistory: true)
        self?.deferred(store, target) { done(show(store, target, nil, nil)) }
      })
    if newWindow == nil {
      newWindow = windowsChanged().sink { [weak self] in self?.windowsCameUp() }
    }
    openWindow(WindowSeed(id: UUID(), restore: false))
  }

  /// A new window waited for: the stores that were up when it was asked, and what opens in it.
  private struct PendingWindow {
    let before: Set<ObjectIdentifier>
    let open: (AppStore) -> Void
  }
  private var pendingWindows: [PendingWindow] = []
  private var claimedWindows: Set<ObjectIdentifier> = []

  /// Hands each new window to the oldest open waiting for one, in the order they were asked.
  private func windowsCameUp() {
    let stores = holders().compactMap { $0 as? AppStore }
    claimedWindows.formIntersection(stores.map(ObjectIdentifier.init))
    while let pending = pendingWindows.first,
      let store = stores.first(where: {
        let id = ObjectIdentifier($0)
        return !pending.before.contains(id) && !claimedWindows.contains(id)
      })
    {
      pendingWindows.removeFirst()
      claimedWindows.insert(ObjectIdentifier(store))
      pending.open(store)
    }
    if pendingWindows.isEmpty { newWindow = nil }
  }

  /// Runs `open` once `holder` can take a tab of `target`: a remote workroom's restored layout
  /// first, which would otherwise replace it.
  private func deferred(
    _ holder: any TerminalRequestHolder, _ target: TerminalTarget, _ open: @escaping () -> Void
  ) {
    guard let store = holder as? AppStore else { return open() }
    store.whenHostLayoutRestored(target) { _ in open() }
  }

  /// The target that owns `opening`'s file, and how its tab names it; nil from no pane for a
  /// path in no target this Mac lists.
  func owner(of opening: Opening) -> (TerminalTarget.ID, FileDescriptor)? {
    var seen: Set<TerminalTarget.ID> = []
    var candidates: [OpenByPathOwner.Candidate] = []
    for store in holders().compactMap({ $0 as? AppStore }) {
      for project in store.projectStore.projects {
        let root = store.projectStore.rootTarget(path: project.path, name: project.displayName)
        let workrooms = project.workrooms.map { $0.target(inProject: project.path) }
        for target in [root] + workrooms
        where target.hostID == opening.host && seen.insert(target.id).inserted {
          let rootFolder = target.id == root.id ? nil : (root.hostID == target.hostID ? root.path : nil)
          candidates.append(.init(id: target.id, folder: target.path, root: rootFolder))
        }
      }
    }
    let local = opening.host == .local
    let owned = OpenByPathOwner.owner(of: opening.path, among: candidates) { root, name in
      local ? OpenByPathOwner.localWorktreeFolder(root: root, name: name) : nil
    }
    if let owned {
      let descriptor =
        owned.relative.map { FileDescriptor(path: $0, isPreview: false) }
        ?? .byPath(opening.path)
      return (owned.id, descriptor)
    }
    guard let caller = opening.caller else { return nil }
    return (caller.target.id, .byPath(opening.path))
  }

  private static func raise(_ holder: any TerminalRequestHolder) {
    NSApp.activate(ignoringOtherApps: true)
    if let store = holder as? AppStore, let window = store.hostWindow {
      store.raiseWindow(window)
    }
  }

  // MARK: --wait

  /// Waits for no tab to show `key`'s buffer, then reports `closed`.
  private func wait(_ id: String, on key: FileDocuments.Key, host: HostID) {
    waiting[id] = Waiting(host: host, key: key, saves: documents.saveCount(key))
    guard checking == nil else { return }
    checking = Task { [weak self] in
      while let self, !self.waiting.isEmpty {
        try? await Task.sleep(for: self.waitCheckInterval)
        self.checkWaits()
      }
      self?.checking = nil
    }
  }

  /// Reports every wait whose buffer no tab shows now.
  func checkWaits() {
    guard !waiting.isEmpty else { return }
    let shown = shownKeys()
    for (id, wait) in waiting where !shown.contains(wait.key) {
      waiting[id] = nil
      report(wait.host, id, .closed(saved: documents.saveCount(wait.key) > wait.saves))
    }
  }

  /// The buffers some file tab shows now, in any window.
  private func shownKeys() -> Set<FileDocuments.Key> {
    var keys: Set<FileDocuments.Key> = []
    for holder in holders() {
      for targetID in holder.terminals.activeTargetIDs {
        guard let target = holder.terminalTarget(forID: targetID) else { continue }
        for tab in holder.terminals.allTabs(for: target) {
          if case .file(let file) = tab.content {
            keys.insert(FileDocuments.Key(file: file, in: target))
          }
        }
      }
    }
    return keys
  }
}
