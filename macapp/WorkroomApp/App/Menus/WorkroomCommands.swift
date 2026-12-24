import AppKit
import Defaults
import SwiftUI
import TextEngine
import UserNotifications
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import os

/// Menu-bar commands + keyboard shortcuts. They act on the shared store so they work
/// regardless of which pane has focus.
struct WorkroomCommands: Commands {
  private static let signposter = OSSignposter(
    subsystem: "com.developwithstyle.workroom", category: "MainMenu")
  #if DEBUG
    static var bodyPasses = 0
  #endif
  @ObservedObject var updater: Updater
  /// Which detached pane has key focus (issue #172), so the pop-out item can flip into its own
  /// inverse. Observed directly because a detached window is not a scene: nothing about it reaches
  /// `@FocusedValue`, so without this the body would never re-evaluate when one becomes key.
  @ObservedObject private var detachedFocus = DetachedPaneFocus.shared
  // Which scopes have Find in Workroom results (#904), so Next/Previous Result enable with them.
  @ObservedObject private var findInWorkroom = FindInWorkroomPresenter.shared
  /// Whether a daemon restart runs, so Restart Daemon… is disabled meanwhile.
  @ObservedObject private var daemonRestart = DaemonRestart.shared
  /// The focused window's store (issue #70). Optional — nil when no Workroom window is key, in which
  /// case actions no-op and toggle bindings read false.
  ///
  /// It does **NOT** go nil merely because a dialog is up, contrary to what this comment used to
  /// claim: verified on the real build, with the Add Project sheet attached every File-menu item still
  /// read `enabled=true` and ⌘T created a second terminal tab behind it. That is why enablement has to
  /// AND in `ModalState.hasModalPresentation` explicitly (see `modalBlocked` and `MenuStateValues`).
  /// The focused window's store, through the `Observable` form of `@FocusedValue`, so Observation
  /// re-evaluates this `Commands` body when a store property it reads changes: checkmarks like
  /// Projects track the focused window's `sidebarVisible` live. `@FocusedObject` would listen only to
  /// `objectWillChange`, which the `@Observable` store never sends.
  @FocusedValue(AppStore.self) private var store
  @FocusedValue(\.roomCommandState) private var roomCommandState
  @FocusedValue(\.workroomSelected) private var workroomSelected
  @FocusedValue(\.hasTerminal) private var hasTerminal
  @FocusedValue(\.hasNotifications) private var hasNotifications
  @FocusedValue(\.hasWaitingTerminals) private var hasWaitingTerminals
  @FocusedValue(\.hasProjects) private var hasProjects
  @FocusedValue(\.hasSidebarContent) private var hasSidebarContent
  @FocusedValue(\.selectionIsInspectable) private var selectionIsInspectable
  @FocusedValue(\.hasWorkroomAnchor) private var hasWorkroomAnchor
  @FocusedValue(\.canNavigateBack) private var canNavigateBack
  @FocusedValue(\.canNavigateForward) private var canNavigateForward
  @FocusedValue(\.canGoToFile) private var canGoToFile
  @FocusedValue(\.hasRunCommand) private var hasRunCommand
  @FocusedValue(\.runCommandActive) private var runCommandActive
  @FocusedValue(\.vcsCanFetch) private var vcsCanFetch
  @FocusedValue(\.vcsCanPush) private var vcsCanPush
  @FocusedValue(\.vcsCanPull) private var vcsCanPull
  @FocusedValue(\.hasRunTerminal) private var hasRunTerminal
  @FocusedValue(\.multipleTerminalTabs) private var multipleTerminalTabs
  @FocusedValue(\.multipleWorkroomTabs) private var multipleWorkroomTabs
  @FocusedValue(\.canSwitchWorkrooms) private var canSwitchWorkrooms
  @FocusedValue(\.canMoveWorkroom) private var canMoveWorkroom
  @FocusedValue(\.modalPresented) private var modalPresented
  // Shared with RootView's inspector + toolbar toggle (same key) so all three stay in sync.
  @Default(.showInspector) private var showInspector
  // Same key as the Settings checkbox so the two stay in sync; GhosttySurfaceView reads it
  // on each selection, so toggling here takes effect on the next drag.
  @Default(.copyOnSelect) private var copyOnSelect
  // Gate the quit-confirmation alert. Same key as the Settings checkbox so the two stay in sync;
  // AppDelegate reads it in applicationShouldTerminate.
  @Default(.confirmOnQuit) private var confirmOnQuit
  // Gate the close-terminal confirmation (default on). Same key as the Settings checkbox and the
  // dialog's "Don't ask me again", so the File-menu checkmark reflects — and drives — all three;
  // AppStore reads it in requestCloseTerminalTab.
  @Default(.confirmOnCloseTerminal) private var confirmOnCloseTerminal
  // Drives the quick dark/light toggle (⌘⇧L, issue #57). RootView's `.onChange(of: appearance)` applies
  // it through the single theme chokepoint; same key as the sidebar's 3-state cycle button.
  @Default(.appearance) private var appearance
  /// The saved shortcut changes (#148). Never read for its value: holding it re-runs this body when
  /// Settings saves one, which Observation of `Shortcuts.shared` alone doesn't do for `Commands`.
  @Default(.shortcutOverridesRaw) private var shortcutOverrides
  /// Settings ▸ Labs ▸ Agents (#754): Go ▸ Agents and View ▸ Sidebar ▸ Agents exist only while it
  /// is on. A `@Default`, so turning it off re-runs this body and takes them out at once.
  @Default(.agentsLab) private var agentsLab
  /// Settings ▸ Editor's default soft wrap (#895), which View ▸ Soft Wrap's checkmark falls back
  /// to. A `@Default`, so changing it re-runs this body.
  @Default(.editorSoftWrap) private var editorSoftWrap
  /// The size a file tab zooms from, which says whether Zoom In and Zoom Out can step.
  /// A `@Default`, so a change in Settings re-runs this body.
  @Default(.editorFontSize) private var editorFontSize
  // Go ▸ Terminal Tab and Workroom list these by name (#148).
  @FocusedValue(\.terminalTabIDs) private var terminalTabIDs
  @FocusedValue(\.flatTabIDs) private var flatTabIDs
  @FocusedValue(\.canSwitchFlatPanes) private var canSwitchFlatPanes
  @FocusedValue(\.workroomTabTitles) private var workroomTabTitles
  /// Opens a new Workroom window (issue #70) — a fresh `WindowSeed` so the window starts blank.
  @Environment(\.openWindow) private var openWindow
  /// Keyboard Shortcuts… opens Settings at its pane (#148).
  @Environment(\.openSettings) private var openSettings

  /// A `Binding<Bool>` onto a `Bool` property of the focused store — reads false and ignores writes
  /// when no window is focused (issue #70). Backs the menu toggles that drive per-window state.
  /// True while a modal presentation owns the focused window. Items whose enablement flows through a
  /// `MenuStateValues` boolean already have this ANDed in at the publication site; the ones below have
  /// no such boolean (the `@Default`-bound View-menu toggles, and Quick Terminal, which is documented
  /// "always enabled"), so they AND it in here. Without this their key equivalents fire straight
  /// through a dialog — verified: ⌘T behind the Add Project sheet really did open a terminal tab.
  private var modalBlocked: Bool { modalPresented == true }

  /// Nothing selected to inspect (no selection, the Quick Terminal): the inspector has nothing to
  /// show, so its View-menu toggles (and their key equivalents, which a disabled item drops) are
  /// off. A terminal with no project has one, which follows its folder (#803).
  private var nothingToInspect: Bool { selectionIsInspectable != true }

  /// Nothing to list in the sidebar: no project and no terminal with a row (ADR 0077).
  private var noSidebarContent: Bool { hasSidebarContent != true }

  /// Whether a workroom-scoped command must be disabled because a DETACHED pane's window is key
  /// (issue #172).
  ///
  /// These windows are deliberately kept out of `WindowRegistry` so the `AppDelegate` key monitor
  /// cannot route ⌘T / ⌘1–9 to the origin store while one is key. The SwiftUI menu had the same hole
  /// by a different route: `@FocusedObject`/`@FocusedValue` are SCENE-scoped, and a detached window is
  /// not a scene, so they keep reporting the last scene's store — and ⌘T would open a terminal in the
  /// main window's currently-selected workroom, which has nothing to do with the pane you are looking
  /// at. `isAppShortcut` withholds those keys from the pane's own TUI either way, so there is no
  /// useful fallback to preserve. Disabling also frees the key equivalent, the same mechanism this
  /// app already relies on for Tab.
  private var detachedWindowKey: Bool { detachedFocus.keyTabID != nil }

  /// The gate every workroom-scoped menu item ANDs in: the item's own precondition, and not aimed at
  /// the wrong window.
  ///
  /// "Workroom-scoped" means the action reads the ORIGIN window's selected workroom or focused pane
  /// — which is not what the user is looking at while a popped-out pane holds key. Push against the
  /// origin's selection is the sharp end of that (a wrong-repo push), but Back/Forward,
  /// Close Other Tabs and the tab cyclers all move a window the user is not in. Items that
  /// are genuinely app-level (New Project, Quick Terminal, Settings, theme, Check for Updates) and
  /// the window-chrome toggles stay ungated: they mean the same thing whichever window is key.
  ///
  /// `MenuCommandGateTests` parses this file and fails on a `<flag> != true` that skipped the gate,
  /// so the next menu item cannot inherit the hole this closed.
  private func workroomCommandEnabled(_ flag: Bool?) -> Bool {
    flag == true && !detachedWindowKey
  }

  /// Go to File's precondition in a key window that publishes no focused scene: a popped-out
  /// pane's (#172) or the Quick Terminal's panel, which search their own terminal's repository.
  private var goToFileInAuxiliaryWindow: Bool {
    guard let window = NSApp.keyWindow else { return false }
    let auxiliary =
      detachedWindowKey || (WindowRegistry.shared.quickTerminal?.owns(window) ?? false)
    return auxiliary && (GoToFile.context(for: window)?.scope.isRepository ?? false)
  }

  /// A key window that publishes no focused scene but holds file tabs: a popped-out pane's (#172)
  /// or the Quick Terminal's panel. `modalPresented` is then the last scene's, not its own.
  private var sceneLessWindowKey: Bool { detachedWindowKey || detachedFocus.quickTerminalIsKey }

  /// The gate for the View menu's file-tab items, Zoom and Soft Wrap (#895), and the Editor
  /// menu's (#900). What they act on is found for the key window itself
  /// (`AppStore.fileTabCommands`), a popped-out pane's or the Quick Terminal's tab included, so
  /// unlike `workroomCommandEnabled` they stay on while one is key: the item's own precondition,
  /// and no modal over the window whose tab it is.
  private func fileTabCommandEnabled(_ flag: Bool?, for fileTab: FileTabCommands?) -> Bool {
    guard flag == true else { return false }
    guard sceneLessWindowKey else { return !modalBlocked }
    return fileTab?.modals.hasModalPresentation == false
  }

  /// File ▸ Save's precondition (#896): a buffer with changes it can save, or a file a save creates
  /// (deleted on disk, #897, or new, #906), and no dialog over the window it is in.
  private func saveEnabled(_ saving: (modals: ModalState, document: FileDocument)?) -> Bool {
    guard let saving, saving.document.hasSomethingToSave, saving.document.isEditable
    else { return false }
    guard sceneLessWindowKey else { return !modalBlocked }
    return !saving.modals.hasModalPresentation
  }

  /// ⌘T's precondition: a selection that opens terminals, or one that opens none (a project's row,
  /// or nothing), where ⌘T opens a standalone terminal (ADR 0077). Never behind a dialog.
  private var newTerminalAvailable: Bool? {
    guard let store, modalPresented == false else { return false }
    return store.newTerminalAvailable(workroomSelected: workroomSelected)
  }

  /// Room ▸ Reveal in Finder's precondition: something is selected and its directory still exists.
  /// Published with the inspected target's command state. Its publisher refreshes availability
  /// without making this body observe every target's status dictionary entry.
  private var revealInFinderEnabled: Bool? {
    roomCommandState?.canRevealInFinder
  }

  // The Room menu's items that only buttons offered before, off while a dialog or sheet is up, as
  // `MenuStateValues` gates the rest. Commit and the pull request items act on what the inspector
  // shows, a workroom or a terminal's followed repository (`RoomCommandState`, which carries the
  // pull request's target with its number); the workroom's own items read the selection, as its
  // right-click menu does.
  private var canCommit: Bool? { roomCommandState?.canCommit }
  private var pullRequest: RoomCommandState.PullRequest? { roomCommandState?.pullRequest }
  /// Ready for Review or Convert to Draft, whichever an open pull request offers.
  private var draftAction: PRAction? {
    pullRequest?.draftAction
  }
  private var canChangeDraft: Bool? { roomCommandState?.canChangeDraft }
  /// The selected workroom, as the menu's title and the workroom's right-click menu take it; a root
  /// is never labelled or deleted, so it has none.
  private var selectedPair: (workroom: Workroom, project: Project)? {
    guard let store, !store.modals.hasModalPresentation, let sid = store.selectedTargetID else {
      return nil
    }
    return store.workroomAndProject(for: sid)
  }
  private var canLabel: Bool? { selectedPair != nil }
  private var canDelete: Bool? {
    selectedPair.map {
      store?.lifecycle.isCreatingWorkroom($0.workroom, in: $0.project) == false
    }
  }

  /// The Room menu's heading: the selected workroom as `InspectorWorkroomHeader` names it.
  private var workroomMenuTitle: String? {
    guard !detachedWindowKey, let store, let sid = store.selectedTargetID,
      let target = store.selectedTarget
    else { return nil }
    let project = store.project(forTargetID: target.id)?.displayName ?? target.title
    return WorkroomSplitTitlePresentation.workroomName(sid: sid, target: target).map {
      "\(project) / \($0)"
    } ?? project
  }

  /// What the inspector pane toggles' checkmarks read of the store. Built in a menu's body, so
  /// Observation re-runs the body when the pane changes (their bindings' getters alone run too
  /// late to be tracked); a toggle takes its value from here, so none can go untracked.
  private struct InspectorPanes {
    let section: ActivitySection?
    let changesCollapsed: Bool?
    let historyCollapsed: Bool?
    let prCollapsed: Bool?

    @MainActor init(_ store: AppStore?) {
      section = store?.activeInspectorSection
      changesCollapsed = store?.changesSectionCollapsed
      historyCollapsed = store?.historySectionCollapsed
      prCollapsed = store?.prSectionCollapsed
    }
  }

  /// The inspector's panes, in its activity bar's order (Details first). In View with their
  /// shortcuts, and copied into Room without them, so no key equivalent belongs to two items.
  @ViewBuilder
  private func inspectorPaneToggles(_ panes: InspectorPanes, shortcuts: Bool) -> some View {
    // Details (where the selected workroom runs, and its ports) and Files are single-section panes:
    // showing one selects it and opens the inspector; turning it off hides the pane. Bumping
    // `inspectorToggles` makes the bar + inspector re-render synchronously, even when the section
    // stays put (see `AppStore.apply`).
    Toggle("Details", isOn: paneBinding(.details, shown: panes.section))
      .shortcut(shortcuts ? .details : nil)
      .disabled(modalBlocked || nothingToInspect)
    // Changes, History and Pull Request share the **Changes** pane (a stack), so "showing" one means
    // selecting that pane, opening the inspector, and expanding its sub-section; the checkmark is on
    // only when all three hold. Turning it off just collapses the sub-section. (History is ⌥⌘Y:
    // ⌥⌘H is macOS "Hide Others".)
    Toggle(
      "Changes",
      isOn: subSectionBinding(\.changesSectionCollapsed, panes, collapsed: panes.changesCollapsed)
    )
    .shortcut(shortcuts ? .changes : nil)
    .disabled(modalBlocked || nothingToInspect)
    Toggle(
      "History",
      isOn: subSectionBinding(\.historySectionCollapsed, panes, collapsed: panes.historyCollapsed)
    )
    .shortcut(shortcuts ? .history : nil)
    .disabled(modalBlocked || nothingToInspect)
    Toggle(
      "Pull Request",
      isOn: subSectionBinding(\.prSectionCollapsed, panes, collapsed: panes.prCollapsed)
    )
    .shortcut(shortcuts ? .pullRequestPane : nil)
    .disabled(modalBlocked || nothingToInspect)
    Toggle("Files", isOn: paneBinding(.files, shown: panes.section))
      .shortcut(shortcuts ? .files : nil)
      .disabled(modalBlocked || nothingToInspect)
  }

  /// `shown`: the inspector's active section, as the menu's body read it.
  private func paneBinding(_ section: ActivitySection, shown: ActivitySection?) -> Binding<Bool> {
    Binding(
      get: { showInspector && shown == section },
      set: { on in
        store?.activeInspectorSection = section
        showInspector = on
        store?.inspectorToggles += 1
      })
  }

  /// `collapsed`: the sub-section's flag, as the menu's body read it into `panes`.
  private func subSectionBinding(
    _ flag: ReferenceWritableKeyPath<AppStore, Bool>, _ panes: InspectorPanes, collapsed: Bool?
  ) -> Binding<Bool> {
    Binding(
      get: { showInspector && panes.section == .changes && collapsed == false },
      set: { on in
        guard let store else { return }
        if on {
          store.activeInspectorSection = .changes
          showInspector = true
          store[keyPath: flag] = false
          store.inspectorToggles += 1
        } else {
          store[keyPath: flag] = true
        }
      })
  }

  /// The run command's lifecycle (issue #7): Run is disabled when no command is configured,
  /// Restart/Stop only while it's running.
  @ViewBuilder private var runItems: some View {
    Button("Run") { store?.runOrFocusRunCommand() }
      .shortcut(.run)
      .disabled(!workroomCommandEnabled(hasRunCommand))
    Button("Restart") { store?.restartSelectedRunCommand() }
      .shortcut(.restart)
      .disabled(!workroomCommandEnabled(runCommandActive))
    Button("Stop") { store?.stopSelectedRunCommand() }
      .shortcut(.stop)
      .disabled(!workroomCommandEnabled(runCommandActive))
    // Jump to the run terminal if one exists — navigation only, so it's named distinctly from Run
    // (which starts the command). Disabled when there's none to go to.
    Button("Go to Run Terminal") { store?.revealRunTerminal() }
      .shortcut(.goToRunTerminal)
      .disabled(!workroomCommandEnabled(hasRunTerminal))
  }

  /// View ▸ Sidebar's Open Tabs or Projects: checked while the sidebar shows `view`. Choosing it,
  /// checked or not, shows that view and a hidden sidebar: it is a pick, never an un-pick.
  private func sidebarViewBinding(_ view: SidebarView, shown: SidebarView?) -> Binding<Bool> {
    Binding(
      get: { shown == view },
      set: { _ in store?.showSidebarView(view) })
  }

  private func storeFlag(_ keyPath: ReferenceWritableKeyPath<AppStore, Bool>) -> Binding<Bool> {
    Binding(
      get: { store?[keyPath: keyPath] ?? false },
      set: { store?[keyPath: keyPath] = $0 })
  }

  // File ▸ New Project sits at the very top (before New Workroom/Open Workroom), with a divider
  // beneath it. New Workroom (⌘N, issue #81) raises the project-picker dialog (RootView observes
  // `requestNewWorkroomPicker`); picking a project creates + opens a workroom in it. Disabled with
  // no projects, so ⌘N is a silent no-op rather than an empty dialog (issue #81 D3). Replaces the
  // standard WindowGroup item so the labels are explicit. Bundled into one computed property (the
  // Commands builder caps its child count) rather than three separate top-level groups.
  @CommandsBuilder
  private var newItemFileMenuCommands: some Commands {
    CommandGroup(replacing: .newItem) {
      Button("New Project…") {
        store?.modals.requestAddProject = true
      }
      .shortcut(.newProject)

      Divider()

      Button("New Workroom…") { store?.raiseWorkroomPicker(.new) }
        .shortcut(.newWorkroom)
        .disabled(hasProjects != true)
      // (split right) (⌥⌘N, issue #163): same picker, but the pick lands BESIDE the current workroom
      // instead of replacing it. Needs an anchor, hence `hasWorkroomAnchor` — which, unlike
      // `workroomSelected`, is not modal-gated, so this behaves like ⌘N while a picker is open.
      Button("New Workroom (split right)") { store?.raiseWorkroomPicker(.new, split: true) }
        .shortcut(.newWorkroomSplit)
        .disabled(hasProjects != true || !workroomCommandEnabled(hasWorkroomAnchor))
      // Open workroom… (⌘O, issue #94): raises the open-existing picker (RootView observes
      // `requestOpenWorkroomPicker`); picking a root/workroom switches + focuses it.
      // Disabled with no
      // projects and no terminals, so ⌘O is a silent no-op rather than an empty picker; a window with
      // only terminals still has those to open (#662).
      Button("Open Workroom…") { store?.raiseWorkroomPicker(.open) }
        .shortcut(.openWorkroom)
        .disabled(noSidebarContent)
      Button("Open Workroom (split right)") { store?.raiseWorkroomPicker(.open, split: true) }
        .shortcut(.openWorkroomSplit)
        .disabled(noSidebarContent || !workroomCommandEnabled(hasWorkroomAnchor))

      Divider()
    }

    CommandGroup(after: .newItem) {
      Button("New Terminal") {
        store?.newTerminalInSelectedTarget()
      }
      .shortcut(.newTerminal)
      .disabled(!workroomCommandEnabled(newTerminalAvailable))

      // A terminal that belongs to no project, from anywhere (ADR 0077).
      Button("New Standalone Terminal") {
        store?.newStandaloneTerminal()
      }
      .shortcut(.newStandaloneTerminal)
      .disabled(!workroomCommandEnabled(modalPresented.map { !$0 }))

      // Quick terminal at ~/ in its own chrome-less window (issue #39): slides it in or out, as the
      // global shortcut does. Always enabled (needs no workroom). Shows the recorded global shortcut
      // (⌥§ by default) as its equivalent: no double-fire, because the registered Carbon hotkey
      // consumes it system-wide before it reaches the menu (Release). In a Debug-only dev run (no
      // Release build owning the global hotkey), the menu equivalent is what makes the shortcut
      // work, so it toggles too.
      Button("Quick Terminal") {
        QuickTerminalRequest.toggle.post()
      }
      .shortcut(.quickTerminal)
      // The shortcut may carry no ⌘ (⌥§ doesn't), and nothing else would stop it opening a whole new
      // window from behind a dialog.
      .disabled(modalBlocked)

      Divider()

      // ⌘W: "Close Tab" sits above the standard File ▸ Close, so it wins the ⌘W
      // equivalent while enabled (Close keeps no shortcut).
      Button("Close Tab") {
        store?.closeCurrentTerminalTab()
      }
      .shortcut(.closeTab)
      .disabled(!workroomCommandEnabled(hasTerminal))

      // Bulk close (issue #72), no shortcuts. Labelled "Tabs" (not "Terminals") since they act on
      // diff/content tabs too. "Close Other Tabs" needs ≥2 tabs; "Close All Tabs" needs ≥1.
      // With flat tabs on they say whose: the title bar shows other workrooms' beside them (#1005).
      Button("Close Other Tabs\(closeScope)") {
        store?.closeOtherTerminalTabsInSelectedTarget()
      }
      .shortcut(.closeOtherTabs)
      .disabled(!workroomCommandEnabled(multipleTerminalTabs))
      Button("Close All Tabs\(closeScope)") {
        store?.closeAllTerminalTabsInSelectedTarget()
      }
      .shortcut(.closeAllTabs)
      .disabled(!workroomCommandEnabled(hasTerminal))

      // The focused file tab's changes (#896): off unless it has some and can save them. Its
      // buffer's state is read here, in the body, so Observation re-runs it as it changes.
      Divider()
      let saving = AppStore.fileDocumentToSave(
        store: store, detachedTabID: detachedFocus.keyTabID)
      Button("Save") { saving?.document.save() }
        .shortcut(.save)
        .disabled(!saveEnabled(saving))

      // Gate the close-terminal confirmation (default on). A set-and-forget preference, so a divider
      // sets it apart from the File actions above (like the Quit toggle); no shortcut. Binds the same
      // key as the Settings checkbox and the dialog's "Don't ask me again", so ticking that box in the
      // confirm alert unchecks this item, and vice versa.
      Divider()
      Toggle("Confirm Before Closing a Terminal", isOn: $confirmOnCloseTerminal)
        .shortcut(.confirmBeforeClosingTerminal)
    }
  }

  var body: some Commands {
    #if DEBUG
      Self.bodyPasses += 1
    #endif
    _ = shortcutOverrides
    let interval = Self.signposter.beginInterval("Workroom commands")
    defer { Self.signposter.endInterval("Workroom commands", interval) }
    return menuCommands
  }

  @ContentBuilder private var menuCommands: some Commands {
    CommandGroup(after: .appInfo) {
      // Sparkle update check, sitting directly beneath "About Workroom". Disabled while a check is
      // already running. See Core/AppShell/Updater.swift.
      Button("Check for Updates…") { updater.checkForUpdates() }
        .shortcut(.checkForUpdates)
        .disabled(!updater.canCheckForUpdates)
    }

    // App menu: the "Install workroom Command" + "Keyboard Shortcuts…" items, sitting just below
    // Settings… and above Services. Anchored `before: .systemServices`, NOT `after: .appSettings`:
    // the `Settings` scene injects the "Settings…" item at the END of the appSettings group, so
    // `after: .appSettings` lands ABOVE Settings… — anchoring before Services is the documented way
    // to sit just below it. Keyboard Shortcuts… opens Settings ▸ Keyboard Shortcuts (#148).
    CommandGroup(before: .systemServices) {
      // App menu: symlink the bundled CLI into the user's PATH (like VS Code's "Install 'code'
      // command"). Prompts for admin only if the target dir needs it. See CommandLineInstaller.
      Button("Install ‘workroom’ Command in PATH…") {
        Task { await CommandLineInstaller.runFromMenu() }
      }
      .shortcut(.installCommandLine)
      // App menu: restart this Mac's daemon, for when terminals, repository reads or the Agents
      // view are stuck on it. Asks first, keeps the terminals when it can, and asks again before
      // ending them; shows its progress and result in an alert. Disabled while a restart runs.
      // See DaemonRestart.
      Button("Restart Daemon…") {
        Task { await DaemonRestart.shared.restart(from: .menu) }
      }
      .disabled(daemonRestart.isBusy)
      Button("Keyboard Shortcuts…") { showKeyboardShortcuts() }
        .shortcut(.keyboardShortcuts)
    }

    // Help menu: the docs site, and the shortcuts pane again where people look for help. Replaces
    // macOS's default "Workroom Help", which needs a Help Book the app doesn't ship. Its Keyboard
    // Shortcuts… has no key equivalent: the app menu's holds it.
    CommandGroup(replacing: .help) {
      Button("Workroom Documentation") {
        NSWorkspace.shared.open(URL(string: "https://workroom.computer/docs")!)
      }
      .shortcut(.documentation)
      Button("Keyboard Shortcuts…") { showKeyboardShortcuts() }
    }

    // The app menu's Hide group, rebuilt so Show/Hide Workroom (the global shortcut's own item,
    // #148) sits just below Hide. The standard items keep their standard keys, which aren't
    // Workroom's to rebind (`StandardShortcut`).
    CommandGroup(replacing: .appVisibility) {
      Button("Hide \(Self.appName)") { NSApp.hide(nil) }
        .keyboardShortcut("h", modifiers: .command)
      Button("Show/Hide \(Self.appName)") { AppDelegate.toggleAppVisibility() }
        .shortcut(.showHideWorkroom)
      Button("Hide Others") { NSApp.hideOtherApplications(nil) }
        .keyboardShortcut("h", modifiers: [.command, .option])
      Button("Show All") { NSApp.unhideAllApplications(nil) }
    }

    // Sit the quit-confirmation toggle just above Quit (default on): `.appVisibility` is the
    // Hide/Show All group, the last thing before Quit, so `after:` lands between it and Quit. A
    // divider separates it from that group; mirrored by the Settings checkbox.
    CommandGroup(after: .appVisibility) {
      Divider()
      Toggle("Confirm Before Quitting", isOn: $confirmOnQuit)
        .shortcut(.confirmBeforeQuitting)
    }

    // View ▸ Sidebar, in place of the default "Show/Hide Sidebar". Show Sidebar is a `Toggle` (not
    // a plain `toggleSidebar` Button) so it shows a checkmark while the sidebar is visible; it binds
    // `store.sidebarVisible`, which drives the column, and keeps the conventional ⌃⌘S. Terminals
    // and Projects pick the sidebar's two views (ADR 0083), as its switcher's tabs do, showing the
    // sidebar if it is hidden, and the one it shows is checked. Its view is read here, in the body,
    // so Observation re-runs the body when it changes (a binding's getter alone runs too late to be
    // tracked, and its checkmark went stale). Their keys are ⌃⌘T and ⌃⌘P, beside ⌃⌘S: ⌘1 and ⌘2
    // switch workroom tabs.
    CommandGroup(replacing: .sidebar) {
      let shown = store?.sidebarView
      Menu("Sidebar") {
        Toggle("Show Sidebar", isOn: storeFlag(\.sidebarVisible))
          .shortcut(.projects)
          .disabled(modalBlocked || noSidebarContent)
        Divider()
        Toggle(SidebarView.open.title, isOn: sidebarViewBinding(.open, shown: shown))
          .shortcut(.showOpenView)
          .disabled(modalBlocked || noSidebarContent)
        Toggle(SidebarView.projects.title, isOn: sidebarViewBinding(.projects, shown: shown))
          .shortcut(.showProjectsView)
          .disabled(modalBlocked || noSidebarContent)
        // The Agents view (#754), only while its lab is on.
        if agentsLab {
          Toggle(SidebarView.agents.title, isOn: sidebarViewBinding(.agents, shown: shown))
            .shortcut(.showAgentsView)
            .disabled(modalBlocked || noSidebarContent)
            .help(ShortcutAction.showAgentsView.summary)
        }
      }
    }

    CommandGroup(after: .sidebar) {
      // View ▸ Inspector: Show Inspector toggles the right-hand panel as a whole (⌘B), whichever
      // section was last active; the section toggles under it select a section AND open it. What
      // their checkmarks read is read here, in the body (`InspectorPanes`).
      let panes = InspectorPanes(store)
      Menu("Inspector") {
        Toggle("Show Inspector", isOn: $showInspector)
          .shortcut(.inspector)
          .disabled(modalBlocked || nothingToInspect)
        Divider()
        inspectorPaneToggles(panes, shortcuts: true)
      }

      // Theme chooser (issue #36). A menu command can't anchor a popover, so it posts a notification
      // that the activity bar (`ActivityBarAppearanceControls`) — which owns the button the dropdown
      // hangs off — observes.
      Divider()
      Button("Theme…") { NotificationCenter.default.post(name: .showThemePicker, object: nil) }
        .shortcut(.theme)
        .disabled(modalBlocked)

      // Quick dark/light toggle (issue #57): flip the *currently visible* appearance. From System
      // it resolves the live OS appearance first, so it always inverts what's on screen and lands on
      // a forced mode — repeat presses then flip cleanly (the sidebar button still cycles back to
      // System). Title names the destination so the menu reads as the action it performs.
      Button(appearance.toggledLightDark.label + " Mode") {
        appearance = appearance.toggledLightDark
      }
      .shortcut(.toggleLightDark)
      .disabled(modalBlocked)

      // The focused file tab's text size and wrap (#895). Off unless a file tab shows its text, so
      // in a terminal ⌘+, ⌘- and ⌘0 reach it and change its own font size (they don't reserve
      // their keys from it). What they read is read here, in the body, so Observation re-runs it.
      // A file tab in its own window (#172), or in the Quick Terminal, is the one while that
      // window is key.
      Divider()
      let fileTab = AppStore.fileTabCommands(store: store, detachedTabID: detachedFocus.keyTabID)
      // Read here, not in the binding's getter, which runs too late to be observed. The default
      // it falls back to is `editorSoftWrap`, a `@Default`, so a change in Settings re-runs this.
      let wraps =
        fileTab.map { $0.image == nil && ($0.tab.softWrapOverride ?? editorSoftWrap) } ?? false
      // Read for the zoom items' enablement, which `canZoom` reads from `Defaults`.
      let _ = editorFontSize
      Button("Zoom In") { fileTab?.zoom(.zoomIn) }
        .shortcut(.zoomIn)
        .disabled(!fileTabCommandEnabled(fileTab?.canZoom(.zoomIn), for: fileTab))
      Button("Zoom Out") { fileTab?.zoom(.zoomOut) }
        .shortcut(.zoomOut)
        .disabled(!fileTabCommandEnabled(fileTab?.canZoom(.zoomOut), for: fileTab))
      Button("Actual Size") { fileTab?.zoom(.actualSize) }
        .shortcut(.actualSize)
        .disabled(!fileTabCommandEnabled(fileTab?.canZoom(.actualSize), for: fileTab))
      Button("Fit Image to Pane") { fileTab?.image?.fit() }
        .shortcut(.fitImage)
        .disabled(!fileTabCommandEnabled(fileTab?.image != nil, for: fileTab))
      Toggle(
        "Soft Wrap",
        isOn: Binding(
          get: { wraps },
          set: { _ in fileTab?.toggleSoftWrap() })
      )
      .shortcut(.softWrap)
      .disabled(!fileTabCommandEnabled(fileTab?.showsText, for: fileTab))

      // Split the focused pane with a new terminal beside it (issue #3): ⌘D right, ⇧⌘D down by
      // default; left/up have no default key.
      Divider()
      Button("Split Right") { store?.splitFocusedRight() }
        .shortcut(.splitRight)
        .disabled(!workroomCommandEnabled(hasTerminal))
      Button("Split Left") { store?.splitFocusedLeft() }
        .shortcut(.splitLeft)
        .disabled(!workroomCommandEnabled(hasTerminal))
      Button("Split Down") { store?.splitFocusedDown() }
        .shortcut(.splitDown)
        .disabled(!workroomCommandEnabled(hasTerminal))
      Button("Split Up") { store?.splitFocusedUp() }
        .shortcut(.splitUp)
        .disabled(!workroomCommandEnabled(hasTerminal))

      // Separate our View items from the system "Enter Full Screen" item that follows.
      Divider()
    }

    // The Editor menu (#900): a file tab's code-editor commands. Each is on only while a file tab
    // showing its text has focus, and the three that edit only while it can be edited, so in a
    // terminal ⌘L and ⌘/ go on to it (they don't reserve their keys from it). The monitor catches
    // ⌘L itself, as it does ⌘P. A file tab in its own window, or in the Quick Terminal, is the one
    // while that window is key.
    CommandMenu("Editor") {
      let fileTab = AppStore.fileTabCommands(store: store, detachedTabID: detachedFocus.keyTabID)
      let editable = fileTab?.isEditable ?? false
      Button(ShortcutAction.goToLine.label) { GoToFile.toggleGoToLine(in: NSApp.keyWindow) }
        .shortcut(.goToLine)
        .disabled(!fileTabCommandEnabled(fileTab?.showsText, for: fileTab))
        .help(ShortcutAction.goToLine.summary)
      Divider()
      Button(ShortcutAction.toggleComment.label) {
        fileTab?.sendEditingCommand(#selector(TextView.toggleComment(_:)))
      }
      .shortcut(.toggleComment)
      .disabled(!fileTabCommandEnabled(editable, for: fileTab))
      .help(ShortcutAction.toggleComment.summary)
      Divider()
      Button(ShortcutAction.indent.label) {
        fileTab?.sendEditingCommand(#selector(TextView.indentLines(_:)))
      }
      .shortcut(.indent)
      .disabled(!fileTabCommandEnabled(editable, for: fileTab))
      .help(ShortcutAction.indent.summary)
      Button(ShortcutAction.outdent.label) {
        fileTab?.sendEditingCommand(#selector(TextView.outdentLines(_:)))
      }
      .shortcut(.outdent)
      .disabled(!fileTabCommandEnabled(editable, for: fileTab))
      .help(ShortcutAction.outdent.summary)
    }

    // The Room menu: everything that acts on the current workroom (its run command, its changes
    // and branch, its pull request, and the workroom itself), after View so it reads as the menu for
    // what the window shows. Every shortcut here is ALSO reserved in `GhosttySurfaceView.isAppShortcut`
    // — without that a focused TUI in an enhanced keyboard mode (Claude/Codex) swallows the keystroke
    // and the menu's key equivalent never fires. The run keys (⌘R / ⌥⌘R / ⇧⌘R) are also handled by
    // the AppDelegate monitor so they fire before the terminal (the monitor consumes them, so no
    // double-fire).
    // Named Room, not Workroom: Release and Nightly's app menu is already "Workroom".
    CommandMenu("Room") {
      // Headed by the workroom it acts on, as the right sidebar's title writes it ("project /
      // workroom", a root its project alone); no heading with nothing selected.
      if let workroomMenuTitle {
        Section(workroomMenuTitle) {
          Divider()
          runItems
        }
      } else {
        runItems
      }

      Divider()
      // The Changes header's commit button.
      Button("Commit…") { store?.requestCommit(store?.inspectorActionTarget) }
        .shortcut(.commit)
        .disabled(!workroomCommandEnabled(canCommit))
      Button("Fetch") { store?.performRemoteAction(.fetch) }
        .shortcut(.fetch)
        .disabled(!workroomCommandEnabled(vcsCanFetch))
      Button("Push") { store?.performRemoteAction(.push) }
        .shortcut(.push)
        .disabled(!workroomCommandEnabled(vcsCanPush))
      Button("Pull with Rebase") { store?.performRemoteAction(.pull) }
        .shortcut(.pullWithRebase)
        .disabled(!workroomCommandEnabled(vcsCanPull))

      // The Pull Request section's actions menu: only while the branch has a pull request.
      if let pullRequest {
        Divider()
        Button("Go to Pull Request") {
          if let url = URL(string: pullRequest.url) { NSWorkspace.shared.open(url) }
        }
        .shortcut(.goToPullRequest)
        .disabled(detachedWindowKey)
        if let draftAction {
          Button(draftAction.label) {
            store?.performPRAction(draftAction, number: pullRequest.number, on: pullRequest.target)
          }
          .shortcut(.changeDraft)
          .disabled(!workroomCommandEnabled(canChangeDraft))
        }
      }

      // The inspector's panes, as View has them (without their shortcuts, which stay View's).
      Divider()
      inspectorPaneToggles(InspectorPanes(store), shortcuts: false)

      Divider()
      Button("Reveal in Finder") {
        if let path = store?.selectedTarget?.path {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
      }
      .shortcut(.revealInFinder)
      .disabled(!workroomCommandEnabled(revealInFinderEnabled))

      // The workroom's own items, as its right-click menu has them (`WorkroomContextMenu`): a root is
      // never labelled or deleted, so these are off for one.
      Divider()
      Button(selectedPair?.workroom.label == nil ? "Set Label…" : "Edit Label…") {
        if let pair = selectedPair {
          store?.modals.pendingWorkroomLabel = PendingWorkroomLabel(
            workroom: pair.workroom, project: pair.project)
        }
      }
      .shortcut(.editLabel)
      .disabled(!workroomCommandEnabled(canLabel))
      if let pair = selectedPair, pair.workroom.label != nil {
        Button("Remove Label") { store?.removeWorkroomLabel(pair.workroom, in: pair.project) }
          .shortcut(.removeLabel)
          .disabled(!workroomCommandEnabled(canLabel))
      }
      // The selected workroom, every terminal of it, into a window of its own (#444).
      Button("Move Workroom into New Window") {
        if let store, let sid = store.selectedTargetID { store.moveWorkroomToNewWindow(sid) }
      }
      .shortcut(.moveWorkroomToNewWindow)
      .disabled(!workroomCommandEnabled(canMoveWorkroom))

      Divider()
      // Through RootView's confirmation, so its title ends in an ellipsis. Not while its setup still
      // runs against the worktree (issue #116).
      Button("Delete Workroom…") {
        if let pair = selectedPair {
          store?.modals.pendingDeletion = PendingWorkroomDeletion(
            workroom: pair.workroom, project: pair.project)
        }
      }
      .shortcut(.deleteWorkroom)
      .disabled(!workroomCommandEnabled(canDelete))
    }

    CommandGroup(after: .pasteboard) {
      // Edit ▸ Find: searches the focused pane — the terminal's scrollback for a terminal pane, or the
      // in-file find for a read-only file viewer. ⌘F opens the find bar; ⌘G / ⇧⌘G step to the next /
      // previous match (wrapping at the ends). All three are reserved in GhosttySurfaceView.isAppShortcut
      // so the menu key-equivalent wins over the terminal even while a TUI in an enhanced keyboard mode
      // (Claude/Codex) is running. Find Next / Previous no-op when no find bar is open. Disabled with no
      // terminal (a workroom always opens with one; a lone file pane is the only gap).
      Divider()
      Button("Find…") { store?.startFindInFocusedPane() }
        .shortcut(.find)
        .disabled(!workroomCommandEnabled(hasTerminal))
      Button("Find Next") { store?.navigateFocusedPaneSearch(forward: true) }
        .shortcut(.findNext)
        .disabled(!workroomCommandEnabled(hasTerminal))
      Button("Find Previous") { store?.navigateFocusedPaneSearch(forward: false) }
        .shortcut(.findPrevious)
        .disabled(!workroomCommandEnabled(hasTerminal))
      // Find in Workroom (#904): searches the text of every file in the scope Go to File uses. The
      // key monitor handles its keys first, so they also close the box from its own field and step
      // through results while it is open. Next/Previous Result step through the last search's
      // results in file tabs without reopening the box.
      Button(ShortcutAction.findInWorkroom.label) { FindInWorkroom.toggle(in: NSApp.keyWindow) }
        .shortcut(.findInWorkroom)
        .disabled(!(workroomCommandEnabled(canGoToFile) || goToFileInAuxiliaryWindow))
        .help(ShortcutAction.findInWorkroom.summary)
      Button(ShortcutAction.nextFindResult.label) {
        FindInWorkroom.step(forward: true, in: NSApp.keyWindow)
      }
      .shortcut(.nextFindResult)
      .disabled(!findInWorkroom.hasResults(for: NSApp.keyWindow))
      .help(ShortcutAction.nextFindResult.summary)
      Button(ShortcutAction.previousFindResult.label) {
        FindInWorkroom.step(forward: false, in: NSApp.keyWindow)
      }
      .shortcut(.previousFindResult)
      .disabled(!findInWorkroom.hasResults(for: NSApp.keyWindow))
      .help(ShortcutAction.previousFindResult.summary)

      // Edit menu: toggle copy-on-select (checkmark reflects state). A divider sets it apart
      // from the standard Cut/Copy/Paste group above, since it governs clipboard behaviour
      // rather than performing an action. No shortcut — it's a set-and-forget preference,
      // mirrored by the Settings checkbox.
      Divider()
      Toggle("Copy on Select", isOn: $copyOnSelect)
        .shortcut(.copyOnSelect)
    }

    // New Window lives at the top of the Window menu (not File) so it sits beside the other
    // window-management commands (Minimize, Zoom, …).
    CommandGroup(before: .windowSize) {
      Button("New Window") { openWindow(value: WindowSeed(id: UUID(), restore: false)) }
        .shortcut(.newWindow)
      // Cycle key focus through the app's windows, the Quick Terminal's too (issue #87). The key
      // monitor catches the keys first, so a terminal can't swallow them; these items make the
      // shortcut visible and mouse-reachable (#148). Always on: with one window it's a no-op.
      Button("Next Window") { WindowRegistry.shared.cycleWindows(forward: true) }
        .shortcut(.nextWindow)
        .disabled(modalBlocked)
      Button("Previous Window") { WindowRegistry.shared.cycleWindows(forward: false) }
        .shortcut(.previousWindow)
        .disabled(modalBlocked)
      Divider()
      // Pop the focused detail panel into a window of its own, or put it back (issue #172). ONE item
      // that flips, rather than two: the two directions are mutually exclusive, the same key does
      // both, and a second permanently-greyed item would be noise. The title-bar buttons and the
      // tear-off drag are the discoverable paths; this makes both keyboard-reachable.
      if let detached = detachedFocus.keyTabID {
        Button("Move back to main window") { AppStore.dockDetachedPane(detached) }
          .shortcut(.movePaneWindow)
      } else if store?.focusedSlotIsPoppedOut == true {
        // The main window shows a popped-out pane's placeholder: this pulls it back into that slot.
        Button("Move back to main window") { store?.detachFocusedPane() }
          .shortcut(.movePaneWindow)
      } else {
        Button("Move pane into new window") { store?.detachFocusedPane() }
          .shortcut(.movePaneWindow)
          .disabled(!workroomCommandEnabled(workroomSelected))
      }
      Divider()
    }

    newItemFileMenuCommands

    // Browser/Finder-style back/forward over the workroom + terminal history (issue #26), plus
    // the jump to the oldest pending notification. Every bound shortcut is reserved from the
    // terminal (GhosttySurfaceView.isAppShortcut) so these key equivalents fire.
    CommandMenu("Go") {
      Button("Back") { store?.navigateBack() }
        .shortcut(.back)
        .disabled(!workroomCommandEnabled(canNavigateBack))
      Button("Forward") { store?.navigateForward() }
        .shortcut(.forward)
        .disabled(!workroomCommandEnabled(canNavigateForward))

      // Go to File (#903): the key window's, a popped-out pane's or the Quick Terminal's too.
      // The key monitor handles ⌘P first, so the key still opens the box while this is off, to say
      // the selection is not a repository.
      Divider()
      Button(ShortcutAction.goToFile.label) { GoToFile.toggle(in: NSApp.keyWindow) }
        .shortcut(.goToFile)
        .disabled(!(workroomCommandEnabled(canGoToFile) || goToFileInAuxiliaryWindow))
        .help(ShortcutAction.goToFile.summary)

      // Scroll the focused terminal to the top/bottom of its scrollback (issue #42). ⌘↑/⌘↓ — the
      // menu key-equivalent fires before the terminal, so it works even in an enhanced-keyboard TUI.
      // Disabled when no terminal is focused: a file tab then gets ⌘↑/⌘↓, to its start and end.
      Divider()
      Button("Scroll to Top") { store?.scrollFocusedTerminalToTop() }
        .shortcut(.scrollToTop)
        .disabled(!workroomCommandEnabled(store?.canScrollFocusedTerminal))
      Button("Scroll to Bottom") { store?.scrollFocusedTerminalToBottom() }
        .shortcut(.scrollToBottom)
        .disabled(!workroomCommandEnabled(store?.canScrollFocusedTerminal))

      // Cycle terminal tabs (⌥⌘←/→) and workrooms (⇧⌥⌘←/→) (issue #29). The keys are caught by
      // the AppDelegate monitor so they fire before the terminal; shown here for discoverability (the
      // monitor consumes them, so no double-fire — like Room ▸ Run). Disabled when there's nothing
      // to cycle between (≤1 tab).
      Divider()
      Button("Next Terminal Tab") { store?.cycleTerminalTab(forward: true) }
        .shortcut(.nextTerminalTab)
        .disabled(!workroomCommandEnabled(multiplePositionedTabs))
      Button("Previous Terminal Tab") { store?.cycleTerminalTab(forward: false) }
        .shortcut(.previousTerminalTab)
        .disabled(!workroomCommandEnabled(multiplePositionedTabs))
      Button("Next Workroom") { store?.cycleWorkroomTab(forward: true) }
        .shortcut(.nextWorkroomTab)
        .disabled(!workroomCommandEnabled(multipleWorkroomTabs))
      Button("Previous Workroom") { store?.cycleWorkroomTab(forward: false) }
        .shortcut(.previousWorkroomTab)
        .disabled(!workroomCommandEnabled(multipleWorkroomTabs))

      // The tabs by position (#148): the key monitor handles the keys first (Focus Terminal Tab and
      // Switch to Workroom, ⌘1–9 / ⌥⌘1–9 by default), so these items show them and make each
      // tab mouse-reachable, named as its chip is.
      Menu("Terminal Tab") {
        ForEach(Array(terminalTabTitles.enumerated()), id: \.offset) { index, title in
          Button(title) { store?.focusTerminalTab(at: index) }
            .shortcut(ShortcutAction.terminalTabs[index])
            .disabled(detachedWindowKey)
        }
      }
      .disabled(!workroomCommandEnabled(positionedTabIDs.map { !$0.isEmpty }))
      Menu("Workroom") {
        ForEach(Array((workroomTabTitles ?? []).enumerated()), id: \.offset) { index, title in
          Button(title) { _ = store?.focusWorkroomTab(at: index) }
            .shortcut(ShortcutAction.workroomTabs[index])
            .disabled(detachedWindowKey)
        }
      }
      .disabled(!workroomCommandEnabled(workroomTabTitles.map { !$0.isEmpty }))

      // Move focus between split panes (issue #3); the key monitor handles the keys first.
      Divider()
      ForEach(ShortcutAction.paneFocus, id: \.self) { action in
        Button(action.label) { _ = action.paneDirection.map { store?.focusPane($0) } }
          .shortcut(action)
          .disabled(!workroomCommandEnabled(hasTerminal))
      }

      // The quick switchers (issue #132, D11), by recency rather than position — here because a
      // shortcut nobody can see is a shortcut nobody uses, and because this is the only way to reach
      // the feature with the mouse. Both key equivalents track their `Defaults` chord.
      //
      // The action goes through the key window, not this menu's focused store — see
      // `QuickSwitcher.stepFromKeyWindow`. Enablement is load-bearing rather than cosmetic: the monitor
      // consumes the keystroke whenever it switched, so these key equivalents are reached only in the
      // pass-through cases, and a disabled item drops its key equivalent — which is what keeps ⌃⇥
      // reaching a TUI in a single-pane workroom instead of being eaten by a menu that would no-op.
      //
      // Set both preferences to the same chord and these two items share a key equivalent; AppKit fires
      // the first enabled match, which is Workrooms — the same tie-break `QuickSwitcherKey.classify`
      // makes, so the menu and the monitor agree even in that configuration.
      //
      // The detached-window gate rides the same mechanism: a popped-out window is not in the registry,
      // so `switcherGate` hands it `.passThrough` and these would no-op anyway — disabling them frees
      // the key equivalent, which is what lets ⌃⇥ reach the detached pane's own TUI (issue #172).
      Divider()
      Button("Last-Used Workroom") { QuickSwitcher.stepFromKeyWindow(.workrooms) }
        .shortcut(.lastUsedWorkroom)
        .disabled(!workroomCommandEnabled(canSwitchWorkrooms))
      Button("Last-Used Pane") { QuickSwitcher.stepFromKeyWindow(.panes) }
        .shortcut(.lastUsedPane)
        .disabled(!workroomCommandEnabled(canSwitchFlatPanes ?? multiplePositionedTabs))

      Divider()

      // ⇧⌘N: jump to the oldest pending notification (bottom of the panel). Opening dismisses it,
      // so repeated presses walk the backlog oldest→newest. Disabled when there are none.
      Button("Next Notification") {
        store?.openOldestNotification()
      }
      .shortcut(.nextNotification)
      .disabled(!workroomCommandEnabled(hasNotifications))

      // ⇧⌘M: the terminal that has waited longest for the user, across every window (#358);
      // repeating it steps through the rest. Next Notification goes through unread notifications.
      Button("Go to Terminal That Needs You") {
        if !ProgramStatusAlerts.shared.goToNextWaiting(from: WindowRegistry.shared.frontHost) {
          NSSound.beep()
        }
      }
      .shortcut(.goToWaitingTerminal)
      .disabled(!workroomCommandEnabled(hasWaitingTerminals))
      .help(
        "Go to the terminal waiting longest for you (Next Notification goes through unread "
          + "notifications)")

      // ⇧⌘A: the window's Agents tab, focused wherever it is, or a new one standalone (#754), only
      // while its lab is on.
      if agentsLab {
        Button("Agents") { store?.showAgentsTab() }
          .shortcut(.agentsTab)
          .disabled(modalBlocked || detachedWindowKey || store == nil)
          .help(ShortcutAction.agentsTab.summary)
        // ⌥⌘A, the Agents panel (#764): global, so in Release the registered hotkey consumes it
        // before it reaches the menu, as Quick Terminal's does, and in a Debug run this item is
        // what answers it. Needs no window.
        Button("Agents Panel") { AgentsPanelController.shared.toggle() }
          .shortcut(.agentsPanel)
          .disabled(modalBlocked)
          .help(ShortcutAction.agentsPanel.summary)
      }
    }
  }

  /// Go ▸ Terminal Tab's titles, read without observing them: a title changes at a spinner's rate,
  /// and observing it would rebuild the whole menu bar on every frame. The items follow the
  /// published ids (added, closed, reordered tabs), and `MenuBarRefresh` re-evaluates this body each
  /// time a menu opens, so the names are current when they're seen.
  private var terminalTabTitles: [String] {
    _ = MenuBarRefresh.shared.opens
    guard let ids = positionedTabIDs, !ids.isEmpty, let store else { return [] }
    return store.positionedTabTitles(ids)
  }

  /// The tabs ⌘1–9 go to: the title bar's with flat tabs on, whatever the selected workroom shows,
  /// else that workroom's.
  private var positionedTabIDs: [UUID?]? { flatTabIDs ?? terminalTabIDs }

  /// Whether the tab shortcuts have more than one tab to go through.
  private var multiplePositionedTabs: Bool? { positionedTabIDs.map { $0.count > 1 } }

  /// " in fix-auth", for the File menu's Close Other Tabs and Close All Tabs with flat tabs on. Read
  /// as each menu opens, as the titles above are.
  private var closeScope: String {
    _ = MenuBarRefresh.shared.opens
    let name = store.flatMap { store in store.selectedTarget.flatMap(store.tabScopeName(for:)) }
    return name.map { " in \($0)" } ?? ""
  }

  /// Settings ▸ Keyboard Shortcuts (#148), whether the Settings window was open already or not.
  private func showKeyboardShortcuts() {
    SettingsRoute.shared.show(pane: .keyboardShortcuts)
    openSettings()
  }

  private static var appName: String { ShortcutAction.appName }
}

extension View {
  /// The key equivalent `action` is bound to now (#148, ADR 0076), or
  /// none when it's unset or `action` is nil. Reads `Shortcuts.shared`, so a menu or view using it
  /// follows every change made in Settings.
  @MainActor
  func shortcut(_ action: ShortcutAction?) -> some View {
    keyboardShortcut(
      action.flatMap { Shortcuts.shared.table.chord(for: $0) }?.keyboardShortcut)
  }
}
