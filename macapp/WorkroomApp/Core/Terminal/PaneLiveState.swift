import Defaults
import Foundation
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import WorkroomWire

/// What one window's terminals report about themselves while they run, written onto their tabs: the
/// title (issue #2) and the coding agent and tool it names, the profile that agent runs with
/// (#480), the cwd (issue #49), the branch of a Quick Terminal pane's folder, a remote pane's cwd on
/// its host (#239) and OSC 9;4 progress. `TerminalPanes` hands it each surface event as it is
/// raised, synchronously, inside the runtime callback that raised it.
///
/// One object per window, not one per tab: the reads it starts are keyed by tab, and `forget`
/// cancels a tab's when the tab leaves the window, by any route (close, reap, hand-off).
@MainActor
final class PaneLiveState {
  private let access: TerminalTabAccess
  private let codingAgentManager: TerminalCodingAgentManager

  /// The sessions' `PersistentSessionService`, asked of `TerminalPanes` each time, so a test or
  /// the Quick Terminal that swaps theirs is followed here.
  private let currentSessionService: @MainActor () -> PersistentSessionService
  private var sessionService: PersistentSessionService { currentSessionService() }
  /// Where a remote pane's host-side working directory is asked for (#239). Settable for tests.
  var hostConnections: HostConnectionManager = .shared
  /// True for the Quick Terminal's sessions: its panes can each be in a different repository and no
  /// workroom knows their branch, so each reads its own (`TerminalState.liveBranch`).
  var readsPaneBranches = false
  /// How a pane's live branch is read (`TerminalState.liveBranch`). Settable for tests.
  var resolveBranch: @Sendable (String) async -> String? = {
    await GitRepositoryProbe().localBranch(path: $0, branch: nil)
  }

  /// How a foreground command not in the curated `ToolLogoRegistry` gets tallied (issue #141
  /// follow-up). Overridable in tests so exercising `titleChanged` never writes the developer's own
  /// `Application Support` file as a side effect — same reasoning as `makeView`.
  ///
  /// Two things the production default must do, found by review:
  /// - **Hop off the main thread.** `titleChanged` runs synchronously inside `ghostty_app_tick`
  ///   (`GhosttyApp.swift`'s render/IO pump, confirmed `DispatchQueue.main`-bound), and the dedup
  ///   gate here is a title-STRING change, not a per-executable-per-session memo — every distinct
  ///   command line typed in an uncurated shell (which is most ordinary commands) does a blocking
  ///   read-decode-encode-atomic-write if this ran inline. This app has two prior documented
  ///   AppHang incidents of exactly this shape (unbounded synchronous work in a main-thread runtime
  ///   callback) — this must not be a third.
  /// - **Skip under `AppEnvironment.current.isFixture`.** Every other side-effecting path added around this
  ///   era of the codebase gates on it; without it, any XCUITest run (or an ordinary `⌘R`/`make
  ///   app-run` Dev session) writes real entries into the same file the developer inspects for
  ///   curation signal, defeating the feature's own purpose.
  var recordUnrecognizedTool: (String) -> Void = { name in
    #if DEBUG
      if AppEnvironment.current.isFixture { return }
    #endif
    DispatchQueue.global(qos: .utility).async {
      UnrecognizedToolUsage.recordUnrecognized(name)
    }
  }

  /// Each remote tab's latest host cwd query. An entry also marks a tab whose first prompt has
  /// already asked, so after that only `command_finished` asks again.
  private var hostCwdQueries: [TerminalTab.ID: Task<Void, Never>] = [:]
  /// Override the local list in tests that control when an in-flight reply arrives.
  var localSessions: (@MainActor () async -> [SessionDescriptor])?
  /// The foreground of the surface's own pty, including a plain shell after an attach failed.
  var localForeground:
    @MainActor (GhosttySurfaceView, Bool) async -> ProcessEnvironment.Foreground? =
      { view, requiringFallback in
        guard let pid = view.foregroundPID else { return nil }
        return await Task.detached(priority: .utility) {
          ProcessEnvironment.foreground(pid: pid, requiringFallback: requiringFallback)
        }.value
      }
  /// Each pane's in-flight branch read: a newer folder's must win over an older one's.
  private var branchQueries: [TerminalTab.ID: Task<Void, Never>] = [:]
  /// Each pane's in-flight foreground-program read (`refreshForegroundProgram`).
  private var programQueries: [TerminalTab.ID: (task: Task<Void, Never>, restoring: Bool)] = [:]
  /// A restore read can finish while the relay is still trying to attach. It doesn't count as
  /// the shell's first title, which may be our first chance to see a fallback login shell.
  private var receivedTitle: Set<TerminalTab.ID> = []
  /// How a linked Codex folder's current login is read. Settable for tests.
  var codexLogin: @MainActor (String) async -> CodexLogin? = {
    await CodingAgentUsageMonitor.shared.codexLogin(in: $0)
  }
  /// How long after a command starts its program is read: the shell titles the command before it
  /// forks it, so a read at once would still find the shell. Settable for tests.
  var programReadDelay: Duration = .milliseconds(300)

  init(
    access: TerminalTabAccess, codingAgentManager: TerminalCodingAgentManager,
    sessionService: @escaping @MainActor () -> PersistentSessionService
  ) {
    self.access = access
    self.codingAgentManager = codingAgentManager
    currentSessionService = sessionService
  }

  /// Cancel `tabID`'s host cwd, foreground and branch reads in flight, and forget that its first
  /// prompt asked: every way a tab leaves the window (close, reap, hand-off) does this.
  func forget(_ tabID: TerminalTab.ID) {
    hostCwdQueries.removeValue(forKey: tabID)?.cancel()
    branchQueries.removeValue(forKey: tabID)?.cancel()
    programQueries.removeValue(forKey: tabID)?.task.cancel()
    receivedTitle.remove(tabID)
  }

  // MARK: Surface reports

  /// A surface-reported title. The first one is the first prompt, which `command_finished` never
  /// marks, so it is also when a remote pane first asks its host where its shell is.
  func titleChanged(_ title: String, tab tabID: TerminalTab.ID, target: TerminalTarget.ID) {
    let previous = access.state(tabID, target)
    let hadTitle = previous?.liveTitle != nil
    updateTitle(title, forTab: tabID, target: target)
    if hostCwdQueries[tabID] == nil {
      refreshHostCwd(forTab: tabID, target: target)
    }
    // The first prompt, and each command's start (its first title since the last finished): the
    // moments the foreground program changes, short of watching the pty.
    let firstPrompt = receivedTitle.insert(tabID).inserted
    let commandStarted = !hadTitle && access.state(tabID, target)?.liveTitle != nil
    let agentStarted =
      previous?.activeCodingAgentBackend == nil
      && access.state(tabID, target)?.activeCodingAgentBackend != nil
    if firstPrompt || commandStarted || agentStarted {
      let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
      let firstDirectory = firstPrompt && Self.isDirectoryTitle(trimmed, cwd: previous?.cwd)
      // The repaint can precede the restore read. Its directory title leaves liveTitle nil,
      // so the replacement read still needs permission to recognise an untitled agent.
      let restoring = firstDirectory && programQueries[tabID]?.restoring == true
      refreshForegroundProgram(
        forTab: tabID, target: target,
        after: commandStarted || agentStarted ? programReadDelay : .zero,
        restoring: restoring, firstDirectory: firstDirectory)
    }
  }

  /// The one writer of `TerminalState.cwd`: the surface's report, written to the tab in the call
  /// that records it on the surface (`handlePwd` raises `.cwdChanged` synchronously), so the status
  /// bar tracks it live (issue #49), a split starts in it and a saved layout keeps it.
  func cwdChanged(_ cwd: String, tab tabID: TerminalTab.ID, target: TerminalTarget.ID) {
    guard let s = access.state(tabID, target), s.cwd != cwd else { return }
    access.mutate(tabID, target) { $0.cwd = cwd }
    refreshBranch(forTab: tabID, target: target)
  }

  /// The shell returned to its prompt (OSC 133 D): drop the finished command's title back to the default
  /// (issue #2) and clear any OSC 9;4 progress, so the indicator stops the moment the command exits.
  func commandFinished(tab tabID: TerminalTab.ID, target: TerminalTarget.ID, exitCode: Int32?) {
    notifyCodingAgentOfCommandFinish(tabID: tabID, target: target, exitCode: exitCode)
    access.mutate(tabID, target) {
      $0.commandFinishGeneration += 1
      $0.liveTitle = nil
      $0.activeCodingAgentBackend = nil
      $0.claudeProfile = nil
      $0.codexHome = nil
      $0.clearCodexLogin()
      $0.reattached = false
      $0.activeTool = nil
      $0.progressActive = nil
      $0.progressFailed = false
    }
    refreshHostCwd(forTab: tabID, target: target)
    refreshBranch(forTab: tabID, target: target)
    refreshForegroundProgram(forTab: tabID, target: target)
  }

  /// Apply an OSC 9;4 progress report (issue #28 follow-up). `active` is false only for the REMOVE state
  /// (the program declared itself idle/done) and true for any live progress (SET / INDETERMINATE / PAUSE
  /// / ERROR). This is the sole driver of `isRunning` — the spinner follows the program's own signal.
  /// `failed` (ERROR) drives `isProgressFailed`.
  func progressReported(
    _ active: Bool, failed: Bool, tab tabID: TerminalTab.ID, target: TerminalTarget.ID
  ) {
    guard let s = access.state(tabID, target),
      s.progressActive != active || s.progressFailed != failed
    else { return }
    access.mutate(tabID, target) {
      $0.progressActive = active
      $0.progressFailed = failed
    }
  }

  // MARK: Title, agent and tool

  /// Show a surface-reported command title on its tab; directory/prompt titles are ignored so the
  /// command sticks until `command_finished` clears it.
  private func updateTitle(_ title: String, forTab tabID: TerminalTab.ID, target: TerminalTarget.ID)
  {
    guard let s = access.state(tabID, target) else { return }
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !Self.isDirectoryTitle(trimmed, cwd: s.cwd) else {
      return
    }
    // Read once, for the agent and the tool alike: a second live PID read is a TOCTOU gap where the
    // foreground process could differ between the two reads (review finding). Not read at all for
    // a title the pane already shows: programs resend their title on every redraw, and the read
    // takes the engine's render lock and a `proc_name` call each time. A program recognised only
    // by its process name, under a title it did not change, is picked up at its next title.
    // A tool run by an interpreter (gemini, pi under node; aider under python) is known by its
    // script, read only while the tab has no tool yet; the interpreter's own entry still covers
    // `node server.js`. This reads the app's own pty, so it reaches only a pane with no daemon
    // session; a daemon-backed pane's program is recognised when its daemon names it
    // (`recogniseProgram`).
    let foreground =
      s.liveTitle == trimmed
      ? nil : access.surface(tabID)?.foregroundExecutable(readingScript: s.activeTool == nil)
    let foregroundExecutableName = foreground?.name
    let detectedCodingAgent =
      CodingAgentProcessRecognition.backend(forProcessName: foreground?.script)
      ?? CodingAgentProcessRecognition.backend(forProcessName: foregroundExecutableName)
      ?? CodingAgentTitleRecognition.backend(for: trimmed)
    let detectedTool =
      ToolLogoRegistry.tool(forExecutableName: foreground?.script)
      ?? ToolLogoRegistry.tool(forExecutableName: foregroundExecutableName)
      ?? ToolLogoRegistry.tool(forTitle: trimmed)
    guard
      s.liveTitle != trimmed || (s.activeCodingAgentBackend == nil && detectedCodingAgent != nil)
        || (s.activeTool == nil && detectedTool != nil)
    else {
      return
    }
    // Usage tracking for issue #141: a genuinely new foreground command that ISN'T in the curated
    // registry at all (not merely missing its fetched asset — `matchingEntry` is the ungated check)
    // gets tallied, so a periodic look at the file shows which non-curated tools are worth adding
    // next. Gated on `s.liveTitle != trimmed` (a real title change, not a repaint of the same still-
    // unrecognized command) so a long-running unmatched program is counted once, not per repaint.
    if s.liveTitle != trimmed, detectedTool == nil,
      let rawName = foregroundExecutableName,
      ToolLogoRegistry.matchingEntry(forExecutableName: rawName) == nil
    {
      recordUnrecognizedTool(rawName)
    }
    // The title goes to its own observable; the tab map is republished only for a newly
    // recognised agent or tool, which other views show.
    s.liveTitle = trimmed
    let newAgent = s.activeCodingAgentBackend == nil ? detectedCodingAgent : nil
    let newTool = s.activeTool == nil ? detectedTool : nil
    if newAgent != nil || newTool != nil {
      access.mutate(tabID, target) {
        if $0.activeCodingAgentBackend == nil { $0.activeCodingAgentBackend = newAgent }
        if $0.activeTool == nil { $0.activeTool = newTool }
      }
    }
  }

  /// `NSHomeDirectory()` resolved once per process. It used to be `isDirectoryTitle`'s default
  /// argument, so it re-ran on every terminal title change, allocating through
  /// `NSHomeDirectoryForUser` → `-[NSURL path]` → `CFURLCopyFileSystemPath`. A process's home
  /// directory cannot change while it runs, so resolving it per title is waste.
  ///
  /// **Unmeasured.** WORKROOM-3P sampled the main thread here, which is how the call site was
  /// found, but one sample is not evidence this is hot — that is the whole point of
  /// `SentryConfig.appHangFingerprint`'s "the leaf is where the sample landed, not where the time
  /// went". This removes a per-title allocation; it does not explain 3P, and 3P stays open.
  static let cachedHomeDirectory = NSHomeDirectory()

  /// Whether `title` is just the working directory (the idle title the shell/prompt sets) rather than a
  /// running command — so the tab strip can ignore it (issue #2). Pure for testability.
  ///
  /// This MUST recognise every form a prompt emits for the cwd: a directory title that slips through is
  /// latched as a `liveTitle` and read as a running command (issue #28), but — being no real command — it
  /// never gets the `command_finished` that would clear it, so the sidebar spinner spins forever. The
  /// shipped zsh integration abbreviates deep paths (`%(4~|…/%3~|%~)` → "…/dir/dir/dir"), and bash's
  /// `PROMPT_DIRTRIM` truncates with ".../", so the full-path match alone isn't enough.
  static func isDirectoryTitle(_ title: String, cwd: String?, home: String = cachedHomeDirectory)
    -> Bool
  {
    guard let cwd, !cwd.isEmpty else { return false }
    var path = title
    if let colon = title.firstIndex(of: ":") {
      let prefix = title[..<colon]
      if prefix.contains("@"), !prefix.contains(" ") {
        path = String(title[title.index(after: colon)...])
      }
    }
    let tilde = cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd

    // Full directory title (bash `\w`, zsh `%~` when the path is shallow enough to fit untruncated).
    if path == cwd || path == tilde { return true }

    // Truncated directory title: a shell abbreviates a deep path to an ellipsis marker plus a trailing
    // run of the path's own components (zsh "…/macapp/WorkroomApp", bash PROMPT_DIRTRIM ".../a/b"). It's
    // a directory title when, after the marker, it's a path-component suffix of the cwd (or its ~-form).
    for marker in ["…/", ".../"] where path.hasPrefix(marker) {
      let tail = path.dropFirst(marker.count)
      guard !tail.isEmpty else { return false }
      return cwd.hasSuffix("/" + tail) || tilde.hasSuffix("/" + tail)
    }
    return false
  }

  /// Build the failed-command context from the surface and hand it to the inline agent (issue #49).
  /// Captures synchronously — we're in the runtime callback before the next prompt renders, so
  /// `readCommandRegion()` returns the just-finished command's output (the A4 race fix, Swift-side).
  /// Gated on the feature flag so the screen read never runs when the agent is off.
  private func notifyCodingAgentOfCommandFinish(
    tabID: TerminalTab.ID, target: TerminalTarget.ID, exitCode: Int32?
  ) {
    guard codingAgentManager.isEnabled, let s = access.state(tabID, target) else { return }
    // Success and interrupts classify as `.skip` whatever was captured, so don't read the screen
    // for them: it is the whole scrollback, on the main thread, on every command (WORKROOM-3S).
    guard let exitCode, !FailureClassifier.boringExitCodes.contains(exitCode) else {
      codingAgentManager.commandFinished(tab: tabID, target: target, failure: nil)
      return
    }
    let view = access.surface(tabID)
    let failure = FailedCommand(
      command: s.liveTitle,
      cwd: s.cwd,
      exitCode: exitCode,
      shell: (ShellEnvironment.loginShell() as NSString).lastPathComponent,
      output: view?.readCommandRegion() ?? "",
      isRunTab: view?.isRunCommandSurface ?? false,
      isRemote: s.sessionID.map(sessionService.isRemote) ?? false)
    codingAgentManager.commandFinished(tab: tabID, target: target, failure: failure)
  }

  // MARK: Foreground program

  /// A reattachment may repaint without sending a title. Discard the previous command even if
  /// the daemon recreated a shell under the same session ID.
  func reattaching(tab tabID: TerminalTab.ID, target: TerminalTarget.ID) {
    receivedTitle.remove(tabID)
    access.mutate(tabID, target) {
      $0.clearForeground()
      $0.reattached = true
    }
    refreshForegroundProgram(
      forTab: tabID, target: target, after: programReadDelay, restoring: true)
  }

  /// Read which program is in the pane's foreground now, for its default title ("vim · ~/dev").
  /// Asked at the first prompt, as each command starts (`after` it has had time to fork) and when
  /// it finishes; never per title, since a TUI that animates its title sends one per frame. A
  /// daemon-backed pane is asked of its daemon, whose pty runs the shell (the app's own pty only
  /// runs the attach helper); a pane with no session, of its own pty, off the main thread. A newer
  /// read replaces an older one, and only a changed name is written.
  func refreshForegroundProgram(
    forTab tabID: TerminalTab.ID, target: TerminalTarget.ID, after delay: Duration = .zero,
    restoring: Bool = false, firstDirectory: Bool = false
  ) {
    guard let s = access.state(tabID, target) else { return }
    programQueries[tabID]?.task.cancel()
    let session = s.sessionID
    let generation = s.commandFinishGeneration
    // A missed local snapshot may be the only lookup for a long-running command. Retry once,
    // in the same cancellable task. A named command without a profile is a valid answer.
    let retry = (restoring || s.liveTitle != nil) && session.map(sessionService.isRemote) != true
    let delays = retry ? [delay, programReadDelay] : [delay]
    let task = Task { [weak self] in
      defer {
        if !Task.isCancelled { self?.programQueries[tabID]?.restoring = false }
      }
      for wait in delays {
        if wait > .zero {
          do { try await Task.sleep(for: wait) } catch { return }
        }
        guard let self, !Task.isCancelled, let before = self.access.state(tabID, target),
          before.sessionID == session, before.commandFinishGeneration == generation
        else { return }
        let result = await self.foreground(tabID, session: session)
        guard !Task.isCancelled, let current = self.access.state(tabID, target),
          current.sessionID == session, current.commandFinishGeneration == generation
        else { return }
        guard let result, let program = TerminalState.programName(result.foreground.command) else {
          if let agent = current.activeCodingAgentBackend {
            self.access.mutate(tabID, target) { $0.confirmAgent(agent, profile: nil) }
          }
          continue
        }
        self.applyForeground(
          program, profile: result.foreground.profile, fallback: result.fallback,
          tab: tabID, target: target, restoring: restoring, firstDirectory: firstDirectory)
        return
      }
    }
    programQueries[tabID] = (task, restoring)
  }

  private func applyForeground(
    _ program: String, profile: String?, fallback: GhosttySurfaceView?, tab tabID: TerminalTab.ID,
    target: TerminalTarget.ID, restoring: Bool, firstDirectory: Bool
  ) {
    guard let current = access.state(tabID, target) else { return }
    // A command may exit between the startup list and attachment, without replaying OSC 133 D.
    // A directory title alone isn't evidence: a running agent can send one too.
    let returnedToShell =
      firstDirectory && program == TerminalState.shellName
      && current.sessionID.map { !sessionService.isRemote($0) } == true
    if fallback != nil || returnedToShell {
      fallback?.relayFellBackToShell()
      access.mutate(tabID, target) {
        $0.clearForeground()
        $0.reattached = false
        $0.foregroundProgram = program
      }
    } else if current.foregroundProgram != program {
      access.mutate(tabID, target) { $0.foregroundProgram = program }
    }
    // At its prompt, a joined session has no older command left. The next one starts here.
    if program == TerminalState.shellName, current.reattached {
      access.mutate(tabID, target) { $0.reattached = false }
    }
    recogniseProgram(
      program, profile: profile, tab: tabID, target: target, restoring: restoring || fallback != nil
    )
  }

  func programRead(forTab tabID: TerminalTab.ID) async { await programQueries[tabID]?.task.value }

  /// Tests can retain a read before it is superseded and await its completion afterwards.
  func programQuery(forTab tabID: TerminalTab.ID) -> Task<Void, Never>? {
    programQueries[tabID]?.task
  }

  /// Take the program and profile from the same descriptor, or one exec-time snapshot. Even the
  /// foreground PID must be sampled after the delay: at preexec it still belongs to the shell.
  private func foreground(_ tabID: TerminalTab.ID, session: UUID?) async
    -> (foreground: ProcessEnvironment.Foreground, fallback: GhosttySurfaceView?)?
  {
    let view = access.surface(tabID)
    if let seeded = view?.foregroundForTesting { return (seeded, nil) }
    if let name = view?.foregroundProgramForTesting ?? view?.foregroundProcessNameForTesting {
      return ((name, nil), nil)
    }
    guard let session, view?.usesLocalPTY != true else {
      guard let view, let local = await localForeground(view, false) else { return nil }
      return (local, nil)
    }
    if let host = sessionService.remoteHost(of: session) {
      let sessions = (try? await hostConnections.sessions(on: host)) ?? []
      guard let command = Self.program(from: sessions.first { $0.identifier.uuid == session })
      else { return nil }
      return ((command, nil), nil)
    }
    // The local relay can exec a plain shell. Require its login invocation or a marked process
    // on this surface's pty; missing daemon metadata never implies fallback.
    if let view, let local = await localForeground(view, true) {
      return (local, view)
    }
    guard !Task.isCancelled else { return nil }
    let sessions: [SessionDescriptor]
    if let localSessions {
      sessions = await localSessions()
    } else {
      sessions = await sessionService.liveSessions()
    }
    guard let descriptor = sessions.first(where: { $0.identifier.uuid == session }),
      let command = Self.program(from: descriptor)
    else { return nil }
    return ((command, Self.profile(from: descriptor, command: command)), nil)
  }

  nonisolated static func profile(from descriptor: SessionDescriptor?, command: String) -> String? {
    guard let agent = CodingAgentProcessRecognition.backend(forProcessName: command) else {
      return nil
    }
    return descriptor?.value(forMetadataKey: "\(agent.rawValue)_profile")
  }

  /// A command's program, as its foreground program read names it, gives a tab with no tool or
  /// coding agent yet the one it is. That read is the daemon's for a daemon-backed pane (every
  /// ordinary terminal), whose pty runs the shell: it names an interpreter's script ("gemini" for
  /// `node …/bin/gemini`, "aider" under framework Python), where the app's own pty sees only the
  /// attach helper. Only while a command runs: at the prompt the program is the shell.
  private func recogniseProgram(
    _ program: String, profile: String?, tab tabID: TerminalTab.ID, target: TerminalTarget.ID,
    restoring: Bool
  ) {
    guard let s = access.state(tabID, target) else { return }
    let agent = CodingAgentProcessRecognition.backend(forProcessName: program)
    guard s.liveTitle != nil || (restoring && agent != nil) else { return }
    let newTool =
      s.activeTool == nil ? ToolLogoRegistry.tool(forExecutableName: program) : nil
    guard agent != nil || newTool != nil else { return }
    access.mutate(tabID, target) {
      if let agent {
        $0.confirmAgent(agent, profile: profile)
        if $0.liveTitle == nil { $0.liveTitle = program }
      }
      if $0.activeTool == nil { $0.activeTool = newTool }
    }
    if let agent, s.sessionID.map(sessionService.isRemote) != true {
      readCodexLogin(forTab: tabID, target: target)
      CodingAgentUsageMonitor.confirmedLocalProfile(agent, directory: profile)
    }
  }

  /// Note which login a local Codex command started with, once per command. Its folder can sign in
  /// to another account while it runs. For a command that was already running, only what was noted
  /// when it started counts: the folder's login now proves nothing about it.
  func readCodexLogin(forTab tabID: TerminalTab.ID, target: TerminalTarget.ID) {
    guard let s = access.state(tabID, target), let home = s.codexHome, s.codexLoginHome != home
    else { return }
    let session = s.sessionID
    let noted = s.reattached ? session.flatMap { Defaults[.codexSessionLogins][$0] } : nil
    access.mutate(tabID, target) {
      $0.codexLoginHome = home
      $0.codexLogin = noted
    }
    guard !s.reattached else { return }
    if let session, Defaults[.codexSessionLogins][session] != nil {
      Defaults[.codexSessionLogins][session] = nil
    }
    let generation = s.commandFinishGeneration
    Task { [weak self] in
      guard let login = await self?.codexLogin(home), let self,
        let current = access.state(tabID, target), current.sessionID == session,
        current.commandFinishGeneration == generation, current.codexLoginHome == home
      else { return }
      access.mutate(tabID, target) { $0.codexLogin = login }
      if let session { Defaults[.codexSessionLogins][session] = login }
    }
  }

  /// The program a session descriptor names (its `command`), by its short name.
  nonisolated static func program(from descriptor: SessionDescriptor?) -> String? {
    descriptor?.value(forMetadataKey: "command").flatMap(TerminalState.programName)
  }

  // MARK: Host cwd (#239)

  /// Ask a remote pane's host where its shell is now (#239), and show it in the status bar.
  ///
  /// Asked when the shell is back at its prompt (a `cd` is a command, so it ends in
  /// `command_finished`), which is when a local pane's OSC 7 arrives too. Not on every title: a TUI
  /// that animates its title, such as an agent's spinner, would send a request per frame. A newer
  /// query replaces an older one, so a slow answer never lands on top of a fresh one. A no-op for a
  /// local pane. For a remote one whose host has no connection yet, it waits for one: nothing
  /// connects to a host to answer this.
  private func refreshHostCwd(forTab tabID: TerminalTab.ID, target: TerminalTarget.ID) {
    guard let s = access.state(tabID, target), let session = s.sessionID,
      let host = sessionService.remoteHost(of: session)
    else { return }
    hostCwdQueries[tabID]?.cancel()
    let connections = hostConnections
    hostCwdQueries[tabID] = Task { [weak self] in
      // Asked once the host has a service connection, which a restored pane's first prompt can
      // come before. Waited for here, in the query's own task, so a newer query still replaces
      // this one and closing the pane still ends the wait; nothing here connects the host.
      for await snapshot in await connections.updates(for: host)
      where snapshot.status == .connected {
        // A failed query keeps what the footer shows; an answer of "no such session" or "could not
        // read it" clears it, rather than leaving a directory the shell may have left.
        let cwd: String?
        do {
          cwd = try await connections.workingDirectory(of: session, on: host)
        } catch RepositoryRoutingError.unavailable {
          continue  // Lost again between the snapshot and the ask: wait for the next one.
        } catch { return }
        guard !Task.isCancelled else { return }
        self?.access.mutate(tabID, target) { $0.hostCwd = cwd }
        return
      }
    }
  }

  // MARK: Branch

  /// Re-read the branch of a Quick Terminal pane's folder: when it opens, changes folder, and after
  /// each command (a `git switch` changes it in place). Workroom panes read theirs from the
  /// workroom, so nothing runs for them.
  func refreshBranch(forTab tabID: TerminalTab.ID, target: TerminalTarget.ID) {
    guard readsPaneBranches, let state = access.state(tabID, target) else { return }
    let path = state.cwd ?? state.launchDirectory
    let resolveBranch = resolveBranch
    branchQueries[tabID]?.cancel()
    branchQueries[tabID] = Task { [weak self] in
      let branch = await resolveBranch(path)
      guard let self, !Task.isCancelled else { return }
      self.access.mutate(tabID, target) { $0.liveBranch = branch }
    }
  }

  /// Wait for a pane's branch read in flight. For tests.
  func branchRead(forTab tabID: TerminalTab.ID) async { await branchQueries[tabID]?.value }
  func branchQuery(forTab tabID: TerminalTab.ID) -> Task<Void, Never>? { branchQueries[tabID] }
}
