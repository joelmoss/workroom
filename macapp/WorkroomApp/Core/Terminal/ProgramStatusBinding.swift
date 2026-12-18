import DaemonConnection
import Foundation
import WorkroomDomain

/// Binds one window's terminal tabs to the program status their sessions report (#358,
/// `docs/program-status.md`): puts the monitor's rollup on every tab attached to a session that
/// changed, marks finished and failed records seen as focus moves, and tells the sessions' owner
/// what each run tab's session says (#522). `TerminalPanes` follows a host here when it makes or
/// adopts a daemon-backed tab, and hands it each surface's focus changes.
@MainActor
final class ProgramStatusBinding {
  private let access: TerminalTabAccess

  /// Where pane indicators read program status from. Tests swap in their own.
  var monitor: ProgramStatusMonitor = .shared
  /// The sessions' `PersistentSessionService`, asked of `TerminalPanes` each time, as
  /// `PaneLiveState` asks it.
  private let currentSessionService: @MainActor () -> PersistentSessionService
  private var sessionService: PersistentSessionService { currentSessionService() }
  private var listener: UUID?
  /// Tabs where a `done` arrived while they had focus: it is marked seen when focus leaves, so a
  /// finish the user watched happen leaves no checkmark behind.
  private var watchedDone: Set<TerminalTab.ID> = []

  init(
    access: TerminalTabAccess,
    sessionService: @escaping @MainActor () -> PersistentSessionService
  ) {
    self.access = access
    currentSessionService = sessionService
  }

  /// Forget a tab that left the window (close, reap, hand-off): a finish it watched is not marked
  /// seen by a focus change it will not get here.
  func forget(_ tabID: TerminalTab.ID) {
    watchedDone.remove(tabID)
  }

  /// Hear the monitor's changes (once per window) and have it watch `host`.
  func follow(_ host: HostID) {
    if listener == nil {
      listener = monitor.addListener { [weak self] change in
        guard let self else { return }
        // One snapshot for both: the rollups written first change no tab's session or launch,
        // the only fields the run status reads.
        let terminals = access.terminals()
        applyProgramStatus(change.sessions, to: terminals)
        applyRunStatus(change, to: terminals)
      }
    }
    monitor.watch(host)
  }

  /// Tells `AppStore` what each run tab's session on `change.host` now says (#522): its run's state
  /// when the daemon has one, or that the session is gone. Gone is known only from what the host
  /// said, a snapshot that did not name the session or an `ended` for it, never from a monitor that
  /// has not heard from the host yet.
  func applyRunStatus(_ change: ProgramStatusMonitor.Change) {
    applyRunStatus(change, to: access.terminals())
  }

  private func applyRunStatus(
    _ change: ProgramStatusMonitor.Change,
    to terminals: [(target: TerminalTarget.ID, tab: TerminalTab.ID, state: TerminalState)]
  ) {
    for (targetID, tabID, state) in terminals {
      guard state.launch.isRunSession, let sessionID = state.sessionID,
        (sessionService.remoteHost(of: sessionID) ?? .local) == change.host,
        change.isSnapshot || change.sessions.contains(sessionID)
      else { continue }
      reportRunStatus(of: sessionID, tab: tabID, target: targetID, gone: true)
    }
  }

  /// What the monitor already knows about a run tab that has just appeared (a restore, after its
  /// host's snapshot may have come): its state, or that it is gone once the host has answered.
  func reportRunStatus(tab tabID: TerminalTab.ID, target: TerminalTarget) {
    guard let state = access.state(tabID, target.id), state.launch.isRunSession,
      let sessionID = state.sessionID
    else { return }
    reportRunStatus(
      of: sessionID, tab: tabID, target: target.id,
      gone: monitor.hasSnapshot(of: target.hostID))
  }

  /// `gone`: whether a session the monitor does not hold may be reported as gone.
  private func reportRunStatus(
    of sessionID: UUID, tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID, gone: Bool
  ) {
    if let run = monitor.run(for: sessionID) {
      access.raise(.runStatus(targetID, tabID, run))
    } else if gone, !monitor.hasSession(sessionID) {
      access.raise(.runSessionGone(targetID, tabID))
    }
  }

  /// Puts the monitor's rollup, and its resume record (#824), on every tab of `terminals`
  /// attached to `sessions`, and tells a pane that resumed its program whether it started or
  /// failed at once (#825).
  private func applyProgramStatus(
    _ sessions: Set<UUID>,
    to terminals: [(target: TerminalTarget.ID, tab: TerminalTab.ID, state: TerminalState)]
  ) {
    for (targetID, tabID, state) in terminals {
      guard let sessionID = state.sessionID, sessions.contains(sessionID) else { continue }
      let focused = access.surface(tabID)?.isEffectivelyFocused == true
      monitor.releaseForTerminal(sessionID, focused: focused)
      let rollup = monitor.rollup(for: sessionID)
      let resume = resume(of: sessionID, keeping: state.resume)
      if rollup != state.programStatus || resume != state.resume {
        if focused, rollup?.done != nil, state.programStatus?.done == nil {
          watchedDone.insert(tabID)
        }
        access.mutate(tabID, targetID) {
          $0.programStatus = rollup
          $0.resume = resume
        }
      }
      // After the record is written: a failed or declined resume forgets the record it wrote.
      guard let attachment = access.surface(tabID)?.attachment else { continue }
      // A remote pane that offered its record (#826) learns first whether this daemon made the
      // session again with it.
      attachment.sessionHeard(boot: monitor.resume(for: sessionID)?.boot)
      if monitor.resumeFailed(for: sessionID) {
        attachment.resumeFailed()
      } else if monitor.resumeStarted(for: sessionID) {
        attachment.resumeStarted()
      } else if monitor.resumeDeclined(for: sessionID) {
        attachment.resumeDeclined()
      } else {
        // The session's daemon has said something, and nothing of the resume yet: the pane's
        // own wait starts now (`resumeFallback`).
        attachment.sessionReported()
      }
    }
  }

  /// A tab whose resume was declined or failed (#825) forgets the record it ran, so a stale command
  /// does not resume again after the next restart: it keeps only a record its session's daemon
  /// holds now, which a program that started and reported again has.
  func forgetResume(tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID) {
    guard let sessionID = access.state(tabID, targetID)?.sessionID else { return }
    access.mutate(tabID, targetID) { $0.resume = self.resume(of: sessionID, keeping: nil) }
  }

  /// A tab pointed at another session (Detached sessions > Active tab) shows that session's
  /// status at once, not the old one's until the new session next changes.
  func refreshProgramStatus(tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID) {
    guard let state = access.state(tabID, targetID), let sessionID = state.sessionID else {
      return
    }
    watchedDone.remove(tabID)
    monitor.releaseForTerminal(
      sessionID, focused: access.surface(tabID)?.isEffectivelyFocused == true)
    let rollup = monitor.rollup(for: sessionID)
    let resume = resume(of: sessionID, keeping: state.resume)
    access.mutate(tabID, targetID) {
      $0.programStatus = rollup
      $0.resume = resume
    }
  }

  /// The resume record a tab attached to `sessionID` saves (#824), given what it holds now: what
  /// the session's daemon last said of it, or `current` while it says nothing of the session (not
  /// heard of yet, ended, or its daemon or host gone), so a session that ends never takes it.
  func resume(of sessionID: UUID, keeping current: ResumeRecord?) -> ResumeRecord? {
    guard let said = monitor.resume(for: sessionID) else { return current }
    return Self.resume(current, after: said.report, boot: said.boot)
  }

  /// `current` once a daemon numbering its sessions `boot` has said `report` of its session's
  /// resume record. A record replaces it. No record clears it only from the daemon that told it:
  /// a daemon that started over (a reboot, a crash, a host restart) has a new shell under the
  /// same id, which has nothing to resume yet, and the pane still has the record it left. One
  /// that says nothing (a daemon that predates records) leaves it.
  nonisolated static func resume(
    _ current: ResumeRecord?, after report: ProgramResumeReport, boot: String
  ) -> ResumeRecord? {
    switch report {
    case .unknown: return current
    case .none: return current?.boot == boot ? nil : current
    case .record(let record):
      return ResumeRecord(
        argv: record.argv, cwd: record.cwd, reportedAt: record.reportedAt, boot: boot)
    }
  }

  /// Focus moving into a pane marks its finished and failed records seen; a finish watched while
  /// focused is marked seen when focus leaves. A status arriving in an already focused pane is not.
  func focusChanged(_ focused: Bool, tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID)
  {
    if focused { access.raise(.terminalSeen(targetID, tabID)) }
    guard let state = access.state(tabID, targetID), let sessionID = state.sessionID else {
      return
    }
    monitor.releaseForTerminal(sessionID, focused: focused)
    if focused {
      watchedDone.remove(tabID)
      if let status = state.programStatus, status.done != nil || status.error != nil {
        monitor.seen(sessionID)
      }
    } else if watchedDone.remove(tabID) != nil {
      monitor.seen(sessionID, states: ["done"])
    }
  }

  /// Every tab attached to `session`, and whether the user is looking at it now.
  func attachments(of session: UUID) -> [(
    target: TerminalTarget.ID, tab: TerminalTab.ID, focused: Bool
  )] {
    access.terminals().compactMap { targetID, tabID, state in
      guard state.sessionID == session else { return nil }
      return (targetID, tabID, access.surface(tabID)?.isEffectivelyFocused == true)
    }
  }

  /// Clear status (the tab's and the sidebar row's context menu): the escape hatch for a program
  /// that left a stale request behind.
  func clearProgramStatus(tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID) {
    guard let sessionID = access.state(tabID, targetID)?.sessionID else { return }
    monitor.clear(sessionID)
  }

  /// The UI-test fixture's seam (`UITestFixture.seedProgramStatus`): a fixture pane has no session
  /// (`TerminalPersistentSessionPolicy`), so give it one and seed its records straight into the
  /// monitor, which then reaches the tab as a real status event would.
  func seedForFixture(
    tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID, host: HostID,
    records: [ProgramStatusRecord], stale: Bool
  ) {
    let session = UUID()
    access.mutate(tabID, targetID) { $0.sessionID = session }
    follow(host)
    monitor.seed(session, host: host, records: records, stale: stale)
  }

  /// How the UI-test fixture's resume goes (`UITestFixture.seedResume`).
  enum FixtureResume {
    /// The program started.
    case started
    /// It started, then exited with an error at once.
    case failed
    /// The daemon declined it: the shell never ran Workroom's hook.
    case declined
  }

  /// The UI-test fixture's seam for a resume (#825, `UITestFixture.seedResume`): the tab's pane
  /// waits on `program` as a launch that handed its record to the relay does, and its session's
  /// daemon then says how it went (`outcome`), as a real status event would.
  func seedResumeForFixture(
    tab tabID: TerminalTab.ID, target targetID: TerminalTarget.ID, program: String,
    outcome: FixtureResume
  ) {
    let session = UUID()
    access.mutate(tabID, targetID) { $0.sessionID = session }
    follow(.local)
    access.surface(tabID)?.attachment.awaitResume(of: program)
    switch outcome {
    case .started:
      monitor.seed(session, records: [], resumeStarted: true)
    case .failed:
      monitor.seed(session, records: [], resumeStarted: true)
      monitor.seed(session, records: [], resumeFailed: true, resumeStarted: true)
    case .declined:
      monitor.seed(session, records: [], resumeDeclined: true)
    }
  }
}
