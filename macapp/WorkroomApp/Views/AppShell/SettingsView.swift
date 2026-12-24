import AppKit
import Defaults
import DesignSystem
import SwiftUI
import WorkroomDomain

/// The app's Settings window (⌘,). A source-list sidebar (`SettingsPane` rows) on the left, the
/// selected group's grouped `Form` on the right — the modern macOS System Settings layout, themed to
/// match the rest of the app. NavigationSplitView is deliberately avoided (it injects a titlebar
/// collapse-toggle and fights the fixed prefs-window sizing); `RootView` already sidesteps the native
/// sidebar the same way. Rows are `Button`s (immediate on click — a `List`-row `.onTapGesture` only
/// updates after the next event, e.g. a cursor move), and selection is a persisted `@Default` with a
/// hand-rolled highlight rather than `List(selection:)`, whose built-in bar fights the custom fill.
///
/// Theming mirrors the main window but via `SettingsWindowThemer` (themed window background +
/// transparent full-size-content title bar showing a "Settings" title) plus a panel fill that
/// `.ignoresSafeArea()` so SwiftUI paints the strip *behind* the title bar too — otherwise
/// `window.backgroundColor` alone gets reset to white by AppKit on some events and the bar flickers.
///
/// Each control binds the *same* `Defaults` key it did as a flat row, so stored values — and
/// everything observing them (appearance in `RootView`, copy-on-select, ⌘-click file opening) — are
/// unchanged; only the surface moves. The selected pane persists via `Defaults[.settingsSelectedPane]`.
struct SettingsView: View {
  /// The Settings window's title, which `SettingsWindowThemer` keeps it at, for the Window menu,
  /// VoiceOver and anything that has to tell this window from the others.
  static let windowTitle = "Settings"

  // Selection is `@State`, NOT `@Default`: the `Defaults` SwiftUI wrapper invalidates the view
  // asynchronously (its `objectWillChange` fires from a detached `Defaults.updates` task), so a
  // `@Default`-driven click only repainted on the *next* runloop tick — i.e. after a cursor move.
  // `@State` invalidates synchronously, so the detail switches on the click. We write through to
  // `Defaults[.settingsSelectedPane]` for persistence and restore from it in `.onAppear`.
  @State private var selection: SettingsPane = Defaults[.settingsSelectedPane]
  @State private var hovered: SettingsPane?
  @State private var history = SettingsHistory()
  /// The provider open in Remote Hosts; nil shows the list of providers.
  @State private var host: HostKind?
  @State private var agentPage: AgentSettingsPage?
  @State private var account: DashboardFooter.Entry.InspectorID?
  @Environment(\.themeTokens) private var tokens

  /// The header strip's height, level with the window's traffic lights, as System Settings' is.
  private static let headerHeight: CGFloat = 52

  var body: some View {
    // Under the transparent title bar, as System Settings is: the sidebar runs the full height with
    // the traffic lights over its top, and the pane's header sits level with them.
    HStack(spacing: 0) {
      sidebar
      Divider()
      VStack(spacing: 0) {
        header
        pane
      }
      .frame(maxWidth: .infinity)
    }
    // The panes grow with the window. It opens taller than this minimum (`SettingsWindowThemer`).
    .frame(minWidth: 720, maxWidth: .infinity, minHeight: 432, maxHeight: .infinity)
    .ignoresSafeArea(.container, edges: .top)
    .background(tokens.panel.ignoresSafeArea())
    .background(SettingsWindowThemer())
    .onAppear {
      selection = Defaults[.settingsSelectedPane]
      // Fresh host option reads each time Settings opens, so a snapshot saved meanwhile shows.
      HostOptionsCatalog.shared.markStale()
      if let project = SettingsRoute.shared.takeRequest() { SettingsRoute.shared.project = project }
      if let pane = SettingsRoute.shared.takePaneRequest() { openRequestedPane(pane) }
    }
    // A main window asked for a project's settings, or a pane, while this window was open.
    .onChange(of: SettingsRoute.shared.requests) {
      if let project = SettingsRoute.shared.takeRequest() {
        go(to: SettingsLocation(pane: .projects, project: project))
      } else if let pane = SettingsRoute.shared.takePaneRequest() {
        openRequestedPane(pane)
      }
    }
  }

  private func openRequestedPane(_ pane: SettingsPane) {
    if pane == .agent,
      SettingsRoute.shared.requestedAccount != nil || CodexBarConnection.setup != nil
    {
      account = SettingsRoute.shared.requestedAccount
      SettingsRoute.shared.requestedAccount = nil
      if selection != .agent { go(to: SettingsLocation(pane: .agent)) }
      go(to: SettingsLocation(pane: .agent, agentPage: .usage))
    } else {
      go(to: SettingsLocation(pane: pane))
    }
  }

  /// Where the window is now.
  private var location: SettingsLocation {
    SettingsLocation(
      pane: selection, project: selection == .projects ? SettingsRoute.shared.project : nil,
      host: selection == .remoteHosts ? host : nil, agentPage: agentPage)
  }

  private var detailTitle: String? {
    if let path = location.project, let project = ProjectStore.shared.project(at: path) {
      return project.displayName
    }
    if let host = location.host { return host.displayName }
    return location.agentPage?.rawValue
  }

  /// Goes to `next` as a step back can undo.
  private func go(to next: SettingsLocation) {
    history.leave(location, for: next)
    show(next)
  }

  /// Back and forward through the places visited, then where the window is.
  private var header: some View {
    HStack(spacing: 4) {
      Group {
        Button {
          if let previous = history.goBack(from: location) { show(previous) }
        } label: {
          Image(systemName: "chevron.left")
        }
        .disabled(!history.canGoBack)
        .shortcut(.back)
        .help("Back")
        .accessibilityLabel("Back")
        Button {
          if let next = history.goForward(from: location) { show(next) }
        } label: {
          Image(systemName: "chevron.right")
        }
        .disabled(!history.canGoForward)
        .shortcut(.forward)
        .help("Forward")
        .accessibilityLabel("Forward")
      }
      .buttonStyle(ToolbarIconButtonStyle(wellSize: 26, horizontalPadding: 0))
      .background(tokens.fgMuted.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.s))
      HStack(spacing: Spacing.s) {
        if let detailTitle {
          Button(selection.title) { go(to: SettingsLocation(pane: selection)) }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .fixedSize()
            .help("Show \(selection.title)")
            .accessibilityIdentifier("settings.breadcrumb.parent")
          Text("/")
            .fontWeight(.regular)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
          Text(detailTitle).accessibilityAddTraits(.isHeader)
        } else {
          Text(selection.title).accessibilityAddTraits(.isHeader)
        }
      }
      .lineLimit(1)
      .font(.title3.weight(.semibold))
      .padding(.leading, Spacing.s)
      Spacer()
    }
    .padding(.horizontal, 14)
    .frame(height: Self.headerHeight)
  }

  /// Shows `location`, and keeps its pane for the next time the window opens.
  private func show(_ location: SettingsLocation) {
    selection = location.pane
    agentPage = location.agentPage
    Defaults[.settingsSelectedPane] = location.pane
    if location.pane == .projects { SettingsRoute.shared.project = location.project }
    if location.pane == .remoteHosts { host = location.host }
  }

  private var sidebar: some View {
    List {
      ForEach(SettingsPane.allCases) { pane in
        Button {
          // Projects and Remote Hosts open on their lists, as a System Settings pane opens on its
          // top page.
          go(to: SettingsLocation(pane: pane))
        } label: {
          Label {
            Text(pane.label)
          } icon: {
            SettingsPaneIcon(symbol: pane.systemImage, tint: pane.tint)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settingsPane.\(pane.rawValue)")
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
        .listRowBackground(rowHighlight(pane))
        .onHover { inside in
          if inside {
            hovered = pane
          } else if hovered == pane {
            hovered = nil
          }
        }
      }
    }
    .listStyle(.sidebar)
    .scrollContentBackground(.hidden)
    // Clear of the traffic lights, which sit over the sidebar's top.
    .safeAreaPadding(.top, Self.headerHeight - 8)
    .frame(width: 180)
  }

  @ViewBuilder private var pane: some View {
    switch selection {
    case .general: GeneralSettingsPane()
    case .notifications: NotificationsSettingsPane()
    case .appearance:
      AppearanceSettingsPane(openThemes: { go(to: SettingsLocation(pane: .themes)) })
    case .themes: ThemesSettingsPane()
    case .terminal: TerminalSettingsPane()
    case .editor: EditorSettingsPane()
    case .keyboardShortcuts: KeyboardShortcutsSettingsPane()
    case .agent:
      CodingAgentSettingsPane(page: agentPage, account: $account) { page in
        go(to: SettingsLocation(pane: .agent, agentPage: page))
      }
    case .projects:
      ProjectsSettingsPane(open: { go(to: SettingsLocation(pane: .projects, project: $0)) })
    case .remoteHosts:
      RemoteHostsSettingsPane(
        host: host, open: { go(to: SettingsLocation(pane: .remoteHosts, host: $0)) })
    case .labs: LabsSettingsPane()
    case .about: AboutSettingsPane()
    }
  }

  // Shared row highlight (see `RowHighlight`): a stronger fill for the selected pane, a subtle one on
  // hover. Drawn ourselves so it uses the theme tokens and doesn't depend on `List`'s built-in
  // selection. Settings rows inset by 6 (vs the project sidebar's 8).
  @ViewBuilder private func rowHighlight(_ pane: SettingsPane) -> some View {
    RowHighlight(
      selected: selection == pane, hovered: hovered == pane, horizontalPadding: Spacing.s)
  }
}

/// A pane's sidebar icon: its symbol, white, on a rounded tile of its own colour, as System
/// Settings draws them.
private struct SettingsPaneIcon: View {
  let symbol: String
  let tint: Color

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 11, weight: .semibold))
      .foregroundStyle(.white)
      .frame(width: 20, height: 20)
      .background(tint.gradient, in: RoundedRectangle(cornerRadius: Radius.xs, style: .continuous))
  }
}

extension SettingsPane {
  /// The colour of the pane's icon tile, after System Settings' own where it has the same pane.
  var tint: Color {
    switch self {
    case .general: .gray
    case .notifications: .red
    case .appearance: .indigo
    case .themes: .pink
    case .terminal: Color(white: 0.25)
    case .editor: .cyan
    case .keyboardShortcuts: Color(white: 0.45)
    case .agent: .purple
    case .projects: .orange
    case .remoteHosts: .blue
    case .labs: .green
    case .about: .teal
    }
  }
}

/// Themes the Settings window to match the app. Unlike the main window's `WindowBackgroundThemer`
/// (which stays themed because `RootView` re-renders constantly, re-running `updateNSView`), the
/// Settings view is static — so `updateNSView` rarely fires and AppKit's occasional reset of the
/// titlebar/background (on focus changes etc.) would stick, flashing the title bar white. This
/// themer instead re-applies on the window's own `didUpdate`/main/key notifications, and guards each
/// set so it only writes when something actually reset (no relayout churn). Combined with the
/// caller's `.background(tokens.panel.ignoresSafeArea())`, SwiftUI also paints behind the (transparent,
/// full-size-content) title bar, so the themed colour holds even between notifications.
private struct SettingsWindowThemer: NSViewRepresentable {
  func makeNSView(context: Context) -> NSView {
    let probe = NSView(frame: .zero)
    context.coordinator.attach(to: probe)
    return probe
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    Self.apply(to: nsView.window)
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  @MainActor final class Coordinator {
    // `nonisolated(unsafe)`: appended on the main actor, and read again only in `deinit`, which runs
    // once nothing else holds the coordinator.
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private weak var probe: NSView?
    /// The window this presentation has already sized, so it opens tall once and is left alone after.
    private weak var sizedWindow: NSWindow?

    func attach(to probe: NSView) {
      self.probe = probe
      DispatchQueue.main.async { [weak self] in
        Self.applyToProbe(self?.probe)
        self?.openTall()
      }

      let center = NotificationCenter.default
      // Theme switch: re-apply regardless of which window posted it.
      observers.append(
        center.addObserver(forName: .themeDidChange, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { Self.applyToProbe(self?.probe) }
        })
      // Window lifecycle events that reset the titlebar/background on a static view. Filtered to our
      // own window in the handler.
      for name: NSNotification.Name in [
        NSWindow.didUpdateNotification,
        NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
        NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        NSWindow.didResizeNotification,
      ] {
        observers.append(
          center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            // Delivered on the main queue (`queue: .main`), so the note never crosses threads.
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated {
              guard let window = self?.probe?.window,
                (note.object as? NSWindow) === window
              else { return }
              SettingsWindowThemer.apply(to: window)
              self?.openTall()
            }
          })
      }
    }

    /// The height the window opens at, so Themes shows its stage and several rows of its grid; the
    /// `Settings` scene would otherwise open it at its minimum.
    static let openingHeight: CGFloat = 720

    /// Grows the window to `openingHeight` the first time it's seen, keeping its top edge and staying
    /// on its screen. Once per presentation, so a window the user resized is left alone.
    private func openTall() {
      guard let window = probe?.window, sizedWindow !== window else { return }
      sizedWindow = window
      var frame = window.frame
      let visible = window.screen?.visibleFrame ?? frame
      let height = min(max(frame.height, Self.openingHeight), visible.height)
      guard height > frame.height else { return }
      let top = frame.maxY
      frame.size.height = height
      frame.origin.y = max(visible.minY, top - height)
      window.setFrame(frame, display: true)
    }

    @MainActor private static func applyToProbe(_ probe: NSView?) {
      SettingsWindowThemer.apply(to: probe?.window)
    }

    deinit {
      observers.forEach(NotificationCenter.default.removeObserver)
    }
  }

  // Guarded so each notification only writes when something actually reset — no relayout churn.
  @MainActor static func apply(to window: NSWindow?) {
    guard let window else { return }
    if !window.styleMask.contains(.fullSizeContentView) {
      window.styleMask.insert(.fullSizeContentView)
    }
    // A `Settings` scene's window is fixed-size by its type; this one resizes, as System Settings'.
    if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
    if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
    // No title in the bar: the pane's own header names it, as System Settings does. The title is
    // still "Settings", for the Window menu and VoiceOver; the `Settings` scene otherwise titles the
    // window "<App> Settings" ("Workroom Dev Settings" in Debug), so it is re-set on each
    // notification so SwiftUI's default doesn't win.
    if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
    if window.title != SettingsView.windowTitle { window.title = SettingsView.windowTitle }
    if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
    let panel = ThemeService.shared.tokens.nsPanel
    if window.backgroundColor != panel { window.backgroundColor = panel }
  }
}

// MARK: - Panes

private struct GeneralSettingsPane: View {
  @Default(.confirmOnQuit) private var confirmOnQuit
  @Default(.quitWithRunningServers) private var quitWithRunningServers
  // "" = the home folder.
  @Default(.defaultProjectFolder) private var projectFolder

  var body: some View {
    Form {
      Toggle("Confirm before quitting", isOn: $confirmOnQuit)
        .help("Ask for confirmation before quitting. Terminals keep running after you quit.")
        .accessibilityIdentifier("settings.control.confirmQuit")

      Picker("When quitting with dev servers running", selection: $quitWithRunningServers) {
        ForEach(QuitWithRunningServers.allCases, id: \.self) { choice in
          Text(choice.title).tag(choice)
        }
      }
      .help(
        "What quitting Workroom does to run commands that are still going. Kept runs pick up "
          + "again in their tabs when you reopen Workroom. Updates always keep them running."
      )
      .accessibilityIdentifier("settings.control.quitWithRunningServers")

      LabeledContent("Default project folder") {
        HStack {
          Text(AddProjectSheetModel.projectFolder(setting: projectFolder))
            .monospaced()
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityIdentifier("settings.control.defaultProjectFolderPath")
          if !projectFolder.isEmpty {
            Button("Use Home") { projectFolder = "" }
              .help("Start new projects in your home folder.")
              .accessibilityIdentifier("settings.control.defaultProjectFolderReset")
          }
          Button("Choose…", action: chooseProjectFolder)
            .help("Choose the folder new projects start in.")
            .accessibilityIdentifier("settings.control.defaultProjectFolder")
        }
      }
      .help(
        "Where New Project clones a repository or creates a new directory, and where its "
          + "Choose… button opens.")

      NewWorkroomsSection()
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }

  private func chooseProjectFolder() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.directoryURL = URL(
      fileURLWithPath: AddProjectSheetModel.projectFolder(setting: projectFolder))
    guard panel.runModal() == .OK, let url = panel.url else { return }
    projectFolder = url.path == NSHomeDirectory() ? "" : url.path
  }
}

private struct NotificationsSettingsPane: View {
  @Default(.showMenuBarItem) private var showMenuBarItem
  @Default(.showMenuBarCount) private var showMenuBarCount
  @Default(.notifyWhenTerminalNeedsMe) private var notifyWhenTerminalNeedsMe
  @Default(.notifyWhenTurnFinishes) private var notifyWhenTurnFinishes

  var body: some View {
    Form {
      Toggle("Show notifications in the menu bar", isOn: $showMenuBarItem)
        .help("Show the Workroom notifications item in the menu bar.")

      Toggle("Show unread count in the menu bar", isOn: $showMenuBarCount)
        .help("Show how many notifications and requests are pending beside the menu bar logo.")
        .disabled(!showMenuBarItem)

      Toggle(isOn: $notifyWhenTerminalNeedsMe) {
        Text("Notify when a terminal needs me")
        Text(
          "Off: no Workroom alerts or Dock badge for terminals waiting on you. Programs' own "
            + "notifications still arrive as before.")
      }
      .help(
        "Alert you, and count it in the Dock badge, when a program in a terminal waits on you."
      )
      .accessibilityIdentifier("settings.control.notifyWhenTerminalNeedsMe")
      .onChange(of: notifyWhenTerminalNeedsMe) { WindowRegistry.shared.recomputeBadge() }

      Toggle(isOn: $notifyWhenTurnFinishes) {
        Text("Notify when a terminal finishes")
        Text(
          "When a program finishes its turn in a terminal you are not looking at. Replaces the "
            + "program's own notification after its turn; off, neither arrives.")
      }
      .help("Alert you when a program in a terminal you are not looking at finishes its turn.")
      .accessibilityIdentifier("settings.control.notifyWhenTurnFinishes")
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }
}

/// The app-wide base branch: where new workrooms start in a project that names none of its own. It
/// lives in the CLI's config (`workroom base set --global`), so a terminal create agrees, and is
/// saved on Return or when the field loses focus, not per keystroke.
private struct NewWorkroomsSection: View {
  @Default(.closeCreationPaneWhenDone) private var closeCreationPaneWhenDone
  @State private var branch = ""
  @State private var saved = ""
  @State private var failure: String?
  @FocusState private var focused: Bool
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Section {
      TextField("Base branch", text: $branch, prompt: Text("origin's default branch"))
        .focused($focused)
        .onSubmit(save)
        .onChange(of: focused) { _, now in if !now { save() } }
        // Closing Settings mid-edit takes no Return and may not end focus first.
        .onDisappear(perform: save)
        .accessibilityIdentifier("settings.control.baseBranch")
      if let failure {
        Text(failure).font(.footnote).foregroundStyle(tokens.failure)
      }
      Toggle("Close the checklist automatically when done", isOn: $closeCreationPaneWhenDone)
        .help(
          "Close a new workroom's checklist a few seconds after it is ready, instead of waiting "
            + "for Done.")
    } header: {
      Text("New Workrooms")
    } footer: {
      Text(
        "New workrooms start from origin's copy of this branch, else the local branch. Write "
          + "upstream/main for another remote's branch, such as a fork's upstream. A project's own "
          + "base branch in Projects wins.")
    }
    .task {
      let current = await AppStore.globalBaseBranch(cli: owner.cli)
      branch = current ?? ""
      saved = branch
    }
  }

  /// The CLI owns the branch: the last active window's CLI asks it, and with no window open the
  /// app's own does, recording into the project store every window's store shares.
  private var owner: (cli: WorkroomCLIProtocol, projectStore: ProjectStore) {
    if let store = WindowRegistry.shared.lastActiveStore { return (store.cli, store.projectStore) }
    return (AppServices.current.cli, WorkroomLifecycle.shared.projectStore)
  }

  private func save() {
    let value = branch.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value != saved else { return }
    let owner = owner
    Task {
      do {
        try await AppStore.setGlobalBaseBranch(
          value.isEmpty ? nil : value, cli: owner.cli, projectStore: owner.projectStore)
        saved = value
        failure = nil
      } catch {
        failure = error.localizedDescription
      }
    }
  }
}

/// Settings ▸ Remote Hosts: a list of the providers, and a click opens one's page, as Projects
/// does; the window's back button returns to the list. A provider's page holds the host options
/// every workroom on it is created with (#575, #633, ADR 0065), shown whether or not it is set up
/// and saving as they change, and for Railway its account (#627). Settings ▸ Projects and the New
/// Workroom dialog's Configure… panel choose over these options.
private struct RemoteHostsSettingsPane: View {
  /// The provider open; nil shows the list.
  let host: HostKind?
  /// Opens a provider's page, as a step the window's back button undoes.
  let open: (HostKind) -> Void
  @Default(.hostOptions) private var hostOptions
  @ObservedObject private var catalog = HostOptionsCatalog.shared
  @ObservedObject private var lostCreates = RailwayLostCreatesModel.shared
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Form {
      if let host {
        page(host)
      } else {
        list
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .task { await lostCreates.refresh() }
  }

  /// One row per provider, each opening its page.
  private var list: some View {
    Section {
      ForEach(HostKind.optionedProviders, id: \.self) { provider in
        SettingsNavigationRow(
          id: "settings.remoteHosts.\(provider.driver)", action: { open(provider) }
        ) {
          Text(provider.displayName)
          Spacer()
          // A create that may have left a sandbox, whose notice is on Railway's page.
          if provider == .railway, !lostCreates.creates.isEmpty {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(tokens.warning)
              .help("A Railway create may have left a sandbox behind. Open Railway to see it.")
              .accessibilityLabel("Needs attention")
          }
        }
        .help("Open \(provider.displayName)'s settings")
      }
    }
  }

  /// A provider's host options, and for Railway its account first, since they need it.
  @ViewBuilder private func page(_ provider: HostKind) -> some View {
    if provider == .railway { RailwayAccountSection(lostCreates: lostCreates) }
    HostOptionsSection(
      provider: provider, options: binding(provider), inherited: nil, catalog: catalog)
  }

  private func binding(_ provider: HostKind) -> Binding<HostOptions> {
    Binding(
      get: { hostOptions[provider: provider] ?? HostOptions() },
      set: { hostOptions[provider: provider] = $0 })
  }
}

/// Railway's account on its Remote Hosts page (#627): Set Up Railway… and its sheet, and the
/// notice of a create that may have left a sandbox, shown here too since it has no workroom.
private struct RailwayAccountSection: View {
  @ObservedObject var lostCreates: RailwayLostCreatesModel
  /// The setup sheet open from here, made fresh each time it opens.
  @State private var setup: RailwaySetup?

  var body: some View {
    Section {
      LabeledContent {
        Button("Set Up Railway…") {
          setup = RailwaySetup(
            account: .shared, neededWorkspaceID: RailwayAccount.neededWorkspaceID)
        }
        .help("Sign in to Railway, pick its workspace, or sign out.")
        .accessibilityIdentifier("settings.control.railwaySetup")
      } label: {
        Text("Account")
        Text("Login with Railway, and the workspace Workroom keeps its hosts in.")
      }
      if !lostCreates.creates.isEmpty { RailwayLostCreatesNotice() }
    }
    .sheet(
      isPresented: Binding(get: { setup != nil }, set: { if !$0 { setup = nil } })
    ) {
      if let setup {
        RailwaySetupSheet(setup: setup, onCancel: { self.setup = nil })
      }
    }
  }
}

/// A Settings list row that opens a page, as System Settings' do: its content, then a chevron.
/// Projects and Remote Hosts list with it.
struct SettingsNavigationRow<Content: View>: View {
  let id: String
  let action: () -> Void
  @ViewBuilder let content: Content
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Button(action: action) {
      HStack {
        content
        Image(systemName: "chevron.right")
          .foregroundStyle(tokens.fgMuted)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(id)
  }
}

/// About + updates (issue #91): the app version, links out to the repo and release notes, and the
/// update controls (Check for Updates…, auto-check, and the Stable/Pre release-channel picker) —
/// moved here from General so everything update-related lives in one place.
private struct AboutSettingsPane: View {
  @Default(.releaseChannel) private var releaseChannel
  @EnvironmentObject private var updater: Updater

  private static let repoURL = URL(
    string: "https://github.com/\(GitHubReleasesClient.owner)/\(GitHubReleasesClient.repo)")!
  private static let releasesURL = repoURL.appendingPathComponent("releases")

  var body: some View {
    Form {
      Section {
        LabeledContent("Version", value: AppVersion.current ?? "unknown")
          .accessibilityIdentifier("about.version")
        Link("View release notes", destination: Self.releasesURL)
          .help("Open the GitHub Releases page in your browser.")
          .accessibilityIdentifier("about.releaseNotes")
        Link("Repository on GitHub", destination: Self.repoURL)
          .help("Open the workroom repository in your browser.")
          .accessibilityIdentifier("about.repo")
      }

      Section {
        Button("Check for Updates…") { updater.checkForUpdates() }
          .disabled(!updater.canCheckForUpdates)
          .help("Check GitHub for a newer version now.")
          .accessibilityIdentifier("about.checkForUpdates")

        // Drives Sparkle's scheduled background checks (persisted as SUEnableAutomaticChecks).
        Toggle(
          "Automatically check for updates",
          isOn: Binding(
            get: { updater.automaticallyChecksForUpdates },
            set: { updater.automaticallyChecksForUpdates = $0 })
        )
        .help("Let Workroom check for new versions automatically in the background.")
        .accessibilityIdentifier("about.autoUpdate")

        // Release channel (issue #91): Stable ⟷ Pre only. Nightly is a separate side-by-side
        // download (its own app), not a runtime switch, so it's not offered here and the picker is
        // hidden entirely on the nightly build (whose channel is fixed). Persist-only: the next
        // update check honors the choice; we don't force a check here (that would pop Sparkle's
        // dialog from inside Settings).
        if !ReleaseChannel.isNightlyBuild {
          Picker("Release channel", selection: $releaseChannel) {
            ForEach(ReleaseChannel.pickerCases, id: \.self) { channel in
              Text(channel.label).tag(channel)
            }
          }
          .help(
            "Which builds Workroom offers as updates: Stable (default) or Pre-release (betas and "
              + "release candidates, plus stable). Applies to the next update check. Nightly builds "
              + "are a separate download that runs alongside this app."
          )
          .accessibilityIdentifier("settings.control.releaseChannel")
        }
      }

      DaemonSection()
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }
}

/// Settings ▸ About ▸ Daemon: one native `LabeledContent` row, as the Railway account row is, so
/// it lines up with the rest of the pane. On the left, whether this Mac's daemon runs (a dot and
/// its state) over a caption; on the right, Restart…, which goes through the same restart as
/// Workroom ▸ Restart Daemon… (`DaemonRestart`). While a restart runs, the left side shows it in
/// place: "Restarting the daemon…" and the step, with a turning symbol beside the button; then the
/// result, with Done in place of Restart… to put it away.
private struct DaemonSection: View {
  @ObservedObject private var restart = DaemonRestart.shared

  private static let caption =
    "Runs your terminals and repository reads in the background. Restarting keeps your "
    + "terminals when it can, and asks before ending them."

  var body: some View {
    let status = restart.status
    Section {
      LabeledContent {
        HStack(spacing: 8) {
          if let phase = symbolPhase {
            DaemonRestartSymbol(phase: phase)
              .accessibilityIdentifier("about.restartDaemonProgress")
              .transition(.opacity.combined(with: .scale(scale: 0.8)))
          }
          if restart.state.isFinished {
            Button(DaemonRestart.doneButton) { restart.acknowledge() }
              .help("Put this result away.")
              .accessibilityIdentifier("about.daemonRestartDone")
          } else {
            Button("Restart…") {
              Task { await restart.restart(from: .settings) }
            }
            .disabled(restart.isBusy)
            .help("Restart the daemon.")
            .accessibilityIdentifier("about.restartDaemon")
          }
        }
      } label: {
        if let (title, detail) = restart.state.headline {
          Text(title)
            .accessibilityIdentifier("about.daemonRestartTitle")
          if !detail.isEmpty {
            Text(detail)
              .help(detail)
              .accessibilityIdentifier("about.daemonRestartDetail")
          }
        } else {
          HStack(spacing: 6) {
            Circle()
              .fill(color(status))
              .frame(width: 8, height: 8)
              .accessibilityHidden(true)
            Text(status.text)
              .accessibilityIdentifier("about.daemonStatus")
          }
          .help(status.help)
          Text(Self.caption)
        }
      }
      .animation(.smooth(duration: 0.25), value: restart.state)
    } header: {
      Text("Daemon")
    }
    .task { await restart.refreshStatus() }
  }

  /// The Restart row's symbol: turning while it restarts, then how it went; none otherwise.
  private var symbolPhase: DaemonRestartSymbol.Phase? {
    switch restart.state {
    case .restarting: .working
    case .done: .done
    case .failed: .failed
    case .idle, .confirming: nil
    }
  }

  private func color(_ status: DaemonRestart.Status) -> Color {
    switch status {
    case .checking, .restarting: .orange
    case .notRunning: .secondary
    case .running: .green
    }
  }
}

/// What a Settings Light theme or Dark theme row says while its side has fallen back (#733): the
/// stored theme is missing or on the wrong side, so the screen shows Workroom's theme for that side
/// instead (`ThemeService.activeThemeName`), and the row's name isn't what's on screen. The setting
/// itself is kept, so the theme comes back when its file does.
struct ThemeFallbackNote: Equatable {
  /// The muted line under the row's button.
  let text: String
  /// Its tooltip, which the button's tooltip also carries.
  let help: String

  /// Nil when `showing`, the theme resolved for `side`, is the stored one. `storedSide` is the side
  /// the stored theme is on (`ThemeCatalog.side(ofThemeNamed:)`), nil when it can't be found.
  init?(side: ThemeSide, stored: String, showing: String, storedSide: ThemeSide?) {
    guard showing != ThemeCatalog.sanitizedThemeName(stored) else { return nil }
    let sideName = side == .dark ? "dark" : "light"
    let reason: String
    if let storedSide, storedSide != side {
      text = "Not a \(sideName) theme: showing \(showing)"
      reason = "“\(stored)” is a \(storedSide == .dark ? "dark" : "light") theme"
    } else {
      text = "Not found: showing \(showing)"
      reason = "Workroom can't find a theme called “\(stored)”"
    }
    help =
      "\(reason), so Workroom shows \(showing) while the appearance is \(sideName). Your choice is "
      + "kept, and comes back when the theme does."
  }
}

private struct AppearanceSettingsPane: View {
  @Default(.appearance) private var appearance
  @Default(.lightTheme) private var lightTheme
  @Default(.darkTheme) private var darkTheme
  @Default(.glassOpacity) private var glassOpacity
  @Default(.diffViewMode) private var diffViewMode
  @Default(.loadRemoteAvatars) private var loadRemoteAvatars
  @Default(.showTitleBarTabs) private var showTitleBarTabs
  @Default(.showTabFolders) private var showTabFolders
  @Bindable private var tabGrouping = TabGroupingSetting.shared
  @Default(.dimUnfocusedPanes) private var dimUnfocusedPanes
  @Default(.autoResizeSplitsEvenly) private var autoResizeSplitsEvenly
  /// Goes to Settings ▸ Themes.
  let openThemes: () -> Void

  /// The Glass slider's stops: 70, 75 … 100%, so 100% (off) is one clean stop at the end.
  private static let glassStep = 0.05

  /// The slider's readout and accessibility value, from the applied (quantized) setting: "Off" at
  /// 100%, otherwise the percentage.
  static func glassReadout(_ opacity: Double) -> String {
    opacity < GlassResolver.opacityRange.upperBound
      ? opacity.formatted(.percent.precision(.fractionLength(0))) : "Off"
  }

  var body: some View {
    let familyLabel = ThemeCatalog.familyLabel(light: lightTheme, dark: darkTheme)
    Form {
      Section {
        Picker("Appearance", selection: $appearance) {
          ForEach(AppearanceMode.allCases, id: \.self) { mode in
            Text(mode.label).tag(mode)
          }
        }
        .help("Match the system appearance, or force Light or Dark.")

        // Themes (issues #36, #733): chosen in their own pane, where every theme is in view. This row
        // names the family the light and dark themes match, or "Custom", and goes there.
        LabeledContent("Themes") {
          Button {
            openThemes()
          } label: {
            HStack(spacing: 4) {
              Text(familyLabel)
              Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .accessibilityHidden(true)
            }
          }
          .buttonStyle(.borderless)
          .foregroundStyle(.secondary)
          .help(
            "\(ThemeCatalog.familySummary(light: lightTheme, dark: darkTheme)). Choose themes in "
              + "Settings ▸ Themes."
          )
          .accessibilityIdentifier("settings.control.themes")
        }

        // Glass (#725): one slider, 70–100%, that frosts the main window, terminals included, at its
        // opacity. 100% is opaque, which is Glass off (and the default). Independent of the theme.
        // Whether it applies is `GlassResolver`'s call: never under Reduce transparency or in full
        // screen. A drag recolours each window's base each percent; only crossing 100% rewrites the
        // terminals' config (`GlassService.refresh`).
        LabeledContent {
          HStack(spacing: 10) {
            Slider(value: $glassOpacity, in: GlassResolver.opacityRange, step: Self.glassStep)
              .labelsHidden()
              .frame(width: 160)
              .accessibilityLabel("Glass")
              .accessibilityValue(Text(Self.glassReadout(GlassService.shared.opacity)))
              .accessibilityIdentifier("settings.control.glass")
            // Fixed width, so the slider holds still as the readout changes length. Identified by
            // its text: on macOS 27 the Text redraws with the new value but its accessibility element
            // kept the first one ("Off" while it showed 85%), so each value gets a fresh element.
            let readout = Self.glassReadout(GlassService.shared.opacity)
            Text(readout)
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .frame(width: 34, alignment: .trailing)
              .id(readout)
              .accessibilityIdentifier("settings.control.glassReadout")
          }
        } label: {
          Text("Glass")
          Text("Off at 100%, in full screen, and when Reduce transparency is on.")
        }
        .help(
          "Frost the window: the desktop shows through, blurred, behind the theme's colours. Lower "
            + "shows more through; 100% is off. Off while the window is in full screen or Reduce "
            + "transparency is on."
        )
      }

      Section("Tabs") {
        // The title bar's tabs, also in the title bar's right-click menu. Off leaves only the open and new workroom
        // buttons there; the sidebar's Open Tabs view still lists what's open.
        Toggle("Show tabs in the title bar", isOn: $showTitleBarTabs)
          .help(
            "Show a tab in the title bar for each open workroom, terminal and terminal group. Off "
              + "hides them; the sidebar's Open Tabs view still lists everything open, and the "
              + "shortcuts still switch between them."
          )
          .accessibilityIdentifier("settings.control.showTitleBarTabs")

        // Flat tabs (on) or a tab per workroom (off), in every window at once (#1005). The saved
        // choice is the other way round (`Defaults[.groupTabsByWorkroom]`).
        let grouped = tabGrouping.groupsByWorkroom
        Toggle(
          "Show grouped tabs in title bar",
          isOn: Binding(
            get: { !tabGrouping.groupsByWorkroom },
            set: { tabGrouping.groupsByWorkroom = !$0 })
        )
        .help(
          "Show every tab in the title bar, in one row, each workroom's and terminal group's "
            + "together after its name. Off gives each one tab in the title bar, with its own tabs "
            + "in a second row above its panes."
        )
        .accessibilityIdentifier("settings.control.showGroupedTabs")

        // Only flat tabs fold: with grouped tabs each target is one tab already. A disabled switch
        // that is on looks much like one in use, so it shows off then, says why, and keeps the choice.
        Toggle(
          isOn: Binding(
            get: { !grouped && tabGrouping.collapsesIdleGroups },
            set: { tabGrouping.collapsesIdleGroups = $0 })
        ) {
          Text("Collapse workrooms and groups you're not in")
            .foregroundStyle(grouped ? .secondary : .primary)
          if grouped { Text("Only when Show grouped tabs in title bar is on.") }
        }
        .disabled(grouped)
        .help(
          "With every tab in one row, fold a workroom's or terminal group's tabs behind its name while "
            + "none of its panes are on screen. Going back shows them again. Needs Show grouped "
            + "tabs in title bar on."
        )
        .accessibilityIdentifier("settings.control.collapseIdleTerminalGroups")

        Toggle("Show current working directory on tabs", isOn: $showTabFolders)
          .help(
            "Show the folder a terminal is in after its program's name on its tab. Off leaves the "
              + "program alone; the folder is still in the tab's tooltip and the pane's title bar."
          )
          .accessibilityIdentifier("settings.control.showTabFolders")
      }

      Section("Panes") {
        // Pane dimming (issue #162): the scrim over every non-focused pane. On by default — it's what
        // makes the active terminal read instantly in a split. See `PaneTreeView.shouldDim`.
        Toggle("Dim unfocused panes", isOn: $dimUnfocusedPanes)
          .help(
            "Shade every pane except the focused one, so the active terminal stands out in a split. "
              + "Off keeps every pane at full contrast."
          )
          .accessibilityIdentifier("settings.control.dimUnfocusedPanes")

        // Auto-even splits (issue #126): a third pane otherwise lands at a quarter width, and removing
        // one leaves the survivors budgeted for a pane that's gone. Only the dividers running the same
        // way as that pane move, and workrooms side by side are weighted by their terminals. Off keeps
        // every divider put.
        Toggle("Automatically resize splits evenly", isOn: $autoResizeSplitsEvenly)
          .help(
            "When you add or close a pane, the panes in its row or column resize to match. With "
              + "workrooms side by side, every terminal in the window ends up the same size. Off "
              + "leaves the dividers where you put them."
          )
          .accessibilityIdentifier("settings.control.autoResizeSplitsEvenly")
      }

      Section("Version Control") {
        // Diff viewer layout (issue #66): unified (default) or side-by-side. Applies to newly opened
        // diff tabs; a narrow diff pane falls back to unified regardless.
        Picker("Diff view", selection: $diffViewMode) {
          ForEach(DiffViewMode.allCases, id: \.self) { mode in
            Text(mode.label).tag(mode)
          }
        }
        .help("Layout for newly opened diff tabs. A narrow pane falls back to unified.")
        .accessibilityIdentifier("settings.control.diffView")

        // Privacy: author/reviewer avatars are fetched from Gravatar (by email hash) and GitHub. Off ⇒
        // only the coloured initials chip shows and nothing is requested, so viewing an untrusted
        // repo's history can't beacon your IP + author-email hashes to those services.
        Toggle("Load author avatars", isOn: $loadRemoteAvatars)
          .help(
            "Fetch author and reviewer avatars from Gravatar and GitHub. Off shows coloured initials "
              + "only and makes no network request — so opening an untrusted repo's history can't "
              + "beacon your IP to those services."
          )
          .accessibilityIdentifier("settings.control.loadRemoteAvatars")
      }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }
}

private struct TerminalSettingsPane: View {
  /// Sessions any window has open or will reattach to: stopping "detached" terminals must never end
  /// one someone is looking at or that a restore is about to bring back.
  @MainActor private static func heldSessionIDs() -> Set<UUID> {
    WindowRegistry.shared.allStores.reduce(into: Set<UUID>()) { $0.formUnion($1.heldSessionIDs) }
  }

  private static let resumeProgramsHelp =
    "When your Mac restarts or Workroom's daemon stops unexpectedly, programs that "
    + "support it, such as Claude Code, come back where they were. Claude Code does so through "
    + "a hook Workroom adds to its settings."

  @Default(.copyOnSelect) private var copyOnSelect
  @Default(.confirmOnCloseTerminal) private var confirmOnCloseTerminal
  @Default(.terminalReportsGhostty) private var reportsGhostty
  // ADR 0082, #827: `ProgramResume` is where the rest of the app reads it.
  @Default(.resumePrograms) private var resumePrograms
  // A Claude profile whose settings Claude Code's resume hook (#828) couldn't go into.
  @ObservedObject private var claudeResumeHook = ClaudeResumeHook.shared
  // The detached sessions "Stop Detached Terminals" found; non-nil presents its alert.
  @State private var detachedToStop: [UUID]?

  var body: some View {
    Form {
      TerminalTypographySections()

      Section {
        Toggle("Copy on select", isOn: $copyOnSelect)
          .help("Automatically copy the terminal selection to the clipboard.")
          .accessibilityIdentifier("settings.control.copyOnSelect")

        Toggle("Confirm before closing a terminal", isOn: $confirmOnCloseTerminal)
          .help("Ask before closing a terminal (kills its shell and any running process, no undo).")

        VStack(alignment: .leading, spacing: 4) {
          Button("Stop Detached Terminals…") {
            Task {
              let held = Self.heldSessionIDs()
              detachedToStop = PersistentSessionService.detachedSessionIDs(
                await PersistentSessionService.shared.liveSessions(), held: held)
            }
          }
          .accessibilityIdentifier("settings.control.stopDetachedTerminals")
          .alert(
            detachedToStop?.isEmpty == true ? "No detached terminals" : "Stop detached terminals?",
            isPresented: Binding(
              get: { detachedToStop != nil }, set: { if !$0 { detachedToStop = nil } })
          ) {
            if let ids = detachedToStop, !ids.isEmpty {
              Button("Stop \(ids.count)", role: .destructive) {
                // Only the sessions counted, each re-checked just before it is ended: one a tab or
                // client took over since the count (or while an earlier kill was awaited) must not
                // lose its shell, and one created since was never offered. The helper's kill does
                // not check attachment itself, so a client attaching between this check and the kill
                // can still lose it; the window is one list round trip.
                Task {
                  let service = PersistentSessionService.shared
                  for id in ids {
                    let stillDetached = PersistentSessionService.detachedSessionIDs(
                      await service.liveSessions(), held: Self.heldSessionIDs())
                    guard stillDetached.contains(id) else { continue }
                    await service.endSession(sessionID: id)
                  }
                }
              }
              Button("Cancel", role: .cancel) {}
            } else {
              Button("OK", role: .cancel) {}
            }
          } message: {
            if let ids = detachedToStop, !ids.isEmpty {
              Text(
                "\(ids.count) background terminal(s) with no open tab will be stopped, "
                  + "along with anything running in them.")
            }
          }
          Text(
            "Terminals keep running in the background after you quit, and reattach when you "
              + "relaunch Workroom. Closing a terminal ends it. Run commands keep running too, "
              + "unless you choose to stop them when you quit. Stopping detached terminals ends "
              + "every one no open tab is attached to."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }

        VStack(alignment: .leading, spacing: 4) {
          Toggle("Resume programs after a restart", isOn: $resumePrograms)
            .help(Self.resumeProgramsHelp)
            .accessibilityIdentifier("settings.control.resumePrograms")
          // Read as each terminal attaches (`ProgramResume`), so it applies to terminals started
          // from now on, and to a terminal whose session is gone when it comes back.
          Text(Self.resumeProgramsHelp)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("settings.control.resumeProgramsCaption")
          if let notice = claudeResumeHook.notice {
            Label {
              Text(notice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(systemName: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
            }
            .help(notice)
            .accessibilityIdentifier("settings.control.resumeProgramsNotice")
          }
        }

        VStack(alignment: .leading, spacing: 4) {
          Toggle("Report terminal as Ghostty", isOn: $reportsGhostty)
            .help(
              "New terminals set TERM=xterm-ghostty instead of xterm-256color. Programs that look "
                + "the terminal up by name, such as tmux, get Ghostty's extra features. Only this Mac "
                + "has the xterm-ghostty entry. top, sudo, and ssh to a machine without the entry "
                + "stop working."
            )
            .accessibilityIdentifier("settings.control.terminalReportsGhostty")
          // A surface takes its TERM from the config when it starts, so the reload `GhosttyApp`
          // makes on the change (`observeTerminalSettings`) is enough: the next terminal opened
          // gets the new value, and running shells keep theirs.
          Text(
            "Off, terminals use xterm-256color, which every Mac, server and container knows. On, "
              + "they use xterm-ghostty, and tmux gets full colour and curly underlines. top, sudo, "
              + "and ssh to a machine without the entry then stop working. Applies to new "
              + "terminals. Remote workrooms don't use this setting."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      } header: {
        Text("Behaviour")
      }

      QuickTerminalSection()
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
  }
}

/// Where the Quick Terminal slides in from, and the folder every terminal with no project starts in.
/// Its shortcut is in Settings ▸ Keyboard Shortcuts (#148).
private struct QuickTerminalSection: View {
  @Default(.quickTerminalEdge) private var edge
  @Default(.quickTerminalHidesWhenUnfocused) private var hidesWhenUnfocused
  // "" = the home folder.
  @Default(.newTerminalDirectory) private var directory

  var body: some View {
    Section {
      Picker("Slides in from", selection: $edge) {
        ForEach(QuickTerminalEdge.allCases, id: \.self) { edge in
          Text(edge.label).tag(edge)
        }
      }
      .help("The screen edge the Quick Terminal slides in from, centred along it.")
      .accessibilityIdentifier("settings.control.quickTerminalEdge")

      Toggle("Slide away when it loses focus", isOn: $hidesWhenUnfocused)
        .help("Hide the Quick Terminal when you click another window or switch apps.")
        .accessibilityIdentifier("settings.control.quickTerminalHidesWhenUnfocused")

      LabeledContent("Starting folder") {
        HStack {
          Text(startingFolder ?? "New terminals open in")
            .monospaced(startingFolder != nil)
            .foregroundStyle(startingFolder == nil ? .secondary : .primary)
            .lineLimit(1)
            .truncationMode(.middle)
          if startingFolder != nil {
            Button("Use “New terminals open in”") {
              section.setStartingFolder(.quickTerminal, to: nil)
            }
            .help("Start the Quick Terminal's new shells in the folder below.")
            .accessibilityIdentifier("settings.control.quickTerminalStartingFolderReset")
          }
          Button("Choose…", action: chooseStartingFolder)
            .help("Choose the folder the Quick Terminal's new shells start in.")
            .accessibilityIdentifier("settings.control.quickTerminalStartingFolder")
        }
      }
      .help(
        "The folder the Quick Terminal's new shells start in. Without one they follow “New "
          + "terminals open in”. A new folder applies from the next new shell.")
    } header: {
      Text("Quick Terminal")
    }

    Section {
      LabeledContent("New terminals open in") {
        HStack {
          Text(directory.isEmpty ? NSHomeDirectory() : directory)
            .monospaced()
            .lineLimit(1)
            .truncationMode(.middle)
          if !directory.isEmpty {
            Button("Use Home") { directory = "" }
              .help("Open new terminals in your home folder.")
              .accessibilityIdentifier("settings.control.newTerminalDirectoryReset")
          }
          Button("Choose…", action: choose)
            .help("Choose the folder new terminals open in.")
            .accessibilityIdentifier("settings.control.newTerminalDirectory")
        }
      }
      .help(
        "The folder a new terminal with no project starts in: a standalone terminal's, or a "
          + "terminal group's or the Quick Terminal's that has no starting folder of its own. A "
          + "folder that is gone opens your home folder.")
    } header: {
      Text("Terminals with no project")
    }
  }

  private func choose() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.directoryURL = URL(
      fileURLWithPath: QuickTerminalController.workingDirectory(for: directory))
    guard panel.runModal() == .OK, let url = panel.url else { return }
    directory = url.path == NSHomeDirectory() ? "" : url.path
  }

  /// The Quick Terminal's group's starting folder (ADR 0077), set here since the Open Tabs view
  /// lists no row for it (#819); nil follows "New terminals open in".
  private var section: TerminalsSection { .shared }
  private var startingFolder: String? { section.quickTerminal.startingFolder }

  private func chooseStartingFolder() {
    let group = section.quickTerminal
    guard
      let folder = TerminalGroupPrompts.chooseStartingFolder(for: group.title, current: group)
    else { return }
    section.setStartingFolder(.quickTerminal, to: folder)
  }
}

extension AgentSettingsPage {
  fileprivate var icon: SettingsPaneIcon {
    switch self {
    case .usage: SettingsPaneIcon(symbol: "chart.bar.fill", tint: .blue)
    case .commands: SettingsPaneIcon(symbol: "terminal", tint: Color(white: 0.25))
    case .integrations: SettingsPaneIcon(symbol: "puzzlepiece.extension", tint: .purple)
    }
  }
}

private struct CodingAgentSettingsPane: View {
  let page: AgentSettingsPage?
  @Binding var account: DashboardFooter.Entry.InspectorID?
  let open: (AgentSettingsPage) -> Void
  @Default(.terminalCodingAgentBackend) private var codingAgentBackend
  @Default(.terminalCodingAgentAutoDiagnose) private var codingAgentAutoDiagnose
  @Default(.terminalCodingAgentRedactSecrets) private var codingAgentRedactSecrets
  @Default(.usageInWindowFooter) private var savedWindowUsage
  @Default(.usageInPaneFooter) private var usageInPaneFooter
  @Default(.claudeUsageDeclined) private var claudeUsageDeclined
  @EnvironmentObject private var claudeUsageBridge: ClaudeUsageBridge
  @EnvironmentObject private var codingAgentUsage: CodingAgentUsageMonitor
  @State private var confirmingClaudeUsage = false
  @State private var bridgeError: String?

  private var windowUsage: Binding<Bool> {
    Binding(
      get: { codingAgentUsage.showsWindowUsage(savedWindowUsage) },
      set: { savedWindowUsage = $0 })
  }

  private func row(_ destination: AgentSettingsPage) -> some View {
    SettingsNavigationRow(id: "agent.\(destination)") {
      open(destination)
    } content: {
      destination.icon.accessibilityHidden(true)
      Text(destination.rawValue)
      Spacer()
    }
  }

  private func usageToggle(
    _ icon: SettingsPaneIcon, title: String, detail: String, isOn: Binding<Bool>, id: String
  ) -> some View {
    Toggle(isOn: isOn) {
      HStack(alignment: .top, spacing: Spacing.m) {
        icon.accessibilityHidden(true)
        VStack(alignment: .leading, spacing: Spacing.xxs) {
          Text(title)
          Text(detail).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .accessibilityIdentifier(id)
  }

  private var windowHint: String {
    if CodexBarConnection.setup != nil {
      return "Show account usage at the bottom of each window."
    }
    if !windowUsage.wrappedValue {
      return "You can still edit accounts below. Turn this on to show their usage in each window."
    }
    return "Choose which accounts show usage at the bottom of each window."
  }

  var body: some View {
    Form {
      if codingAgentUsage.usesDashboard || CodexBarConnection.setup != nil {
        switch page {
        case nil:
          Section {
            row(.usage)
            row(.commands)
            row(.integrations)
          }
        case .usage:
          if (codingAgentUsage.usesDashboard && !CodexBarConnection.awaitingInstallation)
            || CodexBarConnection.setup?.installation != nil
          {
            Section {
              usageToggle(
                SettingsPaneIcon(symbol: "macwindow", tint: .blue),
                title: "Show usage in the window footer",
                detail: windowHint,
                isOn: windowUsage, id: "settings.control.usageInWindowFooter")
              usageToggle(
                SettingsPaneIcon(symbol: "rectangle.split.2x1", tint: .teal),
                title: "Show usage in the terminal footer",
                detail:
                  "Show linked Codex accounts in terminals. For Claude, use the window footer.",
                isOn: $usageInPaneFooter, id: "settings.control.usageInPaneFooter")
            }
            if let inventory = codingAgentUsage.dashboardFooter, !inventory.groups.isEmpty {
              DashboardWindowSettings(inventory: inventory, selection: $account)
            }
            if codingAgentUsage.usesDashboard {
              DashboardPaneSettings(
                footer: codingAgentUsage.dashboardFooter, loading: codingAgentUsage.isPolling)
            }
          }
          Section {
            if let connection = CodexBarConnection.setup {
              CodexBarConnectionSettings(connection: connection)
            } else {
              DashboardDiagnosticsDisclosure { codingAgentUsage.dashboardDiagnostics }
            }
          }
        case .commands:
          failedCommands
        case .integrations:
          ClaudeBridgeRecoverySection()
          WorkroomSkillSection()
        }
      } else {
        standardSettings
      }
    }
    .id(page)
    .task {
      if codingAgentUsage.usesDashboard { await codingAgentUsage.checkDashboardDirectories() }
    }
    .formStyle(.grouped)
    .scrollContentBackground(.hidden)
    .onAppear {
      claudeUsageBridge.refreshState()
      CodexBarConnection.setup?.check()
    }
    .alert("Enable Claude usage?", isPresented: $confirmingClaudeUsage) {
      Button("Cancel", role: .cancel) {}
      Button("Enable") {
        do {
          try claudeUsageBridge.enable()
          claudeUsageDeclined = false
          codingAgentUsage.refresh()
        } catch {
          bridgeError = error.localizedDescription
        }
      }
    } message: {
      Text(
        "Workroom will update ~/.claude/settings.json to run its status-line wrapper. It stores "
          + "only rate_limits and forwards the original input unchanged to your current command."
      )
    }
    .alert(
      "Claude usage wasn’t enabled",
      isPresented: Binding(get: { bridgeError != nil }, set: { if !$0 { bridgeError = nil } })
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(bridgeError ?? "")
    }
  }

  private var failedCommands: some View {
    Section("Failed Commands") {
      Picker("Investigate with", selection: $codingAgentBackend) {
        Text("Auto (Claude, else Codex)").tag("auto")
        Text("Claude").tag("claude")
        Text("Codex").tag("codex")
      }
      .help("Which local agent CLI the Investigate button opens.")

      Toggle(isOn: $codingAgentAutoDiagnose) {
        Text("Diagnose automatically")
        Text(
          "Send failed commands and their output to Claude with its tools disabled. The agent you choose above only applies to Investigate."
        )
      }
      .accessibilityIdentifier("settings.control.autoDiagnose")
      Toggle(isOn: $codingAgentRedactSecrets) {
        Text("Redact obvious secrets before sending")
        Text("Workroom may miss some sensitive text.")
      }
    }
  }

  @ViewBuilder private var standardSettings: some View {
    failedCommands
    Section {
      footerPreferences
      // Only after "Don't Ask Again" in the footer: the one place left to change one's mind. Never
      // while cswap supplies Claude usage, which would ignore the bridge.
      if claudeUsageDeclined, claudeUsageBridge.canEnable, codingAgentUsage.claudeUsesBridge {
        LabeledContent("Claude usage") {
          Button("Enable…") { confirmingClaudeUsage = true }
        }
      }
    } header: {
      VStack(alignment: .leading, spacing: Spacing.xs) {
        Text("Usage")
        Text(usageHint)
          .font(.caption)
          .fontWeight(.regular)
          .foregroundStyle(.secondary)
      }
    }
    ClaudeBridgeRecoverySection()
    WorkroomSkillSection()
  }

  private var usageHint: String {
    let source = claudeUsageBridge.nightly ? "Workroom Stable" : "the footer"
    return "Claude usage comes from cswap when it is installed, one reading per account; otherwise "
      + "from Claude’s status line, once you enable it in \(source). Codex usage comes "
      + "from the Codex app server or its local session files."
  }

  @ViewBuilder private var footerPreferences: some View {
    Toggle("Show in the window footer", isOn: windowUsage)
      .accessibilityIdentifier("settings.control.usageInWindowFooter")
    Toggle("Show in the terminal footer", isOn: $usageInPaneFooter)
      .help("Only while a coding agent runs in that terminal.")
      .accessibilityIdentifier("settings.control.usageInPaneFooter")
  }
}
