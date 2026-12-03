import AppKit
import Combine
import Foundation
import WorkroomDomain

/// One window as `AgentsNavigator` weighs it for a session no tab shows.
struct AgentsNavigatorWindow: Equatable {
  /// Its place in the windows' list.
  let window: Int
  /// The session's workroom as this window lists it; nil when it lists none (gone, or the session
  /// belongs to no workroom).
  let target: TerminalTarget.ID?
  /// It shows that workroom now: selected, or beside the selection in a workroom split.
  let showsWorkroom: Bool
  /// It holds tabs of that workroom, shown or not.
  let holdsWorkroom: Bool
  /// It is the window in front (`WindowRegistry.keyStore`).
  let isCurrent: Bool
}

/// Where `AgentsNavigator` opens a session's terminal.
enum AgentsNavigationPlan: Equatable {
  /// The tab that last focused it, wherever it is.
  case pane(target: TerminalTarget.ID, tab: TerminalTab.ID)
  /// A new tab onto the session in window `window`'s `target`.
  case newTab(window: Int, target: TerminalTarget.ID)
  /// A standalone terminal of its own in window `window`: a session `workroom new` made from no
  /// pane on this Mac, which belongs to no workroom (ADR 0077).
  case standalone(window: Int)
  /// Nowhere: no window, or no window lists its workroom.
  case nowhere
}

/// The one way to open a session's terminal (#760), for ⇧⌘M, the Agents tab and its panel: the
/// tab that last focused it; else a new tab in the window already showing its workroom; else a new
/// tab in the current window. A new tab attaches to the session that is there, as Detached
/// sessions › New tab does: the session is reattached, never restarted.
@MainActor
final class AgentsNavigator {
  static let shared = AgentsNavigator()

  var directory: AgentsDirectory = .shared
  var monitor: ProgramStatusMonitor = .shared
  /// Every window's store. A seam for tests.
  var stores: () -> [AppStore] = { WindowRegistry.shared.allStores }
  var currentStore: () -> AppStore? = { WindowRegistry.shared.keyStore }

  /// The resolution order, from what each window holds.
  nonisolated static func plan(
    lastPane: AgentPane?, windows: [AgentsNavigatorWindow], standaloneOnThisMac: Bool
  ) -> AgentsNavigationPlan {
    if let lastPane { return .pane(target: lastPane.target, tab: lastPane.tab) }
    func pick(_ candidates: [AgentsNavigatorWindow]) -> AgentsNavigationPlan? {
      guard let chosen = candidates.first(where: \.isCurrent) ?? candidates.first,
        let target = chosen.target
      else { return nil }
      return .newTab(window: chosen.window, target: target)
    }
    let listing = windows.filter { $0.target != nil }
    if let plan = pick(listing.filter(\.showsWorkroom)) { return plan }
    if let plan = pick(listing.filter(\.holdsWorkroom)) { return plan }
    guard let current = windows.first(where: \.isCurrent) ?? windows.first else { return .nowhere }
    if let target = current.target { return .newTab(window: current.window, target: target) }
    return standaloneOnThisMac ? .standalone(window: current.window) : .nowhere
  }

  /// Opens `session`'s terminal and brings its window forward. False when it can't: it has ended,
  /// it is a run (Run's tab shows it), or no window can show it.
  @discardableResult
  func open(session: AgentSession) -> Bool {
    open(sessionID: session.id, known: session)
  }

  /// `open(session:)` by id, with what the directory knows of it.
  @discardableResult
  func open(sessionID: UUID) -> Bool {
    open(sessionID: sessionID, known: directory.session(sessionID))
  }

  private func open(sessionID: UUID, known: AgentSession?) -> Bool {
    let stores = stores()
    let current = currentStore()
    let host = known?.host ?? monitor.sessions[sessionID]?.host ?? .local
    let workroom = known?.workroom
    let windows = stores.enumerated().map { index, store in
      let target = workroom.flatMap { store.agentsTarget(forSessionWorkroom: $0, on: host) }
      return AgentsNavigatorWindow(
        window: index, target: target?.id,
        showsWorkroom: target.map { store.isShowingTarget($0.id) } ?? false,
        holdsWorkroom: target.map { store.terminals.activeTargetIDs.contains($0.id) } ?? false,
        isCurrent: store === current)
    }
    let pane = directory.lastFocusedPane(of: sessionID)
    // Only a session its host still holds is opened in a new tab: one that has gone would start
    // a new shell, not reattach.
    guard pane != nil || (monitor.hasSession(sessionID) && monitor.run(for: sessionID) == nil)
    else { return false }
    let standalone = host == .local && known?.isUnscopedNew == true
    switch Self.plan(lastPane: pane, windows: windows, standaloneOnThisMac: standalone) {
    case .pane(let target, let tab):
      WindowRegistry.shared.open(targetID: target, tabID: tab, notifID: nil)
    case .newTab(let index, let targetID):
      guard let target = stores[index].terminalTarget(forID: targetID) else { return false }
      openTab(sessionID, label: known?.label, in: target, of: stores[index])
    case .standalone(let index):
      let store = stores[index]
      raise(store)
      store.openAsStandaloneTerminal(session: sessionID)
    case .nowhere:
      return false
    }
    return true
  }

  // MARK: The rows' menu

  /// Whether `open(inNewWindow:)` can open `session`: its host still holds it, no tab shows it (a
  /// session has one tab at a time, which Go to Terminal brings forward) and it is no run.
  func canOpenInNewWindow(_ session: AgentSession) -> Bool {
    monitor.hasSession(session.id) && monitor.run(for: session.id) == nil
      && directory.lastFocusedPane(of: session.id) == nil && openWindow != nil
  }

  /// Opens a new window, and in it a new tab onto `session` in its workroom (a standalone terminal
  /// for one that belongs to none), attached as Go to Terminal's is. False when it can't
  /// (`canOpenInNewWindow`).
  @discardableResult
  func open(inNewWindow session: AgentSession) -> Bool {
    guard canOpenInNewWindow(session), let openWindow else { return false }
    let before = Set(stores().map(ObjectIdentifier.init))
    // The window is up once it registers; it opens the session then, and only one waits at a time.
    newWindow = windowsChanged().sink { [weak self] in
      guard let self,
        let store = self.stores().first(where: {
          !before.contains(ObjectIdentifier($0))
        })
      else { return }
      self.newWindow = nil
      self.openInFreshWindow(session, store: store)
    }
    openWindow(WindowSeed(id: UUID(), restore: false))
    return true
  }

  /// How a new window opens (`WindowRegistry.openWindow`, nil before the first window is up). A
  /// seam for tests.
  var newWindowOpener: () -> ((WindowSeed) -> Void)? = { WindowRegistry.shared.openWindow }
  private var openWindow: ((WindowSeed) -> Void)? { newWindowOpener() }
  /// Ticks as windows come and go. A seam for tests.
  var windowsChanged: () -> AnyPublisher<Void, Never> = {
    WindowRegistry.shared.$windowsChanged.dropFirst().map { _ in () }.eraseToAnyPublisher()
  }
  private var newWindow: AnyCancellable?

  private func openInFreshWindow(_ session: AgentSession, store: AppStore) {
    if let key = session.workroom,
      let target = store.agentsTarget(forSessionWorkroom: key, on: session.host)
    {
      openTab(session.id, label: session.label, in: target, of: store)
    } else if session.host == .local, session.isUnscopedNew {
      raise(store)
      store.openAsStandaloneTerminal(session: session.id)
    }
  }

  /// Show Workroom: the session's workroom selected in the window already showing it, else one
  /// holding its tabs, else the current window, which comes forward. False when no window lists it.
  @discardableResult
  func showWorkroom(of session: AgentSession) -> Bool {
    guard let key = session.workroom else { return false }
    let current = currentStore()
    let listing = stores().compactMap { store in
      store.agentsTarget(forSessionWorkroom: key, on: session.host).map { (store, $0) }
    }
    let chosen =
      listing.first { $0.0.isShowingTarget($0.1.id) }
      ?? listing.first { $0.0.terminals.activeTargetIDs.contains($0.1.id) }
      ?? listing.first { $0.0 === current } ?? listing.first
    guard let (store, target) = chosen else { return false }
    raise(store)
    store.openTerminal(targetID: target.id, tabID: nil, notifID: nil)
    return true
  }

  // MARK: Resume (#772)

  /// The workroom a conversation resumes in, in the window that shows it, else one holding its
  /// tabs, else the current window: the one its session was tagged with (`workroom`), else the
  /// one whose folder is its cwd or holds it, deepest first. Nil when no window lists one.
  func resumeTarget(on host: HostID, workroom key: String?, cwd: String?) -> (
    store: AppStore, target: TerminalTarget
  )? {
    let current = currentStore()
    let listing = stores().compactMap { store -> (AppStore, TerminalTarget)? in
      if let key, let target = store.agentsTarget(forSessionWorkroom: key, on: host) {
        return (store, target)
      }
      return cwd.flatMap { store.agentsTarget(containing: $0, on: host) }.map { (store, $0) }
    }
    let chosen =
      listing.first { $0.0.isShowingTarget($0.1.id) }
      ?? listing.first { $0.0.terminals.activeTargetIDs.contains($0.1.id) }
      ?? listing.first { $0.0 === current } ?? listing.first
    return chosen.map { (store: $0.0, target: $0.1) }
  }

  /// The Resumes under way, which no list offers again. A seam for tests.
  var resumesInFlight: AgentResumesInFlight = .shared

  /// Whether a folder on this Mac is there now. A seam for tests; the app's caches each answer
  /// briefly (`AgentFolderCheck`), since the rows ask on every redraw.
  var folderExists: @MainActor (String) -> Bool = { AgentFolderCheck.shared.exists($0) }

  /// What Resume would do with `conversation` now, or why it can't (`AgentResumeOffer`): a new
  /// tab in a workroom a window lists for it; else, on this Mac, a new standalone terminal in its
  /// folder (ADR 0077), since a terminal needs no project. A host's conversation needs a
  /// workroom, as standalone terminals are this Mac's only. `readAt`, when the list last read the
  /// past conversations: a Resume whose wait lapsed after it is still taken as under way
  /// (`AgentResumesInFlight.awaitsRead`); nil holds none up that way.
  func resumeOffer(_ conversation: AgentConversation, workroom: String?, readAt: Date? = nil)
    -> AgentResumeOffer
  {
    resumePlan(conversation, workroom: workroom, readAt: readAt).offer
  }

  /// Whether `resume` can open `conversation` (`resumeOffer`).
  func canResume(_ conversation: AgentConversation, workroom: String?) -> Bool {
    resumeOffer(conversation, workroom: workroom).isAvailable
  }

  /// Where a Resume opens, with the command it runs; nil with why not.
  private enum ResumePlan {
    case workroom(AppStore, TerminalTarget, AgentResumeCommand)
    case standalone(AppStore, AgentResumeCommand)
    case unavailable(AgentResumeOffer.Reason)

    var offer: AgentResumeOffer {
      switch self {
      case .workroom: .workroom
      case .standalone(_, let command): .standalone(folder: command.cwd)
      case .unavailable(let reason): .unavailable(reason)
      }
    }
  }

  private func resumePlan(_ conversation: AgentConversation, workroom: String?, readAt: Date?)
    -> ResumePlan
  {
    if resumesInFlight.contains(conversation)
      || readAt.map({ resumesInFlight.awaitsRead(conversation, readAt: $0) }) == true
    {
      return .unavailable(.resuming)
    }
    let plan: ResumePlan
    if let (store, target) = resumeTarget(
      on: conversation.host, workroom: workroom, cwd: conversation.cwd)
    {
      guard target.opensTerminals,
        let command = AgentResumeCommand(conversation, fallbackCWD: target.path)
      else { return .unavailable(.noCommand) }
      plan = .workroom(store, target, command)
    } else if conversation.host != .local {
      return .unavailable(.noWorkroomOnHost)
    } else {
      guard let command = AgentResumeCommand(conversation) else {
        return .unavailable(.noCommand)
      }
      guard let store = currentStore() ?? stores().first else {
        return .unavailable(.noWindow)
      }
      plan = .standalone(store, command)
    }
    // Its folder on this Mac must still be there: a resume in a folder that has gone comes to
    // nothing. A host's is checked there, as the session starts.
    if conversation.host == .local {
      let folder =
        switch plan {
        case .workroom(_, _, let command), .standalone(_, let command): command.cwd
        case .unavailable: ""
        }
      if !folderExists(folder) { return .unavailable(.folderGone) }
    }
    return plan
  }

  /// Resume: a new tab whose new session runs the program's resume command in the conversation's
  /// folder, on its host (ADR 0082's resume launch): in its workroom when a window lists one,
  /// else in a new standalone terminal in the current window, placed and selected as New
  /// Standalone Terminal places one. False when it can't (`resumeOffer`, with the same `readAt`,
  /// says why).
  @discardableResult
  func resume(_ conversation: AgentConversation, workroom: String?, readAt: Date? = nil) -> Bool {
    switch resumePlan(conversation, workroom: workroom, readAt: readAt) {
    case .unavailable:
      return false
    case .workroom(let store, let target, let command):
      let failed = resumesInFlight.begin(conversation)
      raise(store)
      let record = command.launchRecord
      store.whenHostLayoutRestored(target) { [weak store] target in
        guard let store else { return failed() }
        let tab = store.terminals.addTab(for: target, resuming: record, failed: failed)
        store.markSessionDirty()
        WindowRegistry.shared.open(targetID: target.id, tabID: tab.id, notifID: nil)
      }
      return true
    case .standalone(let store, let command):
      let failed = resumesInFlight.begin(conversation)
      raise(store)
      // A standalone terminal is this Mac's, so there is no host layout to wait for.
      guard store.newStandaloneTerminal(resuming: command.launchRecord, failed: failed) else {
        failed()
        return false
      }
      return true
    }
  }

  /// Clear Status: every record of the session goes, as a tab's Clear Status does. Not while its
  /// host's link is down, which would never hear it.
  func clearStatus(of session: AgentSession) {
    guard !session.rollup.stale else { return }
    monitor.clear(session.id)
  }

  private func raise(_ store: AppStore) {
    NSApp.activate(ignoringOtherApps: true)
    store.hostWindow?.makeKeyAndOrderFront(nil)
  }

  /// A new tab onto `session` in `store`'s `target`, focused, once its host's layout is restored:
  /// a restore that brought the session back in a tab of its own goes there instead.
  private func openTab(
    _ session: UUID, label: String?, in target: TerminalTarget, of store: AppStore
  ) {
    raise(store)
    store.whenHostLayoutRestored(target) { [weak store, monitor] target in
      guard let store else { return }
      if let shown = store.terminals.attachments(of: session).first {
        return WindowRegistry.shared.open(targetID: shown.target, tabID: shown.tab, notifID: nil)
      }
      guard monitor.hasSession(session) else { return }
      let tab = store.terminals.addTab(for: target, sessionID: session)
      if let label { store.terminals.applySessionLabel(label, forTab: tab.id, in: target) }
      store.markSessionDirty()
      // The waiting list counts only sessions an open pane shows.
      WindowRegistry.shared.recomputeBadge()
      WindowRegistry.shared.open(targetID: target.id, tabID: tab.id, notifID: nil)
    }
  }
}

extension AppStore {
  /// The target a session tagged `key` on `host` belongs to in this window: on this Mac the target
  /// its tag encodes, on a remote host the workroom whose own id it is (#255); nil when this
  /// window lists none.
  func agentsTarget(forSessionWorkroom key: String, on host: HostID) -> TerminalTarget? {
    guard host != .local else { return TargetID(encoded: key).flatMap(terminalTarget(forID:)) }
    for project in projectStore.projects {
      for workroom in project.workrooms {
        let target = workroom.target(inProject: project.path)
        if target.hostID == host, target.sessionWorkroomKey == key { return target }
      }
    }
    return nil
  }

  /// The target on `host` whose folder is `path` or holds it, the deepest when several do (a
  /// workroom inside its project's root): where a conversation that ran in `path` belongs.
  func agentsTarget(containing path: String, on host: HostID) -> TerminalTarget? {
    let wanted = AppStore.trimmedFolder(path)
    var best: TerminalTarget?
    for project in projectStore.projects {
      let targets =
        [projectStore.rootTarget(path: project.path, name: project.displayName)]
        + project.workrooms.map { $0.target(inProject: project.path) }
      for target in targets where target.hostID == host {
        let folder = AppStore.trimmedFolder(target.path)
        guard wanted == folder || wanted.hasPrefix(folder + "/") else { continue }
        if best.map({ AppStore.trimmedFolder($0.path).count < folder.count }) ?? true {
          best = target
        }
      }
    }
    return best
  }

  nonisolated static func trimmedFolder(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }
}
