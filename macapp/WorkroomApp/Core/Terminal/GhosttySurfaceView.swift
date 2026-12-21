import AppKit
import Defaults
import GhosttyKit
import Metal
import SwiftUI
import WorkroomDomain
import WorkroomVCS
import WorkroomWire

/// What a surface tells its owner, `TerminalPanes`, through `GhosttySurfaceView.onEvent`: the
/// same single-sink rule as `TerminalPanes.Event` (ADR 0021), one layer down.
enum SurfaceEvent {
  /// A desktop notification the program raised, for the notification spine.
  case activity(TerminalActivity)
  /// ⌘-click on a word, with the surface's last known cwd: the paths it may be part of, best first
  /// (`TerminalLinkOpener.wrappedPathCandidates`, #788), at least one of which
  /// `resolveCmdHoverFile` passed. The host picks the one to open.
  case cmdClickFile([String], cwd: String?)
  /// The full source texture for the inline image in the frame the user ⌘-clicked.
  case cmdClickImage(any MTLTexture)
  /// The latest title (OSC 0/2, via shell integration): the running command while busy, the
  /// working directory when idle (issue #2).
  case titleChanged(String)
  /// The shell's cwd changed (`GHOSTTY_ACTION_PWD`, issue #49).
  case cwdChanged(String)
  /// The shell returned to its prompt (OSC 133 D), with the command's exit code, or nil when the
  /// shell didn't report one (issues #2, #49).
  case commandFinished(Int32?)
  /// OSC 9;4 progress: `active` while the program says it is working; `failed` is the ERROR state,
  /// which is still working (issue #28).
  case progressReport(active: Bool, failed: Bool)
  /// The child process exited (`GHOSTTY_ACTION_SHOW_CHILD_EXITED`). The pane stays open.
  case childExited(UInt32)
  /// A key at a run-command pane's "Process exited. Press any key to close" prompt (issue #7).
  case closeRequested
  /// The pane became first responder (issue #3).
  case focused
  /// The pane gained or lost effective focus: first responder in the key window (#358).
  case effectiveFocusChanged(Bool)
  /// The right-click menu's "Move to New Window" / "Move Back to Main Window" (#444).
  case windowToggleRequested
  /// The right-click menu's New Terminal, a split or Close Terminal, for THIS pane (#583).
  case paneCommand(PaneCommand)
}

/// A right-click pane command, which the host owning the pane's tab carries out on that tab and its
/// target. Raised as an event, not sent to the key window's store: the Quick Terminal and a
/// detached pane's window have none, so that lookup fell through to the last main window (#583).
enum PaneCommand: Equatable {
  /// A new terminal in the pane's target.
  case newTerminal
  /// A new terminal beside the pane, on `edge`.
  case split(PaneEdge)
  /// Close the pane, through the close confirm.
  case close
}

/// One terminal surface: an `NSView` that hosts a `ghostty_surface_t` (Metal-rendered by libghostty
/// given our `nsview`), drives a local PTY, and bridges macOS keyboard/IME/mouse into libghostty.
/// This is the libghostty replacement for SwiftTerm's `LocalProcessTerminalView`.
///
/// Ported from Muxy's `GhosttyTerminalNSView` (MIT) as inspiration, trimmed to Workroom's existing
/// feature set: no splits UI, search, progress, dynamic titles, or remote streaming. (File/image
/// drops are handled host-side — see the drag-and-drop extension below.)
///
/// Lifecycle (plan A1): the surface is created when the view enters a window and freed in
/// `tearDown()`/`deinit`; callbacks are nil'd and the C-string config pointers freed on teardown so
/// no in-flight libghostty callback can touch a dead view.
final class GhosttySurfaceView: NSView {
  /// The live surface, or nil before creation / after teardown. `nonisolated(unsafe)` because the
  /// runtime callbacks (via `ghostty_surface_userdata`) read it; all writes happen on the main thread.
  nonisolated(unsafe) private(set) var surface: ghostty_surface_t?

  /// Set once `tearDown()` runs — the view is dead and must NEVER re-spawn its surface. SwiftUI/AppKit
  /// can re-mount a still-referenced view after its tab closed (a `closeTab` teardown racing a pending
  /// view update); without this, `viewDidMoveToWindow` → `createSurface` would relaunch the command on
  /// the dead view, spawning an UNTRACKED duplicate the app can't stop — for a run command that's a
  /// phantom dev server orphaned on its port ("A server is already running" next start; issue #7).
  private(set) var isTornDown = false

  /// Unit-test seam for foreground-process recognition. Production always leaves this nil and asks
  /// libghostty for the PTY foreground process group.
  var foregroundProcessNameForTesting: String?
  /// Unit-test seam for the pane's foreground program read (`PaneLiveState.
  /// refreshForegroundProgram`): its daemon's session command for a daemon-backed pane, whose own
  /// pty runs only the attach helper. Nil reads `foregroundProcessNameForTesting` instead.
  var foregroundProgramForTesting: String?
  var foregroundForTesting: ProcessEnvironment.Foreground?

  /// A failed attach can leave the tab's session ID intact while this surface runs a plain shell.
  /// Until a surface launches, a restored tab can still recover its foreground from the daemon.
  private(set) var usesLocalPTY = false

  func relayFellBackToShell() {
    usesLocalPTY = true
  }

  func recordLaunch(startedPersistent: Bool) {
    usesLocalPTY = !startedPersistent
    if usesLocalPTY, attachment.sessionID != nil {
      // Discard any foreground restored before the attach failed, including a list still in flight.
      attachment.willReattach()
    }
  }

  /// The basename of the PTY's current foreground process, or nil (no surface, dead pid, name
  /// unresolved). Resolved via `proc_name`, not the argv0-based lookup the daemon's reattach path
  /// uses (that unification is a deferred follow-up, see TODOS.md — no known bug today since
  /// `updateTitle`'s title-fallback safety-nets the curated-tool lookup for the same limitation).
  /// `PaneLiveState.updateTitle` reads this ONCE and derives the coding agent, the curated-tool
  /// match (`ToolLogoRegistry.tool(forExecutableName:)`) and the usage-tracking raw name from the
  /// same read — a second live PID read would reopen the TOCTOU gap a review caught and closed.
  var foregroundExecutableName: String? {
    foregroundExecutable(readingScript: false)?.name
  }

  /// The foreground process's `proc_name` and, when `readingScript` and that process is an
  /// interpreter (`ProcessEnvironment.interpreters`), the short name of the script it runs from its
  /// argv: "gemini" for `node /opt/homebrew/bin/gemini`, whose `proc_name` is "node". One read of
  /// the pid serves both, so they can't name two different processes. The argv read is a sysctl,
  /// so callers ask for it only while they still need it.
  func foregroundExecutable(readingScript: Bool) -> (name: String, script: String?)? {
    if let foregroundProcessNameForTesting {
      if readingScript { scriptReadsForTesting += 1 }
      return (foregroundProcessNameForTesting, readingScript ? foregroundScriptForTesting : nil)
    }
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard let pid = foregroundPID, proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else {
      return nil
    }
    let name = String(cString: buffer)
    guard readingScript, ProcessEnvironment.isInterpreter(name) else {
      return (name, nil)
    }
    return (name, ProcessEnvironment.command(pid: pid).flatMap(TerminalState.programName))
  }

  /// Unit-test seam for the script an interpreter in the foreground runs; read only with
  /// `foregroundProcessNameForTesting`, and only when asked for, as a real read is.
  var foregroundScriptForTesting: String?
  /// How many times the seam was asked for the script: a test that it is asked only while needed.
  private(set) var scriptReadsForTesting = 0

  /// The PTY's foreground program by its short name ("zsh", "vim"), for the tab's default title:
  /// from its exec-time `argv[0]` (what workroomd reads too), else `proc_name`. For a daemon-backed
  /// pane this names the attach helper, so only a pane the app runs itself asks it.
  var foregroundProgramName: String? {
    if let foregroundProcessNameForTesting { return foregroundProcessNameForTesting }
    guard let pid = foregroundPID else { return nil }
    return ProcessEnvironment.command(pid: pid).flatMap(TerminalState.programName)
      ?? foregroundExecutableName.flatMap(TerminalState.programName)
  }

  /// The PTY's foreground process id, or nil (no surface, or no real process).
  var foregroundPID: pid_t? {
    guard let surface else { return nil }
    let pid = pid_t(ghostty_surface_foreground_pid(surface))
    return pid > 1 ? pid : nil
  }

  /// The cwd the surface spawned its shell in. `internal` (not `private`) so tests can assert it
  /// (e.g. the quick terminal at `~/`).
  let workingDirectory: String

  /// When non-nil/non-empty, the surface launches this command instead of a login shell, and keeps
  /// the pane open after it exits (`wait_after_command`): an Investigate tab's agent (#49). For a
  /// run session (`isRunSession`) it is the project's run command, which the daemon runs instead.
  /// Nil for every ordinary terminal.
  private let runCommand: String?
  /// A run tab (#522): `runCommand` goes to the daemon as a run session, never into this process.
  var isRunSession = false
  /// A run tab that got no daemon session, so it runs nothing and says why (D5).
  private(set) var refusedRun = false
  /// What such a pane says.
  static let noRunNotice = CommandLineInstaller.shellQuoted(
    "Workroom's daemon isn't available, so the run command can't start here. "
      + "Press Run to try again.")

  /// The daemon session this pane attaches to, and when it attaches again. `createSurface` asks it
  /// what to launch; its child's exit, the pane's close and network changes reach it.
  let attachment = PaneSessionAttachment()

  /// Test seam (view-layer unit tests): when `false`, `createSurface()` is a no-op, so the view still
  /// mounts as a real `NSView` in the window — letting `PaneRenderingTests` assert on the AppKit
  /// hierarchy (which panes are window-mounted, and at what size) — but without spawning libghostty's
  /// Metal renderer + a login shell, which is unsafe to tear down in the headless CI test host. Always
  /// `true` in the app: a real terminal spawns its surface exactly as before.
  private let spawnsSurface: Bool

  /// Everything this surface tells its owner, set once by `TerminalPanes.wire` (again when
  /// another window adopts the tab, #444) and cleared by `tearDown`. A plain synchronous call at the
  /// moment each thing happens, in the order it happens, never deferred through a `Task`, queue or
  /// stream (ADR 0021): titles, cwd and progress arrive on every frame, and the owner's handling of
  /// one must finish before the next. Nil for a surface no sessions own (the exe.dev setup sheet's).
  var onEvent: ((SurfaceEvent) -> Void)?

  // Queries the owner answers: each needs a value back at once, so they are not events.
  /// Open a link libghostty reports (OSC 8 or a detected URL); false lets libghostty open it itself.
  var onOpenURL: ((URL) -> Bool)?
  /// Whether ⌘ over this word shows the hand cursor, which is also the ⌘-click's gate (`mouseDown`).
  var resolveCmdHoverFile: ((String) -> Bool)?
  /// The right-click menu's "Move to…" (`PaneMove.choices`), asked as the menu opens.
  var moveToWorkroomChoices: (() -> [PaneWorkroomGroup])?

  /// Whether the context menu offers New Terminal, the splits and Close Terminal, raised for this
  /// pane as `.paneCommand`: off for a terminal that is no workroom's, as in the exe.dev setup sheet.
  var offersPaneCommands = true
  /// Whether the right-click menu offers "Move to New Window" / "Move Back to Main Window" for THIS
  /// pane (#444), raised as `.windowToggleRequested`. Off where panes can't move (the Quick
  /// Terminal).
  var offersWindowToggle = false
  /// True while this run surface is stopped but kept open under the supervisor (issue #7): the
  /// supervisor process is still alive (so `processHasExited` is false), but the user's command has
  /// exited and the supervisor printed "Process exited. Press any key to close the terminal.". A key
  /// then raises `.closeRequested`, matching libghostty's native wait_after_command UX.
  /// The host flips this true on a stop/exit and false on a (re)start.
  var runStoppedAwaitingClose = false

  /// Scrollback find (⌘F): the observable bridge between this surface and its SwiftUI find bar.
  /// libghostty owns the search itself; this carries the needle out and the match counts back (see
  /// `TerminalSearch.swift`). Per-surface, so each tab/split keeps its own search.
  let searchModel = TerminalSearchModel()

  /// Set from `GHOSTTY_ACTION_MOUSE_OVER_LINK` (an OSC 8 / detected URL is under the pointer).
  var hasOSC8LinkUnderCursor = false
  /// Latest shell cwd from `GHOSTTY_ACTION_PWD` (the authoritative cwd source for ⌘-click path
  /// resolution). Nil until shell integration reports.
  private(set) var lastKnownCwd: String?

  // Occlusion (plan A4): a surface renders only when its pane is active AND its window is visible.
  private var isPaneVisible = true
  private var isWindowVisible = true
  nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?
  // Observers scoped to this view's window: key-window focus, driving the surface's focus report
  // when the *key window* changes without a first-responder change — e.g. switching between two
  // Workroom windows or the Quick Terminal, and app activate/deactivate (see `syncFocusToKeyWindow`);
  // and screen changes (see `syncDisplayID`).
  nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []

  // IME / marked-text state.
  private var markedText = ""
  private var imeMarkedRange = NSRange(location: NSNotFound, length: 0)
  private var imeSelectedRange = NSRange(location: 0, length: 0)

  // keyDown ↔ NSTextInputClient handshake.
  private var keyTextAccumulator: [String] = []
  private var currentKeyEvent: NSEvent?
  private var commandSelectorCalled = false

  // Surface-config C strings must outlive `ghostty_surface_new`; freed on teardown. These three are
  // `nonisolated(unsafe)` only so `deinit` can free them: every other access is on the main actor.
  nonisolated(unsafe) private var surfaceCStrings: [UnsafeMutablePointer<CChar>] = []
  // Backing buffer for the surface config's `env_vars` array; held for the surface's lifetime
  // alongside `surfaceCStrings` and freed on teardown.
  nonisolated(unsafe) private var envVarsBuffer: UnsafeMutablePointer<ghostty_env_var_s>?
  nonisolated(unsafe) private var envVarCount = 0
  private var pendingSurfaceCreation = false
  private(set) var isShowingHandCursor = false
  private var imageFrameObservation: NSKeyValueObservation?
  private var hoveringImage = false
  /// The pointer shape the engine last asked for (#466). It never sends a starting one.
  private var mouseShape = GhosttySurfaceView.restingMouseShape
  /// Set when a ⌘-click opened a file or image (no terminal press was sent); makes the matching
  /// mouseUp a no-op so it doesn't send an unbalanced RELEASE or run copy-on-select.
  private var suppressNextMouseUp = false
  private var trackingAreaRef: NSTrackingArea?

  // Overlay scrollbar (restores SwiftTerm's scrollbar). libghostty draws none and exposes no scroll
  // position to poll — it only pushes geometry via `GHOSTTY_ACTION_SCROLLBAR` — so we keep the last
  // metrics, render a thin pass-through thumb on the right edge, and fade it out when idle.
  private let scrollbarWidth: CGFloat = 7
  private let scrollbarThumb = ScrollbarThumbView()
  private var scrollbarMetrics: (total: UInt64, offset: UInt64, len: UInt64)?
  private var scrollbarFadeWork: DispatchWorkItem?

  // "Scroll to bottom" overlay (issue #42): a small circular button pinned bottom-right, shown only
  // while the viewport is scrolled back from the live bottom (the same condition that flashes the
  // scrollbar). Faded at rest, opaque on hover. Complements the ⌘↑/⌘↓ shortcuts in `keyDown`.
  private let goToBottomSize: CGFloat = 28
  private let goToBottomInset: CGFloat = 12
  private let goToBottomButton = GoToBottomButton()

  // A toast over this pane (`PaneNoticeToast`), for news about the pane itself (#459).
  private var paneNotice: PaneNoticeHost?

  /// Who else is typing into this pane's session (#696), floating at the top centre.
  private(set) lazy var typingMarker = PaneTypingMarkerOverlay(
    surface: self, session: { [weak self] in self?.attachment.sessionID },
    isOnScreen: { [weak self] in
      guard let self, let window = self.window else { return false }
      return self.isPaneVisible && window.isVisible && window.occlusionState.contains(.visible)
    },
    noticeBottom: { [weak self] in self?.paneNoticeBottom ?? 0 })

  /// How far from the top of the terminal the pane notice's card reaches, 0 with none showing:
  /// the typing marker sits below it.
  private var paneNoticeBottom: CGFloat {
    guard let paneNotice else { return 0 }
    return bounds.height - (paneNotice.frame.minY + PaneNoticeToast.shadowRoom)
  }

  // OSC 9;4 progress safety timer (issue #28 follow-up): a program that reports it's working but never
  // sends REMOVE — or a long-idle TUI — would otherwise pin the busy indicator on forever. It's a
  // "declared busy but went silent" backstop, not a fixed time-since-last-report cutoff: while the
  // program keeps repainting (title frames — see `handleTitleChange`) the timer is refreshed, so a long
  // task doesn't stop spinning mid-run (issue #38). OSC 9;4 is edge-triggered — Claude emits it once at
  // the start (and once at finish), Codex never — but both animate their title ~1–10×/s the whole time
  // they work, so the title is the liveness heartbeat the progress signal itself lacks.
  nonisolated(unsafe) private var progressTimeoutTimer: Timer?
  private var progressActive = false
  private static let progressTimeout: TimeInterval = 30

  // MARK: Terminal content accessibility (CMT-3)
  //
  // A libghostty surface renders through Metal, so its content is otherwise invisible to VoiceOver —
  // there is no per-frame "content changed" callback from the engine to drive notifications off (the
  // adapter's `GHOSTTY_ACTION_*` switch has nothing render-shaped), so this polls instead, but only
  // while VoiceOver is on: `NSWorkspace.isVoiceOverEnabled` is observable, and the timer's 2.5
  // wakeups a second per pane bought nothing for everyone else (measured 2026-10-23).
  nonisolated(unsafe) private var accessibilityPollTimer: Timer?
  nonisolated(unsafe) private var voiceOverObservation: NSKeyValueObservation?
  private static let accessibilityPollInterval: TimeInterval = 0.4
  private var lastAccessibilityValue: String?
  /// Set while a `GHOSTTY_ACTION_SELECTION_CHANGED` hop is already queued — see
  /// `handleSelectionChanged()`, which coalesces a drag's per-mouse-move burst into one notification.
  private(set) var selectionChangePending = false

  init(workingDirectory: String, command: String? = nil, spawnsSurface: Bool = true) {
    self.workingDirectory = workingDirectory
    self.runCommand = command
    self.spawnsSurface = spawnsSurface
    super.init(frame: .zero)
    wantsLayer = true
    setupTrackingArea()
    setupScrollbar()
    setupGoToBottomButton()
    setupDragAndDrop()
    setAccessibilityRole(.textArea)
    // Stable id so UI tests can count on-screen panes (a surface only appears in the a11y tree while
    // it's actually mounted in a window — exactly the "is this pane rendering?" signal we need).
    setAccessibilityIdentifier("terminal.surface")
    let dir = URL(fileURLWithPath: workingDirectory).lastPathComponent
    setAccessibilityLabel(dir.isEmpty ? "Terminal" : "Terminal — \(dir)")
    // The find bar's only channel to the engine: every search action runs as a libghostty keybind
    // action on this surface.
    searchModel.perform = { [weak self] action in
      guard let self else { return }
      self.performBindingAction(action.bindingString)
      // Closing the bar (Esc / ✕) hands keyboard focus back to the terminal — otherwise first
      // responder is left on the now-removed search field (→ the window), and the next keystroke
      // wouldn't reach the shell until you clicked the pane.
      if action == .end { self.window?.makeFirstResponder(self) }
    }
    attachment.surface = self
    typingMarker.start()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  // MARK: Surface lifecycle (A1)

  /// Whether a (re-)spawn should proceed now. One predicate gates every entry into `createSurface`
  /// (window mount, background `ensureSurfaceCreated`, deferred `setFrameSize`/`layout`) so no path can
  /// slip through: a torn-down view must NEVER re-spawn (issue #7 phantom respawn — SwiftUI can re-mount
  /// a closed run tab's view, which would relaunch its command as an untracked dev server orphaned on
  /// its port), a test view (`spawnsSurface == false`) stays surface-less, and an already-spawned one
  /// isn't duplicated. Exposed so the lifecycle guards are unit-testable without a live libghostty surface.
  var canSpawnSurface: Bool { !isTornDown && spawnsSurface && surface == nil }

  private func createSurface() {
    guard canSpawnSurface, let app = GhosttyApp.shared.app else { return }
    guard let backingSize = initialViewport else {
      pendingSurfaceCreation = true
      return
    }
    pendingSurfaceCreation = false

    var config = ghostty_surface_config_new()
    config.platform_tag = GHOSTTY_PLATFORM_MACOS
    config.platform = ghostty_platform_u(
      macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque()))
    config.userdata = Unmanaged.passUnretained(self).toOpaque()
    config.scale_factor = backingSize.scale
    config.context = GHOSTTY_SURFACE_CONTEXT_TAB  // Workroom: one surface per tab (no splits yet)

    // Spawn a login shell in the target directory. No explicit `command` → libghostty launches the
    // user's default shell as a login shell (matches Workroom's prior `startProcess(... -l)`).
    freeSurfaceCStrings()
    guard let cwd = strdup(workingDirectory) else { return }
    surfaceCStrings.append(cwd)
    config.working_directory = UnsafePointer(cwd)

    var envPairs: [(String, String)] = []
    if let terminfo = GhosttyApp.shared.terminfoDirectory {
      envPairs.append(("TERMINFO", terminfo))
    }
    // Every pane, attached or a plain fallback shell: the attach client forwards its environment to
    // the daemon's shell, which puts the daemon's bin folder (`WORKROOM_BIN_DIR`, #695) ahead of
    // this entry, and in zsh, fish and bash puts it first again after the startup files. A plain
    // fallback shell has only this entry, which a login shell moves behind /etc/paths and the
    // user's dotfile entries.
    if let path = WorkroomCLI.panePath() {
      envPairs.append(("PATH", path))
    }

    // Non-nil sets `config.command`; see `PaneSessionAttachment.launch` for what that does and does
    // not mean.
    var startedPersistent = false
    let launch = attachment.launch(
      workingDirectory: workingDirectory, runCommand: runCommand, isRunSession: isRunSession)
    #if DEBUG
      // A hosted unit test never reaches this build's own daemon: it fails, and nothing spawns.
      if let launch, HostedRunSessionGuard.refuses(launch, workingDirectory: workingDirectory) {
        return
      }
    #endif
    if let launch, let attachPointer = strdup(launch.command) {
      surfaceCStrings.append(attachPointer)
      config.command = UnsafePointer(attachPointer)
      config.wait_after_command = false
      envPairs.append(contentsOf: launch.environment)
      startedPersistent = true
    }

    // A run session's command runs only in a daemon session, whose supervisor the app stops,
    // restarts and reattaches to (#522, D5). Run here it would be none of those, and a restored
    // run tab would start its dev server unasked, so the pane says why there is no run instead.
    let command =
      isRunSession && !startedPersistent
      ? "/bin/sh -c " + CommandLineInstaller.shellQuoted("printf '%s\\n' " + Self.noRunNotice)
      : runCommand
    if !startedPersistent, let command, !command.isEmpty, let cmd = strdup(command) {
      surfaceCStrings.append(cmd)
      config.command = UnsafePointer(cmd)
      config.wait_after_command = true
      refusedRun = isRunSession
    }

    if !envPairs.isEmpty {
      let buffer = UnsafeMutablePointer<ghostty_env_var_s>.allocate(capacity: envPairs.count)
      for (index, pair) in envPairs.enumerated() {
        guard let key = strdup(pair.0), let value = strdup(pair.1) else { continue }
        surfaceCStrings.append(key)
        surfaceCStrings.append(value)
        buffer[index] = ghostty_env_var_s(key: UnsafePointer(key), value: UnsafePointer(value))
      }
      envVarsBuffer = buffer
      envVarCount = envPairs.count
      config.env_vars = buffer
      config.env_var_count = envPairs.count
    }

    recordLaunch(startedPersistent: startedPersistent)
    let creationInterval = LaunchSignposts.begin("Create terminal surface")
    // The attach helper reads the PTY size at launch. A resize after creation can arrive after
    // the daemon has already cropped and placed the restored images.
    surface = ghostty_surface_new_with_size(app, &config, backingSize.width, backingSize.height)
    LaunchSignposts.end("Create terminal surface", creationInterval)
    guard let surface else {
      freeSurfaceCStrings()
      // No surface, no ssh: the attach its command recorded is gone (#356).
      attachment.surfaceGone()
      return
    }

    applyColorScheme(isDark: Self.isCurrentAppearanceDark())
    syncDisplayID()
    applyOcclusionState()
    // Keep the overlay scrollbar and go-to-bottom button above the surface's Metal content.
    addSubview(scrollbarThumb, positioned: .above, relativeTo: nil)
    addSubview(goToBottomButton, positioned: .above, relativeTo: nil)
    layoutGoToBottomButton()
    if let paneNotice { addSubview(paneNotice, positioned: .above, relativeTo: nil) }
    typingMarker.raise()
    // The surface may have been created AFTER this view already became first responder: a zero-bounds
    // attach defers `createSurface` to `setFrameSize`/`layout`, so `becomeFirstResponder` ran while
    // `surface == nil` and its `setSurfaceFocused(true)` no-oped (see `setSurfaceFocused`). Without
    // this the surface comes up blurred while the view holds first responder — keys reach `keyDown`
    // but libghostty drops them on an unfocused surface, and a click can't recover because
    // `makeFirstResponder` short-circuits on an already-first-responder view. Re-sync the flag now.
    adoptFocusIfFirstResponder()
  }

  /// Test seam: how many times `ensureSurfaceCreated` was asked, which a test view counts though it
  /// makes nothing.
  private(set) var surfaceRequests = 0

  /// Spawn the surface's PTY *without* waiting for window mount (issue #67, background run). Normally
  /// `createSurface` fires from `viewDidMoveToWindow`, so a run tab that's started in the background and
  /// never made active would never mount — and its command would never start (the toast would claim
  /// "running" while nothing ran). `createSurface` only hard-requires positive bounds
  /// (`initialViewport`); every window reference inside it is a soft fallback. So give the view a
  /// non-zero frame and create the surface now; it re-sizes correctly when it later mounts into a real
  /// pane. No-op if the surface already exists or this is a test view (`spawnsSurface == false`).
  func ensureSurfaceCreated(initialSize: CGSize) {
    surfaceRequests += 1
    guard spawnsSurface, surface == nil else { return }
    if bounds.width <= 0 || bounds.height <= 0 {
      // Positive bounds are the one thing `createSurface` can't proceed without (it defers via
      // `pendingSurfaceCreation` otherwise). A sane initial size also gives the spawned command a
      // reasonable COLUMNS/LINES until the first on-window resize.
      let valid = initialSize.width > 0 && initialSize.height > 0
      setFrameSize(valid ? initialSize : TerminalPanes.backgroundRunInitialSize)
    }
    createSurface()
  }

  private func destroySurface() {
    endCommandHover()
    if let surface { ghostty_surface_free(surface) }
    surface = nil
    usesLocalPTY = false
    // Its ssh went with it, so it no longer counts as attached to its remote host (#356).
    attachment.surfaceGone()
    lastSetFocus = nil  // a new surface starts unfocused — don't let a stale value skip the re-sync
    freeSurfaceCStrings()
  }

  /// Explicit teardown on close/delete (plan A1). Clears callbacks first so a late libghostty
  /// callback resolving this view via `userdata` can't invoke a dangling closure, then frees.
  func tearDown() {
    isTornDown = true  // dead view: block any later re-spawn (issue #7 phantom respawn)
    attachment.close()
    onEvent = nil
    onOpenURL = nil
    resolveCmdHoverFile = nil
    moveToWorkroomChoices = nil
    offersWindowToggle = false
    progressActive = false
    progressTimeoutTimer?.invalidate()
    progressTimeoutTimer = nil
    stopAccessibilityPolling()
    typingMarker.stop()
    if let occlusionObserver {
      NotificationCenter.default.removeObserver(occlusionObserver)
      self.occlusionObserver = nil
    }
    for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
    windowObservers = []
    destroySurface()
    removeFromSuperview()
  }

  deinit {
    progressTimeoutTimer?.invalidate()
    accessibilityPollTimer?.invalidate()
    if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
    if let surface { ghostty_surface_free(surface) }
    freeSurfaceCStrings()
    // A window closing frees its panes without a teardown; their ssh goes with them (#356). Only
    // this pane's own mark goes (its attachment's token), so the hop to the main actor cannot undo
    // a later pane's attach, and it goes by that token, so a tab already gone does not matter.
    if surface != nil {
      let attachment = attachment
      Task { @MainActor in attachment.surfaceGone() }
    }
  }

  private nonisolated func freeSurfaceCStrings() {
    for ptr in surfaceCStrings { free(ptr) }
    surfaceCStrings.removeAll()
    envVarsBuffer?.deinitialize(count: envVarCount)
    envVarsBuffer?.deallocate()
    envVarsBuffer = nil
    envVarCount = 0
  }

  /// Free the surface and spawn it again, which attaches anew: only `attachment.reattach` calls
  /// this, after its own torn-down check. The spawn still goes through `canSpawnSurface`.
  func respawnSurface() {
    destroySurface()
    if bounds.width <= 0 || bounds.height <= 0 {
      setFrameSize(lastViewport?.points ?? TerminalPanes.backgroundRunInitialSize)
    }
    createSurface()
  }

  // MARK: Geometry / render sizing

  /// A hidden pane has no window to convert its bounds to backing pixels. Use the exact size
  /// it last sent to Ghostty, not a temporary size that can crop the daemon's first repaint.
  var lastViewport: TerminalViewport?

  var initialViewport: TerminalViewport? {
    if window == nil, let lastViewport { return lastViewport }
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let size: CGSize
    if window != nil {
      size = convertToBacking(bounds).size
    } else {
      size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }
    guard size.width >= 1, size.height >= 1 else { return nil }
    return TerminalViewport(width: UInt32(size.width), height: UInt32(size.height), scale: scale)
  }

  private func updateMetalLayerSize() {
    guard let window, let viewport = initialViewport else { return }
    lastViewport = viewport
    guard let surface else { return }
    layer?.contentsScale = window.backingScaleFactor
    ghostty_surface_set_content_scale(surface, viewport.scale, viewport.scale)
    ghostty_surface_set_size(surface, viewport.width, viewport.height)
  }

  /// Points the renderer's display link at this view's screen. Only on surface creation and screen
  /// changes, as Ghostty does: each call queues a renderer message with no timeout and can stop the
  /// display link, so calling it per resize frame froze the app after wake (WORKROOM-3V).
  private func syncDisplayID() {
    guard let surface, let screen = window?.screen ?? NSScreen.main,
      let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
    else { return }
    ghostty_surface_set_display_id(surface, displayID)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let occlusionObserver {
      NotificationCenter.default.removeObserver(occlusionObserver)
      self.occlusionObserver = nil
    }
    for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
    windowObservers = []
    guard let window else {
      // Detached from any window → stop rendering. `updateWindowVisibility` defaults to "visible"
      // when window is nil, so set it explicitly here rather than leaving the last (stale) value.
      isWindowVisible = false
      endCommandHover()
      applyOcclusionState()
      stopAccessibilityPolling()
      // Leaving the window never calls `resignFirstResponder` (the window takes first responder
      // silently), so a pane swapped out for a diff or file tab would otherwise still read as the
      // one the user is looking at, and its program's alerts would be held back (#358).
      if isEffectivelyFocused {
        isEffectivelyFocused = false
        onEvent?(.effectiveFocusChanged(false))
      }
      return
    }
    if surface == nil { createSurface() }
    startAccessibilityPolling()
    occlusionObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.updateWindowVisibility() } }
    // Report focus in/out when THIS window gains or loses key without a first-responder change —
    // switching between two Workroom windows / the Quick Terminal, and app activate/deactivate
    // (a window is not key while its app is inactive). Scoped to `window`; torn down above on the
    // next move. First-responder-driven focus is still handled by become/resignFirstResponder.
    let center = NotificationCenter.default
    windowObservers = [
      center.addObserver(
        forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
      ) { [weak self] _ in MainActor.assumeIsolated { self?.syncFocusToKeyWindow() } },
      center.addObserver(
        forName: NSWindow.didResignKeyNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.endCommandHover()
          self?.syncFocusToKeyWindow()
        }
      },
      center.addObserver(
        forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
      ) { [weak self] _ in MainActor.assumeIsolated { self?.syncDisplayID() } },
    ]
    updateWindowVisibility()
    updateMetalLayerSize()
    // A pane moved into another window (detached or back) may now be on another screen.
    syncDisplayID()
    // Claim first responder the moment the focused pane's surface lands in a window. On a tab/target
    // switch the active tab gets a freshly-mounted container that often isn't in the window yet when the
    // host's `applyFocus` runs, so that one-shot async `makeFirstResponder` silently bailed and the
    // terminal never took focus (you had to switch away and back). This runs exactly when the window
    // becomes available, so it can't race. Gated by `wantsFocus` so non-focused split panes don't grab,
    // and, in a window with a store, by its live selection instead (`WindowRegistry.holdsKeyboard`):
    // `wantsFocus` is what the last render said, and a render can be stale by now.
    if WindowRegistry.shared.holdsKeyboard(self, in: window, rendered: wantsFocus),
      window.firstResponder !== self
    {
      window.makeFirstResponder(self)
    }
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    if pendingSurfaceCreation { createSurface() }
    updateMetalLayerSize()
    layoutScrollbar()
    layoutGoToBottomButton()
    layoutPaneNotice()
    typingMarker.layout()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateMetalLayerSize()
  }

  override func layout() {
    super.layout()
    // Retry a surface creation that was deferred because bounds were zero at window-attach time
    // (setFrameSize isn't guaranteed to fire for every path that establishes the final size).
    if surface == nil, pendingSurfaceCreation { createSurface() }
  }

  // MARK: Occlusion (A4)

  /// Called by the host when this pane becomes the active tab (true) or is hidden (false).
  func setVisible(_ visible: Bool) {
    guard isPaneVisible != visible else { return }
    isPaneVisible = visible
    applyOcclusionState()
  }

  private func updateWindowVisibility() {
    let visible = window?.occlusionState.contains(.visible) ?? true
    guard isWindowVisible != visible else { return }
    isWindowVisible = visible
    applyOcclusionState()
  }

  /// Whether the surface renders: its pane is active and its window reports itself visible. What
  /// `applyOcclusionState` hands libghostty, and what a test reads, since a non-spawning surface
  /// has none.
  var rendersVisible: Bool { isPaneVisible && isWindowVisible }

  private func applyOcclusionState() {
    guard let surface else { return }
    ghostty_surface_set_occlusion(surface, rendersVisible)
  }

  // MARK: Focus

  /// Set by the host (`TerminalContainerView`) from `isFocusedPane`: this is the pane that should hold
  /// keyboard focus. When true, the surface claims first responder the instant it enters a window (see
  /// `viewDidMoveToWindow`) — the deterministic counterpart to the host's `applyFocus`, which only fires
  /// `makeFirstResponder` when the container is *already* in a window and so raced (and silently lost) on
  /// a tab/target switch. Non-focused split panes keep it false so they never steal focus.
  var wantsFocus = false

  override var acceptsFirstResponder: Bool { true }

  /// `.focused` is a pane choice, so a first responder change a popover makes doesn't raise it
  /// (`isPaneChoice`). A popover hands its parent window's first responder back as it orders out
  /// (`_setSharesParentFirstResponder`), during the click inside the popover that closed it. That is
  /// AppKit restoring the pane the popover opened over, not a choice of it, and taking it as one put
  /// the selection back on that pane, over the member of a workroom split Investigate had just
  /// brought forward from the diagnosis popover.
  override func becomeFirstResponder() -> Bool {
    let ok = super.becomeFirstResponder()
    if ok {
      setSurfaceFocused(true)
      if Self.isPaneChoice(eventWindow: NSApp.currentEvent?.window, surfaceWindow: window) {
        onEvent?(.focused)
      }
    }
    return ok
  }

  /// Whether a first responder change made while `NSApp.currentEvent` is in `eventWindow` is a
  /// choice of a pane in `surfaceWindow`. It isn't when that event is in one of the pane's
  /// window's child windows, as a popover is: the popover handing its parent's first responder back
  /// as the click in it closes it. Anything else stands, since `currentEvent` is only the last
  /// event, not necessarily what moved the focus: a menu item, another window's drag or panel, or
  /// code running long after the event.
  static func isPaneChoice(eventWindow: NSWindow?, surfaceWindow: NSWindow?) -> Bool {
    guard let eventWindow, let surfaceWindow, eventWindow !== surfaceWindow else { return true }
    return eventWindow.parent !== surfaceWindow
  }

  override func resignFirstResponder() -> Bool {
    let ok = super.resignFirstResponder()
    if ok { setSurfaceFocused(false) }
    return ok
  }

  /// The last value pushed to `ghostty_surface_set_focus`, so `setSurfaceFocused` can no-op a
  /// repeat. Several triggers now agree on the surface's focus (first-responder changes AND
  /// key-window changes — `syncFocusToKeyWindow`); without this guard, two triggers landing on the
  /// same value would emit a duplicate DECSET-1004 focus report to the TUI. Reset to nil in
  /// `destroySurface` so a freshly-created surface (whose libghostty focus defaults to unfocused) is
  /// always re-synced rather than skipped by a stale match.
  private var lastSetFocus: Bool?

  /// Whether this pane has effective focus: first responder in the key window, whatever moved it
  /// there (#358). Each change raises `.effectiveFocusChanged`; program status reads the user as
  /// having seen a pane only then.
  private(set) var isEffectivelyFocused = false

  private func setSurfaceFocused(_ focused: Bool) {
    let effective = focused && (window?.isKeyWindow ?? false)
    if effective != isEffectivelyFocused {
      isEffectivelyFocused = effective
      onEvent?(.effectiveFocusChanged(effective))
    }
    guard let surface else { return }
    guard focused != lastSetFocus else { return }
    lastSetFocus = focused
    ghostty_surface_set_focus(surface, focused)
  }

  /// Drive the surface's focus report from key-window state. A surface should report itself focused
  /// only when it holds first responder AND its window is key (`isKeyWindow` is false whenever the
  /// app is inactive, so this also covers app deactivate/reactivate). First-responder changes are
  /// already handled by `becomeFirstResponder`/`resignFirstResponder`; this covers the case where
  /// the *key window* changes with no first-responder change — switching between two Workroom
  /// windows or the Quick Terminal — where AppKit keeps first responder and neither fires. Non-
  /// focused split panes aren't first responder, so they resolve to `false` (a dedup'd no-op).
  private func syncFocusToKeyWindow() {
    setSurfaceFocused(holdsFirstResponder && (window?.isKeyWindow ?? false))
  }

  /// True when this view currently holds the window's first responder. The predicate the
  /// surface-creation focus re-sync hinges on; exposed (like `canSpawnSurface`) so the decision is
  /// unit-testable against a real `NSWindow` without a live libghostty surface.
  var holdsFirstResponder: Bool { window?.firstResponder === self }

  /// Test-observable count of focus re-syncs performed by `adoptFocusIfFirstResponder` (which
  /// otherwise routes through the surface-guarded `setSurfaceFocused`, invisible without a getter).
  private(set) var focusSyncCount = 0

  /// Re-sync libghostty's per-surface focus flag to AppKit first-responder state. `createSurface`
  /// calls this at the end to cover the case where `becomeFirstResponder` fired before the surface
  /// existed (its `setSurfaceFocused` no-oped). Only `becomeFirstResponder` raised `.focused` back
  /// then — the AppStore logical focus is already correct — so this re-syncs the ghostty flag ONLY
  /// and deliberately does not raise `.focused` again. No-op when the view isn't first responder, so it
  /// can never create the inverse desync (ghostty focused while AppKit isn't).
  func adoptFocusIfFirstResponder() {
    guard holdsFirstResponder else { return }
    focusSyncCount += 1
    setSurfaceFocused(true)
  }

  // MARK: Theming

  func applyColorScheme(isDark: Bool) {
    guard let surface else { return }
    ghostty_surface_set_color_scheme(
      surface, isDark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColorScheme(isDark: Self.isCurrentAppearanceDark())
    updateScrollbarColor()
    goToBottomButton.applyColors()
  }

  // MARK: Overlay scrollbar

  private func setupScrollbar() {
    scrollbarThumb.wantsLayer = true
    scrollbarThumb.layer?.cornerRadius = scrollbarWidth / 2
    scrollbarThumb.alphaValue = 0
    scrollbarThumb.isHidden = true
    updateScrollbarColor()
    addSubview(scrollbarThumb)
  }

  // MARK: Go-to-bottom button (issue #42)

  private func setupGoToBottomButton() {
    goToBottomButton.isHidden = true
    goToBottomButton.onClick = { [weak self] in self?.scrollToBottom() }
    addSubview(goToBottomButton)
  }

  private func layoutGoToBottomButton() {
    // Bottom-right, just inside the overlay scrollbar's right edge (non-flipped: y is from the bottom).
    goToBottomButton.frame = CGRect(
      x: bounds.width - goToBottomSize - goToBottomInset,
      y: goToBottomInset,
      width: goToBottomSize, height: goToBottomSize)
  }

  // MARK: Pane notice (#459)

  /// Shows `message` as a toast over this pane, replacing any showing.
  func showPaneNotice(_ message: String) {
    paneNotice?.removeFromSuperview()
    let host = PaneNoticeHost(
      rootView: PaneNoticeToast(message: message, width: paneNoticeWidth) { [weak self] in
        self?.paneNotice?.removeFromSuperview()
        self?.paneNotice = nil
        self?.typingMarker.layout()
      }
      .themeTokensRoot())
    addSubview(host, positioned: .above, relativeTo: nil)
    paneNotice = host
    layoutPaneNotice()
    typingMarker.layout()
    // Told to VoiceOver too: a user typing in the terminal would otherwise never learn of it.
    NSAccessibility.post(
      element: host, notification: .announcementRequested,
      userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  /// The house toast width, narrowed to fit a narrow split pane.
  private var paneNoticeWidth: CGFloat { min(300, bounds.width - 2 * goToBottomInset) }

  private func layoutPaneNotice() {
    guard let paneNotice else { return }
    if paneNotice.rootView.content.width != paneNoticeWidth {
      paneNotice.rootView.content.width = paneNoticeWidth
    }
    // The card sits as far in from the top-right as the go-to-bottom button does from the
    // bottom-right; its shadow room may run past the pane's edge (non-flipped: y is from the bottom).
    let size = paneNotice.fittingSize
    let overhang = PaneNoticeToast.shadowRoom - goToBottomInset
    paneNotice.frame = CGRect(
      x: bounds.width - size.width + overhang,
      y: bounds.height - size.height + overhang,
      width: size.width, height: size.height)
  }

  /// Called by `GhosttyRuntimeAdapter` on `GHOSTTY_ACTION_SCROLLBAR`. All values are in rows;
  /// `offset` is the viewport top's distance from the top of the scrollback (live == `total - len`).
  func updateScrollbar(total: UInt64, offset: UInt64, len: UInt64) {
    scrollbarMetrics = (total, offset, len)
    layoutScrollbar()
    let scrolledBack = Self.isScrolledBack(total: total, offset: offset, len: len)
    // The go-to-bottom button is present exactly while scrolled back from the live bottom (issue #42).
    goToBottomButton.isHidden = !scrolledBack
    // Only surface the indicator while scrolled back through history — not on every line of live
    // output (which would flash it constantly during a build).
    if scrolledBack { flashScrollbar() }
  }

  private func layoutScrollbar() {
    guard let m = scrollbarMetrics,
      let rect = Self.scrollbarThumbRect(
        total: m.total, offset: m.offset, len: m.len, bounds: bounds,
        width: scrollbarWidth, inset: Self.scrollbarInset, minThumb: Self.scrollbarMinThumb)
    else {
      scrollbarThumb.isHidden = true
      return
    }
    scrollbarThumb.isHidden = false
    scrollbarThumb.frame = rect
  }

  static let scrollbarInset: CGFloat = 2
  static let scrollbarMinThumb: CGFloat = 28

  /// Pure geometry for the overlay thumb (extracted so it's unit-testable). Returns nil when there's
  /// nothing to scroll (`total <= len`). Bottom-left origin: live (`offset == total - len`) sits at
  /// the bottom; fully scrolled up (`offset == 0`) sits at the top. `position` 0 = top, 1 = live.
  static func scrollbarThumbRect(
    total: UInt64, offset: UInt64, len: UInt64, bounds: CGRect,
    width: CGFloat, inset: CGFloat, minThumb: CGFloat
  ) -> CGRect? {
    guard total > len else { return nil }
    let trackHeight = max(0, bounds.height - inset * 2)
    let thumbHeight = max(minThumb, trackHeight * CGFloat(len) / CGFloat(total))
    let maxOffset = total - len
    let position = maxOffset > 0 ? CGFloat(offset) / CGFloat(maxOffset) : 1
    let y = inset + (trackHeight - thumbHeight) * (1 - position)
    return CGRect(x: bounds.width - width - inset, y: y, width: width, height: thumbHeight)
  }

  /// True when the viewport is scrolled back above the live bottom (there's scrollback AND the
  /// viewport top isn't at `total - len`). Drives both the scrollbar flash and the go-to-bottom
  /// button's visibility (issue #42). Pure predicate for tests.
  static func isScrolledBack(total: UInt64, offset: UInt64, len: UInt64) -> Bool {
    total > len && offset < total - len
  }

  /// Flash the indicator only while scrolled back, not at the live bottom (so live output doesn't
  /// flash it constantly). Extracted as a pure predicate for tests.
  static func scrollbarShouldFlash(total: UInt64, offset: UInt64, len: UInt64) -> Bool {
    isScrolledBack(total: total, offset: offset, len: len)
  }

  private func flashScrollbar() {
    scrollbarFadeWork?.cancel()
    scrollbarThumb.alphaValue = 1
    let work = DispatchWorkItem { [weak self] in
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.4
        self?.scrollbarThumb.animator().alphaValue = 0
      }
    }
    scrollbarFadeWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
  }

  private func updateScrollbarColor() {
    let dark = Self.isCurrentAppearanceDark()
    scrollbarThumb.layer?.backgroundColor =
      (dark ? NSColor(white: 1, alpha: 0.35) : NSColor(white: 0, alpha: 0.35)).cgColor
  }

  private static func isCurrentAppearanceDark() -> Bool {
    NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
  }

  // MARK: PWD (CMT-1)

  /// Called by `GhosttyRuntimeAdapter` on `GHOSTTY_ACTION_PWD`.
  func handlePwd(_ pwd: String) {
    guard lastKnownCwd != pwd else { return }
    lastKnownCwd = pwd
    onEvent?(.cwdChanged(pwd))
  }

  // MARK: Progress (OSC 9;4)

  /// Called by `GhosttyRuntimeAdapter` on `GHOSTTY_ACTION_PROGRESS_REPORT`. Forwards the busy state to
  /// the host and arms a safety timer: a "working" report (re)starts the countdown; an idle report
  /// cancels it. The countdown is also refreshed by title activity while busy (`handleTitleChange`), so
  /// it only elapses when a program that declared itself working goes fully silent — synthesising an
  /// idle state so it can't pin the spinner on (issue #28) without cutting off a long task that signals
  /// progress only once at the start (issue #38).
  func handleProgressReport(_ active: Bool, failed: Bool = false) {
    progressActive = active
    if active {
      armProgressTimeout()
    } else {
      progressTimeoutTimer?.invalidate()
      progressTimeoutTimer = nil
    }
    onEvent?(.progressReport(active: active, failed: active && failed))
  }

  /// Called by `GhosttyRuntimeAdapter` on `GHOSTTY_ACTION_SET_TITLE` (OSC 0/2). Forwards to the host
  /// and, while the program has declared itself busy via OSC 9;4, treats the title repaint as a liveness
  /// heartbeat that refreshes the safety timer. Agents repaint an animated title the whole time they
  /// work but emit OSC 9;4 only at the edges, so this keeps the spinner alive across a long task while
  /// still letting a genuinely silent program time out (issue #38). The title NEVER starts the busy
  /// state on its own — it only extends one already set by OSC 9;4 (issue #28).
  func handleTitleChange(_ title: String) {
    onEvent?(.titleChanged(title))
    if progressActive { armProgressTimeout() }
  }

  /// Called by `GhosttyRuntimeAdapter` on `GHOSTTY_ACTION_SHOW_CHILD_EXITED` — the surface's child
  /// process exited. Its attachment hears first (a remote pane may reconnect); then the host, where
  /// only run tabs act on it (issue #7).
  func handleChildExited(exitCode: UInt32) {
    attachment.childExited()
    onEvent?(.childExited(exitCode))
  }

  /// Whether the surface's child process has already exited (`wait_after_command` keeps such a pane
  /// open). Lets the host skip the "stops any running process" close confirmation — there's nothing
  /// left running to lose (issue #7). False before the surface exists.
  var processHasExited: Bool {
    if let processExitedOverrideForTesting { return processExitedOverrideForTesting }
    return surface.map { ghostty_surface_process_exited($0) } ?? false
  }

  /// Test seam: forces `processHasExited` (a test surface never spawns, so it never exits).
  var processExitedOverrideForTesting: Bool?

  /// Test seam: forces `hasLiveProcess` (tests run with `spawnsSurface: false`, so there's no real
  /// PTY to report a live child). Production leaves this nil and reads libghostty.
  var liveProcessOverrideForTesting: Bool?

  /// Whether a child process is still running in this surface — vs. already exited with the pane held
  /// open by `wait_after_command`, or no surface yet. The run-command graceful stop (issue #7) keys
  /// off this: only a LIVE process needs a Ctrl-C + wait-for-exit before its surface is freed, so that
  /// a dev server (e.g. Puma) cleans up its pidfile/port instead of being orphaned by a bare
  /// surface-free (a PTY hangup → SIGHUP, which Puma ignores → "A server is already running" later).
  var hasLiveProcess: Bool {
    if let liveProcessOverrideForTesting { return liveProcessOverrideForTesting }
    return surface != nil && !processHasExited
  }

  /// Test seam: forces `awaitsMount` (a test view never spawns, so it never awaits a mount).
  var awaitsMountOverrideForTesting: Bool?

  /// Whether this pane has not been mounted yet: no surface, and one spawns when it is (a restored
  /// tab in a workroom not opened since launch).
  var awaitsMount: Bool { awaitsMountOverrideForTesting ?? canSpawnSurface }

  /// Test seam: forces `didSpawnFail` (tests run with `spawnsSurface: false`, where a nil surface is
  /// intentional, so the real check can't exercise the failed-spawn path). Production leaves this nil.
  var spawnFailOverrideForTesting: Bool?

  /// Whether an attempted surface spawn (`ensureSurfaceCreated`) failed — the libghostty surface
  /// couldn't be created (issue #67 background run). Distinct from "process exited": this is "the
  /// surface object itself doesn't exist after we tried to make one", so it's race-free against a
  /// command that exits instantly. Always false for test views (`spawnsSurface == false`), where a nil
  /// surface is intentional, so the run state machine's tests are unaffected (unless overridden).
  var didSpawnFail: Bool {
    if let spawnFailOverrideForTesting { return spawnFailOverrideForTesting }
    return spawnsSurface && surface == nil
  }

  private func armProgressTimeout() {
    progressTimeoutTimer?.invalidate()
    progressTimeoutTimer = Timer.scheduledTimer(
      withTimeInterval: Self.progressTimeout, repeats: false
    ) { [weak self] _ in
      // Scheduled from the main actor, so it fires on the main run loop.
      MainActor.assumeIsolated {
        self?.progressTimeoutTimer = nil
        self?.progressActive = false
        self?.onEvent?(.progressReport(active: false, failed: false))
      }
    }
  }

  // MARK: Selection

  func readSelectionText() -> String? {
    guard let surface, ghostty_surface_has_selection(surface) else { return nil }
    var text = ghostty_text_s()
    guard ghostty_surface_read_selection(surface, &text) else { return nil }
    defer { ghostty_surface_free_text(surface, &text) }
    return Self.extractString(from: text)
  }

  private static func extractString(from text: ghostty_text_s) -> String? {
    guard let ptr = text.text, text.text_len > 0 else { return nil }
    let len = Int(text.text_len)
    return ptr.withMemoryRebound(to: UInt8.self, capacity: len) { raw in
      String(bytes: UnsafeBufferPointer(start: raw, count: len), encoding: .utf8)
    }
  }

  // MARK: Inline agent capture (issue #49)

  /// Relay `GHOSTTY_ACTION_COMMAND_FINISHED` to the host, resolving the raw `Int16` exit code from
  /// the action payload (`-1` → "shell didn't report"; see `TerminalCapture.resolveExitCode`).
  func handleCommandFinished(rawExitCode: Int16) {
    onEvent?(.commandFinished(TerminalCapture.resolveExitCode(commandFinished: rawExitCode)))
  }

  /// Read the rendered text of the active screen — the prompt, the command, and its output — for the
  /// inline agent. Call this **synchronously** when a command finishes (we are on the main thread in
  /// the runtime callback, before the next prompt renders), so the captured region is the
  /// just-finished command's, not a later one. Returns `nil` when nothing meaningful is on screen.
  /// `ghostty.h` has no call for the exact command-start boundary (checked on v1.4.0); reading the
  /// active screen captures recent output (errors live at the end), and the host trims/caps via
  /// `TerminalCapture`.
  func readCommandRegion(maxBytes: Int = 16_384) -> String? {
    guard let surface else { return nil }
    var selection = ghostty_selection_s()
    selection.top_left = ghostty_point_s(
      tag: GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0)
    selection.bottom_right = ghostty_point_s(
      tag: GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0)
    selection.rectangle = false
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
    defer { ghostty_surface_free_text(surface, &text) }
    guard let raw = Self.extractString(from: text) else { return nil }
    return TerminalCapture.tidy(raw, maxBytes: maxBytes)
  }

  /// Read the rendered text for one point tag, or nil when the region is empty or unreadable.
  ///
  /// Tag semantics measured in the issue #144 spike. On v1.4.0 they were re-read from the source
  /// (`SURFACE` is the core `history` tag), not re-measured:
  /// - `SURFACE` — the **scrollback only**; the current viewport is NOT included, and the call
  ///   returns false when nothing has scrolled off yet (a fresh pane has no history to read).
  /// - `VIEWPORT` / `ACTIVE` — what is on screen now.
  /// - `SCREEN` — scrollback + viewport, but **unusable while a TUI holds the alternate screen**:
  ///   it then returns the TUI frame and hides the real history.
  private func readText(tag: ghostty_point_tag_e) -> String? {
    guard let surface else { return nil }
    var selection = ghostty_selection_s()
    selection.top_left = ghostty_point_s(
      tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0)
    selection.bottom_right = ghostty_point_s(
      tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0)
    selection.rectangle = false
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
    defer { ghostty_surface_free_text(surface, &text) }
    return Self.extractString(from: text)
  }

  /// Read the surface's SCROLLBACK (capped) for a run-tab diagnosis (issue #49, A1). Run commands
  /// `exec` over the shell so there are no OSC 133 command marks — the whole surface is the
  /// command's output, and long output (a failing test suite) may have scrolled, so we read SURFACE
  /// (the history) rather than just the active screen.
  ///
  /// Returns nil when nothing has scrolled yet; SURFACE is history, and a short command that never
  /// filled a screen leaves none. That is not a failure — see `readText(tag:)`.
  func readFullSurface(maxBytes: Int = 65_536) -> String? {
    guard let raw = readText(tag: GHOSTTY_POINT_SURFACE) else { return nil }
    return TerminalCapture.tidy(raw, maxBytes: maxBytes)
  }

  /// Send literal text to the surface as an unconfirmed paste, with no newline added ("Insert fix",
  /// issue #49): the user reviews and presses Return themselves — we never auto-execute an
  /// AI-suggested command. Paste protection is skipped, and without bracketed paste a line break in
  /// `string` is a Return, so `CodingAgentPrompt` drops multi-line fixes before they get here (#550).
  func sendText(_ string: String) {
    guard let surface, !string.isEmpty else { return }
    string.withCString { ghostty_surface_text(surface, $0, UInt(string.utf8.count)) }
  }

  /// Gate for every accessibility override below: real content publishes only while something is
  /// actually listening. Without this, `isAccessibilityElement()`/`accessibilityValue()` being
  /// unconditionally true would let ANY process holding the Accessibility (TCC) permission read a
  /// mounted pane's live content at any time via `AXUIElementCopyAttributeValue` — silently, with no
  /// pasteboard write or synthesized keystroke to leave a trace — not just VoiceOver. That's a wider
  /// exposure than this feature's actual purpose (VoiceOver support), so content is published only
  /// while VoiceOver is genuinely on, or under the UI-test fixture (which needs it regardless, to
  /// assert terminal content in XCUITest — see `accessibilityIdentifier`'s doc).
  private var accessibilityContentEnabled: Bool {
    #if DEBUG
      if AppEnvironment.current.isFixture { return true }
    #endif
    return NSWorkspace.shared.isVoiceOverEnabled
  }

  /// Expose the visible screen text to the accessibility tree (CMT-3) — VoiceOver's only way to read a
  /// libghostty pane, since it renders through Metal and has no text layer of its own.
  ///
  /// **Exposes exactly what copy/select already exposes, no more.** `VIEWPORT` reads the same rendered
  /// screen a sighted user can select and copy; it cannot see anything a terminal itself would mask.
  /// That parity is *why* this is safe rather than an accident that happens to be: a password prompt
  /// with local echo disabled (`read -s`, an `ssh` passphrase) renders nothing for the typed
  /// characters — the PTY never emits them for the terminal to draw in the first place — so there is
  /// nothing here for VoiceOver to leak. Verified against a real `read`-with-echo-disabled prompt in
  /// `TerminalAccessibilityUITests.testPasswordPromptWithEchoDisabledRendersNoTypedCharacters`. A TUI
  /// drawing its own masked field (`••••`) is a different case — the mask characters DO render, and DO
  /// get exposed, exactly as they're visible to a sighted user.
  override func isAccessibilityElement() -> Bool {
    accessibilityContentEnabled ? true : super.isAccessibilityElement()
  }

  override func accessibilityValue() -> Any? {
    guard accessibilityContentEnabled else { return super.accessibilityValue() }
    return readText(tag: GHOSTTY_POINT_VIEWPORT) ?? ""
  }

  override func accessibilitySelectedText() -> String? {
    guard accessibilityContentEnabled else { return nil }
    return readSelectionText()
  }

  /// Fixture-only backdoor for the exact string handed to the pty at spawn (e.g. the full
  /// `claude '<prompt>'` Investigate seeds) — lets a UI test assert on the seeded ARGV directly
  /// instead of waiting for the spawned process's own rendered output. Moot for a real `claude`
  /// invocation: it gates on its own first-run trust prompt before rendering anything, so nothing
  /// about the seed is ever visible on screen to wait for. Reuses `accessibilityContentEnabled`
  /// rather than a bespoke gate — this is our own seeded INPUT, not terminal output, but one gate to
  /// reason about beats two.
  override func accessibilityPlaceholderValue() -> String? {
    guard accessibilityContentEnabled else { return super.accessibilityPlaceholderValue() }
    return runCommand
  }

  /// **Fixture-only.** A stable id so an XCUITest can find this exact surface among several —
  /// VoiceOver has no use for it, only test code. Gated on `AppEnvironment.current.isFixture`, which
  /// exists only in Debug: a release build publishes no identifier.
  override func accessibilityIdentifier() -> String {
    #if DEBUG
      if AppEnvironment.current.isFixture { return "terminal.surface" }
    #endif
    return super.accessibilityIdentifier()
  }

  /// Poll the visible screen at a fixed interval and tell VoiceOver when it changed.
  ///
  /// No libghostty action reports that the screen CONTENT changed — the linked header's action list
  /// has nothing of that shape (`GHOSTTY_ACTION_RENDER` is a draw request, not a content diff, and
  /// this embedding never sees it: libghostty drives its own layer, we call no draw entry point) — so
  /// the screen half polls. The SELECTION half doesn't: it's engine-pushed via
  /// `GHOSTTY_ACTION_SELECTION_CHANGED` into `handleSelectionChanged()`. The timer runs only while
  /// `NSWorkspace.shared.isVoiceOverEnabled`, observed so turning VoiceOver on or off mid-session
  /// starts or stops it: the real cost — materializing the whole viewport into a `String` — and the
  /// wakeups are both paid only while VoiceOver is actually listening.
  private func startAccessibilityPolling() {
    guard voiceOverObservation == nil else { return }
    voiceOverObservation = NSWorkspace.shared.observe(
      \.isVoiceOverEnabled, options: [.initial, .new]
    ) { [weak self] workspace, _ in
      let listening = workspace.isVoiceOverEnabled
      Task { @MainActor in
        guard let self, self.voiceOverObservation != nil else { return }
        if listening {
          guard self.accessibilityPollTimer == nil else { return }
          self.accessibilityPollTimer = Timer.scheduledTimer(
            withTimeInterval: Self.accessibilityPollInterval, repeats: true
          ) { [weak self] _ in MainActor.assumeIsolated { self?.pollAccessibilityContent() } }
        } else {
          self.accessibilityPollTimer?.invalidate()
          self.accessibilityPollTimer = nil
        }
      }
    }
  }

  private func stopAccessibilityPolling() {
    voiceOverObservation?.invalidate()
    voiceOverObservation = nil
    accessibilityPollTimer?.invalidate()
    accessibilityPollTimer = nil
  }

  private func pollAccessibilityContent() {
    guard NSWorkspace.shared.isVoiceOverEnabled else { return }
    let value = readText(tag: GHOSTTY_POINT_VIEWPORT) ?? ""
    if value != lastAccessibilityValue {
      lastAccessibilityValue = value
      NSAccessibility.post(element: self, notification: .valueChanged)
    }
  }

  /// `GHOSTTY_ACTION_SELECTION_CHANGED` — the engine changed the selection. A bare tag, no payload.
  ///
  /// **Never call back into the engine from this stack.** libghostty emits the action from inside
  /// `Surface.setSelection`, which upstream documents as "must be called with the renderer mutex
  /// held" (verified in `src/Surface.zig` at our pinned rev) — and `ghostty_surface_has_selection` /
  /// `ghostty_surface_read_selection` both lock that same `std.Thread.Mutex`, which is NOT recursive.
  /// Reading the selection here would re-lock it on the thread already holding it and wedge the main
  /// thread permanently. So this hops to the next runloop turn, by which point the engine has
  /// released the lock, and only posts the notification — VoiceOver pulls the text itself via
  /// `accessibilitySelectedText()`, off this stack.
  ///
  /// The hop coalesces too, which the poll used to do for free: a drag emits one action per
  /// mouse-move (`cursorPosCallback`), and `selectionChangePending` collapses that burst into one
  /// notification per runloop turn. No last-value diff either — the engine fires this only on a
  /// genuine change, so unlike the poll there is nothing to compare against and no stale comparison
  /// to go wrong after VoiceOver is toggled mid-session.
  func handleSelectionChanged() {
    guard !selectionChangePending else { return }
    selectionChangePending = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      selectionChangePending = false
      // Gate on the same seam as the content accessors, not raw VoiceOver: a detached view has no
      // listener (`viewDidMoveToWindow` stops the poll for the same reason), and the fixture seam
      // keeps this path drivable from an XCUITest.
      guard window != nil, accessibilityContentEnabled else { return }
      NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }
  }

  /// Whether this surface runs a fixed command (the Run feature) rather than a login shell. Run tabs
  /// always qualify for inline-agent diagnosis (issue #49, A1), since they're the issue's headline
  /// cases (dev server / test suite).
  var isRunCommandSurface: Bool { runCommand != nil }

  var closesRunOnKeyPress: Bool {
    isRunCommandSurface && (processHasExited || runStoppedAwaitingClose)
  }

  // MARK: Keyboard

  override func keyDown(with event: NSEvent) {
    guard let surface else {
      super.keyDown(with: event)
      return
    }
    // "Process exited. Press any key to close" (run command at its `wait_after_command` prompt):
    // libghostty shows the prompt but never emits a close action here, so close the tab ourselves on
    // the next key. Only a run-command pane its sessions own does; ordinary tabs fall through and
    // forward keys as usual (a finished login shell just keeps its pane) (issue #7).
    if closesRunOnKeyPress, let onEvent {
      onEvent(.closeRequested)
      return
    }
    let action: ghostty_input_action_e =
      event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let optionAsAlt = translatedOptionAsAlt(for: event)

    // A shortcut bound without ⌘ (⌃R, ⌥E, F5, #148) is withheld here too, as the ⌘ path below
    // withholds its own: the key monitor already offered it to the menu, and a disabled item must
    // not hand reserved keys to the program in this terminal.
    // Only a press with ⌃ or ⌥, or an F-key, can be one: plain typing skips the lookup.
    if !flags.contains(.command), !hasMarkedText(),
      !flags.isDisjoint(with: [.control, .option])
        || KeyChord.functionKeyCodes.contains(Int(event.keyCode))
    {
      if handleScrollKeyEquivalent(event) { return }
      if isAppShortcut(event) { return }
    }

    // control-only (no ⌘/⌥), not composing: send the control keystroke directly.
    if flags.contains(.control), !flags.contains(.command), !flags.contains(.option),
      !hasMarkedText()
    {
      var keyEvent = buildKeyEvent(from: event, action: action)
      let text = Self.filterSpecialCharacters(event.characters ?? "")
      if text.isEmpty {
        keyEvent.text = nil
        _ = ghostty_surface_key(surface, keyEvent)
      } else {
        text.withCString {
          keyEvent.text = $0
          _ = ghostty_surface_key(surface, keyEvent)
        }
      }
      return
    }

    // ⌘-modified: app shortcuts are handled by the menu / ⌘1-9 monitor (A3); everything else goes
    // to the terminal with no text payload.
    if flags.contains(.command) {
      if handleScrollKeyEquivalent(event) { return }
      if isAppShortcut(event) { return }
      var keyEvent = buildKeyEvent(from: event, action: action)
      keyEvent.text = nil
      _ = ghostty_surface_key(surface, keyEvent)
      return
    }

    // Normal path: drive the input context (IME) and capture any produced text.
    let hadMarkedText = hasMarkedText()
    currentKeyEvent = event
    keyTextAccumulator = []
    commandSelectorCalled = false
    let interpretEvent = optionAsAlt ? eventStrippingOption(event) : event
    interpretKeyEvents([interpretEvent])
    currentKeyEvent = nil
    syncPreedit(clearIfNeeded: hadMarkedText)
    let commandWasCalled = commandSelectorCalled

    if !keyTextAccumulator.isEmpty {
      for text in keyTextAccumulator {
        var keyEvent = buildKeyEvent(from: event, action: action)
        keyEvent.consumed_mods =
          commandWasCalled
          ? GHOSTTY_MODS_NONE : consumedModsFromFlags(flags, consumeOption: !optionAsAlt)
        text.withCString {
          keyEvent.text = $0
          _ = ghostty_surface_key(surface, keyEvent)
        }
      }
    } else {
      var keyEvent = buildKeyEvent(from: event, action: action)
      keyEvent.consumed_mods =
        commandWasCalled
        ? GHOSTTY_MODS_NONE : consumedModsFromFlags(flags, consumeOption: !optionAsAlt)
      keyEvent.composing = hasMarkedText() || hadMarkedText
      // Derive text from `event.characters`, dropping AppKit sentinels (see `filterSpecialCharacters`):
      // function keys / arrows resolve to "" here and fall through to the keycode-only branch, which
      // libghostty encodes correctly. DEL (U+7F, the Backspace key) stays as text, as upstream's
      // `ghosttyCharacters` leaves it: the encoder sends a lone control character through its
      // function-key table, so Backspace gives `\x7f` by either path (checked in the v1.4.0 source).
      let text = Self.filterSpecialCharacters(event.characters ?? "")
      if !text.isEmpty, !keyEvent.composing {
        text.withCString {
          keyEvent.text = $0
          _ = ghostty_surface_key(surface, keyEvent)
        }
      } else {
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.text = nil
        _ = ghostty_surface_key(surface, keyEvent)
      }
    }
  }

  override func keyUp(with event: NSEvent) {
    guard let surface else { return }
    var keyEvent = buildKeyEvent(from: event, action: GHOSTTY_ACTION_RELEASE)
    keyEvent.text = nil
    _ = ghostty_surface_key(surface, keyEvent)
  }

  override func flagsChanged(with event: NSEvent) {
    guard let surface else { return }
    // During IME composition we don't forward bare modifier changes (they'd disrupt the input
    // context), but still refresh the ⌘-hover cursor so releasing ⌘ mid-composition clears it.
    guard !hasMarkedText() else {
      updateCmdHoverCursor(modifierFlags: event.modifierFlags)
      return
    }
    let action: ghostty_input_action_e =
      isFlagPress(event) ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
    var keyEvent = buildKeyEvent(from: event, action: action)
    keyEvent.text = nil
    _ = ghostty_surface_key(surface, keyEvent)
    updateCmdHoverCursor(modifierFlags: event.modifierFlags)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown, let surface else { return false }
    guard window?.firstResponder === self || window?.firstResponder === inputContext else {
      return false
    }
    if handleScrollKeyEquivalent(event) { return true }
    if isAppShortcut(event) { return false }
    if let action = Self.fontSizeAction(
      keyCode: event.keyCode, modifierFlags: event.modifierFlags,
      characters: KeyChord.unshifted(event))
    {
      performBindingAction(action)
      return true
    }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    guard flags.contains(.command) || flags.contains(.control) || flags.contains(.option) else {
      return false
    }
    var keyEvent = buildKeyEvent(
      from: event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS)
    keyEvent.text = nil
    return ghostty_surface_key(surface, keyEvent)
  }

  override func doCommand(by selector: Selector) { commandSelectorCalled = true }

  override func insertText(_ insertString: Any) {
    insertText(insertString, replacementRange: NSRange(location: NSNotFound, length: 0))
  }

  /// Workroom's app-owned shortcuts that must NOT reach the terminal (plan A3): every bound
  /// shortcut that reserves its keys, and the standard macOS items whose keys must reach their menu
  /// (⌘Q, ⌘H, ⌘M, ⌘,). ⌘C/⌘V/etc. fall through to libghostty.
  private func isAppShortcut(_ event: NSEvent) -> Bool {
    Self.isAppShortcut(
      modifierFlags: event.modifierFlags, keyCode: event.keyCode,
      characters: KeyChord.unshifted(event))
  }

  /// The reservation decision, as a pure function of what an `NSEvent` contributes (`characters`
  /// is the key's unshifted character) and the shortcuts in effect (#148, ADR 0076).
  ///
  /// Split out of the instance method so it can be unit-tested without fabricating an `NSEvent`. It
  /// is load-bearing and easy to get wrong: a menu shortcut that ISN'T reserved reaches the terminal,
  /// and a TUI in an enhanced keyboard mode (Claude/Codex) consumes it, so the menu's key equivalent
  /// never fires. That has shipped as a bug twice (most recently issue #128), which is why the
  /// registry, not a hand-kept list, now decides: a shortcut is reserved wherever it is bound.
  /// The actions that hand their keys to the terminal when they can't act (Switch to Workroom Tab,
  /// Focus Pane, the quick switchers) are never reserved: whether the app owns Tab or ⌃⌘arrows
  /// depends on runtime state, and the key monitor runs before the terminal when it does act.
  static func isAppShortcut(
    modifierFlags: NSEvent.ModifierFlags, keyCode: UInt16, characters: String?,
    table: ShortcutTable = Shortcuts.current
  ) -> Bool {
    guard
      let chord = KeyChord(keyCode: Int(keyCode), flags: modifierFlags, unshifted: characters)
    else { return false }
    return table.isReserved(chord)
  }

  /// The libghostty action for a font size key it doesn't bind itself: ⌘+, which is ⇧⌘= on a US
  /// layout. The View menu's Zoom In shows ⌘+, and in a terminal those keys are its own text size
  /// (#895), but libghostty binds only ⌘= and ⌘-.
  static func fontSizeAction(
    keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, characters: String?
  ) -> String? {
    let chord = KeyChord(keyCode: Int(keyCode), flags: modifierFlags, unshifted: characters)
    return chord == .key("=", [.command, .shift]) ? "increase_font_size:1" : nil
  }

  /// ⌘↑ / ⌘↓ jump the viewport to the top / bottom of the scrollback (issue #42). libghostty's macOS
  /// default binds these to `jump_to_prompt`, so we intercept them before forwarding the keystroke:
  /// our scroll wins, and it works even while a TUI in an enhanced keyboard mode (Claude/Codex) is
  /// running. Command-only (any extra modifier falls through to the terminal, so ⇧⌘↑ / ⇧⌘↓ reach the
  /// engine's own `jump_to_prompt`). Returns true when it consumed the event.
  private func handleScrollKeyEquivalent(_ event: NSEvent) -> Bool {
    guard surface != nil, let chord = KeyChord(event) else { return false }
    switch Shortcuts.current.match(chord)?.action {
    case .scrollToTop:
      performBindingAction("scroll_to_top")
      return true
    case .scrollToBottom:
      performBindingAction("scroll_to_bottom")
      return true
    default: return false
    }
  }

  /// Jump the viewport to the top / bottom of the scrollback (issue #42). Public so the Go menu can
  /// drive the focused surface; the ⌘↑/⌘↓ shortcuts reach these via `handleScrollKeyEquivalent`, and
  /// the overlay button calls `scrollToBottom()`.
  func scrollToTop() { performBindingAction("scroll_to_top") }
  func scrollToBottom() { performBindingAction("scroll_to_bottom") }

  /// Open the scrollback find bar on this surface (⌘F / Edit ▸ Find). Drives libghostty's
  /// `start_search`; the bar then appears via the `START_SEARCH` callback (the model also shows it
  /// optimistically). The bar feeds the needle / navigation / close back through `searchModel.perform`.
  func startSearch() { searchModel.start() }

  /// Run a libghostty keybind action by name (e.g. `scroll_to_top`, `start_search`, `search:foo`) on
  /// this surface, bypassing the keymap. Used for the ⌘↑/⌘↓ shortcuts, the go-to-bottom button, and
  /// every find-bar action (via `searchModel.perform`).
  private func performBindingAction(_ name: String) {
    guard let surface else { return }
    let count = name.utf8.count
    name.withCString { _ = ghostty_surface_binding_action(surface, $0, UInt(count)) }
  }

  /// Feed a libghostty search apprt-action callback (START/TOTAL/SELECTED/END) into the find model.
  /// Called from `GhosttyRuntimeAdapter` on the main thread, where the action callbacks fire.
  func applySearchEvent(_ event: TerminalSearchState.Event) { searchModel.apply(event) }

  private func buildKeyEvent(from event: NSEvent, action: ghostty_input_action_e)
    -> ghostty_input_key_s
  {
    var keyEvent = ghostty_input_key_s()
    keyEvent.action = action
    keyEvent.keycode = UInt32(event.keyCode)  // native macOS virtual keycode; libghostty maps it
    keyEvent.mods = modsFromEvent(event)
    keyEvent.consumed_mods = GHOSTTY_MODS_NONE
    keyEvent.composing = false
    keyEvent.text = nil
    keyEvent.unshifted_codepoint = Self.unshiftedCodepoint(for: event)
    return keyEvent
  }

  /// The unshifted codepoint for a key event, or 0 when the event has no characters to speak of.
  ///
  /// **`charactersIgnoringModifiers` is only legal on `.keyDown`/`.keyUp`.** AppKit raises
  /// `NSInternalInconsistencyException` ("Invalid message sent to event") for every other type, and
  /// `flagsChanged(with:)` routes bare modifier presses through `buildKeyEvent` too — so reading it
  /// unconditionally threw an ObjC exception on EVERY modifier press and release over a terminal
  /// surface. Observed live: nine of them from three ⌘-Tab round-trips, all
  /// `type=FlagsChanged keyCode=55`. AppKit catches the exception at its event-dispatch boundary so
  /// the app survives, but it unwinds out of Swift frames (which cannot be unwound safely), and the
  /// two statements after the `buildKeyEvent` call in `flagsChanged` never run: libghostty is never
  /// told the modifier changed, and `updateCmdHoverCursor` never refreshes.
  ///
  /// Guarding here rather than at the `flagsChanged` call site covers all seven `buildKeyEvent`
  /// callers at once, including any future one that forwards a non-key event.
  static func unshiftedCodepoint(for event: NSEvent) -> UInt32 {
    guard event.type == .keyDown || event.type == .keyUp else { return 0 }
    return event.charactersIgnoringModifiers?.unicodeScalars.first?.value ?? 0
  }

  private func consumedModsFromFlags(
    _ flags: NSEvent.ModifierFlags, consumeOption: Bool = true
  ) -> ghostty_input_mods_e {
    var mods = GHOSTTY_MODS_NONE.rawValue
    if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
    if consumeOption, flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
    return ghostty_input_mods_e(rawValue: mods)
  }

  private enum RightModifierMask {
    static let shift: UInt = 0x04, control: UInt = 0x2000, option: UInt = 0x40, command: UInt = 0x10
  }

  private func modsFromEvent(_ event: NSEvent) -> ghostty_input_mods_e {
    var mods = GHOSTTY_MODS_NONE.rawValue
    let flags = event.modifierFlags
    let raw = flags.rawValue
    if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
    if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
    if flags.contains(.option) { mods |= GHOSTTY_MODS_ALT.rawValue }
    if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
    if flags.contains(.capsLock) { mods |= GHOSTTY_MODS_CAPS.rawValue }
    if raw & RightModifierMask.shift != 0 { mods |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
    if raw & RightModifierMask.control != 0 { mods |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
    if raw & RightModifierMask.option != 0 { mods |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
    if raw & RightModifierMask.command != 0 { mods |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
    return ghostty_input_mods_e(rawValue: mods)
  }

  /// True when the option key should be treated as a text-composition modifier (macOS-style) rather
  /// than Alt — libghostty tells us via its key-translation mods.
  private func translatedOptionAsAlt(for event: NSEvent) -> Bool {
    guard let surface, event.modifierFlags.contains(.option) else { return false }
    let translated = ghostty_surface_key_translation_mods(surface, modsFromEvent(event))
    return translated.rawValue & GHOSTTY_MODS_ALT.rawValue == 0
  }

  private func eventStrippingOption(_ event: NSEvent) -> NSEvent {
    let stripped = event.modifierFlags.subtracting(.option)
    return NSEvent.keyEvent(
      with: event.type, location: event.locationInWindow, modifierFlags: stripped,
      timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
      characters: event.charactersIgnoringModifiers ?? "",
      charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
      isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
  }

  private func isFlagPress(_ event: NSEvent) -> Bool {
    let flags = event.modifierFlags
    switch event.keyCode {
    case 56, 60: return flags.contains(.shift)
    case 58, 61: return flags.contains(.option)
    case 59, 62: return flags.contains(.control)
    case 55, 54: return flags.contains(.command)
    case 57: return flags.contains(.capsLock)
    default: return false
    }
  }

  /// Decide whether a key's `event.characters` is real insertable text or an AppKit sentinel we must
  /// NOT forward as text. macOS reports non-text keys via the function-key private-use range
  /// (U+F700–U+F8FF: arrows, F-keys, Home/End, Page Up/Down, forward-delete) and C0 control chars
  /// via codepoints < 0x20; for those we send the key by keycode only and let libghostty encode the
  /// escape sequence (so arrows navigate instead of inserting a glyph). DEL (U+007F — the
  /// Backspace/Delete key) is kept; it encodes to the same `\x7f` as the keycode-only path.
  /// Mirrors Ghostty's own macOS surface: first scalar decides; pass or drop the whole string.
  /// `static` so it's unit-testable as a pure function (it uses no instance state).
  static func filterSpecialCharacters(_ s: String) -> String {
    guard let scalar = s.unicodeScalars.first else { return "" }
    let value = scalar.value
    if value < 0x20 || (0xF700...0xF8FF).contains(value) { return "" }
    return s
  }

  private func syncPreedit(clearIfNeeded: Bool = true) {
    guard let surface else { return }
    if hasMarkedText(), !markedText.isEmpty {
      let text = markedText
      text.withCString { ghostty_surface_preedit(surface, $0, UInt(text.utf8.count)) }
    } else if clearIfNeeded {
      ghostty_surface_preedit(surface, nil, 0)
    }
  }

  // MARK: Mouse

  private func mousePoint(from event: NSEvent) -> CGPoint {
    mousePoint(inWindow: event.locationInWindow)
  }

  private func mousePoint(inWindow point: CGPoint) -> CGPoint {
    let local = convert(point, from: nil)
    return CGPoint(x: local.x, y: bounds.height - local.y)  // libghostty uses a top-left origin
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    guard let surface else { return }
    let pt = mousePoint(from: event)
    ghostty_surface_mouse_pos(surface, pt.x, pt.y, modsFromEvent(event))
    if let onEvent, let texture = inlineImage(at: pt, flags: event.modifierFlags) {
      suppressNextMouseUp = true
      onEvent(.cmdClickImage(texture))
      return
    }
    // ⌘-click a (non-OSC8) word that RESOLVES TO A REAL FILE → open in a file tab and
    // consume the gesture (suppress the matching mouseUp). Any other ⌘-click falls through to a
    // normal terminal press, so plain-text ⌘-clicks aren't swallowed and the press/release balance.
    if event.modifierFlags.contains(.command), !hasOSC8LinkUnderCursor,
      let resolve = resolveCmdHoverFile,
      case let words = cmdClickCandidates(), words.contains(where: resolve)
    {
      onEvent?(.cmdClickFile(words, cwd: lastKnownCwd))
      suppressNextMouseUp = true
      return
    }
    suppressNextMouseUp = false
    _ = ghostty_surface_mouse_button(
      surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, modsFromEvent(event))
  }

  /// Hover and click both test the currently presented frame. Hover releases the retained texture
  /// immediately, without reading its pixels or keeping a stale hit for the click.
  private func inlineImage(at point: CGPoint, flags: NSEvent.ModifierFlags) -> (any MTLTexture)? {
    // A foreground image covers a link; a background image leaves the link clickable.
    guard let surface, Self.shouldProbeInlineImage(at: point, in: bounds, flags: flags),
      let raw = ghostty_surface_copy_image_texture(
        surface, point.x, point.y, hasOSC8LinkUnderCursor)
    else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? any MTLTexture
  }

  /// Whether to hit-test an inline image: exactly ⌘ (caps lock aside), a finite point
  /// inside the view (top-left origin, in points like `ghostty_surface_mouse_pos`).
  static func shouldProbeInlineImage(
    at pt: CGPoint, in bounds: CGRect, flags: NSEvent.ModifierFlags
  ) -> Bool {
    let mods = flags.intersection(.deviceIndependentFlagsMask)
      .subtracting([.capsLock, .numericPad, .function])
    guard mods == .command else { return false }
    return pt.x >= 0 && pt.y >= 0 && pt.x < bounds.width && pt.y < bounds.height
  }

  override func mouseUp(with event: NSEvent) {
    guard let surface else { return }
    if suppressNextMouseUp {
      // The click opened a file or image: no PRESS was sent and the selection was left intact,
      // so skip the RELEASE and copy-on-select (which would otherwise clobber the pasteboard).
      suppressNextMouseUp = false
      return
    }
    let pt = mousePoint(from: event)
    ghostty_surface_mouse_pos(surface, pt.x, pt.y, modsFromEvent(event))
    _ = ghostty_surface_mouse_button(
      surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, modsFromEvent(event))
    autoCopySelectionIfEnabled()
  }

  override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
  override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

  override func mouseMoved(with event: NSEvent) {
    guard let surface else { return }
    let pt = mousePoint(from: event)
    ghostty_surface_mouse_pos(surface, pt.x, pt.y, modsFromEvent(event))
    updateCmdHoverCursor(modifierFlags: event.modifierFlags, at: pt)
  }

  // mouseExited leaves the engine a negative position; put the real one back, or it treats the
  // pointer as outside and drops wheel reports to a mouse-reporting program. Ghostty's own view
  // does the same.
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    guard let surface else { return }
    let pt = mousePoint(from: event)
    ghostty_surface_mouse_pos(surface, pt.x, pt.y, modsFromEvent(event))
    updateCmdHoverCursor(modifierFlags: event.modifierFlags, at: pt)
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    endCommandHover()
    // A negative position tells the engine the pointer left, so it drops its link hover and
    // highlight. Not mid-drag: the drag keeps sending positions, and the engine reports a
    // negative one to a mouse-reporting program and scrolls the selection by it.
    guard NSEvent.pressedMouseButtons == 0, let surface else { return }
    ghostty_surface_mouse_pos(surface, -1, -1, modsFromEvent(event))
  }

  override func rightMouseDown(with event: NSEvent) {
    guard let surface else { return }
    let pt = mousePoint(from: event)
    ghostty_surface_mouse_pos(surface, pt.x, pt.y, modsFromEvent(event))
    let consumed = ghostty_surface_mouse_button(
      surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, modsFromEvent(event))
    if !consumed {
      presentContextMenu(with: event)
      // popUpContextMenu runs a modal tracking loop that swallows the physical rightMouseUp, so
      // libghostty would never receive the RELEASE for the press above — balance it explicitly.
      // Re-read `self.surface` rather than reusing the captured pointer: a context-menu command can
      // free the surface during the modal (Close Terminal), and the balancing RELEASE on a freed
      // surface is a use-after-free crash. (Those commands are also deferred — see presentContextMenu —
      // so teardown happens after this event fully returns.)
      if let surface = self.surface {
        _ = ghostty_surface_mouse_button(
          surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, modsFromEvent(event))
      }
    }
  }

  override func rightMouseUp(with event: NSEvent) {
    guard let surface else {
      super.rightMouseUp(with: event)
      return
    }
    let pt = mousePoint(from: event)
    ghostty_surface_mouse_pos(surface, pt.x, pt.y, modsFromEvent(event))
    _ = ghostty_surface_mouse_button(
      surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, modsFromEvent(event))
  }

  override func scrollWheel(with event: NSEvent) {
    guard let surface else { return }
    var mods: ghostty_input_scroll_mods_t = 0
    if event.hasPreciseScrollingDeltas { mods |= 1 }
    ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, mods)
  }

  /// What the word under the pointer may name, best first, for the ⌘-hover cursor and ⌘-click: the
  /// word libghostty picks (its quicklook word, which already crosses a row the terminal wrapped)
  /// and, when it starts or ends its row, its joins with the rows around it, for a path a program
  /// broke over rows itself (#788, `TerminalLinkOpener.wrappedPathCandidates`).
  private func cmdClickCandidates() -> [String] {
    guard let surface else { return [] }
    var text = ghostty_text_s()
    guard ghostty_surface_quicklook_word(surface, &text) else { return [] }
    defer { ghostty_surface_free_text(surface, &text) }
    guard
      let word = Self.extractString(from: text)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !word.isEmpty
    else { return [] }
    // Where the word sits: `offset_start` is its first cell in the viewport read as one array of
    // cells, `offset_len` the distance to its last. A negative `tl_px_x` means it isn't on screen.
    let size = ghostty_surface_size(surface)
    let columns = Int(size.columns)
    let rows = Int(size.rows)
    guard text.tl_px_x >= 0, columns > 0 else { return [word] }
    let start = Int(text.offset_start)
    let end = start + Int(text.offset_len)
    let (startRow, startColumn) = (start / columns, start % columns)
    let (endRow, endColumn) = (end / columns, end % columns)
    func cells(_ row: Int, from first: Int, to last: Int) -> String {
      guard first <= last else { return "" }
      return readViewportText(row: row, from: first, to: last) ?? ""
    }
    let startsRow = cells(startRow, from: 0, to: startColumn - 1).allSatisfy(\.isWhitespace)
    let endsRow = cells(endRow, from: endColumn + 1, to: columns - 1).allSatisfy(\.isWhitespace)
    let limit = TerminalLinkOpener.wrappedPathRowLimit
    let above =
      startsRow
      ? stride(from: startRow - 1, through: max(0, startRow - limit), by: -1).map {
        cells($0, from: 0, to: columns - 1)
      } : []
    let below =
      endsRow
      ? stride(from: endRow + 1, through: min(rows - 1, endRow + limit), by: 1).map {
        cells($0, from: 0, to: columns - 1)
      } : []
    return TerminalLinkOpener.wrappedPathCandidates(
      word: word, startsRow: startsRow, endsRow: endsRow, rowsAbove: above, rowsBelow: below)
  }

  /// The text of viewport `row`'s cells `first` through `last`, or nil when there is none.
  private func readViewportText(row: Int, from first: Int, to last: Int) -> String? {
    guard let surface else { return nil }
    var selection = ghostty_selection_s()
    selection.top_left = ghostty_point_s(
      tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(first),
      y: UInt32(row))
    selection.bottom_right = ghostty_point_s(
      tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(last),
      y: UInt32(row))
    selection.rectangle = false
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
    defer { ghostty_surface_free_text(surface, &text) }
    return Self.extractString(from: text)
  }

  /// Copy-on-select: on mouse-up, copy the current selection to the pasteboard if enabled (the
  /// xterm/iTerm2 convention). Gated by the `copyOnSelect` setting.
  private func autoCopySelectionIfEnabled() {
    guard Defaults[.copyOnSelect], let selection = readSelectionText(), !selection.isEmpty else {
      return
    }
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(selection, forType: .string)
  }

  // MARK: ⌘-hover cursor

  /// AppKit sends modifiers to the first responder, which can be a different split or an editor.
  /// Update the cursor over the pointer without sending keystrokes to an unfocused terminal.
  static func updateUnfocusedHover(
    in window: NSWindow, at point: NSPoint, flags: NSEvent.ModifierFlags
  ) {
    guard let content = window.contentView, let frame = content.superview,
      let hovered = content.hitTest(frame.convert(point, from: nil)) as? GhosttySurfaceView,
      hovered !== window.firstResponder
    else { return }
    hovered.updateCmdHoverCursor(modifierFlags: flags, at: hovered.mousePoint(inWindow: point))
  }

  private func endCommandHover() {
    imageFrameObservation = nil
    hoveringImage = false
    setHandCursor(false)
  }

  private func updateCmdHoverCursor(modifierFlags: NSEvent.ModifierFlags, at point: CGPoint? = nil)
  {
    guard modifierFlags.contains(.command),
      let position = point
        ?? window.map({ mousePoint(inWindow: $0.mouseLocationOutsideOfEventStream) }),
      bounds.contains(position)
    else { return endCommandHover() }

    if onEvent != nil, Self.shouldProbeInlineImage(at: position, in: bounds, flags: modifierFlags) {
      hoveringImage = inlineImage(at: position, flags: modifierFlags) != nil
      if imageFrameObservation == nil {
        // A new frame can move an image without moving the pointer. Recheck after presentation,
        // outside the renderer lock, and only while ⌘ is over this surface.
        imageFrameObservation = layer?.observe(\.contents) { [weak self] _, _ in
          DispatchQueue.main.async { self?.imageFrameChanged() }
        }
      }
    } else {
      imageFrameObservation = nil
      hoveringImage = false
    }
    updateHandCursor()
  }

  private func imageFrameChanged() {
    guard imageFrameObservation != nil, let window else { return }
    let point = mousePoint(inWindow: window.mouseLocationOutsideOfEventStream)
    let hit = inlineImage(at: point, flags: .command) != nil
    // Don't run file resolution on every frame of an animating terminal.
    guard hit != hoveringImage else { return }
    hoveringImage = hit
    updateHandCursor()
  }

  private func updateHandCursor() {
    if hasOSC8LinkUnderCursor || hoveringImage {
      setHandCursor(true)
    } else if let resolve = resolveCmdHoverFile {
      setHandCursor(cmdClickCandidates().contains(where: resolve))
    } else {
      setHandCursor(false)
    }
  }

  private func setHandCursor(_ on: Bool) {
    guard on != isShowingHandCursor else { return }
    isShowingHandCursor = on
    refreshCursor()
  }

  // MARK: Pointer shape (#466)

  /// The engine's default shape, shown until it asks for another.
  static let restingMouseShape = GHOSTTY_MOUSE_SHAPE_TEXT

  /// The engine's shape as an AppKit cursor. Shapes AppKit has no cursor for show the arrow.
  static func cursor(for shape: ghostty_action_mouse_shape_e) -> NSCursor {
    switch shape {
    case GHOSTTY_MOUSE_SHAPE_TEXT: .iBeam
    case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT: .iBeamCursorForVerticalLayout
    case GHOSTTY_MOUSE_SHAPE_POINTER: .pointingHand
    case GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU: .contextualMenu
    case GHOSTTY_MOUSE_SHAPE_CROSSHAIR, GHOSTTY_MOUSE_SHAPE_CELL: .crosshair
    case GHOSTTY_MOUSE_SHAPE_ALIAS: .dragLink
    case GHOSTTY_MOUSE_SHAPE_COPY: .dragCopy
    case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP: .operationNotAllowed
    case GHOSTTY_MOUSE_SHAPE_GRAB: .openHand
    case GHOSTTY_MOUSE_SHAPE_GRABBING: .closedHand
    case GHOSTTY_MOUSE_SHAPE_ZOOM_IN: .zoomIn
    case GHOSTTY_MOUSE_SHAPE_ZOOM_OUT: .zoomOut
    case GHOSTTY_MOUSE_SHAPE_COL_RESIZE, GHOSTTY_MOUSE_SHAPE_EW_RESIZE:
      .columnResize(directions: .all)
    case GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, GHOSTTY_MOUSE_SHAPE_NS_RESIZE: .rowResize(directions: .all)
    case GHOSTTY_MOUSE_SHAPE_N_RESIZE: .frameResize(position: .top, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_E_RESIZE: .frameResize(position: .right, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_S_RESIZE: .frameResize(position: .bottom, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_W_RESIZE: .frameResize(position: .left, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_NE_RESIZE, GHOSTTY_MOUSE_SHAPE_NESW_RESIZE:
      .frameResize(position: .topRight, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_NW_RESIZE, GHOSTTY_MOUSE_SHAPE_NWSE_RESIZE:
      .frameResize(position: .topLeft, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_SE_RESIZE: .frameResize(position: .bottomRight, directions: .all)
    case GHOSTTY_MOUSE_SHAPE_SW_RESIZE: .frameResize(position: .bottomLeft, directions: .all)
    default: .arrow
    }
  }

  /// The one cursor the pane shows: its ⌘-hover hand while that's up, else the engine's shape.
  static func paneCursor(shape: ghostty_action_mouse_shape_e, showingHand: Bool) -> NSCursor {
    showingHand ? .pointingHand : cursor(for: shape)
  }

  /// `GHOSTTY_ACTION_MOUSE_SHAPE`. The engine sends it holding its render lock (link refresh inside
  /// `ghostty_surface_mouse_pos`), so this stores the shape and defers the cursor work a runloop:
  /// nothing reachable from here may call back into the surface, e.g. the ⌘-hover word lookup,
  /// or it deadlocks.
  func handleMouseShape(_ shape: ghostty_action_mouse_shape_e) {
    guard shape != mouseShape else { return }
    mouseShape = shape
    DispatchQueue.main.async { [weak self] in self?.refreshCursor() }
  }

  // A cursor rect, not NSCursor.set/push: AppKit re-applies it whenever the pointer enters the
  // pane, so another pane's shape or a divider's resize cursor never sticks here.
  override func resetCursorRects() {
    addCursorRect(
      bounds, cursor: Self.paneCursor(shape: mouseShape, showingHand: isShowingHandCursor))
  }

  private func refreshCursor() {
    guard let window else { return }
    window.invalidateCursorRects(for: self)
    // Rects are rebuilt on the next event; show the change now if the pointer is on the terminal.
    // From the content view, so an overlay that isn't ours (the ⌘F bar) counts as covering it.
    guard window.isKeyWindow, let contentView = window.contentView,
      let frameView = contentView.superview
    else { return }
    let point = frameView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
    guard contentView.hitTest(point) === self else { return }
    Self.paneCursor(shape: mouseShape, showingHand: isShowingHandCursor).set()
  }

  // MARK: Context menu

  private func presentContextMenu(with event: NSEvent) {
    // Right-click focuses this pane so the split/close commands below act on the one clicked.
    window?.makeFirstResponder(self)
    NSMenu.popUpContextMenu(contextMenu(), with: event, for: self)
  }

  /// Paste, then, where `offersPaneCommands`, the pane commands.
  func contextMenu() -> NSMenu {
    let menu = NSMenu(title: "Terminal")
    let paste = NSMenuItem(title: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
    paste.target = self
    paste.isEnabled = NSPasteboard.general.string(forType: .string).map { !$0.isEmpty } ?? false
    menu.addItem(paste)
    guard offersPaneCommands else { return menu }
    menu.addItem(.separator())
    // A detached pane's window holds that one pane, so it offers no new terminal or split: the menu
    // bar disables those while one is key, for the same reason (`WorkroomCommands`).
    if !(window is DetachedPaneWindow) {
      menu.addItem(contextItem("New Terminal", #selector(contextNewTerminal), "t", .command))
      menu.addItem(contextItem("Split Right", #selector(contextSplitRight), "d", .command))
      menu.addItem(contextItem("Split Left", #selector(contextSplitLeft)))
      menu.addItem(contextItem("Split Down", #selector(contextSplitDown), "d", [.command, .shift]))
      menu.addItem(contextItem("Split Up", #selector(contextSplitUp)))
      menu.addItem(.separator())
    }
    if offersWindowToggle {
      menu.addItem(
        contextItem(
          window is DetachedPaneWindow ? "Move Back to Main Window" : "Move to New Window",
          #selector(contextToggleWindow), "o", [.command, .control]))
      menu.addItem(.separator())
    }
    if let groups = moveToWorkroomChoices?() {
      let submenu = NSMenu(title: "Move to…")
      // Its own enabling: the menu's automatic validation would enable every item with a target.
      submenu.autoenablesItems = false
      if groups.isEmpty {
        let none = NSMenuItem(title: "Nowhere to Move", action: nil, keyEquivalent: "")
        none.isEnabled = false
        submenu.addItem(none)
      }
      for (index, group) in groups.enumerated() {
        if index > 0 { submenu.addItem(.separator()) }
        if let header = group.header { submenu.addItem(.sectionHeader(title: header)) }
        for choice in group.choices {
          let item = NSMenuItem(
            title: choice.title, action: #selector(contextMoveToWorkroom(_:)), keyEquivalent: "")
          item.target = self
          item.representedObject = choice
          item.isEnabled = choice.enabled
          // The pane's own place is checked, as a native menu marks where something is now.
          item.state = choice.isCurrent ? .on : .off
          // Why a move it can't make is disabled (a remote workroom's, say).
          item.toolTip = choice.help
          item.image = NSImage(systemSymbolName: choice.glyph, accessibilityDescription: nil)
          submenu.addItem(item)
        }
      }
      let parent = NSMenuItem(title: "Move to…", action: nil, keyEquivalent: "")
      parent.image = .moveTerminal
      parent.submenu = submenu
      menu.addItem(parent)
      menu.addItem(.separator())
    }
    menu.addItem(contextItem("Close Terminal", #selector(contextCloseTerminal), "w", .command))
    return menu
  }

  @objc private func contextMoveToWorkroom(_ item: NSMenuItem) {
    guard let choice = item.representedObject as? PaneWorkroomChoice else { return }
    DispatchQueue.main.async { choice.move() }
  }

  /// Build a context-menu item targeting this view; the optional key/modifiers are shown as a hint.
  private func contextItem(
    _ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = []
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.keyEquivalentModifierMask = mods
    item.target = self
    return item
  }

  // Context-menu commands act on THIS pane, raised to the sessions that own its tab, so they reach
  // its own window's host: the key window's store would be a main window's even when the pane is
  // the Quick Terminal's or in a detached window, which register none (#583).
  // Deferred to the next runloop so they run AFTER the menu modal and the `rightMouseDown` handler
  // unwind: closing a pane frees its surface, and doing that mid-event (while `rightMouseDown` still
  // holds a surface pointer for its balancing RELEASE) is a use-after-free crash.
  @objc private func contextNewTerminal() { raiseDeferred(.paneCommand(.newTerminal)) }
  @objc private func contextCloseTerminal() { raiseDeferred(.paneCommand(.close)) }
  @objc private func contextSplitRight() { raiseDeferred(.paneCommand(.split(.right))) }
  @objc private func contextSplitLeft() { raiseDeferred(.paneCommand(.split(.left))) }
  @objc private func contextSplitDown() { raiseDeferred(.paneCommand(.split(.bottom))) }
  @objc private func contextSplitUp() { raiseDeferred(.paneCommand(.split(.top))) }
  @objc private func contextToggleWindow() { raiseDeferred(.windowToggleRequested) }

  private func raiseDeferred(_ event: SurfaceEvent) {
    DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
  }

  @objc func paste(_ sender: Any?) {
    window?.makeFirstResponder(self)
    guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
    insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
  }

  // MARK: Tracking area

  private func setupTrackingArea() {
    if let existing = trackingAreaRef { removeTrackingArea(existing) }
    // `.activeAlways`, as Ghostty's own view: the engine keeps a current pointer position (and mouse
    // reports reach programs) in a window that isn't key, so the negative position mouseExited
    // leaves is always replaced on the way back in (#466).
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self)
    addTrackingArea(area)
    trackingAreaRef = area
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    setupTrackingArea()
  }
}

// MARK: - Drag-and-drop (files / images → a path at the cursor)

extension GhosttySurfaceView {
  /// Accept file and image drops. A terminal can't render an image, so a drop inserts a
  /// shell-quoted path at the cursor: a dropped file's own path, or — for raw image data with no
  /// file backing (a browser image, a Preview selection, a screenshot) — a temp PNG we write.
  /// (Issue #21.)
  func setupDragAndDrop() {
    registerForDraggedTypes([.fileURL, .png, .tiff])
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    dropOperation(for: sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    dropOperation(for: sender)
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let paths = droppedPaths(from: sender.draggingPasteboard)
    guard !paths.isEmpty else { return false }
    // Route input here so what the user types after the path lands in this terminal.
    window?.makeFirstResponder(self)
    // Trailing space separates the path(s) from whatever is typed next.
    let text = paths.map(Self.shellQuoted).joined(separator: " ") + " "
    insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    return true
  }

  /// `.copy` when the drag carries something we can turn into a path, else none (declines it).
  private func dropOperation(for sender: NSDraggingInfo) -> NSDragOperation {
    canAcceptDrop(sender.draggingPasteboard) ? .copy : []
  }

  private func canAcceptDrop(_ pasteboard: NSPasteboard) -> Bool {
    if pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    {
      return true
    }
    return pasteboard.data(forType: .png) != nil || pasteboard.data(forType: .tiff) != nil
  }

  /// The absolute path(s) a drop resolves to: dropped files keep their own paths; raw image data is
  /// written to a temp PNG. File URLs win when both are present (a Finder image drag carries both).
  private func droppedPaths(from pasteboard: NSPasteboard) -> [String] {
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
      !urls.isEmpty
    {
      return urls.map(\.path)
    }
    if let path = Self.saveDroppedImage(pasteboard) { return [path] }
    return []
  }

  /// Persist raw dropped image data to a temp PNG and return its path. TIFF (the common in-memory
  /// drag form) is transcoded to PNG so the on-disk file matches its `.png` extension.
  private static func saveDroppedImage(_ pasteboard: NSPasteboard) -> String? {
    let pngData: Data?
    if let png = pasteboard.data(forType: .png) {
      pngData = png
    } else if let tiff = pasteboard.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff) {
      pngData = rep.representation(using: .png, properties: [:])
    } else {
      pngData = nil
    }
    guard let data = pngData else { return nil }
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("WorkroomDroppedImages", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("image-\(UUID().uuidString).png")
    do {
      try data.write(to: url)
    } catch {
      return nil
    }
    return url.path
  }

  /// POSIX single-quote a path so spaces and shell metacharacters are taken literally by the shell
  /// that receives the inserted text.
  static func shellQuoted(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}

// MARK: - NSTextInputClient (IME / marked text)

// `@preconcurrency`: AppKit calls the text-input methods on the main thread but the SDK leaves the
// protocol unannotated, so the main-actor view's conformance would otherwise read as crossing actors.
extension GhosttySurfaceView: @preconcurrency NSTextInputClient {
  func insertText(_ string: Any, replacementRange: NSRange) {
    let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
    unmarkText()
    guard !text.isEmpty else { return }
    if currentKeyEvent != nil {
      keyTextAccumulator.append(text)
    } else if let surface {
      text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
    }
  }

  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
    markedText = text
    imeMarkedRange =
      text.isEmpty
      ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: text.utf16.count)
    imeSelectedRange = clampedMarkedRange(selectedRange)
    if currentKeyEvent == nil { syncPreedit() }
  }

  func unmarkText() {
    guard hasMarkedText() else { return }
    markedText = ""
    imeMarkedRange = NSRange(location: NSNotFound, length: 0)
    imeSelectedRange = NSRange(location: 0, length: 0)
    syncPreedit()
  }

  func selectedRange() -> NSRange { imeSelectedRange }
  func markedRange() -> NSRange { imeMarkedRange }
  func hasMarkedText() -> Bool { imeMarkedRange.location != NSNotFound }

  func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
    -> NSAttributedString?
  {
    guard hasMarkedText() else {
      actualRange?.pointee = NSRange(location: 0, length: 0)
      return range.location == 0 && range.length == 0 ? NSAttributedString(string: "") : nil
    }
    guard let safe = intersection(range, with: imeMarkedRange) else { return nil }
    actualRange?.pointee = safe
    return NSAttributedString(string: (markedText as NSString).substring(with: safe))
  }

  func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
  func characterIndex(for point: NSPoint) -> Int { NSNotFound }

  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    guard let surface else { return .zero }
    var x = 0.0
    var y = 0.0
    var w = 0.0
    var h = 0.0
    ghostty_surface_ime_point(surface, &x, &y, &w, &h)
    let viewPt = NSPoint(x: x, y: bounds.height - y)
    let screenPt = window?.convertPoint(toScreen: convert(viewPt, to: nil)) ?? viewPt
    return NSRect(x: screenPt.x, y: screenPt.y - h, width: w, height: h)
  }

  private func clampedMarkedRange(_ range: NSRange) -> NSRange {
    guard range.location != NSNotFound else { return NSRange(location: 0, length: 0) }
    let length = markedText.utf16.count
    let location = min(range.location, length)
    return NSRange(location: location, length: min(range.length, length - location))
  }

  private func intersection(_ a: NSRange, with b: NSRange) -> NSRange? {
    guard a.location != NSNotFound, b.location != NSNotFound else { return nil }
    let start = max(a.location, b.location)
    let end = min(a.location + a.length, b.location + b.length)
    guard start <= end else { return nil }
    return NSRange(location: start, length: end - start)
  }
}

/// The overlay scrollbar thumb. Hit-testing returns nil so the indicator never intercepts mouse
/// events — clicks, drags, and selection pass straight through to the terminal beneath it.
private final class ScrollbarThumbView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The "scroll to bottom" overlay button (issue #42): a circular chevron pinned bottom-right, faded at
/// rest and opaque on hover. Unlike the scrollbar thumb it DOES take clicks (its bounds hit-test to
/// itself), but it's small and only present while scrolled back, so it doesn't fight terminal selection.
private final class GoToBottomButton: NSView {
  var onClick: (() -> Void)?

  private let restAlpha: CGFloat = 0.4
  private let chevron = NSImageView()
  private var hoverTracking: NSTrackingArea?

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerCurve = .continuous
    alphaValue = restAlpha

    chevron.image = NSImage(
      systemSymbolName: "chevron.down", accessibilityDescription: "Scroll to bottom"
    )?
    .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
    chevron.imageScaling = .scaleNone
    chevron.translatesAutoresizingMaskIntoConstraints = false
    addSubview(chevron)
    NSLayoutConstraint.activate([
      chevron.centerXAnchor.constraint(equalTo: centerXAnchor),
      chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])

    toolTip = "Scroll to bottom"
    setAccessibilityRole(.button)
    setAccessibilityLabel("Scroll to bottom")
    applyColors()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override func layout() {
    super.layout()
    layer?.cornerRadius = bounds.height / 2
  }

  // The arrow, not the terminal's cursor rect beneath it (#466).
  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .arrow)
  }

  /// Theme the circle + chevron for the current light/dark appearance.
  func applyColors() {
    let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    layer?.backgroundColor =
      (dark ? NSColor(white: 0.22, alpha: 0.92) : NSColor(white: 0.97, alpha: 0.96)).cgColor
    layer?.borderWidth = 1
    layer?.borderColor =
      (dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.12)).cgColor
    chevron.contentTintColor =
      dark ? NSColor(white: 0.92, alpha: 1) : NSColor(white: 0.2, alpha: 1)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverTracking { removeTrackingArea(hoverTracking) }
    let area = NSTrackingArea(
      rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp], owner: self)
    addTrackingArea(area)
    hoverTracking = area
  }

  override func mouseEntered(with event: NSEvent) { animateAlpha(to: 1) }
  override func mouseExited(with event: NSEvent) { animateAlpha(to: restAlpha) }

  private func animateAlpha(to value: CGFloat) {
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.15
      animator().alphaValue = value
    }
  }

  // Act on mouse-up inside bounds (standard button behavior), swallowing the press so it never reaches
  // the terminal beneath as a click/selection.
  override func mouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
  }
}

extension GhosttySurfaceView: PaneSessionSurface {}
