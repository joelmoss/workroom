import AppKit
import Defaults
import SwiftUI
import UserNotifications
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import os

/// Installs the app's local key monitor: the shortcuts that are handled *here* rather than as menu
/// items, because they'd clutter the menu (⌘1–9 / ⌥⌘1–9 tab focus), because they have no menu home
/// (⌘` window cycling, ⌃⌘arrows pane focus, ⌥Tab / ⌃Tab quick switching), or because the monitor must
/// beat a competing menu item (⌘W in the quick terminal). A local monitor runs inside
/// `NSApp.sendEvent`, ahead of both menu key-equivalent dispatch and the focused terminal surface, so
/// it is also the only place a shortcut can be claimed *conditionally* — see the ⌥Tab / ⌃Tab branch,
/// which passes the key back to the terminal when there is nothing to switch to.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  /// A UI-test fixture launch: it skips the Quick Terminal's orphan sweep and quits without asking.
  /// Never in Release.
  nonisolated private static var isFixtureLaunch: Bool {
    #if DEBUG
      AppEnvironment.current.isFixture
    #else
      false
    #endif
  }

  private var monitor: Any?
  /// Watches ⌥ for the Agents view's agent card (`AgentCardWindow.optionChanged`).
  private var flagsMonitor: Any?
  /// The global Show/Hide Workroom shortcut (issue #13) and the Quick Terminal's (issue #39), while
  /// bound, each registered with Carbon under its own id. `updateGlobalShortcuts()` keeps them in
  /// step with Settings ▸ Keyboard Shortcuts (#148).
  private var showHideHotkey: GlobalHotkey?
  private var quickTerminalHotkey: GlobalHotkey?
  /// The Agents panel's (#764), bound only while Agents is on in Settings ▸ Labs.
  private var agentsPanelHotkey: GlobalHotkey?
  /// The chords those are registered with (nil: not registered), so a change re-registers only
  /// what moved.
  private var registeredShowHide: KeyChord?
  private var registeredQuickTerminal: KeyChord?
  private var registeredAgentsPanel: KeyChord?
  /// While a menu is open the global hotkeys are let go: macOS holds key presses until it closes
  /// and would then deliver a held one late.
  private var menuTracking = false
  private var menuTrackingObservations: [Task<Void, Never>] = []
  /// The quick terminal (issue #39) — a ~/ shell in its own chrome-less window. One persistent
  /// controller; its window/surface come and go as it's summoned/closed.
  private let quickTerminal = QuickTerminalController()
  /// Re-registers the global hotkeys when one is rebound, or recording starts or stops.
  private var globalsObservation: Task<Void, Never>?
  /// The system menu-bar item (issue #33) — an `NSStatusItem` owned here so a click can branch on the
  /// notification count (open the list, or just focus the app when there's nothing pending). Retained
  /// for the app's lifetime; created in `applicationDidFinishLaunching`.
  private var menuBarController: MenuBarController?
  /// Catches SIGTERM so a signalled quit stops run commands gracefully (issue #7). Retained so the
  /// `DispatchSource` stays alive for the process's lifetime.
  private var sigtermSource: DispatchSourceSignal?
  /// Retains the background-save observer (issue #46) for the app's lifetime.
  private var resignActiveObserver: Any?

  /// The other keys Zoom In answers while it is on ⌘+, as in every Mac app (#895): ⌘= without
  /// ⇧, and ⇧⌘= as the key monitor reads ⌘+ typed with ⇧, before the menu sees it.
  nonisolated static let zoomInAliases: Set<KeyChord> = [
    .key("=", .command), .key("=", [.command, .shift]), .key("+", [.command, .shift]),
  ]

  /// Whether `chord`, which no shortcut holds, is Zoom In's by being one of `zoomInAliases`.
  nonisolated static func isZoomInAlias(
    _ chord: KeyChord?, in table: ShortcutTable = Shortcuts.current
  ) -> Bool {
    guard let chord, zoomInAliases.contains(chord) else { return false }
    return table.match(.key("+", .command))?.action == .zoomIn
  }

  /// The store a shortcut in the key monitor below may act on: the one owning the window the event is
  /// actually headed for, and only while that window has no command-palette dialog up.
  ///
  /// Deliberately **not** `WindowRegistry.keyStore`. That resolves
  /// `store(for: NSApp.keyWindow) ?? lastActiveStore ?? allStores.first` (WindowRegistry.swift:113),
  /// so it falls back *past* a foreign key window — which is right for its other callers (the
  /// menu-bar popover, where `store(for:)` is legitimately nil; notification-click routing) but
  /// wrong here: it fires ⌘R / ⌘1-9 / ⌥⌘S into a *background* workroom whenever a sheet, Settings,
  /// About, Sparkle's updater or the quick terminal is key. Those windows
  /// are all unregistered, so `store(for:)` returns nil for them with no extra checks — which is what
  /// lets every branch below simply no-op instead of needing a swallow-with-allowlist (an allowlist
  /// was the first design; it was the sole source of a ⌘⌫ gap, broken ⌘V on non-Latin layouts, and a
  /// ⌘↑/⌘↓ collision with the Scroll to Top/Bottom menu items).
  /// `registry` is injectable purely so tests don't have to mutate the `WindowRegistry.shared`
  /// singleton — registering on it leaks window registrations into later tests unless every test pairs
  /// its cleanup in tearDown. Production always takes the default.
  @MainActor static func shortcutStore(
    for window: NSWindow?, in registry: WindowRegistry = .shared
  ) -> AppStore? {
    guard let store = registry.store(for: window), store.modals.activePicker == nil else {
      return nil
    }
    return store
  }

  /// What a quick-switcher keystroke (⌥Tab / ⌃Tab, issue #132) should do for `window`.
  ///
  /// Three outcomes, because this shortcut is the first one whose consumption is *conditional*:
  /// - `.passThrough` — not one of our windows (Settings, About, the quick terminal). The key belongs
  ///   to whatever is focused there; a terminal's own ⌃Tab binding then consumes it (#555).
  /// - `.swallow` — one of ours with a modal up. Raising a window and moving its selection under its
  ///   own sheet would leave that sheet acting on a workroom the user never chose (for the commit
  ///   sheet, a wrong-target VCS write). Gated on the FULL `hasModalPresentation` predicate, not
  ///   `activePicker` — hence resolving through the registry rather than `shortcutStore`, which nils
  ///   out a picker window and a foreign window alike, two cases that must differ here.
  /// - `.act(store)` — go ahead; whether the event is consumed then depends on whether the switcher
  ///   actually switched (nothing to switch to ⇒ the terminal keeps the key).
  ///
  /// `registry` is injectable for the same reason as `shortcutStore`'s: so tests don't register windows
  /// on the shared singleton.
  @MainActor static func switcherGate(
    for window: NSWindow?, in registry: WindowRegistry = .shared
  ) -> SwitcherGate {
    guard let store = registry.store(for: window) else { return .passThrough }
    return store.modals.hasModalPresentation ? .swallow : .act(store)
  }

  /// The file tab ⌘= or ⇧⌘= zooms (Zoom In's aliases, #895), or nil when the keys go on: not one
  /// of our windows, a modal up (the View menu's Zoom In is off then, and the alias must not act
  /// where the menu can't), or no file tab showing its text.
  @MainActor static func zoomAliasTarget(
    for window: NSWindow?, in registry: WindowRegistry = .shared
  ) -> FileTabCommands? {
    // A pane in its own window (#172) is in no registered window: its tab, through its owner.
    if let tabID = (window as? DetachedPaneWindow)?.tabID {
      guard
        let fileTab = AppStore.fileTabCommands(store: nil, detachedTabID: tabID, in: registry),
        !fileTab.modals.hasModalPresentation
      else { return nil }
      return fileTab
    }
    // The Quick Terminal's panel is in no registered window either: its host's focused tab.
    if let window, let quickTerminal = registry.quickTerminal, quickTerminal.owns(window) {
      guard let host = quickTerminal.host, !host.modals.hasModalPresentation,
        let tab = host.terminals.focusedTab(for: host.target)
      else { return nil }
      return FileTabCommands(
        terminals: host.terminals, modals: host.modals, target: host.target, tab: tab)
    }
    guard case .act(let store) = switcherGate(for: window, in: registry) else { return nil }
    return store.focusedFileTabCommands
  }

  /// Whether `window` is one of ours *and* has a command-palette dialog open — the case where a
  /// shortcut must be actively swallowed rather than merely no-op'd, because the branch doesn't
  /// consult a store at all (⌘` window cycling).
  @MainActor static func hasModalPicker(
    _ window: NSWindow?, in registry: WindowRegistry = .shared
  ) -> Bool {
    registry.store(for: window)?.modals.activePicker != nil
  }

  private var didScheduleWarmups = false

  /// The first visible window has completed its update. Keep optional
  /// preparation out of that update and give input/display a turn between the two warmups.
  func prewarmAfterDisplay() {
    guard !didScheduleWarmups else { return }
    didScheduleWarmups = true
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) {
      SwitcherPanelController.shared.prepare()
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) {
        MarkdownWebViewPool.shared.prewarm()
      }
    }
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    // Before launch finishes, so the test host's launch activation and Dock icon never happen
    // (`AppEnvironment.prohibitsActivation`). Every `NSApp.activate` after this is a no-op.
    if AppEnvironment.prohibitsActivation() {
      NSApp.setActivationPolicy(.prohibited)
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let interval = LaunchSignposts.begin("Application did finish launching")
    defer { LaunchSignposts.end("Application did finish launching", interval) }
    // Disable native macOS window tabbing. It tabs whole app windows (each with its own
    // sidebar) — a level above our per-workroom terminal tabs and a poor fit for a
    // single-window, sidebar-driven app. Off, it also drops the auto-injected
    // "Show/Hide Tab Bar" + "Show All Tabs" View-menu items that otherwise read as if they
    // control the terminal tabs.
    NSWindow.allowsAutomaticWindowTabbing = false

    // The buffers, made now so the backups an earlier run left are looked for before any file tab
    // reads its file (#899).
    _ = FileDocuments.shared

    // Receive notification clicks (authorization is requested lazily on first post).
    UNUserNotificationCenter.current().delegate = self
    // The "needs you" banner's Allow and Deny (#771), before any banner posts.
    NeedsYouActions.registerCategories()

    // Install the menu-bar item (issue #33). Creating it here also forces `WindowRegistry.shared`
    // into existence early, so its key-window observer is live before the first window appears.
    menuBarController = MenuBarController(registry: .shared)
    // Alerts for terminals that need the user (#358), app-wide; their count joins the badge.
    ProgramStatusAlerts.shared.onWaitingChange = { WindowRegistry.shared.recomputeBadge() }
    ProgramStatusAlerts.shared.start()
    // With Settings ▸ Labs ▸ Agents on (#760): every connected host watched, pane or not, and
    // ⇧⌘M reaching sessions no tab shows; off, as before.
    AgentsDirectory.shared.start()
    // This Mac's daemon heard from launch, not only once a pane mounts: `workroom open` from
    // outside every terminal asks the app to open a file (#906).
    PaneTypingMonitor.shared.watch(.local)
    #if DEBUG
      // The Agents fixture's coding agents (`-WorkroomUITestAgents 1`), with no daemon.
      UITestFixture.seedAgents()
      // Every state of a tab, in a window of its own (`-WorkroomUITestTabGallery 1`).
      TabGallery.showIfAsked()
    #endif
    // The sidebar's Agents view, the Agents tab and their shortcuts follow the same switch, in
    // every window at once.
    AppStore.followAgentsLab()

    // Not under test (`AppEnvironment.current.isTestProcess`): it would replace the developer's real daemon.
    if !AppEnvironment.current.isTestProcess {
      // Hand an older running daemon to the bundled one (#230), before panes are likely to attach.
      MainActor.assumeIsolated { DaemonHandOff.start() }
      // An older build's Quick Terminal ended its shells at quit, so one still running under its
      // legacy tag was left by a crash or force quit, unseen: end those, and only those (ADR 0077).
      // Today's are the built-in group's, which come back below. Its own sweep, since the workroom
      // one waits for a project list.
      if !Self.isFixtureLaunch {
        Task { @MainActor in
          let service = PersistentSessionService.shared
          await service.prepareBackend()
          await service.endOrphanedSessions(resolves: QuickTerminalController.sweepResolves)
        }
      }
      // Remote panes reattach on wake and network changes, not a minute later.
      MainActor.assumeIsolated { RemoteLinkMonitor.shared.start() }
    }

    // The Workroom skill for Claude Code and Codex (#697), brought up to this build's text while
    // its setting is on; a test process installs only into its throwaway home, or nowhere.
    MainActor.assumeIsolated { WorkroomSkill.shared.launched() }
    // Claude Code's resume hook (#828), in each Claude profile while "Resume programs after a
    // restart" is on and removed once it's off, reconciled now and at each change of it.
    MainActor.assumeIsolated { ClaudeResumeHook.shared.follow() }
    // Agents' hooks for Claude Code and Codex (#768, #769): kept installed on this Mac while
    // Settings ▸ Labs ▸ Agents is on and they were installed, and removed once it's off.
    MainActor.assumeIsolated { AgentHooksInstaller.shared.follow() }

    // Wire shortcuts now; the optional panel render waits for the first window update. An earlier
    // reveal still prepares it on demand through `show`, so input never depends on the warmup.
    SwitcherPanelController.shared.attach(to: .shared)

    // Save the session whenever the app goes to the background (issue #46). Belt and braces on top
    // of the coalesced writes: ⌘-tabbing away is the most common moment a user leaves a layout they
    // would hate to lose, and it costs nothing when nothing changed (the coordinator compares the
    // captured document with the last one written).
    resignActiveObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willResignActiveNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { SavedLayoutCoordinator.shared.writeIfChanged() }
    }

    // ⌥ alone arrives as a modifier change, not a key: it grows the Agents view's agent card into
    // the peek while held (#922). Only watched, never taken, so ⌥ keeps every other meaning.
    flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
      // ⌥ on its own: on the way to ⌥⌘A or ⌥Tab, it lets go of the peek as the other key joins.
      let held =
        event.modifierFlags.intersection([.command, .shift, .option, .control]) == .option
      MainActor.assumeIsolated {
        AgentCardWindow.optionChanged(held: held)
        if let window = event.window ?? NSApp.keyWindow {
          GhosttySurfaceView.updateUnfocusedHover(
            in: window, at: window.mouseLocationOutsideOfEventStream, flags: event.modifierFlags)
        }
      }
      return event
    }

    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [quickTerminal] event in
      // A Settings row is recording keys (#148): they're its, not shortcuts. Standing down here
      // rather than relying on monitor order keeps ⌘W from closing Settings mid-recording.
      if Shortcuts.recording { return event }
      let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
      // Every shortcut below is the registry's (#148, ADR 0076): what the keys are bound to now,
      // not literals. `match` is nil for keys no Workroom shortcut holds. Only a press with ⌘, ⌥
      // or ⌃, or an F-key, can be one, so plain typing skips the lookup.
      let chord =
        !flags.isDisjoint(with: [.command, .option, .control])
          || KeyChord.functionKeyCodes.contains(Int(event.keyCode))
        ? KeyChord(event) : nil
      let match = chord.flatMap { Shortcuts.current.match($0) }
      // Find in Workroom's box is open in this window (#904): it holds the keys, as Go to File's
      // does below. ⌥⌘C, ⌥⌘W and ⌥⌘R switch its options, ahead of their usual commands; Next and
      // Previous Result move its selection; its own key and Go to File's go on to close or swap
      // the box. Every other Workroom shortcut is held back.
      if MainActor.assumeIsolated({
        FindInWorkroomPresenter.shared.isShown(in: event.window ?? NSApp.keyWindow)
      }) {
        if let chord,
          MainActor.assumeIsolated({
            FindInWorkroomPresenter.shared.handleBoxKey(
              chord, in: event.window ?? NSApp.keyWindow)
          })
        {
          return nil
        }
        if let match {
          switch match.action {
          case .nextFindResult, .previousFindResult:
            let forward = match.action == .nextFindResult
            MainActor.assumeIsolated {
              _ = FindInWorkroom.step(forward: forward, in: event.window ?? NSApp.keyWindow)
            }
            return nil
          case .findInWorkroom, .goToFile: break
          default: return nil
          }
        }
      }
      // Go to File's box is open in this window (#903): it holds the keys. Every Workroom
      // shortcut but its own ⌘P (and Find in Workroom's, which swaps the box) is held back, so ⌘W
      // or ⌘T can't change the tabs under it. Typing and the standard keys (copy, paste, undo,
      // select all, Quit) go on to its field and the menus, as they do in the Agents panel.
      if let match, match.action != .goToFile, match.action != .goToLine,
        match.action != .findInWorkroom,
        MainActor.assumeIsolated({
          GoToFilePresenter.shared.isShown(in: event.window ?? NSApp.keyWindow)
        })
      {
        return nil
      }
      // ⌘D and ⌘F inside a theme list (the ⌘⇧K picker, Settings ▸ Themes): star the highlighted
      // theme, and the favourites filter. Ahead of every registry shortcut, since both keys are
      // other commands' (Split Right, Find) everywhere else; `ThemeListKeys` takes them only while
      // a theme list is up in the window they're headed for.
      if let command = chord.flatMap(ThemeListKeys.Command.init),
        MainActor.assumeIsolated({
          ThemeListKeys.shared.handle(command, in: event.window ?? NSApp.keyWindow)
        })
      {
        return nil
      }
      // The Quick Terminal's own keys (issue #39) when its window is key: Close Tab closes a pane,
      // New Terminal opens a tab, Split Right/Down split, Focus Terminal Tab 1–9 its tabs, Focus Pane
      // its panes, on whatever keys those are bound to. The menu's items for those target the main
      // window's tabs, and the workroom handlers below resolve only registered windows' stores, so
      // catch them here. Gated on the key window being a QuickTerminalWindow, so they still act on
      // a workroom everywhere else.
      if (event.window ?? NSApp.keyWindow) is QuickTerminalWindow, let match,
        let key = QuickTerminalKey(match),
        MainActor.assumeIsolated({ quickTerminal.perform(key) })
      {
        return nil
      }
      // The Agents panel (#764) when it is key: Close Tab closes it, its own shortcut reaches the
      // menu item that toggles it, and every other Workroom shortcut is held back, since the menus
      // would act on a workroom behind it. Typing and the standard keys (copy, paste, select all,
      // Quit) go on to its filter field and the menus.
      if (event.window ?? NSApp.keyWindow) is AgentsPanel, let match {
        switch AgentsPanelController.keyEquivalent(match.action) {
        case .close:
          MainActor.assumeIsolated { AgentsPanelController.shared.close(.dismissed) }
          return nil
        case .pass: return event
        case .swallow: return nil
        }
      }
      // Close Tab on an auxiliary window (Settings, About) — a window with no AppStore (not a
      // workroom window). The menu's "Close Tab" owns its keys app-wide but is disabled there (no
      // focused terminal), so they would otherwise just beep. Close the window, as the standard
      // File ▸ Close would. Workroom windows (store != nil) fall through so their "Close Tab" fires.
      if match?.action == .closeTab, let keyWindow = event.window ?? NSApp.keyWindow,
        MainActor.assumeIsolated({ WindowRegistry.shared.store(for: keyWindow) }) == nil
      {
        keyWindow.performClose(nil)
        return nil
      }
      // The window this event is headed for, resolved once for every branch below. `event.window` is
      // nil for ⌘ key-equivalents, hence the `?? NSApp.keyWindow` — same idiom as the two branches
      // above. Those two run BEFORE this point on purpose: Close Tab acts on the modal in front (a
      // sheet, the quick terminal), not on the window behind it, so it must keep working while a
      // dialog is up.
      let window = event.window ?? NSApp.keyWindow
      // Next / Previous Window (⌘` / ⇧⌘` by default): cycle key focus through the app's windows incl.
      // the quick terminal (issue #87). Caught here so the focused terminal surface doesn't swallow
      // the key as input. Consumed regardless (window cycling has no terminal use worth keeping).
      if let match, match.action == .nextWindow || match.action == .previousWindow {
        // Alone among the branches here this one consults no store, so `shortcutStore` returning nil
        // wouldn't stop it — swallow explicitly while a dialog is up.
        if MainActor.assumeIsolated({ Self.hasModalPicker(window) }) { return nil }
        let forward = match.action == .nextWindow
        MainActor.assumeIsolated { WindowRegistry.shared.cycleWindows(forward: forward) }
        return nil
      }
      // ⌥Tab / ⌃Tab: the quick switchers (issue #132) — ⌥Tab steps open workrooms across every
      // window by most-recent use, ⌃Tab steps the current workroom's panes. Caught here for the same
      // reason as ⌘1–9, and *only* here: Tab is deliberately NOT in `isAppShortcut`, because whether
      // the app owns it depends on runtime state (a workroom with one pane has nothing to switch to,
      // so the key is left to the terminal, where Ghostty's `next_tab` binding consumes it, #555).
      // Both trigger modifiers are preferences — a global hotkey grabber like AltTab beats this
      // monitor and can't be detected.
      if QuickSwitcherKey.classify(keyCode: event.keyCode, flags: flags) != nil {
        // Decided on the main actor; the event itself goes back out here, since `NSEvent` isn't
        // Sendable and can't be the closure's result.
        let passes = MainActor.assumeIsolated { () -> Bool in
          switch Self.switcherGate(for: window) {
          case .passThrough: return true
          case .swallow: return false
          case .act(let store):
            // Autorepeat would spin the switcher (~15 steps/sec); macOS's own ⌘Tab ignores repeats too.
            // Tested INSIDE `.act`, not above the gate: above it, a held ⌃Tab in the quick terminal or
            // in a single-pane workroom — the cases deliberately left to the terminal — passed its
            // first keystroke through and had every repeat after it silently eaten.
            if event.isARepeat { return false }
            guard let hit = QuickSwitcherKey.classify(keyCode: event.keyCode, flags: flags) else {
              return true
            }
            // Consumed only when it switched, so a single-pane workroom leaves ⌃Tab to the terminal —
            // the same rule as the ⌥⌘digit / ⌥⌘arrow branches below.
            return QuickSwitcherController.shared.handleTrigger(
              hit.kind, reverse: hit.reverse, in: store) == false
          }
        }
        return passes ? event : nil
      }
      // Escape and ←/→ while a switcher session is live (issue #132). Ahead of every other branch that
      // could claim them, because a live session owns the keyboard until it ends — and behind the Tab
      // branch above, which is what starts one.
      //
      // Gated on the window like the Tab branch, and on the modifiers: without the window gate, Escape
      // pressed in the quick terminal or in Settings was swallowed to cancel the rail instead of
      // dismissing what was actually in front of the user. `handleArrow` enforces the rest — revealed
      // only, and no modifier beyond the trigger, so a live session can't steal ⌥⌘←/→ or ⇧⌥⌘←/→.
      if MainActor.assumeIsolated({ QuickSwitcherController.shared.isLive }),
        MainActor.assumeIsolated({
          if case .passThrough = Self.switcherGate(for: window) { false } else { true }
        })
      {
        if event.keyCode == 53 {  // Escape
          return MainActor.assumeIsolated { QuickSwitcherController.shared.handleEscape() }
            ? nil : event
        }
        if event.keyCode == 123 || event.keyCode == 124 {  // ← / →
          let reverse = event.keyCode == 123
          return MainActor.assumeIsolated {
            QuickSwitcherController.shared.handleArrow(reverse: reverse, flags: flags)
          } ? nil : event
        }
      }
      // Escape closes the Agents view's open agent card (#922). Taken only while that view's
      // list has the keyboard: a terminal still gets its Escape, the card closing as well.
      if event.keyCode == 53, flags.isEmpty,
        MainActor.assumeIsolated({ AgentCardWindow.escape(in: window) })
      {
        return nil
      }
      // ⌥⌘S: the OS-standard "Toggle Sidebar" shortcut (Finder, Notes, etc. — AppKit's
      // `toggleSidebar:` first-responder action). Not ours to rebind (the recorder refuses it), but
      // RootView's NavigationSplitView still keeps a REAL native sidebar column, forced
      // `.detailOnly`, purely for toolbar/title-bar layering (see RootView) — and AppKit auto-wires
      // ITS default toggle to that column regardless of what our menu does. Left alone, ⌥⌘S pops that
      // column open, truly empty: the "opens the sidebar as a thinner bar, with nothing in it" bug
      // (issue #128). Catching it here stops it reaching AppKit's responder chain; since users expect
      // ⌥⌘S to mean "toggle the sidebar" regardless of which one, it toggles our real one.
      if match == nil, chord == .key("s", [.command, .option]) {
        Task { @MainActor in Self.shortcutStore(for: window)?.toggleSidebar() }
        return nil
      }
      // Zoom In on ⌘+ answers ⌘= and ⇧⌘= too, as in every Mac app (#895). Only while a file tab
      // shows its text and no modal is up; otherwise the keys go on, to a terminal's own font size.
      if match == nil, Self.isZoomInAlias(chord),
        MainActor.assumeIsolated({
          guard let fileTab = Self.zoomAliasTarget(for: window) else { return false }
          fileTab.zoom(.zoomIn)
          return true
        })
      {
        return nil
      }
      guard let match, let chord else { return event }
      if let index = match.action.terminalTabIndex {
        // Focus the Nth tab, caught here so it fires before the terminal swallows the digit.
        Task { @MainActor in Self.shortcutStore(for: window)?.focusTerminalTab(at: index) }
        return nil
      }
      if let index = match.action.workroomTabIndex {
        // The Nth workroom tab (issue #23). Consumed only when there's an Nth tab to switch to
        // (focusWorkroomTab returns true), so the keys still reach the terminal otherwise.
        let switched = MainActor.assumeIsolated {
          Self.shortcutStore(for: window)?.focusWorkroomTab(at: index) ?? false
        }
        return switched ? nil : event
      }
      if let direction = match.action.paneDirection {
        // Move focus between split panes (issue #3). Wraps at a split's edge; consumed only when
        // focus actually moves, so with no other pane the keys reach the terminal.
        let moved = MainActor.assumeIsolated {
          Self.shortcutStore(for: window)?.focusPane(direction) ?? false
        }
        return moved ? nil : event
      }
      switch match.action {
      case .run:
        // Run-or-focus the selected workroom's run command (issue #7), caught here so it fires
        // before the terminal. Consumed unconditionally; with no command configured it opens the
        // project's settings with a warning instead of doing nothing (issue #127).
        // Autorepeat is swallowed: each restart needs its own keypress. A popped-out run terminal's
        // window is no workroom window, so it restarts through whichever store holds the run.
        if event.isARepeat { return nil }
        Task { @MainActor in
          if let store = Self.shortcutStore(for: window) {
            store.runOrFocusRunCommand()
          } else if let window {
            let stores = WindowRegistry.shared.allStores
            _ = stores.contains { $0.restartRunHoldingKeyboard(in: window) }
          }
        }
        return nil
      case .stop:
        // Stop the run command if it's running (issue #7). No-op when nothing's running; consumed
        // regardless (it's reserved in `isAppShortcut` anyway).
        Task { @MainActor in Self.shortcutStore(for: window)?.stopSelectedRunCommand() }
        return nil
      case .restart:
        Task { @MainActor in Self.shortcutStore(for: window)?.restartSelectedRunCommand() }
        return nil
      case .nextTerminalTab, .previousTerminalTab:
        // Cycle terminal tabs (issue #29); consumed when it switches a tab, and reserved in
        // `isAppShortcut` anyway so it never reaches the terminal as input.
        let forward = match.action == .nextTerminalTab
        let cycled = MainActor.assumeIsolated {
          Self.shortcutStore(for: window)?.cycleTerminalTab(forward: forward) ?? false
        }
        return cycled ? nil : event
      case .nextWorkroomTab, .previousWorkroomTab:
        let forward = match.action == .nextWorkroomTab
        let cycled = MainActor.assumeIsolated {
          Self.shortcutStore(for: window)?.cycleWorkroomTab(forward: forward) ?? false
        }
        return cycled ? nil : event
      case .projects:
        // Toggle the Projects sidebar (issue #128), caught here — not just left to the menu's
        // key-equivalent — so it fires reliably even with a focused TUI.
        Task { @MainActor in Self.shortcutStore(for: window)?.toggleSidebar() }
        return nil
      case .goToFile:
        // Go to File (#903): caught here rather than left to the menu, which drops the key while
        // its item is off, so ⌘P still opens the box outside a repository to say so, and closes an
        // open box from its own field. A window with nothing to search passes the key on.
        let acted = MainActor.assumeIsolated { GoToFile.toggle(in: window) }
        return acted ? nil : event
      case .goToLine:
        // Go to Line (#900): Go to File's box with `:` typed, over a file tab showing its text.
        // Anywhere else the key goes on: ⌘L stays a terminal program's. Caught here so it also
        // closes the box from its own field.
        let acted = MainActor.assumeIsolated { GoToFile.toggleGoToLine(in: window) }
        return acted ? nil : event
      case .findInWorkroom:
        // Find in Workroom (#904): caught here, as ⌘P is, so the key still opens the box outside
        // a repository to say so, and closes an open box from its own field.
        let acted = MainActor.assumeIsolated { FindInWorkroom.toggle(in: window) }
        return acted ? nil : event
      case .nextFindResult, .previousFindResult:
        // Step through the last Find in Workroom results in file tabs. With none, the key goes on.
        let forward = match.action == .nextFindResult
        let acted = MainActor.assumeIsolated { FindInWorkroom.step(forward: forward, in: window) }
        return acted ? nil : event
      default:
        // Everything else is its menu item's. A binding with ⌘ reaches the menu the usual way, after
        // the focused view declines it (`isAppShortcut` makes a terminal decline). One without ⌘
        // (⌃R, ⌥E, F5) never gets that far from a focused terminal, which takes it as input, so ask
        // the menu first there; a disabled item declines, and the terminal still withholds reserved
        // keys. Only there: elsewhere (Settings, say) the window's own controls get the keys first,
        // so Back rebound to ⌃[ steps Settings back rather than a workroom window behind it.
        if !chord.modifiers.contains(.command),
          MainActor.assumeIsolated({
            window?.firstResponder is GhosttySurfaceView
              && NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
          })
        {
          return nil
        }
        return event
      }
    }

    // ⌘-click-to-open and copy-on-select now live inside GhosttySurfaceView (we own the
    // NSView), so the SwiftTerm-era NSEvent monitors that worked around its public-not-open methods
    // are gone.

    // The global shortcuts (#148): Show/Hide Workroom from anywhere (issue #13), the Quick
    // Terminal (issue #39) and, with the Agents lab on, the Agents panel (#764). Registered now, then again whenever one is rebound or unset in Settings,
    // a row starts or stops recording (so keys they hold can be recorded), or a menu opens or closes.
    updateGlobalShortcuts()
    globalsObservation = Task { @MainActor [weak self] in
      for await _ in NotificationCenter.default.notifications(named: .shortcutsGlobalsChanged) {
        self?.updateGlobalShortcuts()
      }
    }
    for (name, tracking) in [
      (NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false),
    ] {
      menuTrackingObservations.append(
        Task { @MainActor [weak self] in
          for await _ in NotificationCenter.default.notifications(named: name) {
            self?.menuTracking = tracking
            self?.updateGlobalShortcuts()
            if tracking { MenuBarRefresh.shared.menuOpened() }
          }
        })
    }

    // The toolbar button, the menu item and the sidebar row (issue #39) post `QuickTerminalRequest`s;
    // the controller lives here, out of the SwiftUI views' reach. The global shortcut calls the
    // controller directly (see updateGlobalShortcuts).
    quickTerminal.observeRequests()
    // Its terminals share the app's notification list, and opening one of theirs slides it in.
    WindowRegistry.shared.quickTerminal = quickTerminal
    // Its panel's saved layout comes back, hidden, so its sessions reattach and notify (ADR 0077).
    // Held synchronously, so a save before the restore lands writes it back as it was read.
    quickTerminal.restoreAtLaunch(SavedLayoutCoordinator.shared.savedQuickTerminal())

    installSigtermHandler()
  }

  /// The first step of every quit: ⌘Q's, a signal's and a UI-test fixture's. The app is
  /// terminating, so a window's own close handler doesn't also prompt or stop (#70), and nothing that
  /// closes as the process goes ends a terminal or drops a Terminals-section row: every terminal,
  /// the Quick Terminal's included, comes back at the next launch (ADR 0077).
  @MainActor static func beginQuit(_ registry: WindowRegistry = .shared) {
    registry.isTerminating = true
  }

  /// Stop run commands gracefully on SIGTERM, then exit. macOS routes only a real ⌘Q / Quit
  /// Apple-event through `applicationShouldTerminate`, NOT a signal — so without this, a `kill`,
  /// `pkill`, or `make app-run` replacing the dev instance would skip the graceful stop and orphan
  /// the dev server (a PTY hangup Puma ignores → "A server is already running" later, issue #7). A
  /// `DispatchSource` handler runs on the main queue, so it can safely touch the store (a raw signal
  /// handler can't); `SIG_IGN` disables the default terminate so the source receives it instead. We
  /// `exit()` rather than `NSApp.terminate` to avoid re-entering the quit confirmation, and only
  /// after the run commands are gone — the OS then reclaims libghostty as on any quit. SIGKILL /
  /// force-quit still can't be caught by anything.
  private func installSigtermHandler() {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler {
      // The source fires on the main queue, so we're main-actor-isolated in practice (same pattern
      // as the NSEvent monitor above) — assert it so we can touch the store synchronously.
      MainActor.assumeIsolated {
        // A quit, as ⌘Q's is: nothing that closes from here on ends a terminal or drops a row.
        Self.beginQuit()
        // SIGTERM is the path `XCUIApplication.terminate()`, `make app-run` and `pkill` take —
        // `applicationShouldTerminate` never runs for a signal, so the session flush has to happen
        // here too or none of those exits save anything (issue #46). Remote workrooms' layouts go
        // to their hosts first, for at most a second (#255, D14).
        // Nobody can be asked about a signal, so the quit setting decides, and keeps runs going
        // while it is still Ask (#522, Q12). Runs it stops are left out of what is saved.
        let action = QuitWithRunningServers.action(
          setting: Defaults[.quitWithRunningServers],
          hasLiveRuns: RunCommands.shared.hasAnyLiveRun,
          isUpdateRelaunch: Updater.isInstallingUpdate, canAsk: false)
        // Nobody can be asked about unsaved changes either: their backups carry them (#899).
        _ = FileDocuments.shared.flushBackups()
        Self.saveAndDrain(stoppingRuns: action == .stop, stopTimeout: 4) { exit(EXIT_SUCCESS) }
      }
    }
    source.resume()
    sigtermSource = source
  }

  /// Register the global hotkeys — Show/Hide Workroom (issue #13), the Quick Terminal (issue #39)
  /// and the Agents panel (#764) — as Settings ▸ Keyboard Shortcuts binds them (#148): an unset
  /// one is not registered,
  /// and none is while a row is recording or a menu is open. Re-registers only one whose chord
  /// changed, so it's safe to call on launch and on every change. Carbon's RegisterEventHotKey is
  /// system-wide and needs no permission.
  @MainActor private func updateGlobalShortcuts() {
    // The "Workroom Dev" build runs alongside the release build, and a Carbon hotkey is
    // system-wide — two instances registering the same combo would fight over it. The release build
    // owns the global hotkeys; the Debug build never claims them (so its menu items answer them).
    // Compiling the body out (rather than an early `return`) keeps both configs warning-clean.
    #if !DEBUG
      let shortcuts = Shortcuts.shared
      let paused = shortcuts.isRecording || menuTracking
      func wanted(_ action: ShortcutAction) -> KeyChord? {
        guard !paused, case .chord(let chord)? = shortcuts.table.binding(for: action) else {
          return nil
        }
        return chord
      }
      // Carbon registers by key code, so compare that too: the same character on another key moves.
      func same(_ lhs: KeyChord?, _ rhs: KeyChord?) -> Bool {
        lhs == rhs && lhs?.keyCode == rhs?.keyCode
      }
      let showHide = wanted(.showHideWorkroom)
      if !same(showHide, registeredShowHide) {
        showHideHotkey = nil  // GlobalHotkey.deinit unregisters
        showHideHotkey = showHide.flatMap {
          GlobalHotkey.register($0, id: 1) {
            MainActor.assumeIsolated { AppDelegate.toggleAppVisibility() }
          }
        }
        registeredShowHide = showHideHotkey == nil ? nil : showHide
      }
      let quick = wanted(.quickTerminal)
      if !same(quick, registeredQuickTerminal) {
        quickTerminalHotkey = nil
        // The controller, not `self`, as for the toolbar button's observer above.
        quickTerminalHotkey = quick.flatMap {
          GlobalHotkey.register($0, id: 2) { [quickTerminal] in
            MainActor.assumeIsolated { quickTerminal.toggle() }
          }
        }
        registeredQuickTerminal = quickTerminalHotkey == nil ? nil : quick
      }
      // Unbound while the Agents lab is off (`ShortcutAction.needsAgentsLab`), so turning the lab
      // off lets ⌥⌘A go, and on registers it again.
      let agents = wanted(.agentsPanel)
      if !same(agents, registeredAgentsPanel) {
        agentsPanelHotkey = nil
        agentsPanelHotkey = agents.flatMap {
          GlobalHotkey.register($0, id: 3) {
            MainActor.assumeIsolated { AgentsPanelController.shared.toggle() }
          }
        }
        registeredAgentsPanel = agentsPanelHotkey == nil ? nil : agents
      }
    #endif
  }

  /// Show/hide Workroom for the global hotkey: hide when we're frontmost, otherwise unhide and pull
  /// the app forward. Runs on the main thread (Carbon delivers hot-key events there).
  @MainActor static func toggleAppVisibility() {
    if NSApp.isActive {
      NSApp.hide(nil)
    } else {
      NSApp.unhide(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  /// A notification was clicked: route to its terminal (the ids ride in `userInfo`). Reuses the
  /// same `openTerminal` path as an in-app panel tap, so there's one routing implementation.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    // An answer action (#771) answers the request its banner showed and opens nothing: the app
    // stays where the user left it.
    if NeedsYouActions.decision(forAction: response.actionIdentifier) != nil {
      let action = response.actionIdentifier
      // `userInfo` holds only strings: copied as such to cross onto the main actor.
      let strings = info.reduce(into: [String: String]()) { result, entry in
        if let key = entry.key as? String, let value = entry.value as? String {
          result[key] = value
        }
      }
      Task { @MainActor in _ = NeedsYouActions.respond(action: action, userInfo: strings) }
      completionHandler()
      return
    }
    if let targetID = (info["targetID"] as? String).flatMap(TargetID.init(encoded:)) {
      let tabID = (info["tabID"] as? String).flatMap(UUID.init(uuidString:))
      let notifID = (info["notifID"] as? String).flatMap(UUID.init(uuidString:))
      // `open` activates the app for a window's terminal, not for the Quick Terminal's: that panel
      // slides in over the frontmost app without bringing the rest of Workroom forward.
      Task { @MainActor in
        WindowRegistry.shared.open(targetID: targetID, tabID: tabID, notifID: notifID)
      }
    }
    completionHandler()
  }

  /// Confirm a user quit when requested or when a tab's program can't survive the quit.
  /// "Don't ask me again" only applies to ordinary quits.
  /// `@MainActor` so the `NSAlert` (a main-actor AppKit type) call is clean — AppKit always invokes
  /// this on the main thread. Closing a window doesn't quit the app, so this fires only on a quit.
  @MainActor
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // UI-test fixture quits cleanly (no modal, no waiting) so XCUITest teardown never blocks. The
    // session still flushes here: this branch IS terminating, and a UI test that relaunches to check
    // what was restored must not race the coalescing timer (issue #46).
    if Self.isFixtureLaunch {
      Self.beginQuit()
      CodingAgentUsageMonitor.shared.cancelDashboardRead()
      SavedLayoutCoordinator.shared.flushAndFreeze()
      return .terminateNow
    }
    // Run commands are daemon sessions, which outlive the app unless quitting stops them (#522).
    // The first quit with one going asks, whether or not quit confirmation is on, and keeps the
    // answer; that dialog's Cancel stands in for the confirmation (Q9, Q10).
    // An update relaunch, a logout, a restart or a shutdown: no one chose this quit at the
    // keyboard, so it asks nothing it can do without (ADR 0090).
    let unattended = Updater.isInstallingUpdate || Self.isSessionEnding()
    var action = QuitWithRunningServers.action(
      setting: Defaults[.quitWithRunningServers],
      hasLiveRuns: RunCommands.shared.hasAnyLiveRun,
      isUpdateRelaunch: Updater.isInstallingUpdate, canAsk: !unattended)
    if !unattended,
      let alert = Self.quitAlert(
        for: action, confirm: Defaults[.confirmOnQuit],
        hasLivePrograms: RunCommands.shared.hasLiveProgramsAtQuit(quickTerminal: quickTerminal.host)
      )
    {
      let answer = alert.runModal()
      if action == .ask {
        switch answer {
        case .alertFirstButtonReturn: action = .keep
        case .alertSecondButtonReturn: action = .stop
        default: return .terminateCancel
        }
        Defaults[.quitWithRunningServers] = action == .stop ? .stop : .keepRunning
      } else {
        if alert.suppressionButton?.state == .on { Defaults[.confirmOnQuit] = false }
        guard answer == .alertFirstButtonReturn else { return .terminateCancel }
      }
    }
    // Unsaved changes are the last question (#898), so the quit is certain when Discard drops
    // them. Asked before anything starts to quit: a Cancel leaves the app as it was, and stops a
    // logout or shutdown, as TextEdit does.
    let unsaved = FileCloseGuard.everyUnsaved()
    guard !unsaved.isEmpty else {
      return stopRunCommandsThenTerminate(sender, stoppingRuns: action == .stop)
    }
    // An update relaunch, a logout, a restart or a shutdown doesn't ask: the buffers' backups bring
    // the edits back on the next launch, once every one is written (ADR 0090). A backup that can't
    // be written asks after all.
    if unattended, FileDocuments.shared.flushBackups() {
      return stopRunCommandsThenTerminate(sender, stoppingRuns: action == .stop)
    }
    let stoppingRuns = action == .stop
    // A logout, shutdown or update relaunch can come while Workroom is in the background: bring
    // it forward, so its question is seen and the logout doesn't seem to hang.
    NSApp.activate()
    // The single-file question for one, else the sheet grouped by workroom, on the key window or
    // app-modal with none. Typing goes on while Save All runs, so the quit asks again about any
    // file that has unsaved changes once it is done.
    Task { @MainActor in
      var asking = unsaved
      while !asking.isEmpty {
        guard await FileCloseGuard.resolve(asking, for: .quit, grouped: true) else {
          return sender.reply(toApplicationShouldTerminate: false)
        }
        asking = FileCloseGuard.everyUnsaved()
      }
      _ = self.stopRunCommandsThenTerminate(sender, stoppingRuns: stoppingRuns)
    }
    return .terminateLater
  }

  /// Whether the quit under way is the system's, for a logout, a restart or a shutdown: the reason
  /// its quit Apple event carries. A ⌘Q, the menu's Quit or a `quit` event of a script has none.
  ///
  /// The reason is looked for as a parameter and as an attribute, and read as an enumeration or a
  /// type code: where macOS puts it has varied (#899 review).
  @MainActor
  static func isSessionEnding() -> Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
    let keyword = AEKeyword(kAEQuitReason)
    let descriptors = [
      event.paramDescriptor(forKeyword: keyword), event.attributeDescriptor(forKeyword: keyword),
    ]
    return descriptors.contains { descriptor in
      guard let descriptor else { return false }
      return sessionEndingReasons.contains(descriptor.enumCodeValue)
        || sessionEndingReasons.contains(descriptor.typeCodeValue)
    }
  }

  private static let sessionEndingReasons: Set<OSType> = Set(
    [
      kAELogOut, kAEReallyLogOut, kAERestart, kAEShowRestartDialog, kAEShutDown,
      kAEShowShutdownDialog,
    ].map { OSType($0) })

  /// Ask once, even when the user also needs to choose what to do with dev servers.
  /// The ordinary quit preference can't suppress a warning about losing running programs.
  @MainActor
  static func quitAlert(
    for action: QuitWithRunningServers.Action, confirm: Bool, hasLivePrograms: Bool
  ) -> NSAlert? {
    guard action == .ask || confirm || hasLivePrograms else { return nil }
    let alert = NSAlert()
    let warning =
      "Quitting stops programs opened from other apps and ends Investigate sessions. "
      + "Their tabs won’t reopen."
    if action == .ask {
      alert.messageText = "Keep your dev servers running after Workroom quits?"
      alert.informativeText =
        "Your run commands keep running, and their tabs pick them up again when you reopen "
        + "Workroom. Stopping them ends each one as Stop does. Workroom remembers your answer, and "
        + "you can change it in Settings ▸ General."
      if hasLivePrograms { alert.informativeText += "\n\n" + warning }
      alert.addButton(withTitle: "Keep Running and Quit")
      alert.addButton(withTitle: "Stop Servers and Quit")
    } else {
      alert.messageText = "Quit Workroom?"
      if hasLivePrograms {
        alert.informativeText = warning
      } else {
        alert.informativeText =
          "Your terminals keep running in the background and will be waiting when you reopen "
          + "Workroom."
      }
      alert.addButton(withTitle: "Quit")
      if !hasLivePrograms {
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask me again"
      }
    }
    alert.addButton(withTitle: "Cancel")
    return alert
  }

  /// `stoppingRuns`: stop every live run command and let it exit before the process dies, so dev
  /// servers clean up (release their port + pidfile) — the quit setting asked for it (#522). Run
  /// commands that keep running are left alone: they are daemon sessions, and their tabs reattach
  /// on the next launch. Never frees a surface, so the no-mass-free-on-quit rationale in
  /// `applicationWillTerminate` still holds. Bounded so a wedged server can't block the quit.
  @MainActor
  private func stopRunCommandsThenTerminate(
    _ sender: NSApplication, stoppingRuns: Bool
  ) -> NSApplication.TerminateReply {
    Self.beginQuit()
    // The backups' removals of buffers just discarded land before the process goes, so Don't Save
    // never brings them back on the next launch (#899 review).
    _ = FileDocuments.shared.backups?.flush()
    // Write the session and stop writing (issue #46). Deliberately HERE and not at the top of
    // `applicationShouldTerminate`: that method can still return `.terminateCancel` at the confirm
    // dialog, and freezing above that guard would silently kill session saving for the rest of the
    // app's life after one cancelled ⌘Q. This point is past the guard and still before any window
    // closes — which is exactly what the freeze protects, since the document is rebuilt from the
    // live windows: the reply below, which closes them, waits on the drain.
    Self.saveAndDrain(stoppingRuns: stoppingRuns, stopTimeout: 5) {
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  /// The end of a quit, ⌘Q's and a signal's, once nothing is left to ask: save the session and
  /// stop saving, stop the run commands when `stoppingRuns`, wait for pending close kills, then
  /// `done`.
  ///
  /// Remote workrooms' layouts go to their hosts first, for at most a second (#255, D14), so the
  /// session written next marks only what did not get there as stale. Runs this quit stops don't
  /// come back, so their tabs are left out of what is saved (#522).
  @MainActor
  private static func saveAndDrain(
    stoppingRuns: Bool, stopTimeout: TimeInterval, then done: @escaping @MainActor () -> Void
  ) {
    RunCommands.shared.quitStopsRuns = stoppingRuns
    let group = DispatchGroup()
    group.enter()
    Task {
      await AppStore.flushHostLayouts(budget: 1)
      SavedLayoutCoordinator.shared.flushAndFreeze()
      // Only once frozen: the document is built from the live windows, which stopping changes.
      if stoppingRuns {
        group.enter()
        // Stop every window's run commands, not just the focused one's.
        RunCommands.shared.gracefullyStopAllWindows(timeout: stopTimeout) { group.leave() }
      }
      group.leave()
    }
    // A tab closed moments before quitting fires an unstructured kill Task (`closeTab`); wait for
    // it unconditionally — skipping this (the old early-return did, with no run command live) let
    // that one session outlive the quit despite the user having explicitly closed it.
    group.enter()
    Task {
      await PersistentSessionService.shared.awaitPendingCloseKills(
        until: ContinuousClock.now + PersistentSessionService.closeKillQuitBudget)
      group.leave()
    }
    group.notify(queue: .main) { MainActor.assumeIsolated { done() } }
  }

  /// Files Finder, `open` or another app hands Workroom (#949, ADR 0092): each opens in a file
  /// tab, once the projects are listed and the saved windows are back.
  func application(_ application: NSApplication, open urls: [URL]) {
    MainActor.assumeIsolated { FilesFromOtherApps.shared.receive(urls) }
  }

  /// Reactivation (Dock click, or clicking a notification while the app is inactive): bring an
  /// EXISTING window forward rather than letting AppKit open a brand-new one (issue #70). A
  /// value-based `WindowGroup` otherwise spawns a fresh window on reopen — so a notification click
  /// would pop a new window instead of returning to the window where the event happened (the
  /// notification handler then brings that specific owner window forward). Only ask AppKit to create
  /// a window when none exists.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool)
    -> Bool
  {
    let registry = WindowRegistry.shared
    if let window = registry.lastActiveStore?.hostWindow ?? registry.allStores.first?.hostWindow {
      window.makeKeyAndOrderFront(nil)
      return false
    }
    return true
  }

  /// Deliberately does NOT tear down libghostty on quit. Freeing surfaces (or the app) while their
  /// IO/render is still active races libghostty's surface teardown and crashes — EXC_BAD_ACCESS in
  /// `Surface.deinit`, or `os_unfair_lock` corruption in `Surface.handleMessage` — most readily when a
  /// run command's dev server (issue #7) is still busy. The process is exiting anyway: the OS reclaims
  /// libghostty's memory and closes the PTYs, so every child shell/server gets SIGHUP exactly as a
  /// manual `ghostty_surface_free` would deliver. (The per-workroom delete path still reaps a single
  /// steady-state surface — that's not a mass-free racing termination.)
  ///
  /// Run commands are the exception that SIGHUP doesn't safely cover: a dev server like Puma ignores
  /// the hangup and is left orphaned on its port/pidfile. Run commands are daemon sessions now, so
  /// quitting keeps them running unless the quit setting says to stop them (#522); then
  /// `applicationShouldTerminate` asks each one's supervisor to stop and waits for it *before*
  /// returning, never freeing a surface, so the no-mass-free rationale above still holds.
  @MainActor
  func applicationWillTerminate(_ notification: Notification) {}
}
