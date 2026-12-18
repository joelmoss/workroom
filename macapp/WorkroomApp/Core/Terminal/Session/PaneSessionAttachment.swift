import Foundation
import WorkroomDomain
import os

/// What a `PaneSessionAttachment` needs from the surface it attaches: `GhosttySurfaceView`, or a
/// test's stand-in, so the attach and reconnect rules are tested without an `NSView`.
@MainActor
protocol PaneSessionSurface: AnyObject {
  /// Set once the pane closed: it must never attach again (issue #7 phantom respawn).
  var isTornDown: Bool { get }
  /// Whether the surface's child process, the attach, still runs.
  var hasLiveProcess: Bool { get }
  /// A toast over the pane, for news about its session (#459).
  func showPaneNotice(_ message: String)
  /// Free the surface and create it again, which attaches anew through `launch`.
  func respawnSurface()
}

/// The daemon session a terminal pane attaches to, and when it attaches again: what the surface
/// launches instead of a login shell, the remote reconnect after a lost link (#241, #392, #507), and
/// the re-attach on wake or a network change. The surface asks it; the session policy lives here.
@MainActor
final class PaneSessionAttachment {
  private static let logger = Logger(
    subsystem: "com.developwithstyle.workroom", category: "PersistentSession")

  /// What a pane attached to a session runs instead of a login shell.
  struct Launch {
    let command: String
    let environment: [(key: String, value: String)]
  }

  /// Where this pane's session is attached and ended. `TerminalPanes` sets its own
  /// `sessionService` here when it makes the pane, before the surface can launch.
  var service: PersistentSessionService
  /// The surface it attaches. Weak: the surface owns its attachment.
  weak var surface: (any PaneSessionSurface)?

  /// Names this pane's attach (`PersistentSessionService.attachCommand(by:)`), so only this pane
  /// clears it. Not its object identity, which a later view can reuse once this one is freed.
  let token = UUID()
  /// Where `sessionID` is read: the pane's tab (`TerminalState.sessionID`), which
  /// `TerminalPanes` points this at when it makes the tab. Read by the tab's id from the app's tab
  /// records, so it follows the tab through a move between windows. Nil for a surface no tab owns.
  var tabSessionID: @MainActor () -> UUID? = { nil }
  /// Daemon session this pane attaches to: its tab's, never a copy. When set and the helper is
  /// available, the surface launches `workroom-session attach` instead of a login shell.
  var sessionID: UUID? { tabSessionID() }
  /// Whether `sessionID` was carried over from a previous launch rather than minted for this pane.
  /// Only a restored id can name a session that has since died, and only a restored id is
  /// re-checked before attaching — asking about a fresh one would refuse every new pane, since no
  /// helper holds an id that has never existed.
  var isRestored = false
  /// Set by a daemon restart that ended this pane's session (`DaemonRestart`), for its next launch
  /// only: that launch's new shell says the restart was why (`replacedNotice`).
  var reopensAfterDaemonRestart = false
  /// What this launch's pane says when it got a new shell in place of its gone session.
  private var replacedNotice = PaneNoticeToast.sessionReplaced
  /// Project / workroom / tab / title metadata sent on attach.
  var metadata: [(key: String, value: String)] = []
  /// Where the tab's resume record is read (ADR 0082, #825): `TerminalState.resume`, by the tab's
  /// id, as `tabSessionID` is. Nil for a surface no tab owns.
  var tabResume: @MainActor () -> ResumeRecord? = { nil }
  /// Forgets the tab's resume record once this pane's resume was declined or failed (#825), so a
  /// stale command does not resume again after the next restart. `TerminalPanes` points it at the
  /// window that holds the tab (`ProgramStatusBinding.forgetResume`).
  var forgetTabResume: @MainActor () -> Void = {}
  /// The pane discards the old foreground and checks the reattached session even without an OSC title.
  var willReattach: @MainActor () -> Void = {}
  /// A record this pane's new session is made with (#772): a tab opened to resume a coding agent's
  /// conversation (`TerminalPanes.addTab(for:resuming:)`), run whatever "Resume programs after a
  /// restart" says, since the user asked for it now; never saved. Every launch hands it again,
  /// as a restored pane's gone session's, until the session's daemon first says anything of the
  /// session (`sessionHeard`): a remote pane whose first attach never reached its host (ssh's 255,
  /// a host offline or still waking) makes the session with it on the next. Once the session is
  /// there no daemon runs it again (the local one finds the session owned, a host's makes it
  /// only if it is gone), and once it is heard it goes, with its pane restored from then on.
  var launchResume: ResumeRecord?
  /// Told once when `launchResume` came to nothing (#772): the attach could never be made, the
  /// pane closed or stopped reconnecting before its session was heard, or the daemon declined or
  /// failed the resume. The Agents list then offers Resume again (`AgentResumesInFlight`).
  var launchResumeFailed: @MainActor () -> Void = {}

  /// Where this pane's last launch stands on resuming its program (#825), by its toast's name.
  enum ResumeState: Equatable {
    /// A remote pane's record handed to its client (#826), which sends it with its first attach:
    /// only the host knows whether the session is gone. Its daemon numbering the session other
    /// than `boot`, the record's, says it made the session again (a host restart), which then
    /// awaits its start as a local one does; the same says it was live, and it stays as it is.
    case offered(program: String, boot: String)
    /// Handed to the relay; nothing has said yet whether it started.
    case awaiting(program: String)
    /// The daemon said it started, and the pane said "Resumed".
    case started(program: String, at: Date)
    /// The daemon declined it, and the pane said it got a new shell and forgot the record; a start
    /// or a failure heard soon after still corrects that.
    case declined(program: String, at: Date)
    /// Nothing said how it went within `resumeConfirmationWait`, and the pane said it got a new
    /// shell, but kept the record: the daemon waits on a shell whose Workroom hook loaded for as
    /// long as it lives (a passphrase answered minutes later), so a start or failure it says
    /// later, however late, still corrects the toast, and a decline it says still forgets it.
    case unconfirmed(program: String)
  }
  private(set) var resumeState: ResumeState?
  /// The wait that turns an unconfirmed resume into a declined one, once it has started
  /// (`sessionReported`).
  private var resumeConfirmation: DispatchWorkItem?
  /// How long a resume waits, once its session's daemon has first said anything of the session,
  /// for it to say the program started or that it declined the resume, before the pane says it got
  /// a new shell anyway, keeping the record (`resumeUnconfirmed`). Only a fallback: for a shell
  /// that never loaded Workroom's hook the daemon declines the resume itself, at its first prompt
  /// or, for one whose prompt sends no OSC 133, 30 s after the session started
  /// (`resume::DECLINE_AFTER`), and it publishes the session's first status as it starts it, so
  /// this clock starts then too. It outlasts that wait, so it speaks only where the daemon says
  /// neither: a shell whose hook loaded and is still starting (the daemon waits for it with no
  /// deadline), one whose startup files keep the loaded hook from running (`exec fish` at the end
  /// of `.zshrc`, the accepted cost: the record stays, and this says so at each restart), a link
  /// that dropped, a daemon replaced meanwhile. It is counted from that first word rather than from
  /// `launch`, so hidden tabs restored together on a cold disk, whose login shells start slowly,
  /// never time out before their daemon has decided.
  static let resumeConfirmationWait: TimeInterval = 45
  /// This pane's: a test seam, so a test runs out the wait itself (`resumeUnconfirmed`).
  var resumeConfirmationWait = PaneSessionAttachment.resumeConfirmationWait
  /// How long after a resume's "Resumed" toast, or a decline the daemon said, a failure or start
  /// heard still changes it: the daemon says a failure within 5 s of the program starting, and once
  /// it has declined a resume (claiming the launch file) it can't say the program started at all,
  /// so this is only for an app that heard late, past which it says nothing. An unconfirmed
  /// resume's toast has no such limit (`ResumeState.unconfirmed`).
  static let resumeFailureWindow: TimeInterval = 30

  /// When a remote pane reattaches after its ssh exits 255, and when it stops trying.
  private var backoff = RemoteReconnectBackoff()
  /// When this pane last attached, to tell a link that dropped after a while (start the backoff
  /// again) from one that never came up (keep backing off).
  private var lastAttachAt = Date.distantPast
  /// Whether the last attach was up long enough to count as a link that was up, so attaching again
  /// is a restored pane's (`reconnectIfTheLinkDropped`).
  private var linkWasUp: Bool {
    Date().timeIntervalSince(lastAttachAt) > RemoteReconnectBackoff.ceiling
  }
  /// Whether the app's own reconnect started the current attach, so one that brings back a
  /// restored session keeps trying when it is killed before ssh exits (#507).
  private var attachedByTheAppsReconnect = false
  /// The reconnect waiting out its delay, cancelled by any other reattach so the pane does not
  /// attach twice, and by closing the pane.
  private(set) var pendingReconnect: DispatchWorkItem?

  /// `RemoteLinkMonitor`'s, for the pane's lifetime: a hidden tab or a detached pane keeps its ssh
  /// while it is in no window. `nonisolated(unsafe)` only so `deinit` can remove it.
  nonisolated(unsafe) private var remoteLinkObserver: NSObjectProtocol?

  /// Test seam: forces `isReattachingAfterLinkLoss`.
  var reattachingOverrideForTesting: Bool?

  #if DEBUG
    /// Whether this is a plain UI-test fixture pane (`launch`). A seam, so a hosted test, which is
    /// no fixture launch, can be one.
    var isPlainFixturePane = TerminalPersistentSessionPolicy.isPlainFixturePane
  #endif

  init(service: PersistentSessionService = .shared) {
    self.service = service
    remoteLinkObserver = NotificationCenter.default.addObserver(
      forName: RemoteLinkMonitor.linksStale, object: nil, queue: .main
    ) { [weak self] note in
      let stale = note.userInfo?[RemoteLinkMonitor.staleHostsKey] as? Set<HostID> ?? []
      MainActor.assumeIsolated { self?.reattachAfterNetworkChange(staleHosts: stale) }
    }
  }

  deinit {
    if let remoteLinkObserver { NotificationCenter.default.removeObserver(remoteLinkObserver) }
  }

  /// Whether the pane may attach: it has a surface, and that surface was not torn down.
  private var surfaceIsLive: Bool { surface.map { !$0.isTornDown } ?? false }

  /// What the surface launches for its session, asked synchronously before it creates the surface;
  /// nil for a login shell (or the surface's own command).
  ///
  /// Non-nil is not strictly "a session was attached". A restored session that has since ended gets
  /// `workroomd attach --no-create`, which tells the user so and starts a new session in its place,
  /// or a plain shell if even that fails. The surface only uses the answer to decide whether to
  /// install a run command, and a pane with a persistent session is never a run-command pane
  /// (`TerminalPersistentSessionPolicy` excludes them), so the distinction costs nothing.
  func launch(workingDirectory: String, runCommand: String?, isRunSession: Bool) -> Launch? {
    // No session was requested for this pane — not a failure, nothing to log.
    guard let sessionID else { return nil }
    // Read once, by this launch: a later one (a reconnect, a reload) is no restart's doing.
    replacedNotice =
      reopensAfterDaemonRestart
      ? PaneNoticeToast.restartedWithDaemon : PaneNoticeToast.sessionReplaced
    reopensAfterDaemonRestart = false
    #if DEBUG
      // A plain UI-test fixture pane is a plain shell (`TerminalPersistentSessionPolicy`), though
      // its tab may carry an id that only keys seeded program status
      // (`ProgramStatusBinding.seedForFixture`). One pointed at a session is restored, and attaches.
      if isPlainFixturePane, !isRestored { return nil }
    #endif
    // A tab opened to resume a conversation (#772) has a new id no daemon holds. Until its daemon
    // has said anything of the session, each attach goes as a restored pane's whose session is
    // gone: asked for the session, refused, then made with the record, which runs in its folder.
    // The pane is not marked restored until then (`sessionHeard`): a first attach that never
    // reached a host must make the session on the next, not show it ended.
    let resuming = isRunSession ? nil : launchResume
    if resuming != nil {
      service.resumesRegardless.insert(sessionID)
      resumesRegardlessFor = sessionID
    }
    let restored = isRestored || resuming != nil

    // Ask the retired Swift helper once more, before committing to an attach, whether it still holds
    // this. It CREATES a session on attach for an id it does not hold, so a cached ownership answer
    // that has outlived its session would turn a reattach into a brand new shell with nothing to
    // mark it as one. A lost one drops its cached owner, so the attach below re-resolves to the
    // daemon, whose `--no-create` attach shows the session ended and starts a new one in its place.
    // See `confirmBeforeAttach`.
    service.confirmBeforeAttach(sessionID: sessionID, wasRestored: restored)
    // A run session that is gone is never replaced (#522, D2): its tab says the run ended. Any
    // other gone session is made again, running its tab's resume record in its folder when it has
    // one (ADR 0082, #825), which the relay is handed in a file; else it is a new shell. Its
    // "Resumed" waits for the daemon to say the program started (`resumeStarted`).
    // With "Resume programs after a restart" off (#827) no record goes: a gone session here is a
    // new shell, and on a host it has ended. The new shell forgets the record, as a declined
    // resume does: it is what the pane runs now, and the record would resume over it once the
    // setting is on again.
    endResume()
    forgetsRecordAfter = nil
    var resumeFile: String?
    let resumes = service.programResumeIsOn()
    let resumeRecord = resuming ?? (resumes ? tabResume() : nil)
    if !isRunSession, service.willReplaceRestoredSession(sessionID, wasRestored: restored) {
      // Once its new daemon says it has the session (`sessionHeard`): until then the app may
      // still hold what the gone daemon last said of it, which the record would be read back from.
      if !resumes, let record = tabResume() { forgetsRecordAfter = record.boot }
      if let record = resumeRecord,
        let file = service.writeResumeLaunch(
          record, for: sessionID, savedFolder: workingDirectory)
      {
        resumeFile = file
        awaitResume(of: record.displayName)
      } else {
        surface?.showPaneNotice(replacedNotice)
      }
    } else if !isRunSession, restored, service.isRemote(sessionID), let record = resumeRecord,
      let file = service.writeResumeLaunch(record, for: sessionID, savedFolder: workingDirectory)
    {
      // A remote pane's (#826): its host's daemon makes the session again with it only if it is
      // gone, and its status then says so.
      resumeFile = file
      offerResume(of: record.displayName, boot: record.boot)
    }
    // Deliberately NOT gated on `PersistentSessionService.isAvailable`, and
    // `PersistentSessionAttachGateTests` fails if that is ever reintroduced. `isAvailable` answers
    // for the backend a NEW session would go to, so it goes false whenever the daemon is unhealthy
    // — which is precisely when a session the retired Swift helper still holds most needs reaching.
    // Gating here rejected those panes before `attachCommand` could route them, defeating the
    // attach-only client in its own use case. `attachCommand(forSession:)` already answers nil when
    // the owning backend has no binary, so the global check bought nothing on this path.
    guard
      let attach = service.attach(
        forSession: sessionID, restored: restored, by: token)
    else {
      // A pane that expected a persisted session fell back to a plain login shell. Whatever the
      // helper-side session was doing is now orphaned/unreachable from this pane — worth a log
      // line since the resulting terminal otherwise looks identical to a normal fresh shell.
      Self.logger.error(
        """
        persistent session \(sessionID.uuidString, privacy: .public) unavailable \
        (no owning helper resolved); falling back to a plain shell
        """)
      // No relay will claim it.
      if let resumeFile { unlink(resumeFile) }
      endResume()
      // Nothing can make the session a conversation's resume was waiting on.
      dropLaunchResume()
      return nil
    }
    // A remote pane whose host's attach couldn't be built runs only a notice that says so (#826):
    // no relay claims the file this launch just wrote, which holds the record's arguments, so it
    // goes now rather than at a later write's hour-old sweep.
    if !attach.reachesSession, let file = resumeFile {
      unlink(file)
      resumeFile = nil
      endResume()
    }
    let command = attach.command
    var environment = service.launchEnvironment(
      sessionID: sessionID,
      workingDirectory: workingDirectory,
      metadata: metadata,
      runCommand: isRunSession ? runCommand : nil)
    if let resumeFile { environment.append((ResumeLaunchFile.variable, resumeFile)) }
    // A pane's first attach starts here, not in `reattach`: without this its `lastAttachAt` stays
    // `.distantPast`, and a first attach that never connected reads as a link that was up
    // (`reconnectIfTheLinkDropped`).
    lastAttachAt = Date()
    return Launch(command: command, environment: environment)
  }

  /// This pane's launch handed `program`'s record to the relay (#825): it says nothing until the
  /// daemon says whether the program started or the resume was declined, or, once the daemon has
  /// first said anything of the session (`sessionReported`), `resumeConfirmationWait` runs out.
  func awaitResume(of program: String) {
    endResume()
    resumeState = .awaiting(program: program)
  }

  /// This remote pane's launch handed `program`'s record, told by a daemon numbering its sessions
  /// `boot`, to its client (#826), which sends it with its first attach: it says nothing until the
  /// host's daemon says something of the session (`sessionHeard`).
  func offerResume(of program: String, boot: String) {
    endResume()
    resumeState = .offered(program: program, boot: boot)
  }

  /// The daemon of this pane's session said something of it, numbering its sessions `boot` (nil:
  /// nothing of it yet). A remote pane that offered its record (#826) learns from it whether the
  /// daemon made the session again with the record: one numbering its sessions other than the
  /// record's daemon did is a new daemon, after a host restart, whose session this pane's attach
  /// made, so the pane awaits its start; the record's own daemon held it live, so nothing resumed
  /// and the offer stays, saying nothing: it is inert, and a word from the old daemon heard after
  /// the relaunch can't cancel the new one's. A daemon's hand-off keeps its numbering.
  func sessionHeard(boot: String?) {
    // A conversation's resume (#772) has its session: no attach hands the record again, and every
    // later one is to that session, as a restored pane's is.
    if launchResume != nil {
      launchResume = nil
      isRestored = true
    }
    forgetResumesRegardless()
    // A new shell made while resume was off (#827) forgets its record once a daemon other than
    // the record's has the session: the gone one's last word would hand the record back.
    if let recorded = forgetsRecordAfter, let boot, boot != recorded {
      forgetsRecordAfter = nil
      forgetTabResume()
    }
    guard case .offered(let program, let offered) = resumeState, let boot, boot != offered
    else { return }
    awaitResume(of: program)
  }

  /// The boot of the record this pane forgets once another daemon has its session (#827): set when
  /// it was given a new shell with resume off.
  private var forgetsRecordAfter: String?

  /// The session this pane's `launchResume` put in the service's `resumesRegardless`, so it is
  /// taken out again whatever the tab's session reads by then (#772).
  private var resumesRegardlessFor: UUID?

  /// Out of the service's `resumesRegardless` (#772): its record was handed over, or never will be.
  private func forgetResumesRegardless() {
    guard let session = resumesRegardlessFor else { return }
    resumesRegardlessFor = nil
    service.resumesRegardless.remove(session)
  }

  /// `launchResume` will never make this pane's session (#772): no attach can be made, the pane
  /// stopped reconnecting or closed, or it was pointed at another session.
  private func dropLaunchResume() {
    launchResume = nil
    forgetResumesRegardless()
    launchResumeCameToNothing()
  }

  /// Tells `launchResumeFailed`, once.
  private func launchResumeCameToNothing() {
    let told = launchResumeFailed
    launchResumeFailed = {}
    told()
  }

  /// The pane's session's daemon said something of it, and nothing yet of its resume (#825): the
  /// fallback wait starts, once.
  func sessionReported() {
    guard case .awaiting = resumeState, resumeConfirmation == nil else { return }
    let wait = DispatchWorkItem { [weak self] in self?.resumeUnconfirmed() }
    resumeConfirmation = wait
    DispatchQueue.main.asyncAfter(deadline: .now() + resumeConfirmationWait, execute: wait)
  }

  /// The daemon declined the resume this pane's session was started for (#825): its folder is
  /// gone, its shell has no Workroom hook, or the hook never loaded. The pane says it got a new
  /// shell, once, and the tab forgets the record, which would be declined again at every restart.
  /// One heard after the fallback already said so forgets the record without a second toast.
  func resumeDeclined() {
    switch resumeState {
    case .awaiting(let program):
      decline(program)
    case .unconfirmed(let program):
      resumeState = .declined(program: program, at: Date())
      forgetTabResume()
      launchResumeCameToNothing()
    default:
      return
    }
  }

  /// The daemon said the program this pane's session was started to resume really started
  /// (#825): the pane says "Resumed", once. One heard after the fallback ran out, however late
  /// (a passphrase answered minutes later), or soon after a decline, corrects the new-shell toast;
  /// a record a decline forgot comes back with the daemon's own, which a started program has.
  func resumeStarted() {
    switch resumeState {
    case .awaiting(let program), .unconfirmed(let program):
      confirmResume(of: program)
    case .declined(let program, let at) where Self.isRecent(at):
      confirmResume(of: program)
    default:
      return
    }
  }

  /// The daemon said the program this pane's session was started to resume exited with an error
  /// at once (#825): the pane says "Couldn't resume", once, and only for a resume this pane
  /// launched lately, and the tab forgets the record, which would fail again after a restart.
  func resumeFailed() {
    let program: String
    switch resumeState {
    case .awaiting(let name), .unconfirmed(let name): program = name
    case .started(let name, let at) where Self.isRecent(at): program = name
    case .declined(let name, let at) where Self.isRecent(at): program = name
    default: return
    }
    endResume()
    surface?.showPaneNotice(PaneNoticeToast.couldNotResume(program))
    forgetTabResume()
    launchResumeCameToNothing()
  }

  /// Nothing said whether the resumed program started, or that its resume was declined, within
  /// `resumeConfirmationWait` (`sessionReported`): the pane says it got a new shell, as one with no
  /// record does, but the tab keeps the record. Only the daemon's own decline forgets it: a shell
  /// whose Workroom hook loaded may still start the program (`ResumeState.unconfirmed`), and one
  /// whose startup files keep the hook from running tries it again at the next restart, which
  /// says so again.
  func resumeUnconfirmed() {
    guard case .awaiting(let program) = resumeState else { return }
    resumeConfirmation?.cancel()
    resumeConfirmation = nil
    resumeState = .unconfirmed(program: program)
    surface?.showPaneNotice(replacedNotice)
  }

  private func decline(_ program: String) {
    resumeConfirmation?.cancel()
    resumeConfirmation = nil
    resumeState = .declined(program: program, at: Date())
    surface?.showPaneNotice(replacedNotice)
    forgetTabResume()
    launchResumeCameToNothing()
  }

  private func confirmResume(of program: String) {
    endResume()
    resumeState = .started(program: program, at: Date())
    surface?.showPaneNotice(PaneNoticeToast.resumed(program))
  }

  /// No resume to wait for any more.
  private func endResume() {
    resumeConfirmation?.cancel()
    resumeConfirmation = nil
    resumeState = nil
  }

  private static func isRecent(_ date: Date) -> Bool {
    Date().timeIntervalSince(date) < resumeFailureWindow
  }

  /// The surface's child exited: its ssh, for a remote pane.
  func childExited() {
    // A dead ssh no longer counts as attached, whether or not it reconnects (#356).
    surfaceGone()
    reconnectIfTheLinkDropped()
  }

  /// This pane's ssh is gone with its surface (freed, or never made): it no longer counts as
  /// attached to its remote host (#356). Cleared by this pane's token, not by the tab's session:
  /// a window closing frees its surfaces after its tabs have gone, and a tab pointed at another
  /// session names the new one before the old surface goes.
  func surfaceGone() {
    service.paneDetached(by: token)
  }

  /// Its tab was pointed at another session (the detached-sessions list), one that already
  /// exists: the old one's ssh goes with the surface it is about to lose, so it no longer counts as
  /// attached to its remote host (#356), and the pane attaches to the new one.
  func sessionChanged() {
    surfaceGone()
    dropLaunchResume()
    isRestored = true
    reattach()
  }

  /// The pane closed (`GhosttySurfaceView.tearDown`): a reconnect waiting out its delay never runs,
  /// and network changes no longer reach it.
  func close() {
    pendingReconnect?.cancel()
    pendingReconnect = nil
    endResume()
    forgetsRecordAfter = nil
    dropLaunchResume()
    if let remoteLinkObserver {
      NotificationCenter.default.removeObserver(remoteLinkObserver)
      self.remoteLinkObserver = nil
    }
  }

  /// A pane on a remote host whose ssh lost the link reattaches, rather than sitting on a dead
  /// process while its session runs on: 255 is ssh's own failure, as after laptop sleep, a network
  /// change or the host rebooting. It reattaches as a restored pane, so a session that ended
  /// meanwhile shows as ended. See `RemoteReconnectBackoff` for when it gives up: a host its
  /// provider says is gone stops it at once, and its pane then gives way to the gone notice
  /// (`TargetTerminalDetail`).
  ///
  /// ssh's status comes from what the attach wrapper recorded, never from the pane's exit status:
  /// libghostty runs every command under macOS `login`, which exits 0 whatever ran under it, so
  /// gating on the exit status meant no pane ever reattached (#392).
  ///
  /// Only a pane whose attach had been up becomes a restored one. A new pane whose first attach
  /// never connected (opened offline, or before the bootstrap installed the daemon) has no session
  /// on the host yet: reattaching it with `--no-create` would show it ended instead of creating
  /// it. Up means longer than the backoff's ceiling, which already reads that as a link that was up.
  ///
  /// An attach that recorded no status was killed before ssh exited, as by a Ctrl-C typed while
  /// ssh was still connecting. Ctrl-C does there what it does to any ssh. When the app's own
  /// reconnect was bringing back a restored session (one on the host already, as after a link
  /// that was up or a launch), the pane keeps trying, as the retry notice on screen promises: what
  /// the user meant to stop was most likely the program they had been typing to (#507). A new
  /// pane's attaches, and any attach the app's reconnect did not start, stay stopped.
  private func reconnectIfTheLinkDropped() {
    let attachedFor = Date().timeIntervalSince(lastAttachAt)
    guard let session = sessionID, surfaceIsLive,
      service.isRemote(session),
      case let ended = service.remoteLastAttach(session),
      ended == .lostLink
        || (ended == .unrecorded && attachedByTheAppsReconnect && isRestored)
    else { return }
    guard
      let delay = backoff.next(
        attachedFor: attachedFor,
        refused: service.remoteHostRefusedLastAttach(session),
        gone: service.remoteHostIsGone(session))
    else {
      // It stops: a conversation's resume still waiting on its session never makes it (#772).
      dropLaunchResume()
      return
    }
    let wasUp = linkWasUp
    let reconnect = DispatchWorkItem { [weak self] in
      guard let self, self.surfaceIsLive, self.sessionID == session else { return }
      if wasUp { self.isRestored = true }
      self.reattach(reconnecting: true)
    }
    pendingReconnect = reconnect
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: reconnect)
  }

  /// The Mac woke or changed networks (`RemoteLinkMonitor`): attach again now rather than wait up
  /// to a minute for ssh's keepalive to notice a dead link, or out a backoff of up to 30 s. A pane
  /// that stopped (refused for good, or its session ended) stays stopped. A pane whose ssh still
  /// runs attaches again only when its host didn't answer (`staleHosts`), since one that did most
  /// likely still carries it. A container's link is loopback, which no network change breaks.
  func reattachAfterNetworkChange(staleHosts: Set<HostID>) {
    guard let session = sessionID, surfaceIsLive,
      service.remoteLinkCrossesNetwork(session)
    else { return }
    if let pendingReconnect {
      backoff = RemoteReconnectBackoff()
      // Its own work item, which knows whether the link had been up (`reconnectIfTheLinkDropped`).
      pendingReconnect.perform()
      return
    }
    guard surface?.hasLiveProcess == true, let host = service.remoteHost(of: session),
      staleHosts.contains(host)
    else { return }
    backoff = RemoteReconnectBackoff()
    if linkWasUp { isRestored = true }
    reattach(reconnecting: true)
  }

  /// Attach again: the surface is freed and made anew. `reconnecting`: the app's own reconnect is
  /// starting this attach, not the user (#507).
  func reattach(reconnecting: Bool = false) {
    guard sessionID != nil, let surface, !surface.isTornDown else { return }
    attachedByTheAppsReconnect = reconnecting
    pendingReconnect?.cancel()
    pendingReconnect = nil
    lastAttachAt = Date()
    willReattach()
    surface.respawnSurface()
  }

  /// Whether the app is reattaching this remote pane after its link dropped, or is about to: a run
  /// session that ended meanwhile then shows the daemon's ended notice and holds, so the run's end
  /// never reaches this pane's own exit (#522).
  var isReattachingAfterLinkLoss: Bool {
    reattachingOverrideForTesting ?? (pendingReconnect != nil || attachedByTheAppsReconnect)
  }
}

/// When a remote pane whose ssh exited 255 attaches again, and when it stops (#241).
///
/// Backs off from 1s, doubling to 30s, and keeps trying for as long as it takes: a rebooting cloud
/// VM can be gone for minutes, and its pane should come back to its last screen (#232) on its own.
/// The exception is a host that answered and refused for good (a changed host key, a refused key:
/// `HostTerminalDriver.hostRefusedLastAttach`). The fifth of those within 30s of an attach stops
/// the pane with ssh's message on screen, since retrying would only repeat it. Other failures in
/// between do not restart that count, so a refusal that alternates with a host that is briefly
/// unreachable still stops. A pane whose host its provider says is gone (`GoneHosts`, #629) stops
/// at once: that host never comes back.
struct RemoteReconnectBackoff {
  static let ceiling: TimeInterval = 30
  static let maxRefusals = 5
  private(set) var delay: TimeInterval = 1
  private(set) var refusals = 0

  /// The wait before the next attach, or nil to stop. `attachedFor` is how long ago the attach
  /// that just failed began; longer than the ceiling is a link that dropped after it was up.
  mutating func next(attachedFor: TimeInterval, refused: Bool, gone: Bool = false)
    -> TimeInterval?
  {
    if gone { return nil }
    if attachedFor > Self.ceiling {
      delay = 1
      refusals = 0
    } else if refused {
      refusals += 1
      guard refusals < Self.maxRefusals else { return nil }
    }
    defer { delay = min(delay * 2, Self.ceiling) }
    return delay
  }
}
