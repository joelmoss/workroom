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
  /// Attach it again as a restored pane, once the new daemon runs.
  let reattach: @MainActor () -> Void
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

/// Restarts this Mac's session daemon at the user's asking: Workroom ▸ Restart Daemon… and
/// Settings ▸ About ▸ Session daemon both come here, so one restart runs at a time.
///
/// It asks the CLI first to keep every terminal (`workroom daemon restart`), which loses nothing,
/// so nothing is confirmed first. A daemon that can't keep them (`SessionsWouldEnd`: stuck on a
/// repository command or a mount, too old to hand off, not answering) is restarted only once the
/// user confirms, with what that does to the terminals open here, counted from this app's own
/// local panes. After any restart the app's local service connection is dropped and made again,
/// so repository reads and the Agents view recover without a relaunch. After one that ended the
/// terminals, every local pane attaches again as a restored pane does at launch
/// (`PaneSessionAttachment.launch`): its session is gone, so a coding agent with a resume record
/// resumes, a run tab comes back stopped, and any other terminal starts a new shell. Its resume
/// launch file is written then, after the new daemon's start swept the old ones. A pane on a
/// remote host is never touched: this restarts this Mac's daemon only.
@MainActor
final class DaemonRestart: ObservableObject {
  /// Where the restart was asked for: the menu says how it went in an alert, Settings in its row.
  enum Origin { case menu, settings }

  enum State: Equatable {
    case idle
    /// The restart is being asked whether to end the terminals.
    case confirming
    case restarting
    /// It restarted: what to say, "Daemon restarted. Terminals kept.".
    case done(String)
    /// It didn't: the CLI's message.
    case failed(String)
  }

  /// What the user is asked before a restart ends the daemon's terminals.
  struct Confirmation: Equatable {
    let title: String
    let message: String
    let plan: DaemonRestartPlan
  }

  /// Runs `workroom daemon restart`, with `--end-sessions` when `endSessions`.
  typealias Runner = @Sendable (_ endSessions: Bool) async throws -> DaemonRestartReport

  @Published private(set) var state: State = .idle
  /// The running daemon's process id, nil when none answers; read by `refreshStatus`.
  @Published private(set) var runningPID: Int32?
  /// Whether `refreshStatus` has answered yet.
  @Published private(set) var statusKnown = false

  /// Whether a restart is under way, being confirmed or run: neither entry point starts another.
  var isBusy: Bool { state == .confirming || state == .restarting }

  private let runner: Runner
  private let panes: @MainActor () -> [DaemonRestartPane]
  private let refreshConnection: @MainActor () async -> Void
  private let confirm: @MainActor (Confirmation) async -> Bool
  private let report: @MainActor (Origin, State) -> Void
  private let status: @Sendable () async -> Int32?

  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  init(
    runner: @escaping Runner,
    panes: @escaping @MainActor () -> [DaemonRestartPane],
    refreshConnection: @escaping @MainActor () async -> Void,
    confirm: @escaping @MainActor (Confirmation) async -> Bool,
    report: @escaping @MainActor (Origin, State) -> Void = { _, _ in },
    status: @escaping @Sendable () async -> Int32? = { nil }
  ) {
    self.runner = runner
    self.panes = panes
    self.refreshConnection = refreshConnection
    self.confirm = confirm
    self.report = report
    self.status = status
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
          }, panes: { [] }, refreshConnection: {}, confirm: { _ in false })
      }
    #endif
    return DaemonRestart(
      runner: liveRunner, panes: livePanes, refreshConnection: refreshLiveConnection,
      confirm: presentConfirmation, report: presentResult, status: liveStatus)
  }()

  /// Restarts the daemon, asking first only when that ends its terminals. Returns once it has
  /// restarted, failed, or the user said no. Does nothing while another is under way.
  func restart(from origin: Origin) async {
    guard !isBusy else { return }
    state = .restarting
    let ended: State
    do {
      let result: DaemonRestartReport
      do {
        result = try await runner(false)
      } catch WorkroomCLIError.sessionsWouldEnd(let why, _) {
        Self.logger.notice(
          "daemon restart: it can't keep its terminals (\(why.reason, privacy: .public))")
        state = .confirming
        guard await confirm(Self.confirmation(why, plan: DaemonRestartPlan(panes()))) else {
          state = .idle
          return
        }
        state = .restarting
        result = try await runner(true)
      }
      ended = .done(await finish(result))
    } catch {
      let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      Self.logger.error("daemon restart failed: \(message, privacy: .public)")
      ended = .failed(message)
    }
    state = ended
    report(origin, ended)
    await refreshStatus()
  }

  /// The restart went in: the connection is made again, and the panes whose sessions it ended
  /// attach again. Returns what to say.
  private func finish(_ result: DaemonRestartReport) async -> String {
    Self.logger.notice(
      """
      daemon restart: \(result.outcome.rawValue, privacy: .public), pid \(result.pid) \
      (was \(result.previousPID.map(String.init) ?? "none", privacy: .public))
      """)
    // Counted before anything attaches again: a resume that is declined forgets its record.
    let ended = result.outcome == .keptSessions ? [] : panes()
    // The panes first: their attach needs only the new daemon, which the CLI waited for.
    for pane in ended { pane.reattach() }
    await refreshConnection()
    return Self.resultText(result.outcome, plan: DaemonRestartPlan(ended))
  }

  /// Reads whether a daemon answers, for Settings ▸ About.
  func refreshStatus() async {
    runningPID = await status()
    statusKnown = true
  }

  // MARK: Words

  static let confirmationTitle = "Restart the daemon and end its terminals?"
  static let confirmButton = "End Terminals and Restart"

  static func confirmation(_ why: SessionsWouldEnd, plan: DaemonRestartPlan) -> Confirmation {
    Confirmation(
      title: confirmationTitle,
      message: reasonSentence(why.reason) + "\n\n" + planSentences(plan),
      plan: plan)
  }

  /// Why the daemon can't keep its terminals, in one plain sentence.
  static func reasonSentence(_ reason: String) -> String {
    switch reason {
    case "repository_busy": "A repository command is still running, or the daemon is stuck."
    case "filesystem_stuck": "A file lookup is stuck on a mount."
    case "predates_hand_off": "The running daemon is too old to hand its terminals over."
    case "unresponsive": "The daemon isn't answering."
    default: "The daemon can't hand its terminals over to a new one right now."
    }
  }

  /// What restarting does to the terminals open here.
  static func planSentences(_ plan: DaemonRestartPlan) -> String {
    let ends = "Restarting ends every terminal on this Mac."
    guard !plan.isEmpty else { return ends + " None is open in Workroom now." }
    var parts: [String] = []
    if !plan.agents.isEmpty {
      let names = plan.agents
      if names.count <= 3, Set(names).count == names.count {
        parts.append(
          list(names) + " will resume where \(names.count == 1 ? "it was" : "they were")")
      } else {
        parts.append("\(names.count) coding agents will resume where they were")
      }
    }
    if plan.shells > 0 {
      parts.append(
        plan.shells == 1
          ? "1 terminal will start a new shell" : "\(plan.shells) terminals will start new shells")
    }
    if plan.runs > 0 {
      parts.append(
        plan.runs == 1 ? "1 run command will stop" : "\(plan.runs) run commands will stop")
    }
    let sentence = list(parts)
    return ends + " " + sentence.prefix(1).uppercased() + sentence.dropFirst() + "."
  }

  /// "a", "a and b", "a, b, and c".
  private static func list(_ items: [String]) -> String {
    switch items.count {
    case 0: ""
    case 1: items[0]
    case 2: "\(items[0]) and \(items[1])"
    default: items.dropLast().joined(separator: ", ") + ", and " + items[items.count - 1]
    }
  }

  /// What a restart that went in says.
  static func resultText(_ outcome: DaemonRestartReport.Outcome, plan: DaemonRestartPlan) -> String
  {
    let lead = outcome == .started ? "Daemon started." : "Daemon restarted."
    switch outcome {
    case .keptSessions:
      return lead + " Terminals kept."
    case .started, .endedSessions:
      if !plan.agents.isEmpty {
        let count = plan.agents.count
        return lead + " \(count) \(count == 1 ? "agent" : "agents") resuming."
      }
      return plan.isEmpty ? lead : lead + " Terminals started new shells."
    }
  }

  static let failureTitle = "Couldn't restart the daemon"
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
    TerminalTabs.shared.allSurfaces.compactMap { view in
      let attachment = view.attachment
      guard !view.isTornDown, let session = attachment.sessionID,
        !attachment.service.isRemote(session)
      else { return nil }
      let kind: DaemonRestartPane.Kind
      if view.isRunSession {
        kind = .run
      } else if attachment.service.programResumeIsOn(), let record = attachment.tabResume() {
        kind = .agent(record.displayName)
      } else {
        kind = .shell
      }
      return DaemonRestartPane(kind: kind) { [weak view] in
        // A surface not made yet (a tab never shown) makes its session when it is, as it would
        // have anyway.
        guard let view, !view.isTornDown, view.surface != nil else { return }
        view.attachment.isRestored = true
        view.attachment.reattach()
      }
    }
  }

  /// Drops this Mac's service connection and makes it again, so repository reads negotiate with
  /// the new daemon; then wakes what waits on a new local daemon (`LocalDaemonHandOffs`): the
  /// Agents view's program-status subscription. Each window then reads its repositories again.
  static func refreshLiveConnection() async {
    let manager = HostConnectionManager.shared
    if let lease = await manager.snapshot(for: .local).lease { await manager.disconnect(lease) }
    // Made before the wake, so the subscriptions it wakes find it up.
    _ = try? await LocalDaemonVCS.shared.programStatus()
    LocalDaemonHandOffs.shared.completed()
    for store in WindowRegistry.shared.allStores {
      store.refreshHistoryIfActive()
      store.refreshRemoteStateIfActive()
      // Not awaited: a `list` per window, bounded at 5 s, needn't hold the result.
      Task { await store.reloadIfStale(minInterval: 0) }
    }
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

  /// The confirmation, as a sheet on the window the restart was asked from (the main window from
  /// the menu, Settings from its row), else an app-modal alert.
  static func presentConfirmation(_ confirmation: Confirmation) async -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = confirmation.title
    alert.informativeText = confirmation.message
    alert.addButton(withTitle: confirmButton).hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    return await present(alert) == .alertFirstButtonReturn
  }

  /// The menu's restart says how it went; Settings says so in its row instead.
  static func presentResult(_ origin: Origin, _ state: State) {
    guard origin == .menu else { return }
    let alert = NSAlert()
    switch state {
    case .done(let text):
      // "Daemon restarted." as the title, what became of the terminals under it.
      alert.alertStyle = .informational
      let (title, detail) = splitResult(text)
      alert.messageText = title
      alert.informativeText = detail
    case .failed(let message):
      alert.alertStyle = .warning
      alert.messageText = failureTitle
      alert.informativeText = message
    default:
      return
    }
    Task { _ = await present(alert) }
  }

  /// A result's first sentence, and the rest ("" when there is none).
  static func splitResult(_ text: String) -> (String, String) {
    guard let end = text.range(of: ". ") else { return (text, "") }
    return (String(text[..<end.lowerBound]) + ".", String(text[end.upperBound...]))
  }

  private static func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible,
      window.attachedSheet == nil
    else { return alert.runModal() }
    return await withCheckedContinuation { continuation in
      alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
    }
  }
}
