import Defaults
import DesignSystem
import Foundation
import WorkroomDomain

// MARK: - Dotted key names cannot be OBSERVED (measured 2026-09-03)
//
// Twelve keys below carry a dot in their `UserDefaults` name (`"sidebar.visible"`,
// `"inspector.width"`, `"app.lastSeenVersion"`, …), which is why every launch logs a dozen
// `[Defaults] The key name must be ASCII, not start with @, and cannot contain a dot (.)` faults.
//
// That warning is not cosmetic. `Defaults` observes a key with raw KVO
// (`suite.addObserver(self, forKeyPath: name, …)`, `Observation.swift:177`), and `UserDefaults` KVO
// treats a dot as a KEY-PATH SEPARATOR — so it looks for a `sidebar` container with a `visible`
// member instead of a key literally named `sidebar.visible`, and the observation silently never
// fires. Measured directly, not inferred: writing a flat key notified its observer, writing a
// dotted key notified nothing, and both values read back correctly. Storage works; notification
// does not.
//
// **No live bug today, and that is the only reason these names still stand:** none of the dotted
// keys is observed anywhere — no `@Default(…)`, no `Defaults.observe(…)`, no `Defaults.publisher(…)`
// (audited across `Views/` and `Core/`). Every one is read and written imperatively, which works
// fine.
//
// **So the rule is: do NOT attach `@Default`, `Defaults.observe` or `Defaults.publisher` to any key
// whose name contains a dot.** It will compile, run, and silently never update — the worst failure
// shape there is. Rename the key (and migrate the stored value, or the user loses that setting on
// upgrade) BEFORE observing it. Renaming all twelve pre-emptively was considered and deliberately
// not done: it rewrites persisted user state to remove log noise and a latent trap, which is a poor
// trade immediately before a release.
//
// New keys should simply avoid the dot — prefer `sidebarVisible` over `sidebar.visible`.

// MARK: - A `Defaults.observe` closure must be `@Sendable`
//
// The change arrives on whichever thread delivers it, which needn't be the main one or the one that
// wrote it. Written in a `@MainActor` type without `@Sendable`, the closure is isolated to the main
// actor, and Swift traps as it is entered on any other thread, before a `Thread.isMainThread` check
// or a `Task { @MainActor in … }` inside it can run. The compiler doesn't warn.
// `OffMainPreferenceChangeTests` covers each one: add to it with a new observer.

/// A project's "Run command" config (issue #7). Configured per PROJECT (keyed by the project's
/// absolute path in `Defaults[.runCommands]`), but executed in the SELECTED WORKROOM's directory.
/// `Codable` → `Defaults` serialises it as JSON. The field names (`command`/`autoRun`) and the key
/// string (`runCommands`) are a stored-data contract: changing either silently drops every user's
/// saved config on upgrade, so keep them byte-for-byte stable once shipped.
struct RunConfig: Codable, Hashable, Defaults.Serializable {
  var command: String
  var autoRun: Bool

  static let empty = RunConfig(command: "", autoRun: false)

  /// True when there's a non-blank command to run.
  var hasCommand: Bool { !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// Host options (#575) are stored as JSON, as `RunConfig` is: their field and case names are the
/// stored-data contract (`HostOptionsTests.testStoredOptionsDecode`).
extension HostOptions: Defaults.Serializable {}

/// A host is stored as a string: `local` for this Mac, else the remote host's id
/// (`UUID.uuidString`), the stored-data contract of the hosts keys
/// (`AgentHooksInstallerTests.testStoredHostsRead`). A string that is neither is dropped on read.
extension HostID: Defaults.Serializable {
  public static let bridge = HostIDBridge()
}

public struct HostIDBridge: Defaults.Bridge, Sendable {
  public typealias Value = HostID
  public typealias Serializable = String

  public func serialize(_ value: HostID?) -> String? {
    switch value {
    case .local: "local"
    case .remote(let id): id.uuidString
    case nil: nil
    }
  }

  public func deserialize(_ object: String?) -> HostID? {
    guard let object else { return nil }
    return object == "local" ? .local : UUID(uuidString: object).map(HostID.remote)
  }
}

/// The single source of truth for every persisted preference: each `Key` owns both the
/// UserDefaults key string *and* the default value, so a default lives in exactly one place
/// (no more duplicating it across an enum getter and every `@Default`/`@AppStorage` site).
/// Read via `@Default(.foo)` in SwiftUI views and `Defaults[.foo]` everywhere else.
///
/// The key *strings* must stay byte-for-byte what they were under the old `@AppStorage`/enum-wrapper
/// storage so existing users' stored preferences carry over on upgrade. Sparkle's
/// `SUEnableAutomaticChecks` is deliberately absent — it's owned by `SPUUpdater`, not us.
extension Defaults.Keys {
  /// Parent folder last used for each ssh destination, also supplies the recent hosts list.
  static let sshHostParents = Key<[String: String]>("sshHostParents", default: [:], suite: .app)
  /// Appearance: System (follows the OS) / Light / Dark. Stored as the bare raw string via
  /// `AppearanceMode: PreferRawRepresentable`. Until #733 this was `themePreference`;
  /// `ThemeService.upgradeThemeSettings` carries an old value across at launch.
  static let appearance = Key<AppearanceMode>("appearance", default: .system, suite: .app)

  /// The light theme's name: the theme used while the appearance is light (#733). Chosen apart from
  /// the dark theme; choosing a theme family sets both. Resolved, with its own fallback to Workroom
  /// Light, by `ThemeService.activeThemeName`. Replaces the single `themeFamily` setting, which
  /// `ThemeService.upgradeThemeSettings` carries across at launch.
  static let lightTheme = Key<String>(
    "lightTheme", default: ThemeCatalog.defaultFamily.light, suite: .app)

  /// The dark theme's name: the theme used while the appearance is dark (#733). See `lightTheme`.
  static let darkTheme = Key<String>(
    "darkTheme", default: ThemeCatalog.defaultFamily.dark, suite: .app)

  /// Glass (#725): how much of the theme background the frosted main window keeps, terminals
  /// included, 70–100%. 100% (the default) is opaque, which is Glass off. Independent of the theme.
  /// Whether a window actually draws frosted is `GlassResolver`'s call, not this key's.
  static let glassOpacity = Key<Double>(
    "glassOpacity", default: GlassResolver.opacityRange.upperBound, suite: .app)

  /// The themes the user has starred, by name (`ThemeFavourites`). A name counts on whichever side
  /// the theme is on. A theme that's gone keeps its star and is listed again when it comes back.
  static let favouriteThemes = Key<Set<String>>("favouriteThemes", default: [], suite: .app)

  /// The theme families the user has starred, by name, apart from `favouriteThemes`.
  static let favouriteFamilies = Key<Set<String>>("favouriteFamilies", default: [], suite: .app)

  /// Whether the theme lists show only favourites: one setting for the ⌘⇧K picker and Settings ▸
  /// Themes, kept between openings.
  static let themeFavouritesOnly = Key<Bool>("themeFavouritesOnly", default: false, suite: .app)

  /// The theme setting for one side: `lightTheme` or `darkTheme`.
  static func theme(for side: ThemeSide) -> Key<String> {
    switch side {
    case .light: lightTheme
    case .dark: darkTheme
    }
  }

  /// Copy a finished terminal selection to the pasteboard automatically (xterm/iTerm2 convention).
  static let copyOnSelect = Key<Bool>("copyOnSelect", default: true, suite: .app)

  /// Confirm before quitting (quitting tears down every terminal with no undo).
  static let confirmOnQuit = Key<Bool>("confirmOnQuit", default: true, suite: .app)

  /// What quitting does to running dev servers (#522, Q9–Q12): ask the first time (the answer is
  /// kept here), keep them running, or stop them. Settings ▸ General.
  static let quitWithRunningServers = Key<QuitWithRunningServers>(
    "quitWithRunningServers", default: .ask, suite: .app)

  /// Confirm before closing a terminal (closing kills its shell and any running process, no undo).
  static let confirmOnCloseTerminal = Key<Bool>(
    "confirmOnCloseTerminal", default: true, suite: .app)

  /// New local terminals set `TERM=xterm-ghostty` rather than `xterm-256color`. Off by default,
  /// because only this Mac has the `xterm-ghostty` entry, and only through `TERMINFO`: setuid
  /// programs (macOS's `top`), `sudo` and `ssh` cannot find it. Remote workrooms ignore this: they
  /// use `xterm-ghostty` once Workroom has installed its entry on the host, and `xterm-256color`
  /// until then (the host's daemon decides, ADR 0074). Settings ▸ Terminal.
  static let terminalReportsGhostty = Key<Bool>(
    "terminalReportsGhostty", default: false, suite: .app)

  /// "Resume programs after a restart" (ADR 0082, #827), Settings ▸ Terminal: a pane whose session
  /// is gone runs again the program its record names. On by default. Read only through
  /// `ProgramResume`, the one place the app asks it.
  static let resumePrograms = Key<Bool>("resumePrograms", default: true, suite: .app)
  /// Settings ▸ Labs ▸ Agents (#754): the experimental Agents feature, app-wide. Off by default.
  /// Read only through `AgentsLab`, the one gate the feature checks.
  static let agentsLab = Key<Bool>("agentsLab", default: false, suite: .app)
  /// Whether this Mac wants Workroom's hooks for Claude Code and Codex (#768, #769): never
  /// offered, the offer dismissed, or installed. Read and written only through
  /// `AgentHooksInstaller`.
  static let agentHooks = Key<AgentHooksChoice>(
    "agentHooks", default: .notOffered, suite: .app)
  /// Whether this app's want of the hooks may be recorded on this Mac: marked as an install is
  /// about to start, unmarked once a removal went through (`AgentHooksInstaller`).
  static let agentHooksOnMac = Key<Bool>("agentHooksOnMac", default: false, suite: .app)
  /// The hosts this app's want of the hooks may be recorded on, by the same rule.
  static let agentHooksHosts = Key<[HostID]>("agentHooksHosts", default: [], suite: .app)
  /// Where Settings ▸ Labs ▸ Remove (`remove --all`) hasn't gone through yet: this Mac (`.local`)
  /// and each host it hadn't reached, each dropped once its removal there went through.
  static let agentHooksRemoveEverywhere = Key<[HostID]>(
    "agentHooksRemoveEverywhere", default: [], suite: .app)
  /// The hosts (`WorkroomSkill.key`) Claude Code's resume hook (#828) may be on: each is marked as
  /// an install is about to start there, and unmarked once a removal there went through with
  /// `resumePrograms` off (`ClaudeResumeHook`).
  static let claudeResumeHookHosts = Key<[String]>(
    "claudeResumeHookHosts", default: [], suite: .app)
  /// Whether Claude Code's resume hook may be on this Mac, by the same rule.
  static let claudeResumeHookOnMac = Key<Bool>(
    "claudeResumeHookOnMac", default: false, suite: .app)

  /// The terminal's font and cursor (Settings ▸ Terminal), written into the generated
  /// `ghostty.conf` by `TerminalTypography.configLines`. Each default writes no line.
  /// The font family; "" is libghostty's built-in JetBrains Mono.
  static let terminalFontFamily = Key<String>(
    "terminalFontFamily", default: TerminalTypography.defaults.family, suite: .app)
  /// CSS-style weight, 100–900.
  static let terminalFontWeight = Key<Int>(
    "terminalFontWeight", default: TerminalTypography.defaults.weight, suite: .app)
  static let terminalFontItalic = Key<Bool>(
    "terminalFontItalic", default: TerminalTypography.defaults.italic, suite: .app)
  /// Points.
  static let terminalFontSize = Key<Double>(
    "terminalFontSize", default: TerminalTypography.defaults.size, suite: .app)
  /// A multiple of the font's own line height.
  static let terminalLineHeight = Key<Double>(
    "terminalLineHeight", default: TerminalTypography.defaults.lineHeight, suite: .app)
  static let terminalCursorShape = Key<TerminalCursorShape>(
    "terminalCursorShape", default: TerminalTypography.defaults.cursorShape, suite: .app)
  static let terminalCursorBlinks = Key<Bool>(
    "terminalCursorBlinks", default: TerminalTypography.defaults.cursorBlinks, suite: .app)

  /// File tabs' font, caret and wrap (Settings ▸ Editor, #895), read through `EditorTypography`.
  /// The font family; "" (saved when the editor could follow the terminal's) is the bundled one.
  static let editorFontFamily = Key<String>(
    "editorFontFamily", default: EditorTypography.defaults.family, suite: .app)
  /// Points.
  static let editorFontSize = Key<Double>(
    "editorFontSize", default: EditorTypography.defaults.size, suite: .app)
  /// A multiple of the font's own line height.
  static let editorLineHeight = Key<Double>(
    "editorLineHeight", default: EditorTypography.defaults.lineHeight, suite: .app)
  static let editorCaretShape = Key<EditorCaretShape>(
    "editorCaretShape", default: EditorTypography.defaults.caretShape, suite: .app)
  static let editorCaretBlinks = Key<Bool>(
    "editorCaretBlinks", default: EditorTypography.defaults.caretBlinks, suite: .app)
  /// Whether a file tab wraps long lines, unless View ▸ Soft Wrap says otherwise for it.
  static let editorSoftWrap = Key<Bool>(
    "editorSoftWrap", default: EditorTypography.defaults.softWrap, suite: .app)
  /// Settings ▸ Editor's Indentation and On Save (#900), read through `EditorSettings.current`. A
  /// workroom's `.editorconfig` overrides each of them (ADR 0091).
  static let editorIndentStyle = Key<EditorIndentStyleSetting>(
    "editorIndentStyle", default: .detect, suite: .app)
  /// Columns per indent level; 0 is Detect.
  static let editorIndentWidth = Key<Int>("editorIndentWidth", default: 0, suite: .app)
  /// How many columns a tab is drawn across.
  static let editorTabWidth = Key<Int>("editorTabWidth", default: 4, suite: .app)
  static let editorTrimTrailingWhitespace = Key<Bool>(
    "editorTrimTrailingWhitespace", default: false, suite: .app)
  static let editorInsertFinalNewline = Key<Bool>(
    "editorInsertFinalNewline", default: false, suite: .app)
  /// Settings ▸ Editor's Auto Save (#931), read through `FileAutoSave.current`.
  static let editorAutoSave = Key<FileAutoSave.Mode>("editorAutoSave", default: .off, suite: .app)
  /// After Delay's wait after the last edit, in milliseconds.
  static let editorAutoSaveDelay = Key<Int>(
    "editorAutoSaveDelay", default: FileAutoSave.defaultDelay, suite: .app)
  /// Whether a Markdown file opens rendered (its preview) rather than as source, unless its tab's
  /// Source/Preview switch says otherwise: Settings ▸ Editor.
  static let markdownOpensPreview = Key<Bool>("markdownOpensPreview", default: true, suite: .app)
  /// The app each text file type had before Settings ▸ Editor's Open text files in Workroom made
  /// Workroom its default, by type identifier, as the app's path: turning it off gives each back
  /// (#949, ADR 0092).
  static let textFileAppsBefore = Key<[String: String]>(
    "textFileAppsBefore", default: [:], suite: .app)

  /// The host options every boxd and exe.dev workroom is created with (#575, ADR 0065), keyed by
  /// `HostKind.hostOptionsKey`: Settings ▸ Remote Hosts.
  static let hostOptions = Key<[String: HostOptions]>("hostOptions", default: [:], suite: .app)
  /// One project's host options, over Settings', keyed by the project's absolute path, then by
  /// `HostKind.hostOptionsKey`: Settings ▸ Projects.
  static let projectHostOptions = Key<[String: [String: HostOptions]]>(
    "projectHostOptions", default: [:], suite: .app)

  /// CPUs and memory (`8G`) each container workroom gets (#309), over the defaults
  /// `RemoteHosts.resources` picks. Hidden: `defaults write <bundle id> containerCPUs -int 6`.
  static let containerCPUs = Key<Int?>("containerCPUs", default: nil, suite: .app)
  static let containerMemory = Key<String?>("containerMemory", default: nil, suite: .app)

  /// Close a finished create's checklist by itself after a few seconds, rather than wait for Done
  /// (#483). Off by default.
  static let closeCreationPaneWhenDone = Key<Bool>(
    "closeCreationPaneWhenDone", default: false, suite: .app)

  /// The screen edge the Quick Terminal slides in from (Settings ▸ Terminal).
  static let quickTerminalEdge = Key<QuickTerminalEdge>(
    "quickTerminalEdge", default: .top, suite: .app)

  /// Where along its edge the Quick Terminal sits: its centre as a fraction of the edge's length,
  /// 0.5 centred. Set by dragging it, or resizing it from a side.
  static let quickTerminalOffset = Key<Double>("quickTerminalOffset", default: 0.5, suite: .app)

  /// Slide the Quick Terminal away when it loses focus (Settings ▸ Terminal). On by default.
  static let quickTerminalHidesWhenUnfocused = Key<Bool>(
    "quickTerminalHidesWhenUnfocused", default: true, suite: .app)

  /// The folder a new Quick Terminal shell started in before "New terminals open in" replaced it
  /// (ADR 0077). Read once, by `migrateNewTerminalDirectory`, and left for an older build.
  static let quickTerminalDirectory = Key<String>(
    "quickTerminalDirectory", default: "", suite: .app)

  /// "New terminals open in": the folder a terminal with no project starts in, a standalone
  /// terminal's or the Quick Terminal's (ADR 0077); "" = the home folder.
  static let newTerminalDirectory = Key<String>(
    "newTerminalDirectory", default: "", suite: .app)

  /// The folder new projects start in (Settings ▸ General): where "Clone a repository…" clones to
  /// and "Create new directory…" creates in, and where "Choose…" opens (#620); "" = the home folder.
  static let defaultProjectFolder = Key<String>("defaultProjectFolder", default: "", suite: .app)

  /// Dim every pane that isn't the focused one (issue #162). On by default — the scrim is what makes
  /// the active terminal read instantly in a split; off keeps every pane at full contrast.
  static let dimUnfocusedPanes = Key<Bool>("dimUnfocusedPanes", default: true, suite: .app)

  /// Whether the window's title bar shows its tabs (one per workroom, standalone terminal or group
  /// with a terminal). On by default. Off leaves the open-workroom and new-workroom buttons where a
  /// window with no tabs has them; the sidebar's Open Tabs view still lists what is open, and the
  /// workroom-tab shortcuts still switch in the same order. Shown as "Show tabs in the title bar" in
  /// Settings and as "Show Tabs" in the title bar's right-click menu
  /// (`TitlebarContextMenu`); app-wide, so every window follows it live.
  static let showTitleBarTabs = Key<Bool>("showTitleBarTabs", default: true, suite: .app)

  /// Whether the title bar has a tab per workroom, with its own tabs in a strip above its panes, or
  /// every tab in one row (#1005). Settings shows the opposite, as "Show grouped tabs in title bar":
  /// on there is false here. App-wide, read through `TabGroupingSetting`. Nil only until the first
  /// launch decides (`decideAtLaunch`): false for a new install, true for one that has run before.
  static let groupTabsByWorkroom = Key<Bool?>("groupTabsByWorkroom", suite: .app)
  /// Whether a workroom's or terminal group's flat tabs fold behind its name as its panes leave the
  /// screen (#1005): Settings ▸ Appearance, held by `TabGroupingSetting`. On by default, or a row of
  /// every workroom's tabs soon outgrows the title bar. Off, each stays as the user last had it.
  static let collapseIdleTerminalGroups = Key<Bool>(
    "collapseIdleTerminalGroups", default: true, suite: .app)

  /// Whether a terminal's tab shows the folder it is in after its program (`TabTerminalTitle`), in
  /// the title bar and the tab strips. Shown as "Show current working directory on tabs". A pane's
  /// own title bar and the sidebar show it either way.
  static let showTabFolders = Key<Bool>("showTabFolders", default: true, suite: .app)

  /// Re-even a split's dividers whenever a pane is added to or removed from it (issue #126). On by
  /// default: a third pane otherwise lands at a quarter width, and removing one leaves the survivors
  /// budgeted for a pane that's gone. Only dividers along the axis of the pane that joined or left
  /// move, and a workroom split weights each workroom by its terminals along that axis
  /// (`AppStore.workroomLeafSlots`). Off keeps every divider where it is. Shown as "Automatically
  /// resize splits evenly".
  static let autoResizeSplitsEvenly = Key<Bool>(
    "autoResizeSplitsEvenly", default: true, suite: .app)

  /// Whether the right-hand inspector (Changes / Files / Pull Request) is open. The stored key is
  /// still `showNotificationsInspector` for back-compat — the inspector used to carry a Notifications
  /// section (moved to the left sidebar, issue #118), but the persisted user state is preserved.
  static let showInspector = Key<Bool>("showNotificationsInspector", default: false, suite: .app)

  /// The selected top-level section in the right activity bar (the vertical icon rail), so it reopens
  /// where you left it. Stored as the bare raw string via `ActivitySection: PreferRawRepresentable`;
  /// a stored value matching no case falls back to `.changes`. Which *pane* the inspector shows;
  /// whether the pane is visible at all is `showInspector`.
  static let activeInspectorSection = Key<ActivitySection>(
    "inspector.activeSection", default: .changes, suite: .app)

  /// Inline terminal agent (issue #49): always on — a failed command can be diagnosed by the local
  /// `claude`/`codex` CLI and a fix suggested in the pane's status bar. (No enable toggle; automatic
  /// vs manual diagnosis is `terminalCodingAgentAutoDiagnose`.)
  /// When on, an eligible failure diagnoses automatically; otherwise the status bar waits for a click.
  /// Set the first time the user accepts the "auto-diagnose next time?" prompt.
  static let terminalCodingAgentAutoDiagnose = Key<Bool>(
    "terminalAgentAutoDiagnose", default: false, suite: .app)
  /// Whether the one-time "auto-diagnose from now on?" prompt has been shown (after the first manual
  /// Diagnose). Prevents re-asking on every manual diagnosis.
  static let terminalCodingAgentAutoDiagnosePrompted = Key<Bool>(
    "terminalAgentAutoDiagnosePrompted", default: false, suite: .app)
  /// An absent preference keeps window usage on across the switch to CodexBar.
  static let usageInWindowFooter = Key<Bool?>("usageInWindowFooter", suite: .app)
  static let dashboardWindowPreferences = Key<DashboardWindowPreferences>(
    "dashboardWindowPreferences", default: .init(), suite: .app)
  static let dashboardPaneLinks = Key<DashboardPaneLinks>(
    "dashboardPaneLinks", default: DashboardPaneLinks(), suite: .app)
  /// A native meter was displayed. Never store its value, provider or account for migration.
  static let nativeUsageDisplayed = Key<Bool>("nativeUsageDisplayed", default: false, suite: .app)
  static let nativeUsageMigrationChecked = Key<Bool>(
    "nativeUsageMigrationChecked", default: false, suite: .app)
  /// Coding-agent usage in a pane's footer while an agent runs in it (#480). Off by default.
  static let usageInPaneFooter = Key<Bool>("usageInPaneFooter", default: false, suite: .app)
  /// Set the first time Claude is seen running in a pane, so the footer's one-time "Enable usage…" for
  /// the status-line bridge survives a relaunch until the bridge is enabled (#480).
  static let claudeSessionSeen = Key<Bool>("claudeSessionSeen", default: false, suite: .app)
  /// The user chose "Don't Ask Again" on the footer's "Enable usage…" (#480): the footer stops
  /// offering the status-line bridge, and Settings ▸ AI Agents ▸ Usage offers it instead.
  static let claudeUsageDeclined = Key<Bool>("claudeUsageDeclined", default: false, suite: .app)
  static let codexBarExecutable = Key<String?>("codexBarExecutable", suite: .app)
  static let usageSetupDismissed = Key<Bool?>("usageSetupDismissed", suite: .app)
  #if DEBUG
    static let codexBarFixtureRoot = Key<String?>("codexBarFixtureRoot", suite: .app)
  #endif
  /// The Workroom skill for Claude Code and Codex (#697): on, `WorkroomSkill` installs it on this
  /// Mac and each host's connect on that host; off, it is removed. Off by default, so Workroom
  /// writes into a coding agent's config only once asked to (ADR 0050).
  static let installWorkroomSkill = Key<Bool>("installWorkroomSkill", default: false, suite: .app)
  /// The hosts (`WorkroomSkill.key`) Workroom's skill may be on: each is marked as an install is
  /// about to start there, and unmarked once a removal there went through, or found nothing,
  /// with the setting off. A build that never had it on marks none, so a Dev build left at the
  /// default never takes away the skill a Nightly beside it installed on a shared host.
  static let workroomSkillHosts = Key<[String]>("workroomSkillHosts", default: [], suite: .app)
  /// Whether Workroom's skill may be on this Mac, by the same rule (`WorkroomSkill.reconcile`).
  static let workroomSkillOnMac = Key<Bool>("workroomSkillOnMac", default: false, suite: .app)
  /// Mask common secret shapes in captured output before it's sent to the agent. On by default.
  static let terminalCodingAgentRedactSecrets = Key<Bool>(
    "terminalAgentRedactSecrets", default: true, suite: .app)
  /// Preferred agent backend: "auto" (claude, else codex), "claude", or "codex".
  static let terminalCodingAgentBackend = Key<String>(
    "terminalAgentBackend", default: "auto", suite: .app)
  /// Model for the inline (no-tools) diagnosis. A fast, cheap model is plenty for a bounded
  /// error diagnosis and avoids the user's default (often Opus) running on every failure. Empty =
  /// let the CLI pick its default. (Issue #49 cost optimisation.)
  static let terminalCodingAgentModel = Key<String>(
    "terminalAgentModel", default: "claude-haiku-4-5-20251001", suite: .app)

  /// The docked right inspector's remembered column width. `.inspector` resets to its `ideal`
  /// width every time it's re-shown, so we feed this back as the ideal — hiding and re-showing
  /// (and relaunching) restores the user's last width instead of snapping back to 300. Written
  /// from the live width measurement, clamped to the `.inspectorColumnWidth` min/max range.
  static let inspectorWidth = Key<Double>("inspector.width", default: 300, suite: .app)

  /// The docked Projects sidebar's remembered column width. The sidebar is a custom resizable column
  /// (`SidebarColumn`, not `NavigationSplitView`'s native one), so its width is persisted here and
  /// fed back on launch — mirrors `inspectorWidth`. Clamped to the column's min/max when applied.
  static let sidebarWidth = Key<Double>("sidebar.width", default: 270, suite: .app)

  /// Whether the Projects sidebar column is shown, mirroring `showInspector`. Persisted so closing
  /// it survives a relaunch — previously session-only (reset to visible on every launch).
  static let sidebarVisible = Key<Bool>("sidebar.visible", default: true, suite: .app)

  /// Whether the notifications menu bar item is shown (issue #33). On by default.
  static let showMenuBarItem = Key<Bool>("showMenuBarItem", default: true, suite: .app)

  /// Whether the menu bar item shows the pending count beside its logo. Off by default: the logo
  /// turning yellow already says something is pending.
  static let showMenuBarCount = Key<Bool>("showMenuBarCount", default: false, suite: .app)

  /// Alert, and count in the Dock badge, when a program in a terminal waits on the user (#358).
  /// Off leaves the marks and the menu bar's list; programs' own notifications are unchanged.
  static let notifyWhenTerminalNeedsMe = Key<Bool>(
    "notifyWhenTerminalNeedsMe", default: true, suite: .app)

  /// Alert when a program in a terminal nobody is looking at finishes its turn. On, it replaces
  /// the program's own notification after the turn (Claude Code's "waiting for your input"); off,
  /// that notification is dropped all the same, since the ✓ says it (#875).
  static let notifyWhenTurnFinishes = Key<Bool>(
    "notifyWhenTurnFinishes", default: true, suite: .app)

  /// Load remote author/reviewer avatars — Gravatar (by commit-author email) and
  /// `github.com/<login>.png`. On by default. Off ⇒ only the coloured initials chip renders and NO
  /// avatar image request is made, so opening an untrusted repo's History never beacons the viewer's
  /// IP + an author-email hash to gravatar.com. A privacy control (issue #59 review); the initials
  /// fallback is always the same one used for unknown/404 avatars, so nothing else changes.
  static let loadRemoteAvatars = Key<Bool>("loadRemoteAvatars", default: true, suite: .app)

  /// The persisted selected sidebar target as a `TargetID.encoded` string, or nil (issue #14).
  static let sidebarSelection = Key<String?>("sidebar.selectionTargetID", default: nil, suite: .app)

  /// The last-viewed pane in the Settings window (⌘,), so it reopens where you left it (macOS
  /// System Settings behaviour). Stored as the bare raw string via `SettingsPane:
  /// PreferRawRepresentable`; a stored value matching no case falls back to `.general`.
  static let settingsSelectedPane = Key<SettingsPane>(
    "settings.selectedPane", default: .general, suite: .app)

  /// The last window's frame as `NSStringFromRect` (issue #70). The launch window restores it so it
  /// reopens at the size you left; empty means "use the default size". The value-based `WindowGroup`
  /// doesn't restore window size itself, so it's managed app-side in `AppStore.attachWindow`.
  static let mainWindowFrame = Key<String>("window.mainFrame", default: "", suite: .app)

  /// Project paths the user has collapsed in the sidebar; absence of a path means expanded
  /// (the default). Persisted natively as a string array (issue #14).
  static let collapsedProjects = Key<Set<String>>(
    "sidebar.collapsedProjects", default: [], suite: .app)

  /// Per-project "Run command" config, keyed by the project's absolute path (issue #7). Absence of a
  /// path means no run command configured. A single path-keyed map (mirrors `collapsedProjects`):
  /// `Defaults` keys are static, so per-project keys aren't an option.
  static let runCommands = Key<[String: RunConfig]>("runCommands", default: [:], suite: .app)

  /// Remembered order of the workroom tab bar, as `TargetID.encoded` strings (issue #23, same
  /// encoding as `sidebarSelection`). Terminals now DO survive a relaunch (issue #46), but this stays
  /// an ordering hint applied to whatever is currently active — stale ids resolve away harmlessly.
  static let workroomTabOrder = Key<[String]>("workroomsView.tabOrder", default: [], suite: .app)

  /// How the sidebar's Open Tabs view groups its tabs, in every window (`OpenTabsGroupingSetting`).
  static let openTabsGrouping = Key<OpenTabsGrouping>(
    "openTabsGrouping", default: .workroom, suite: .app)

  // The quick switchers' trigger modifiers (issue #132) and the Quick Terminal's and Show/Hide
  // Workroom's global shortcuts are shortcuts like any other now, in `Shortcuts` (#148), which
  // carried `switcher.*Modifier`, `quickTerminalShortcut` and `globalHotkeyEnabled` over once.

  /// When Workroom itself last fetched a project, keyed by the project's absolute path (fetch always
  /// runs at the project root, so this is per-project, never per-workroom). Path-keyed map for the
  /// same reason as `runCommands`.
  ///
  /// **Exists because `FETCH_HEAD` is not a complete record of our own fetches.** `gitLastFetch` reads
  /// the mtime of the COMMON git dir's `FETCH_HEAD`, but a project whose root is itself a linked
  /// worktree gets its fetch's `FETCH_HEAD` written under `.git/worktrees/<name>/` instead (verified,
  /// git 2.56), so the backend reports `.never` or an older time right after a successful fetch. (A
  /// fetch run with `--no-write-fetch-head` writes none at all; Workroom's own fetch never passes it.)
  ///
  /// `RemoteStateModel` therefore reports `max(backend evidence, this)`. The backend still wins when
  /// it's newer, which is what keeps a `git fetch` run in the user's own terminal visible.
  static let vcsLastFetch = Key<[String: Date]>("vcs.lastFetch", default: [:], suite: .app)

  /// Global inspector layout (issue #24): which of the inspector's sections are collapsed and the
  /// relative heights of the panes, ordered as `InspectorSectionKind.allCases` — Changes, Files, Pull
  /// Request, History. That is NOT the on-screen order (the Changes pane stacks Changes → History →
  /// Pull Request); it's the canonical `storeIndex` order, and the vector is four unnamed bools, so
  /// the two must not be confused. Shared across ALL workrooms and windows — switching the selected
  /// workroom changes the inspector's *content* but never its section collapse/size (a single global
  /// shape, not per-workroom). A stored layout whose entry count doesn't match the current section
  /// count is discarded to the default on load. (Was a per-workroom map keyed by the target id; a
  /// new key string means old per-workroom data is simply ignored.)
  ///
  /// `.v2` because History moved *into* the Changes stack: the entry count didn't change (History
  /// already held index 3 as a solo pane), so the count check couldn't catch it, yet the stored
  /// weights are meaningless for the new stack — a machine that had dragged the Changes/Pull Request
  /// divider carries a never-dragged weight of 1 for History and would open it squeezed to its floor.
  /// The rename discards those once, so the three sections start at equal heights.
  static let inspectorLayout = Key<InspectorPaneState>(
    "inspector.layout.v2", default: .default, suite: .app)

  /// The app `CFBundleShortVersionString` whose release notes the user has already seen (issue: What's
  /// New). nil on a fresh install / first launch after this feature shipped — recorded silently with
  /// no historical backfill. The What's-New dialog shows only when the running version is newer.
  static let lastSeenVersion = Key<String?>("app.lastSeenVersion", default: nil, suite: .app)

  /// Bounded-retry bookkeeping for the auto What's-New fetch (so a firewalled machine doesn't fire a
  /// doomed GitHub request every launch forever). `whatsNewAttemptVersion` is the version those
  /// attempts were for; the count resets when the running version changes. After
  /// `WhatsNewService.maxAutoAttempts` failures the auto fetch gives up (the menu item still works).
  static let whatsNewAttemptVersion = Key<String?>(
    "app.whatsNewAttemptVersion", default: nil, suite: .app)
  static let whatsNewAttempts = Key<Int>("app.whatsNewAttempts", default: 0, suite: .app)

  /// Diff viewer layout (issue #66): `.unified` (default) or `.sideBySide`. Read by `DiffViewer` at
  /// view-construct time, so the choice applies to newly opened diff tabs (a narrow pane falls back
  /// to unified regardless). Stored as the bare raw string via `DiffViewMode: PreferRawRepresentable`.
  static let diffViewMode = Key<DiffViewMode>("diffViewMode", default: .unified, suite: .app)

  /// Per-workroom display label (issue #41), keyed by the workroom's target id
  /// ("wr|<project>|<name>", `TargetID.workroom(…).encoded`). A label is a display-only alias —
  /// the real workroom name and its git worktree are unchanged. Absence of a key means no
  /// label. Invariant: stored values are always trimmed and non-empty (normalised at the write
  /// boundary in `AppStore.setWorkroomLabel`); a cleared label removes the key rather than storing
  /// "". A single project-scoped map (mirrors `runCommands`): `Defaults` keys
  /// are static, so per-workroom keys aren't an option, and the project-scoped id keeps same-named
  /// workrooms in different projects from colliding. The key *string* `workroomLabels` is a
  /// stored-data contract — keep it byte-for-byte stable once shipped.
  static let workroomLabels = Key<[String: String]>("workroomLabels", default: [:], suite: .app)

  /// The split "Merge" button's chosen strategy (issue #88): create a merge commit (default),
  /// squash, or rebase. Global (not per-project) so the choice persists across projects and
  /// restarts. Stored as the bare raw string via `PRMergeMethod: PreferRawRepresentable`.
  static let prMergeMethod = Key<PRMergeMethod>("prMergeMethod", default: .merge, suite: .app)

  /// The release channel for Sparkle auto-updates (issue #91): stable (default), pre, or nightly.
  /// Drives `SPUUpdaterDelegate.allowedChannels(for:)`, read live so switching the Settings picker
  /// takes effect on the next check. Independent of the Go CLI's own `channel` config: the app is
  /// Sparkle-managed, while the standalone CLI self-updates via `workroom update --channel`. Stored
  /// as the bare raw string via `ReleaseChannel: PreferRawRepresentable`.
  static let releaseChannel = Key<ReleaseChannel>("releaseChannel", default: .stable, suite: .app)
}

/// The global persisted inspector layout: the collapse state and relative pane heights of the
/// sections, ordered as `InspectorSectionKind.allCases` (Changes, Files, Pull Request, History —
/// `storeIndex` order, not display order). `weights` are relative (renormalised among the expanded panes at layout time), so they survive
/// inspector-width/height changes; equal weights == the equal-sections default. A layout whose entry
/// count doesn't match the current section count (e.g. a pre-Files 3-entry layout, or a pre-#118
/// 4-entry layout that still had Notifications) is discarded to this default on load.
struct InspectorPaneState: Codable, Defaults.Serializable, Equatable {
  var collapsed: [Bool]
  var weights: [Double]

  static let `default` = InspectorPaneState(
    collapsed: [false, false, false, false], weights: [1, 1, 1, 1])
}

/// `Defaults[.projectHostOptions]`'s one read and write (#575): a project's options for one
/// provider. Setting empty options, or nil, removes them, and a project left with none goes, so
/// the map never holds empty entries.
extension Dictionary where Key == String, Value == [String: HostOptions] {
  subscript(project path: String, provider provider: HostKind) -> HostOptions? {
    get { provider.hostOptionsKey.flatMap { self[path]?[$0] } }
    set {
      guard let key = provider.hostOptionsKey else { return }
      var chosen = self[path] ?? [:]
      chosen[key] = newValue?.isEmpty == false ? newValue : nil
      self[path] = chosen.isEmpty ? nil : chosen
    }
  }
}

/// `Defaults[.hostOptions]`'s one read and write (#575): the options every workroom of one provider
/// is created with. Setting empty options, or nil, removes them.
extension Dictionary where Key == String, Value == HostOptions {
  subscript(provider provider: HostKind) -> HostOptions? {
    get { provider.hostOptionsKey.flatMap { self[$0] } }
    set {
      guard let key = provider.hostOptionsKey else { return }
      self[key] = newValue?.isEmpty == false ? newValue : nil
    }
  }
}
