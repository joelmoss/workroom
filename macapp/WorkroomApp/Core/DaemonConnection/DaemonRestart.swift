import AppKit
import Darwin
import Foundation
import WorkroomDomain
import WorkroomSystem
import os

/// One of this Mac's open terminals, as a daemon restart that ends them sees it: what becomes of
/// it, and how it attaches again once the new daemon runs.
struct DaemonRestartPane {
  enum Kind: Equatable {
    /// A coding agent that resumes where it was: its tab has a resume record and "Resume programs
    /// after a restart" is on. Named as a toast names it (`ResumeRecord.displayName`).
    case agent(String)
    /// Any other terminal: it starts a new shell.
    case shell
    /// A run tab: its run stops, and the tab comes back stopped (ADR 0058).
    case run
  }

  let kind: Kind
  /// Whether its process has exited. A local pane's process is its relay to the daemon, which
  /// exits only once its session or the daemon is gone: such a pane is left closed by any restart.
  let hasExited: Bool
  /// Attach it again as a restored pane, once the new daemon runs. `sessionsEnded` is whether the
  /// restart ended the daemon's terminals (`ended_sessions`): only then does the pane say the
  /// restart was why (`PaneSessionAttachment.reopensAfterDaemonRestart`).
  let reattach: @MainActor (_ sessionsEnded: Bool) -> Void

  init(
    kind: Kind, hasExited: Bool = false,
    reattach: @escaping @MainActor (_ sessionsEnded: Bool) -> Void
  ) {
    self.kind = kind
    self.hasExited = hasExited
    self.reattach = reattach
  }
}

/// What a restart that ends the daemon's terminals does to the ones open in Workroom.
struct DaemonRestartPlan: Equatable {
  var agents: [String] = []
  var shells = 0
  var runs = 0

  init(agents: [String] = [], shells: Int = 0, runs: Int = 0) {
    self.agents = agents
    self.shells = shells
    self.runs = runs
  }

  init(_ panes: [DaemonRestartPane]) {
    for pane in panes {
      switch pane.kind {
      case .agent(let name): agents.append(name)
      case .shell: shells += 1
      case .run: runs += 1
      }
    }
  }

  var isEmpty: Bool { agents.isEmpty && shells == 0 && runs == 0 }
}

/// Restarts this Mac's daemon at the user's asking: Workroom ▸ Restart Daemon… and Settings ▸
/// About ▸ Daemon both come here, so one restart runs at a time.
///
/// Every restart is confirmed first. Then it asks the CLI to keep every terminal (`workroom daemon
/// restart`). A daemon that can't keep them (`SessionsWouldEnd`: stuck on a repository command or
/// a mount, too old to hand off, not answering) is restarted only once the user confirms again,
/// with what that does to the terminals open here, counted from this app's own local panes. While
/// it runs, the restart shows for at least `Pacing.minimum`, so a hand-off that takes a moment
/// still reads as one; the work itself is never slowed, only what it says is held back. The menu
/// shows the progress in an alert on its window (`DaemonRestartSheet`), Settings in its row; each
/// result stays until the user dismisses it with Done (`acknowledge`).
///
/// After any restart the app's local service connection is dropped and made again, so repository
/// reads and the Agents view recover without a relaunch. After one that ended the terminals,
/// every local pane attaches again as a restored pane does at launch
/// (`PaneSessionAttachment.launch`): its session is gone, so a coding agent with a resume record
/// resumes and any other terminal starts a new shell. Its resume launch file is written then,
/// after the new daemon's start swept the old ones. After any other outcome, and after an
/// `--end-sessions` run that failed once a daemon answers again, only the panes whose process has
/// exited attach again: a live one is still attached, or (on `started`) a fallback shell that
/// attaching again would kill. A run tab is never attached again: its run already shows stopped
/// (`markRunExited`), and attaching would replace its last output with the daemon's ended notice.
/// A pane on a remote host, or one the retired Swift helper holds, is never touched: this restarts
/// this Mac's daemon only.
@MainActor
final class DaemonRestart: ObservableObject {
  /// Where the restart was asked for: the menu shows it in an alert, Settings in its row.
  enum Origin { case menu, settings }

  /// What a running restart is doing, when it is known.
  enum Step: Equatable {
    /// Asking the daemon to hand its terminals to a new one.
    case handingOver
    /// Ending the daemon and its terminals (`--end-sessions`).
    case endingTerminals
    /// Attaching the panes it left closed again.
    case reopening
  }

  enum State: Equatable {
    case idle
    /// A question is up: whether to restart, or whether to end the terminals.
    case confirming
    case restarting(Step)
    /// It restarted: what to say, "Daemon restarted. Terminals kept.". Shown until `acknowledge`.
    case done(String)
    /// It didn't: the CLI's message. Shown until `acknowledge`.
    case failed(String)

    var isRestarting: Bool {
      if case .restarting = self { return true }
      return false
    }

    var isFinished: Bool {
      switch self {
      case .done, .failed: true
      default: false
      }
    }
  }

  /// Whether this Mac's daemon runs, as Settings ▸ About ▸ Daemon says it.
  enum Status: Equatable {
    case checking
    case running(Int32)
    case notRunning
    /// A restart runs. While a question is up the daemon is still as it was.
    case restarting
  }

  /// What the user is asked before a restart.
  struct Confirmation: Equatable {
    enum Kind: Equatable {
      /// Every restart's first question.
      case restart
      /// The daemon can't keep its terminals: restart anyway, ending them?
      case endTerminals
    }

    let kind: Kind
    let title: String
    let message: String
    /// The default button's title, which says what happens.
    let confirmButton: String
    /// What ending the terminals does to the ones open here; nil for the first question.
    let plan: DaemonRestartPlan?

    var isDestructive: Bool { kind == .endTerminals }
  }

  /// How long a restart shows before its result does, and how to wait.
  struct Pacing {
    var minimum: Duration
    var now: @MainActor () -> ContinuousClock.Instant
    var sleep: @MainActor (Duration) async -> Void

    static let live = Pacing(
      minimum: .milliseconds(1500), now: { ContinuousClock.now },
      sleep: { try? await Task.sleep(for: $0) })
    /// Never holds a result back.
    static let none = Pacing(minimum: .zero, now: { ContinuousClock.now }, sleep: { _ in })
  }

  /// Shows a running restart, and hides it while a question is up. The menu's shows an alert
  /// (`DaemonRestartSheet`); Settings shows it in its row and needs none.
  struct Progress {
    var show: @MainActor (DaemonRestart, Origin) -> Void
    /// Returns once what `show` put up is gone, so a question can take the window.
    var hide: @MainActor () async -> Void

    static let none = Progress(show: { _, _ in }, hide: {})
  }

  /// Runs `workroom daemon restart`, with `--end-sessions` when `endSessions`.
  typealias Runner = @Sendable (_ endSessions: Bool) async throws -> DaemonRestartReport

  @Published private(set) var state: State = .idle
  /// The running daemon's process id, nil when none answers; read by `refreshStatus`.
  @Published private(set) var runningPID: Int32?
  /// Whether `refreshStatus` has answered yet.
  @Published private(set) var statusKnown = false

  /// Whether a restart is under way, being confirmed or run: neither entry point starts another.
  /// A result waiting for Done is not: a new restart replaces it.
  var isBusy: Bool { state == .confirming || state.isRestarting }

  var status: Status {
    if state.isRestarting { return .restarting }
    guard statusKnown else { return .checking }
    return runningPID.map(Status.running) ?? .notRunning
  }

  private let runner: Runner
  private let panes: @MainActor () -> [DaemonRestartPane]
  /// Makes the connection again; returns whether a daemon answers then.
  private let refreshConnection: @MainActor () async -> Bool
  private let confirm: @MainActor (Confirmation) async -> Bool
  private let report: @MainActor (Origin, State) -> Void
  private let progress: Progress
  private let pacing: Pacing
  private let readStatus: @Sendable () async -> Int32?
  /// When the restart now showing began to show, for `Pacing.minimum`.
  private var shownSince: ContinuousClock.Instant?

  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  init(
    runner: @escaping Runner,
    panes: @escaping @MainActor () -> [DaemonRestartPane],
    refreshConnection: @escaping @MainActor () async -> Bool,
    confirm: @escaping @MainActor (Confirmation) async -> Bool,
    report: @escaping @MainActor (Origin, State) -> Void = { _, _ in },
    progress: Progress = .none,
    pacing: Pacing = .live,
    status: @escaping @Sendable () async -> Int32? = { nil }
  ) {
    self.runner = runner
    self.panes = panes
    self.refreshConnection = refreshConnection
    self.confirm = confirm
    self.report = report
    self.progress = progress
    self.pacing = pacing
    readStatus = status
  }

  static let shared: DaemonRestart = {
    #if DEBUG
      if AppEnvironment.current.isFixture { return UITestFixture.daemonRestart() }
      // A hosted unit run, or a UI test's live launch: never the developer's daemon.
      if AppEnvironment.current.isTestProcess {
        return DaemonRestart(
          runner: { _ in
            throw WorkroomCLIError.cli(
              kind: "DaemonUnavailable", message: "A test process never restarts the daemon.")
          }, panes: { [] }, refreshConnection: { false }, confirm: { _ in false })
      }
    #endif
    return DaemonRestart(
      runner: liveRunner, panes: livePanes, refreshConnection: refreshLiveConnection,
      confirm: presentConfirmation, report: DaemonRestartSheet.shared.showResult,
      progress: DaemonRestartSheet.shared.progress, status: liveStatus)
  }()

  /// Asks, then restarts the daemon, asking again when that ends its terminals. Returns once it
  /// has restarted, failed, or the user said no. Does nothing while another is under way.
  func restart(from origin: Origin) async {
    guard !isBusy else { return }
    state = .confirming
    guard await confirm(Self.restartConfirmation) else {
      state = .idle
      return
    }
    begin(.handingOver, from: origin)
    guard let ended = await run(from: origin) else {
      state = .idle
      return
    }
    await holdForMinimum()
    state = ended
    report(origin, ended)
    await refreshStatus()
  }

  /// Puts a result away: Done in Settings' row or the menu's alert.
  func acknowledge() {
    guard state.isFinished else { return }
    state = .idle
    Task { await progress.hide() }
  }

  private func begin(_ step: Step, from origin: Origin) {
    state = .restarting(step)
    shownSince = pacing.now()
    progress.show(self, origin)
  }

  /// Waits until the restart has shown for `Pacing.minimum`, whatever it then turns into.
  private func holdForMinimum() async {
    guard let since = shownSince else { return }
    shownSince = nil
    let left = pacing.minimum - (pacing.now() - since)
    if left > .zero { await pacing.sleep(left) }
  }

  /// Runs the restart, asking first when it ends the terminals. Nil when the user said no.
  private func run(from origin: Origin) async -> State? {
    let result: DaemonRestartReport
    do {
      result = try await runner(false)
    } catch WorkroomCLIError.sessionsWouldEnd(let why, _) {
      Self.logger.notice(
        "daemon restart: it can't keep its terminals (\(why.reason.rawValue, privacy: .public))")
      await holdForMinimum()
      await progress.hide()
      state = .confirming
      guard await confirm(Self.confirmation(why, plan: DaemonRestartPlan(panes()))) else {
        return nil
      }
      begin(.endingTerminals, from: origin)
      do {
        result = try await runner(true)
      } catch {
        return .failed(await recover(after: error))
      }
    } catch {
      // Nothing was ended: the daemon, and every pane, is as it was.
      return .failed(Self.failureMessage(error))
    }
    return .done(await finish(result))
  }

  /// The restart went in: the panes it left closed attach again, and the connection is made
  /// again. Returns what to say.
  private func finish(_ result: DaemonRestartReport) async -> String {
    Self.logger.notice(
      """
      daemon restart: \(result.outcome.rawValue, privacy: .public), pid \(result.pid) \
      (was \(result.previousPID.map(String.init) ?? "none", privacy: .public))
      """)
    let ended = result.outcome == .endedSessions
    // Counted before anything attaches again: a resume that is declined forgets its record.
    let closed = Self.closedPanes(panes(), sessionsEnded: ended)
    // The panes first: their attach needs only the new daemon, which the CLI waited for.
    await reattach(closed, sessionsEnded: ended)
    _ = await refreshConnection()
    return Self.resultText(result.outcome, plan: DaemonRestartPlan(closed))
  }

  /// The run that ends the terminals failed, so the old daemon may have gone with them, or not:
  /// the connection is made again (which starts a daemon when none answers), and once one answers
  /// the panes whose process has exited attach again. Returns what to say.
  private func recover(after error: Error) async -> String {
    let message = Self.failureMessage(error)
    guard await refreshConnection() else { return message }
    let closed = Self.closedPanes(panes(), sessionsEnded: false)
    // Whether this run ended the terminals is unknown: the panes keep the generic notice.
    await reattach(closed, sessionsEnded: false)
    let reopened = Self.reopenedText(DaemonRestartPlan(closed))
    return reopened.isEmpty ? message : message + " " + reopened
  }

  /// One pane at a time, yielding between them, so many panes don't hold the main thread.
  private func reattach(_ panes: [DaemonRestartPane], sessionsEnded: Bool) async {
    guard !panes.isEmpty else { return }
    state = .restarting(.reopening)
    for (index, pane) in panes.enumerated() {
      if index > 0 { await Task.yield() }
      pane.reattach(sessionsEnded)
    }
  }

  /// The panes a restart left closed, to attach again: every one when it ended the sessions (a
  /// relay may not have exited yet), else only those whose process has exited. Never a run tab.
  static func closedPanes(_ panes: [DaemonRestartPane], sessionsEnded: Bool)
    -> [DaemonRestartPane]
  {
    panes.filter { $0.kind != .run && (sessionsEnded || $0.hasExited) }
  }

  private static func failureMessage(_ error: Error) -> String {
    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    logger.error("daemon restart failed: \(message, privacy: .public)")
    return sentence(message)
  }

  /// Reads whether a daemon answers, for Settings ▸ About.
  func refreshStatus() async {
    runningPID = await readStatus()
    statusKnown = true
  }
}

// MARK: - Live collaborators

extension DaemonRestart {
  /// The bundled CLI, against this Mac's daemon's socket: the one that answers, else where one
  /// would.
  static let liveRunner: Runner = { endSessions in
    let socket = try await MainActor.run {
      if let live = PersistentSessionService.shared.existingSocketPath(for: .daemon) {
        return live
      }
      return try PersistentSessionPaths.resolveSocketPath(backend: .daemon)
    }
    return try await WorkroomCLI.shared.daemonRestart(socket: socket, endSessions: endSessions)
  }

  /// Every open terminal on this Mac with a daemon session, in any window.
  static func livePanes() -> [DaemonRestartPane] {
    TerminalTabs.shared.allSurfaces.compactMap(pane(for:))
  }

  /// The pane `view` is to a restart of this Mac's daemon, nil when the restart doesn't touch it:
  /// torn down, without a session, on a remote host, or held by the retired Swift helper. Its
  /// owner is the one its attach already resolved and remembered (`backend(forSession:)`).
  static func pane(for view: GhosttySurfaceView) -> DaemonRestartPane? {
    let attachment = view.attachment
    guard !view.isTornDown, let session = attachment.sessionID,
      !attachment.service.isRemote(session),
      attachment.service.backend(forSession: session) == .daemon
    else { return nil }
    let kind: DaemonRestartPane.Kind
    if view.isRunSession {
      kind = .run
    } else if attachment.service.programResumeIsOn(), let record = attachment.tabResume() {
      kind = .agent(record.displayName)
    } else {
      kind = .shell
    }
    return DaemonRestartPane(kind: kind, hasExited: view.processHasExited) {
      [weak view] sessionsEnded in
      // A surface not made yet (a tab never shown) makes its session when it is, as it would
      // have anyway.
      guard let view, !view.isTornDown, view.surface != nil else { return }
      view.attachment.isRestored = true
      // Only a restart that ended the terminals says so; any other keeps the generic notice.
      if sessionsEnded { view.attachment.reopensAfterDaemonRestart = true }
      view.attachment.reattach()
    }
  }

  /// Drops this Mac's service connection and makes it again, so repository reads negotiate with
  /// the new daemon; then wakes what waits on a new local daemon (`LocalDaemonHandOffs`): the
  /// Agents view's program-status subscription. Each window then reads its repositories again.
  /// Returns whether a daemon answers.
  static func refreshLiveConnection() async -> Bool {
    let manager = HostConnectionManager.shared
    if let lease = await manager.snapshot(for: .local).lease { await manager.disconnect(lease) }
    // Made before the wake, so the subscriptions it wakes find it up. Starts a daemon when none
    // answers.
    let answers = (try? await LocalDaemonVCS.shared.programStatus()) != nil
    LocalDaemonHandOffs.shared.completed()
    for store in WindowRegistry.shared.allStores {
      refreshWindow(store)
      // Not awaited: a `list` per window, bounded at 5 s, needn't hold the result.
      Task { await store.reloadIfStale(minInterval: 0) }
    }
    return answers
  }

  /// What a window reads again once the connection is made again: its History, its remote state,
  /// and the Changes of the repository it follows, which no sweep covers.
  static func refreshWindow(_ store: AppStore) {
    store.refreshHistoryIfActive()
    store.refreshRemoteStateIfActive()
    store.refreshFollowedRepository()
  }

  /// The daemon's pid from its socket's listener (`LOCAL_PEERPID`): connecting asks it nothing.
  static let liveStatus: @Sendable () async -> Int32? = {
    guard
      let socket = await MainActor.run(body: {
        PersistentSessionService.shared.existingSocketPath(for: .daemon)
      })
    else { return nil }
    return try? await runBlocking { peerPID(socket: socket) }
  }

  nonisolated static func peerPID(socket: String) -> Int32? {
    guard var address = PersistentSessionControlClient.address(for: socket) else { return nil }
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    let connected = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
      }
    }
    guard connected else { return nil }
    var pid: pid_t = 0
    var length = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else {
      return nil
    }
    return pid
  }
}
