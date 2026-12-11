import AppKit
import WorkroomDomain

/// Go ▸ Go to File… and ⌘P (#903): which window it opens in, what that window searches, and how a
/// file it finds opens there. The key monitor and the menu item both come here.
@MainActor
enum GoToFile {
  /// What ⌘P acts on in `window`: the scope it searches and how a file opens. Nil for a window
  /// that has none: not one of Workroom's, a modal up, or nothing selected.
  struct Context {
    let scope: GoToFileScope
    let open: GoToFilePresenter.Open
  }

  static func context(for window: NSWindow?, in registry: WindowRegistry = .shared) -> Context? {
    guard let window else { return nil }
    // A pane in its own window (#172): its tab's target, through the window that owns it. The
    // file opens there, in the workroom's main window.
    if let tabID = (window as? DetachedPaneWindow)?.tabID {
      guard let owner = registry.ownerOf(tabID: tabID), !owner.modals.hasModalPresentation,
        let target = owner.targetOwning(tabID)
      else { return nil }
      let folder =
        owner.terminals.tab(tabID, for: target).flatMap(Self.folder)
        ?? terminalFolder(
          in: owner.terminals, target: target,
          lastFocused: owner.followedFolder.lastFocusedTerminalTab[target.id])
      let scope = GoToFileScope.make(
        target: target, followsTerminal: Self.followsTerminal(target), folder: folder,
        followed: nil)
      return Context(scope: scope) { [weak owner] path, root, reveal in
        guard let owner else { return }
        owner.openFoundFile(path: path, root: root, reveal: reveal, in: target)
        owner.hostWindow?.makeKeyAndOrderFront(nil)
      }
    }
    if let quickTerminal = registry.quickTerminal, quickTerminal.owns(window),
      let host = quickTerminal.host
    {
      let target = host.target
      // With a file tab focused, the terminal beside it: ⌘P still opens a second file.
      guard let folder = terminalFolder(in: host.terminals, target: target, lastFocused: nil)
      else { return nil }
      return Context(
        scope: GoToFileScope(repository: .containing(folder), target: target)
      ) { [weak host] path, root, reveal in
        host?.openFoundFile(path: path, root: root, reveal: reveal, in: target)
      }
    }
    guard let store = registry.store(for: window), !store.modals.hasModalPresentation,
      let scope = store.goToFileScope
    else { return nil }
    return Context(scope: scope) { [weak store] path, root, reveal in
      store?.openFoundFile(path: path, root: root, reveal: reveal, in: scope.target)
    }
  }

  /// Open or close Go to File in `window`. Returns whether there was one to open: a window of
  /// Workroom's with something to search, or with nothing it knows is a repository, which then
  /// says so.
  @discardableResult
  static func toggle(in window: NSWindow?, registry: WindowRegistry = .shared) -> Bool {
    guard let window else { return false }
    if GoToFilePresenter.shared.isShown(in: window) {
      GoToFilePresenter.shared.close()
      return true
    }
    guard let context = context(for: window, in: registry) else { return false }
    GoToFilePresenter.shared.toggle(in: window, scope: context.scope, open: context.open)
    return true
  }

  /// Whether `target` searches the repository of a terminal's folder rather than its own tree:
  /// a standalone terminal or a terminal group.
  static func followsTerminal(_ target: TerminalTarget) -> Bool {
    switch target.id {
    case .standalone, .terminalGroup: true
    case .root, .workroom, .creation: false
    }
  }

  /// The folder a terminal tab is in: its live working directory, else where it started.
  static func folder(_ tab: TerminalTab) -> String? {
    guard case .terminal(let state) = tab.content else { return nil }
    return state.cwd ?? state.launchDirectory
  }

  /// The folder `target`'s terminal is in, as the inspector follows it but changing nothing: the
  /// focused tab's, else (a file tab has no folder) the terminal tab focused last, else the
  /// first, else the folder the target opens terminals in.
  static func terminalFolder(
    in terminals: TerminalPanes, target: TerminalTarget, lastFocused: TerminalTab.ID?
  ) -> String? {
    let tabs = terminals.tabs(for: target)
    if let focused = terminals.focusedTab(for: target), let path = folder(focused) { return path }
    if let lastFocused, let tab = tabs.first(where: { $0.id == lastFocused }),
      let path = folder(tab)
    {
      return path
    }
    return tabs.lazy.compactMap(folder).first ?? (target.path.isEmpty ? nil : target.path)
  }
}

extension AppStore {
  /// What Go to File searches in this window, and where its file opens: nil with nothing
  /// selected, or a workroom still being made.
  var goToFileScope: GoToFileScope? {
    guard let target = selectedTarget, target.id != .quickTerminal else { return nil }
    if case .creation = target.id { return nil }
    guard GoToFile.followsTerminal(target) else {
      return GoToFileScope.make(target: target, followsTerminal: false, folder: nil, followed: nil)
    }
    // The terminal's folder now, not the inspector's: it keeps the last folder it resolved while
    // git looks up a new one. Its answer counts only when it is for this folder.
    let folder = GoToFile.terminalFolder(
      in: terminals, target: target,
      lastFocused: followedFolder.lastFocusedTerminalTab[target.id])
    let followed = followedFolderState.flatMap { $0.target == target.id ? $0.folder : nil }
    return GoToFileScope.make(
      target: target, followsTerminal: true, folder: folder, followed: followed)
  }

  /// Whether Go ▸ Go to File… is on: something selected that is, or may be, a repository.
  var canGoToFile: Bool { goToFileScope?.isRepository ?? false }
}

extension PaneHost {
  /// Open a file Go to File found (#903) in `target`: a persisted file tab, or the tab already
  /// showing it, with its caret at `reveal` when the query named a line.
  func openFoundFile(path: String, root: String?, reveal: FileReveal?, in target: TerminalTarget) {
    whenHostLayoutRestored(target) { [terminals] target in
      let tabID = terminals.openFilePersistent(
        FileDescriptor(path: path, isPreview: false, root: root), for: target)
      if let reveal { terminals.setFileReveal(reveal, forTab: tabID, in: target) }
    }
  }
}
