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
///   to the caller's target; a file from another app's, to its adopter (`FilesFromOtherApps`,
///   ADR 0092); from no pane, it opens nowhere (`NoTarget`).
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
  /// This app's id among others on the same Mac, as it subscribes (`DaemonClient`).
  var thisApp: () -> String? = { Bundle.main.bundleIdentifier }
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
  /// The project lists ownership is weighed against besides the windows' own. A seam for tests.
  var projectStores: () -> [ProjectStore] = { [ProjectStore.shared] }
  /// How a new window opens, nil before the first window is up. A seam for tests.
  var newWindowOpener: () -> ((WindowSeed) -> Void)? = { WindowRegistry.shared.openWindow }
  /// Ticks as windows come and go. A seam for tests.
  var windowsChanged: () -> AnyPublisher<Void, Never> = {
    WindowRegistry.shared.$windowsChanged.dropFirst().map { _ in () }.eraseToAnyPublisher()
  }
  /// Opens a file of this Mac in its default app, never Workroom (ADR 0092). A seam for tests.
  var openInDefaultApp: (URL) -> Void = { TextFileDefaults.openOutsideWorkroom($0) }
  /// Shows a file or folder of this Mac in Finder. A seam for tests.
  var revealInFinder: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
  /// How often a `--wait` checks whether its file is still shown.
  var waitCheckInterval: Duration = .milliseconds(400)
  var documents: FileDocuments = .shared

  nonisolated static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "open-by-path")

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
    /// Where the file really is, as a host's daemon says (`FileOpenRequest.real`); this Mac's
    /// is read from the disk (`Resolved`).
    var real: String? = nil
    /// A ⌘-click, which means its pane: once the pane has closed it opens nothing.
    var isClick = false
    /// A file from another app, which no pane calls (ADR 0092): the target that takes it when no
    /// working tree holds it, as a caller's target would. Nil for every other open.
    var adopter: Adopter? = nil

    /// The target a file from another app opens in when no working tree holds it, and its holder.
    struct Adopter {
      let holder: any TerminalRequestHolder
      let target: TerminalTarget
    }

    /// This opening, its caller dropped when the caller's pane has closed meanwhile, so it opens
    /// by the owner rule alone; nil for a click, which then opens nothing.
    @MainActor func withoutGoneCaller() -> Opening? {
      guard let caller, caller.holder.terminals.tab(caller.tab, for: caller.target) == nil else {
        return self
      }
      if isClick { return nil }
      var opening = self
      opening.caller = nil
      return opening
    }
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

  /// One `file.opened` from `host`'s daemon. Only the Mac it names acts on it, and only the app
  /// on that Mac it names, when it names one.
  func handle(_ request: FileOpenRequest, from host: HostID) {
    guard let asked = request.hostname, let me = thisMac(), asked == me,
      request.app == nil || request.app == thisApp()
    else { return }
    let caller = request.by.flatMap { callerPane(of: $0) }
    let opening = Opening(
      path: request.path, line: request.line, column: request.column, host: host,
      caller: caller,
      split: request.split.map { $0 == .right ? .right : .bottom },
      focus: (caller?.hadFocus ?? false) || request.wait, raise: request.wait,
      newFile: request.newFile, real: request.real)
    let id = request.request
    open(opening) { [weak self] opened in
      guard let self else { return }
      guard let opened else {
        // Nowhere to open it is NoTarget whenever no pane here called, from a terminal or not, or
        // the pane that did has closed since: only with no caller can a path be in no target.
        let caller = caller.flatMap {
          $0.holder.terminals.tab($0.tab, for: $0.target) == nil ? nil : $0
        }
        let message =
          caller == nil
          ? "\(request.path) is in no project or workroom Workroom knows. Run `workroom open` from a Workroom terminal to open any file."
          : "There was nowhere to open \(request.path)."
        self.report(
          host, id,
          .failed(kind: caller == nil ? "NoTarget" : "InternalError", message: message))
        return
      }
      let scope = opened.target.sessionWorkroomKey
      self.report(host, id, opened.existed ? .focused(workroom: scope) : .opened(workroom: scope))
      if request.wait { self.wait(id, on: opened.key, host: host) }
    }
  }

  /// Files renamed their buffers (#902): a wait on one goes on waiting on it at its new path, so it
  /// ends when its tab closes, not at the rename.
  func moved(_ keys: [(from: FileDocuments.Key, to: FileDocuments.Key)]) {
    for (from, to) in keys {
      for (id, wait) in waiting where wait.key == from {
        waiting[id] = Waiting(host: wait.host, key: to, saves: wait.saves)
      }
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

  // MARK: ⌘-click

  /// The latest local ⌘-click being classified. Tests await it.
  private(set) var localClick: Task<Void, Never>?

  /// A ⌘-click in pane `tabID` of `target`, held by `panes`, found `file` on this Mac (#906). What
  /// it is is told off the main actor (`LocalFiles.classify`), bounded, as a hung mount must not
  /// hang the app. A file opens in a file tab at its position, by the rule above, and takes the
  /// keyboard; one a file tab can't show opens in its default app when that only shows it, else
  /// shows in Finder, so a click never runs what a terminal printed. A folder in the pane's working
  /// tree is revealed in the Files tree; any other opens in Finder.
  func cmdClick(
    _ file: TerminalLinkOpener.ResolvedFile, from tabID: TerminalTab.ID,
    in target: TerminalTarget, panes: TerminalPanes
  ) {
    localClick = Task { [weak self, weak panes] in
      let hit = await GitRepositoryProbe.blockingRead("cmd-click\u{0}\(file.path)", timeout: 3) {
        LocalFiles.classify(file)
      }
      // A path that can't be told in time, or a pane closed meanwhile, does nothing.
      guard let self, let panes, let hit, panes.tab(tabID, for: target) != nil else { return }
      self.handle(hit, from: tabID, in: target, panes: panes)
    }
  }

  private func handle(
    _ hit: TerminalLinkOpener.LocalHit, from tabID: TerminalTab.ID, in target: TerminalTarget,
    panes: TerminalPanes
  ) {
    let holder = holder(of: panes, showing: target)
    switch hit {
    case .folder(let path):
      if let relative = Self.treeRelative(path, in: target), let store = holder as? AppStore {
        store.revealInFiles(relative, of: target)
      } else {
        revealInFinder(URL(fileURLWithPath: path))
      }
    case .openInApp(let url):
      openInDefaultApp(url)
    case .revealInFinder(let url):
      revealInFinder(url)
    case .file(let file):
      let caller = Caller(holder: holder, target: target, tab: tabID, hadFocus: true)
      open(
        Opening(
          // As clicked: `..` after a link is resolved on the disk (`Resolved`), not lexically.
          path: file.path, line: file.line,
          column: file.column, host: .local, caller: caller, split: nil, focus: true,
          raise: false, newFile: false, isClick: true)
      ) { _ in }
    }
  }

  /// A ⌘-click in remote pane `tabID` of `target`, held by `panes`, found `hit` on its host
  /// (#906). A file opens in a file tab at its position, by the rule above, and takes the keyboard;
  /// one a file tab can't show opens with its placeholder, since no app on this Mac can open it. A
  /// folder in the pane's working tree is revealed in the Files tree; for any other, a notice says
  /// why nothing opened.
  func remoteClick(
    _ hit: RemotePaneLinks.Hit, from tabID: TerminalTab.ID, in target: TerminalTarget,
    panes: TerminalPanes
  ) {
    let holder = holder(of: panes, showing: target)
    switch hit {
    case .folder(let path, let relative):
      if let relative, let store = holder as? AppStore {
        store.revealInFiles(relative, of: target)
      } else if let notifying = holder as? any PaneNotifierHost {
        let host = target.machineName ?? "its host"
        notifying.postNotice(
          title: "Not in this workroom",
          detail: "\(path) is a folder on \(host). Only folders in this workroom's working tree"
            + " can be shown.")
      }
    case .file(let path, let line, let column):
      let caller = Caller(holder: holder, target: target, tab: tabID, hadFocus: true)
      open(
        Opening(
          path: path, line: line, column: column, host: target.hostID, caller: caller, split: nil,
          focus: true, raise: false, newFile: false, isClick: true)
      ) { _ in }
    }
  }

  /// The holder whose tabs `panes` are: its window's store, or the Quick Terminal's host; else
  /// `panes` alone, showing `target` (panes no window registered, as a test's are).
  private func holder(of panes: TerminalPanes, showing target: TerminalTarget)
    -> any TerminalRequestHolder
  {
    holders().first { $0.terminals === panes } ?? PanesOnly(terminals: panes, target: target)
  }

  /// Panes in no registered holder: they show the one target a click came from, in no window.
  private final class PanesOnly: TerminalRequestHolder {
    let terminals: TerminalPanes
    let target: TerminalTarget

    init(terminals: TerminalPanes, target: TerminalTarget) {
      self.terminals = terminals
      self.target = target
    }

    func terminalTarget(forID targetID: TerminalTarget.ID) -> TerminalTarget? {
      targetID == target.id ? target : nil
    }
    func isShowingTarget(_ targetID: TerminalTarget.ID) -> Bool { false }
    var isKeyHolder: Bool { false }
    func showRequestedSession(
      _ session: UUID, label: String?, caller: TerminalTab.ID, in target: TerminalTarget,
      split edge: PaneEdge?, unplaced: @escaping () -> Void
    ) { unplaced() }
    func closeRequestedTab(_ tabID: TerminalTab.ID, in target: TerminalTarget) {}
  }

  /// `path` relative to `target`'s working tree, "" for the tree itself; nil outside it or inside
  /// a `.git` folder, which the Files tree doesn't list.
  nonisolated static func treeRelative(_ path: String, in target: TerminalTarget) -> String? {
    let folder = OpenByPathOwner.trimmed(target.path)
    let wanted = OpenByPathOwner.trimmed(path)
    if wanted == folder { return "" }
    guard wanted.hasPrefix(folder == "/" ? "/" : folder + "/") else { return nil }
    let relative = String(wanted.dropFirst(folder == "/" ? 1 : folder.count + 1))
    return relative.split(separator: "/").contains(".git") ? nil : relative
  }

  // MARK: Opening

  /// Why an open found nowhere to go.
  enum Failure: Error {
    /// No target owns the file and nothing adopts it: from no pane, a path in no target this Mac
    /// lists.
    case noOwner
    /// A target owns it but couldn't be shown: its new window never came up or doesn't list it,
    /// or the pane a click came from has closed.
    case nowhereToShow
  }

  /// Opens `opening` by the rule above, then calls `done` with where, or nil when there is
  /// nowhere: from no pane, a path in no target this Mac lists.
  func open(_ opening: Opening, done: @escaping (Opened?) -> Void) {
    open(reporting: opening) { done(try? $0.get()) }
  }

  /// Opens `opening` by the rule above, then says where, or why there was nowhere.
  func open(reporting opening: Opening, _ done: @escaping (Result<Opened, Failure>) -> Void) {
    // On this Mac, what ownership weighs is read off the main actor, bounded, as a checkout can
    // be on a stalled mount (`Resolved`). A host's daemon sends where the file really is.
    guard opening.host == .local else {
      return place(opening, candidates: candidates(for: opening), resolved: nil, done: done)
    }
    let candidates = candidates(for: opening)
    let folders = Array(Set(candidates.flatMap { [$0.folder] + ($0.root.map { [$0] } ?? []) }))
    let path = opening.path
    resolving = Task { [weak self] in
      async let file = GitRepositoryProbe.blockingRead("open-by-path\u{0}\(path)", timeout: 3) {
        Resolved.read(path: path)
      }
      let reals = await self?.realFolders(folders) ?? [:]
      var resolved = await file
      resolved?.folders = reals
      // The caller's pane may have closed while the disk was read.
      guard let self else { return }
      guard let opening = opening.withoutGoneCaller() else { return done(.failure(.nowhereToShow)) }
      self.place(opening, candidates: candidates, resolved: resolved, done: done)
    }
  }

  /// The folder is already resolved. Weigh only local working trees, without interpreting
  /// a directory under `.git` as a file belonging to another checkout.
  func localTerminalDestination(
    for directory: String,
    done: @escaping (Result<(AppStore, TerminalTarget), Failure>) -> Void
  ) {
    let opening = FilesFromOtherApps.opening(directory, adopter: nil)
    let candidates = candidates(for: opening, forTerminal: true)
    resolving = Task {
      let folders = await realFolders(Array(Set(candidates.map(\.folder))))
      let weighed = realCandidates(candidates, folders: folders)
      guard let id = OpenByPathOwner.owner(of: directory, among: weighed)?.id else {
        return done(.failure(.noOwner))
      }
      if let destination = showing(id) { return done(.success(destination)) }
      let failed = { done(.failure(.nowhereToShow)) }
      let asked = inNewWindow(
        { store in
          guard let target = store.terminalTarget(forID: id) else { return failed() }
          done(.success((store, target)))
        }, failed: failed)
      if !asked { failed() }
    }
  }

  /// The latest `open` on this Mac reading what it weighs. Tests await it.
  private(set) var resolving: Task<Void, Never>?

  /// Where each of `folders` really is, links followed, as far as the disk says within 3 s. Each
  /// folder is read on its own, joined by its own key, and remembered a minute, so a folder on a
  /// stalled mount holds one thread and costs one wait, not one per open; one not told in time
  /// is weighed as it is named.
  private func realFolders(_ folders: [String]) async -> [String: String] {
    let now = Date()
    let stale = folders.filter { folder in
      knownFolders[folder].map { now.timeIntervalSince($0.at) > 60 } ?? true
    }
    let read = await withTaskGroup(of: (String, String?).self) { group in
      for folder in stale {
        group.addTask {
          let real = await GitRepositoryProbe.blockingRead("realpath\u{0}\(folder)", timeout: 3) {
            Resolved.realPath(folder) ?? ""
          }
          return (folder, real.flatMap { $0.isEmpty ? nil : $0 })
        }
      }
      var read: [(String, String?)] = []
      for await one in group { read.append(one) }
      return read
    }
    for (folder, real) in read { knownFolders[folder] = (real, now) }
    return folders.reduce(into: [:]) { reals, folder in
      if let real = knownFolders[folder]?.real { reals[folder] = real }
    }
  }
  private var knownFolders: [String: (real: String?, at: Date)] = [:]

  /// What ownership weighs of a path on this Mac, read from the disk: the path with its folder's
  /// links followed and its own name kept (`named`), as the Files tree names a link it holds;
  /// where the file really is (`real`), a link at its name followed too, so a link that leads out
  /// of its working tree opens by where it leads (a file tab reads within its tree); where each
  /// candidate's folder really is (`folders`, `realFolders`), so a project added by a path through
  /// a link still owns the files in it; and where a linked worktree the path is in
  /// (`<root>/.git/worktrees/<name>/`) is checked out, as its `gitdir` says.
  struct Resolved: Sendable {
    var named: String?
    var real: String?
    var folders: [String: String] = [:]
    var worktreeFolder: String?

    nonisolated static func realPath(_ path: String) -> String? {
      guard let resolved = realpath(path, nil) else { return nil }
      defer { free(resolved) }
      return String(cString: resolved)
    }

    nonisolated static func read(path: String) -> Resolved {
      var resolved = Resolved(real: realPath(path))
      let name = (path as NSString).lastPathComponent
      resolved.named = realPath((path as NSString).deletingLastPathComponent)
        .map { ($0 as NSString).appendingPathComponent(name) }
      if let (root, name) = OpenByPath.linkedWorktree(of: resolved.real ?? path) {
        resolved.worktreeFolder = OpenByPathOwner.localWorktreeFolder(root: root, name: name)
          .map { realPath($0) ?? $0 }
      }
      return resolved
    }
  }

  /// The `(root, name)` of a path in `<root>/.git/worktrees/<name>/`, or nil.
  nonisolated static func linkedWorktree(of path: String) -> (root: String, name: String)? {
    guard let marker = path.range(of: "/.git/worktrees/") else { return nil }
    let name = path[marker.upperBound...].split(separator: "/").first.map(String.init)
    guard let name, !name.isEmpty else { return nil }
    let root = String(path[..<marker.lowerBound])
    return (root.isEmpty ? "/" : root, name)
  }

  private func place(
    _ opening: Opening, candidates: [OpenByPathOwner.Candidate], resolved: Resolved?,
    done finish: @escaping (Result<Opened, Failure>) -> Void
  ) {
    guard let (ownerID, descriptor) = owner(of: opening, among: candidates, resolved: resolved)
    else { return finish(.failure(.noOwner)) }
    let done = { (opened: Opened?) in
      finish(opened.map { .success($0) } ?? .failure(.nowhereToShow))
    }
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
    if let adopter = opening.adopter, adopter.target.id == ownerID {
      return deferred(adopter.holder, adopter.target) {
        done(show(adopter.holder, adopter.target, nil, nil))
      }
    }
    if let (holder, target) = showing(ownerID) {
      return deferred(holder, target) { done(show(holder, target, nil, nil)) }
    }
    // A new window for the owner.
    let asked = inNewWindow(
      { [weak self] store in
        guard let target = store.terminalTarget(forID: ownerID),
          let sid = store.sidebarID(for: ownerID)
        else { return done(nil) }
        store.applyLocation(target: sid, tab: nil, recordHistory: true)
        self?.deferred(store, target) { done(show(store, target, nil, nil)) }
      }, failed: { done(nil) })
    if !asked { done(nil) }
  }

  /// The frontmost window showing the owner, including a target visible in a split.
  private func showing(_ id: TerminalTarget.ID) -> (AppStore, TerminalTarget)? {
    let order = NSApp.orderedWindows
    let showing = holders().compactMap { holder -> (AppStore, Int)? in
      guard holder.isShowingTarget(id), let store = holder as? AppStore,
        let window = store.hostWindow
      else { return nil }
      return (store, order.firstIndex(of: window) ?? .max)
    }
    guard let (store, _) = showing.min(by: { $0.1 < $1.1 }),
      let target = store.terminalTarget(forID: id)
    else { return nil }
    return (store, target)
  }

  /// How long a new window is waited for before an open gives up on it.
  var newWindowTimeout: Duration = .seconds(10)

  /// Opens a new window and runs `open` with its store once it is up and on screen, in the order
  /// windows were asked for; `failed` instead when it hasn't come up within `newWindowTimeout`.
  /// False, running neither, before the first window is up.
  @discardableResult
  func inNewWindow(_ open: @escaping (AppStore) -> Void, failed: @escaping () -> Void = {})
    -> Bool
  {
    guard let openWindow = newWindowOpener() else { return false }
    let before = Set(holders().compactMap { ($0 as? AppStore).map(ObjectIdentifier.init) })
    let id = UUID()
    pendingWindows.append(
      PendingWindow(id: id, before: before) { store in
        // Content put in a window before it shows never appears in it: its views' tasks never run
        // (#949). A window up but not shown yet is waited for.
        Self.whenShown(store.hostWindow) { open(store) }
      })
    if newWindow == nil {
      newWindow = windowsChanged().sink { [weak self] in self?.windowsCameUp() }
    }
    Task { [weak self, newWindowTimeout] in
      try? await Task.sleep(for: newWindowTimeout)
      guard let self, let index = self.pendingWindows.firstIndex(where: { $0.id == id }) else {
        return
      }
      self.pendingWindows.remove(at: index)
      self.abandonedSeeds.insert(id)
      if self.pendingWindows.isEmpty { self.newWindow = nil }
      Self.logger.error("open: a new window didn't come up; giving up on it")
      failed()
    }
    openWindow(WindowSeed(id: id, restore: false))
    return true
  }

  /// Runs `body` once `window` is on screen, or now when it is (or there is none, or it is in the
  /// Dock, which bringing it forward restores); after `timeout` whatever it is, so nothing waits
  /// forever on a window that never shows.
  static func whenShown(
    _ window: NSWindow?, timeout: Duration = .seconds(5), _ body: @escaping () -> Void
  ) {
    guard let window, !window.isVisible, !window.isMiniaturized else { return body() }
    let once = ShownOnce(body)
    for name in [
      NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
      NSWindow.didChangeOcclusionStateNotification, NSWindow.didUpdateNotification,
    ] {
      once.tokens.append(
        NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
          [weak window, once] _ in
          MainActor.assumeIsolated {
            if window?.isVisible != false { once.fire() }
          }
        })
    }
    Task { @MainActor [once] in
      try? await Task.sleep(for: timeout)
      once.fire()
    }
  }

  /// `whenShown`'s body, run once, and the observers waiting to run it.
  @MainActor private final class ShownOnce: Sendable {
    private var body: (() -> Void)?
    var tokens: [NSObjectProtocol] = []

    init(_ body: @escaping () -> Void) { self.body = body }

    func fire() {
      for token in tokens { NotificationCenter.default.removeObserver(token) }
      tokens = []
      let body = self.body
      self.body = nil
      body?()
    }
  }

  /// A new window waited for: its seed's id, the stores that were up when it was asked, and what
  /// opens in it.
  private struct PendingWindow {
    let id: UUID
    let before: Set<ObjectIdentifier>
    let open: (AppStore) -> Void
  }
  private var pendingWindows: [PendingWindow] = []
  private var claimedWindows: Set<ObjectIdentifier> = []

  /// Hands each new window to the oldest open waiting for one, in the order they were asked. A
  /// window that comes up after its open gave up on it (its seed's id, the store's `sessionKey`,
  /// among `abandonedSeeds`) goes to no other open: that open's own window is still coming.
  private func windowsCameUp() {
    let stores = holders().compactMap { $0 as? AppStore }
    claimedWindows.formIntersection(stores.map(ObjectIdentifier.init))
    while let pending = pendingWindows.first,
      let store = stores.first(where: {
        let id = ObjectIdentifier($0)
        return !pending.before.contains(id) && !claimedWindows.contains(id)
          && !abandonedSeeds.contains($0.sessionKey)
      })
    {
      pendingWindows.removeFirst()
      claimedWindows.insert(ObjectIdentifier(store))
      pending.open(store)
    }
    if pendingWindows.isEmpty { newWindow = nil }
  }

  /// The seeds of new windows an open gave up waiting for.
  private var abandonedSeeds: Set<UUID> = []

  /// Runs `open` once `holder` can take a tab of `target`: a remote workroom's restored layout
  /// first, which would otherwise replace it.
  private func deferred(
    _ holder: any TerminalRequestHolder, _ target: TerminalTarget, _ open: @escaping () -> Void
  ) {
    guard let store = holder as? AppStore else { return open() }
    store.whenHostLayoutRestored(target) { _ in open() }
  }

  /// The target that owns `opening`'s file, and how its tab names it; nil from no pane for a
  /// path in no target this Mac lists. `candidates` are the roots and workrooms on its host
  /// (`candidates(for:)`); `resolved` is what the disk says of them on this Mac, read (`open`),
  /// nil on a host, whose daemon sends the real file.
  func owner(
    of opening: Opening, among candidates: [OpenByPathOwner.Candidate], resolved: Resolved?
  ) -> (TerminalTarget.ID, FileDescriptor)? {
    let named = resolved?.named ?? opening.path
    let real = resolved?.real ?? opening.real ?? named
    let weighed = realCandidates(candidates, folders: resolved?.folders ?? [:])
    let worktree = Self.linkedWorktree(of: real)
    let owner = { (path: String) in
      OpenByPathOwner.owner(of: path, among: weighed) { root, name in
        worktree.map { OpenByPathOwner.trimmed($0.root) == root && $0.name == name } == true
          ? resolved?.worktreeFolder : nil
      }
    }
    // A file a working tree holds opens as the tree's own, by the name the Files tree gives it,
    // a link included: one buffer with the tree's. A link that leads out of its tree, which a
    // file tab (reading within its tree) can't follow, opens by where it leads.
    // A name that differs from where it leads only in case or Unicode form (`lib/User.rb` on a
    // case-insensitive volume) is no link: it is named as the disk names it.
    let isLink = named.compare(real, options: [.caseInsensitive]) != .orderedSame
    if isLink, let owned = owner(named), let relative = owned.relative,
      owner(real)?.id == owned.id
    {
      return (owned.id, FileDescriptor(path: relative, isPreview: false))
    }
    // Opened by its path, a file is named by where it really is, as `workroom open`'s daemon
    // names it: one buffer however it was reached (`/tmp/a` and `/private/tmp/a`).
    let byPath = FileDescriptor.byPath(real)
    if let owned = owner(real) {
      return (owned.id, owned.relative.map { FileDescriptor(path: $0, isPreview: false) } ?? byPath)
    }
    guard let caller = opening.caller else {
      return opening.adopter.map { ($0.target.id, byPath) }
    }
    return (caller.target.id, byPath)
  }

  private func realCandidates(
    _ candidates: [OpenByPathOwner.Candidate], folders: [String: String]
  ) -> [OpenByPathOwner.Candidate] {
    guard !folders.isEmpty else { return candidates }
    let realFolder = { (folder: String) in folders[folder] ?? folder }
    return candidates.map {
      OpenByPathOwner.Candidate(
        id: $0.id, folder: realFolder($0.folder), root: $0.root.map(realFolder))
    }
  }

  /// The roots and workrooms on `opening`'s host that could own its file: every project's, and
  /// the caller's own target.
  func candidates(for opening: Opening, forTerminal: Bool = false) -> [OpenByPathOwner.Candidate] {
    var seen: Set<TerminalTarget.ID> = []
    var candidates: [OpenByPathOwner.Candidate] = []
    // The windows' project lists, and the app's own with every window closed (#949): a file of a
    // project opens in a new window for it, not as nobody's.
    var lists: [ProjectStore] = []
    for list in holders().compactMap({ ($0 as? AppStore)?.projectStore }) + projectStores()
    where !lists.contains(where: { $0 === list }) {
      lists.append(list)
    }
    for list in lists {
      for project in list.projects {
        let root = list.rootTarget(path: project.path, name: project.displayName)
        let workrooms = project.workrooms.map { $0.target(inProject: project.path) }
        for target in [root] + workrooms
        where target.hostID == opening.host {
          if forTerminal && (target.isRemoteWorkroom || !target.opensTerminals) { continue }
          guard seen.insert(target.id).inserted else { continue }
          let rootFolder =
            !forTerminal && target.id != root.id && root.hostID == target.hostID ? root.path : nil
          candidates.append(.init(id: target.id, folder: target.path, root: rootFolder))
        }
      }
    }
    // The caller's own target always counts, listed by a project or not (a standalone terminal's,
    // a followed folder's).
    if let caller = opening.caller, caller.target.hostID == opening.host,
      seen.insert(caller.target.id).inserted
    {
      candidates.append(.init(id: caller.target.id, folder: caller.target.path, root: nil))
    }
    // So does a file from another app's adopting target.
    if let adopter = opening.adopter, adopter.target.hostID == opening.host,
      seen.insert(adopter.target.id).inserted
    {
      candidates.append(.init(id: adopter.target.id, folder: adopter.target.path, root: nil))
    }
    return candidates
  }

  static func raise(_ holder: any TerminalRequestHolder) {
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
