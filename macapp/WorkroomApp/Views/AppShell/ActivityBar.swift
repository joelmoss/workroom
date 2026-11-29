import AppKit
import Defaults
import DesignSystem
import SwiftUI

/// The right **activity bar** (issue: activity bar) — a thin vertical icon rail pinned to the
/// window's trailing edge, VSCode-style. One large icon per `ActivitySection`; clicking one shows
/// that section's pane in the inspector, clicking the active one collapses the pane (the bar stays).
///
/// Always visible (unlike the inspector content pane it drives). Flat `panel` chrome so it reads as
/// the same surface as the title bar and sidebars. Lives inside `RootView`'s
/// detail `HStack` — inside the detail-only `NavigationSplitView` — so its buttons get working
/// `.onHover` tracking (a raw content view near the title bar loses it, issue #114).
struct ActivityBar: View {
  @EnvironmentObject var store: AppStore
  @EnvironmentObject var vcsStatus: VCSStatusService
  @Default(.showInspector) private var showInspector
  @Environment(\.themeTokens) private var tokens
  /// The rail's width. Not private: its buttons' frames (`RailTabMetrics`, `RailIconMetrics`) and
  /// the window footer's bell, directly below it, size to it, and a hand-copied number would drift.
  static let width: CGFloat = 44

  /// Whether the divider under Agents shows: only between Agents and the section buttons, so never
  /// with either gone (the lab off, or nothing to inspect), when it would divide nothing.
  static func showsAgentsDivider(agents: Bool, sections: Bool) -> Bool { agents && sections }

  var body: some View {
    // Re-renders on every click, so `showInspector` is read fresh (`AppStore.inspectorToggles`).
    let _ = store.inspectorToggles
    let agents = store.agentsLab.isOn
    VStack(spacing: 2) {
      // Agents (⇧⌘A): the Agents tab, as the sidebar Agents view's Overview row opens it, so it has
      // that row's glyph, first on the rail. Only while Settings ▸ Labs ▸ Agents is on —
      // `AgentsLab` is observable, so flipping the switch shows or hides it in every window at
      // once. A section button's look (`RailTabButton`), selected while the main area shows the
      // tab; the two are independent, so it and a section can both look selected. A toggle, as a
      // section button is: a click while the tab shows goes back to the place before it. Its
      // tooltip names the action, so only Show carries ⇧⌘A, which only shows.
      if agents {
        let shows = store.showsAgentsTab
        RailTabButton(active: shows, action: { store.toggleAgentsTab() }) {
          Image(systemName: AgentsIcon.systemImage)
        }
        .help(
          shows ? "Hide Agents" : "Show Agents" + Shortcuts.shared.table.hint(for: .agentsTab)
        )
        .accessibilityLabel("Agents")
        .accessibilityIdentifier("activityBar.agents")
      }
      if Self.showsAgentsDivider(agents: agents, sections: store.selectionIsInspectable) {
        RailDivider()
      }
      // Nothing selected to inspect (no selection, the Quick Terminal): no inspector to show, so
      // only the bottom cluster stays on the rail. A terminal with no project has one: it follows
      // its folder.
      ForEach(store.selectionIsInspectable ? ActivitySection.allCases : []) { section in
        ActivityBarButton(
          section: section,
          // Active only while the pane is actually shown — a closed inspector highlights nothing
          // (VSCode behaviour), so the bar never implies content is visible when it isn't.
          active: showInspector && store.activeInspectorSection == section,
          // A dirty dot on the Changes icon so uncommitted changes are visible without opening (or
          // even leaving) the pane — same orange `warning` tint the sidebar/tab dirty dot uses.
          badged: section == .changes && changesDirty
        ) {
          store.apply(.iconClick(section))
        }
      }
      Spacer(minLength: 0)
      // Quick Terminal (⌥§ by default): a shell in its own slide-in window, from any selection,
      // drawn as the small buttons below it are, over a divider that sets those preferences off.
      // It was the title bar's. Slides the panel in, or out while it shows, as the panel was when
      // the click began (`.toggleFromButton`): the click takes the panel's focus, which can slide
      // it away first. The panel's visibility isn't observable, so the tooltip names both.
      Button {
        QuickTerminalRequest.toggleFromButton.post()
      } label: {
        // The `.badge.plus` extends this glyph's box upward, so a plain centre sits ~0.5pt high vs
        // the other icons; nudge it down to sit on the same line.
        Image(systemName: "macwindow.badge.plus")
          .offset(y: 0.5)
          .railIconGlyph(tokens)
      }
      .buttonStyle(.plain)
      .railIconWell()
      .help("Show or Hide Quick Terminal" + Shortcuts.shared.table.hint(for: .quickTerminal))
      .accessibilityLabel("Quick Terminal")
      .accessibilityIdentifier("activityBar.quickTerminal")
      RailDivider()
      // Appearance and Theme, just above Settings: window-wide looks, like the gear's preferences.
      ActivityBarAppearanceControls(modals: store.modals)
      SettingsLink {
        Image(systemName: "gearshape").railIconGlyph(tokens)
      }
      .buttonStyle(.plain)
      .railIconWell()
      .help("Settings (⌘,)")
      .accessibilityLabel("Settings")
      .accessibilityIdentifier("activityBar.settings")
    }
    .padding(.vertical, 6)
    .frame(width: Self.width)
    .frame(maxHeight: .infinity)
    // Not under the title bar: a fill there leaves the bar out of the window's drag region — see
    // `RootView.detail`. The flat panel, or Glass's chrome backing under glass (#730).
    // A view background stays inside the safe area, as `ignoresSafeAreaEdges: []` did.
    .background { ChromeBackground(role: .bar) }
  }

  /// Whether the inspector's current target has an uncommitted working tree — drives the Changes
  /// icon's dirty dot. Keyed off the inspector's subject (nothing when the selection has no open
  /// tabs, so the Changes pane is empty and the dot stays hidden), matching what the pane shows.
  private var changesDirty: Bool {
    vcsStatus.status(for: store.inspectorRepositorySubject)?.dirty == true
  }
}

/// The activity bar's appearance and theme buttons, stacked above its Settings gear and drawn as the
/// gear is. They were the title bar's; they live on the rail because, unlike the title bar, it is in
/// every window whatever the selection (`RootView.detail` always renders `ActivityBar`), so the
/// `Theme…` command always has its anchor here.
private struct ActivityBarAppearanceControls: View {
  @EnvironmentObject var store: AppStore
  /// The window's (`store.modals`), handed in rather than read from the environment, so a host of
  /// the bar needs only what `ActivityBar` itself reads.
  @ObservedObject var modals: ModalState
  @Environment(\.themeTokens) private var tokens

  @Default(.appearance) private var appearance

  /// The theme dropdown (issue #36), anchored to its own button.
  ///
  /// Window-local `@State`, like the sheets `RootView` owns: the `Theme…` command's notification is
  /// broadcast to every window, and the key-window guard below is what decides which one opens.
  @State private var showThemePicker = false

  /// The tab the dropdown opens on: the current appearance's (#735), worked out as it opens.
  @State private var themePickerTab: ThemePickerTab = .dark

  /// Open or close the dropdown, on the current appearance's tab when opening.
  private func toggleThemePicker() {
    if !showThemePicker { themePickerTab = .current() }
    showThemePicker.toggle()
  }

  var body: some View {
    // No spacing: each button is the bell's full height, whose well leaves the gap between them.
    VStack(spacing: 0) {
      Button {
        appearance = appearance.next
      } label: {
        Image(systemName: appearance.symbol).railIconGlyph(tokens)
      }
      .railIconWell()
      .help("Appearance: \(appearance.label) — click to switch to \(appearance.next.label)")
      .accessibilityLabel("Appearance: \(appearance.label)")
      .accessibilityIdentifier("activityBar.appearance")

      // Theme (⌘⇧K) — a dropdown anchored here rather than a sheet or a window of its own, because
      // picking a theme is a live-preview gesture: ↑/↓ apply families as you move through them, so the
      // app behind the dropdown IS the preview. A sheet made that impossible twice over (measured on
      // the real build): its modality had AppKit render the whole window inactive — traffic lights
      // greyed, the sidebar's VCS dot badges orange → dull brown — and being anchored under the title
      // bar it sat on top of the content whose colours you were choosing, with nothing to drag.
      //
      // A popover is transient, so it needs no dismiss affordance and no modal bookkeeping: clicking
      // anywhere else closes it, and anything that raises a dialog closes it too (below). It is
      // therefore deliberately absent from `ModalState.hasModalPresentation`. It opens to the rail's
      // leading side, over the window rather than off its trailing edge.
      Button {
        toggleThemePicker()
      } label: {
        Image(systemName: "paintpalette").railIconGlyph(tokens)
      }
      .railIconWell()
      .help("Theme" + Shortcuts.shared.table.hint(for: .theme))
      .accessibilityLabel("Theme")
      .accessibilityIdentifier("activityBar.theme")
      .popover(isPresented: $showThemePicker, arrowEdge: .leading) {
        ThemePicker(tab: themePickerTab)
      }
    }
    .buttonStyle(.plain)
    // The `Theme…` command (⌘⇧K) can't anchor a popover from a menu, so it posts and this rail —
    // which owns the anchor — presents. Guarded on the key window because the post reaches every
    // window; toggling means the shortcut closes the dropdown as well as opening it.
    //
    // The guard and the toggle only compose because a popover does NOT take key from the window it is
    // attached to — measured: with the dropdown open and its search field holding first responder,
    // ⌘⇧K still closes it, so `isKeyWindow` was still true. If that ever changed, the shortcut could
    // open the dropdown and then never close it, which is why `ThemePickerUITests` presses ⌘⇧K twice.
    .onReceive(NotificationCenter.default.publisher(for: .showThemePicker)) { _ in
      guard store.hostWindow?.isKeyWindow ?? false else { return }
      toggleThemePicker()
    }
    // A popover dismisses itself on a click outside, but a *keyboard* command never sends that click, so
    // the two window-level changes a command can make close it explicitly: a dialog or sheet coming up
    // (a dropdown hanging over a modal is confusing and unreachable past), and the selection moving
    // (⌥⌘digit, the quick switchers), which a stale dropdown would be sitting on top of.
    //
    // Deliberately NOT exhaustive, so don't read it as "any keystroke closes it": ⌘⇧L (flip light/dark)
    // and ⌘1–9 (focus a terminal tab) change neither value and leave the dropdown up. ⌘⇧L especially is
    // the point — flipping appearance with the picker still open is how you check a family's other
    // variant.
    .onChange(of: modals.hasModalPresentation) { _, blocked in
      if blocked { showThemePicker = false }
    }
    // Only a real navigation BETWEEN two targets closes it. Both transitions involving nil are
    // background events that would otherwise yank away a dropdown the user just opened: `selectedTargetID`
    // is nil until the project list resolves and is then filled from the persisted selection
    // (`AppStore` — "a restore that loses the race to a user click"), and a reload that finds the selected
    // workroom gone nils it back out. Neither is the user navigating.
    .onChange(of: store.selectedTargetID) { old, new in
      if old != nil, new != nil { showThemePicker = false }
    }
  }
}

/// The rail's small icon buttons, the notifications bell's size: the Quick Terminal, appearance,
/// theme and Settings buttons draw their glyphs and wells with these, as the bell does, so the five
/// match by construction. The rail's large buttons are `RailTabMetrics`'.
enum RailIconMetrics {
  static let glyphSize: CGFloat = 13
  static let glyphWeight: Font.Weight = .regular
  /// The button's frame: the rail's width, and the window footer's height, where the bell sits.
  static var width: CGFloat { ActivityBar.width }
  static var height: CGFloat { WindowFooter.height }
  /// The hover well, inset from the frame.
  static let wellRadius: CGFloat = 6
  static let wellInsetH: CGFloat = 4
  static let wellInsetV: CGFloat = 2
}

extension View {
  /// A rail icon's glyph at the bell's size, in its frame and hit area.
  func railIconGlyph(_ tokens: ThemeTokens) -> some View {
    font(.system(size: RailIconMetrics.glyphSize, weight: RailIconMetrics.glyphWeight))
      .foregroundStyle(tokens.fgMuted)
      .frame(width: RailIconMetrics.width, height: RailIconMetrics.height)
      .contentShape(Rectangle())
  }

  /// A rail icon's hover well, the bell's.
  func railIconWell() -> some View { modifier(RailIconWell()) }
}

private struct RailIconWell: ViewModifier {
  @State private var hovering = false
  @Environment(\.themeTokens) private var tokens

  func body(content: Content) -> some View {
    content
      .background {
        RoundedRectangle(cornerRadius: RailIconMetrics.wellRadius)
          .fill(hovering ? tokens.hover : Color.clear)
          .padding(.horizontal, RailIconMetrics.wellInsetH)
          .padding(.vertical, RailIconMetrics.wellInsetV)
      }
      .onHover { hovering = $0 }
  }
}

/// The rail's large icon buttons: Agents and the inspector's section buttons at its top, all drawn
/// by `RailTabButton`, so they match by construction.
enum RailTabMetrics {
  static let glyphSize: CGFloat = 18
  static let glyphWeight: Font.Weight = .regular
  /// The button's frame: the rail's width.
  static var width: CGFloat { ActivityBar.width }
  static let height: CGFloat = 40
  /// The hover (or active) well, inset from the frame: the small buttons' well, so the two line up
  /// down the rail and the dividers between them sit evenly (`RailDivider`).
  static var wellRadius: CGFloat { RailIconMetrics.wellRadius }
  static var wellInsetH: CGFloat { RailIconMetrics.wellInsetH }
  static var wellInsetV: CGFloat { RailIconMetrics.wellInsetV }
  /// The active strip on the inner edge, and how far it stops short of the frame's top and bottom.
  static let stripWidth: CGFloat = 2
  static let stripInsetV: CGFloat = 8
}

/// The rail's hairlines: under Agents, setting it off from the section buttons, and over the
/// preference buttons, setting them off from Quick Terminal. It spans exactly the wells either side
/// of it (both kinds of button inset theirs `wellInsetH`, 4pt), and its gap is the same above and
/// below: each pair of neighbours insets its wells the same `wellInsetV` from their frames.
private struct RailDivider: View {
  @Environment(\.themeTokens) private var tokens
  /// Between the line and each neighbour's frame, on top of the rail's stack spacing.
  static let gap: CGFloat = 4

  var body: some View {
    Rectangle()
      .fill(tokens.border)
      .frame(height: 1)
      .padding(.horizontal, RailIconMetrics.wellInsetH)
      .padding(.vertical, Self.gap)
      .accessibilityHidden(true)
  }
}

/// One large rail icon (`RailTabMetrics`). Active state is signalled by **position** (a 2pt accent
/// strip on the inner edge) and **brightness** (`fg` vs `fgMuted` glyph), not hue alone, so it reads
/// for red/green colour-blind users too (see the `run-status-glyph-colorblind` learning). Hover gets
/// the standard `hover` wash. Callers add the tooltip, accessibility label and stable identifier
/// every control carries.
struct RailTabButton<Glyph: View>: View {
  var active = false
  /// Draws a `warning` dirty dot at the icon's bottom-left (currently the Changes icon when the
  /// working tree has uncommitted changes) — the low corner keeps it clear of the glyph.
  var badged = false
  let action: () -> Void
  @ViewBuilder let glyph: Glyph
  @State private var hovering = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Button(action: action) {
      glyph
        .font(.system(size: RailTabMetrics.glyphSize, weight: RailTabMetrics.glyphWeight))
        .foregroundStyle(active ? tokens.fg : tokens.fgMuted)
        .frame(width: RailTabMetrics.width, height: RailTabMetrics.height)
        .overlay(alignment: .bottomLeading) {
          if badged {
            // A11y-hidden — the caller announces the state once, on the button's accessibility value
            // ("has changes"), which the UITest reads. Low corner so it never crowds the glyph.
            Circle()
              .fill(tokens.warning)
              .frame(width: 7, height: 7)
              .padding(.bottom, 8)
              .padding(.leading, 9)
              .accessibilityHidden(true)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .background {
      ZStack(alignment: .leading) {
        RoundedRectangle(cornerRadius: RailTabMetrics.wellRadius)
          .fill(active ? tokens.accentSoft : (hovering ? tokens.hover : Color.clear))
          .padding(.horizontal, RailTabMetrics.wellInsetH)
          .padding(.vertical, RailTabMetrics.wellInsetV)
        if active {
          tokens.accent
            .frame(width: RailTabMetrics.stripWidth)
            .clipShape(Capsule())
            .padding(.vertical, RailTabMetrics.stripInsetV)
        }
      }
    }
    .onHover { hovering = $0 }
    // The selected look's words, from the same value, so the two can't disagree.
    .accessibilityAddTraits(active ? [.isSelected] : [])
  }
}

/// One inspector section's rail icon: a `RailTabButton` that shows or hides its pane.
private struct ActivityBarButton: View {
  let section: ActivitySection
  let active: Bool
  /// The Changes icon's dirty dot (`RailTabButton.badged`).
  var badged: Bool = false
  let action: () -> Void

  var body: some View {
    RailTabButton(active: active, badged: badged, action: action) { section.image }
      .help(helpText)
      .accessibilityLabel(section.label)
      .accessibilityValue(badged ? "has changes" : "")
      .accessibilityIdentifier("activitySection.\(section.rawValue)")
  }

  /// Tooltip: what the click does plus the View-menu shortcut that does the same thing. Names the
  /// *action*, not the state — while the pane is showing, a click collapses it, so the tooltip says
  /// "Hide" (matching the title bar's sidebar button). The Changes icon appends the dirty-tree state
  /// so the dot has words.
  private var helpText: String {
    let action = active ? "Hide \(section.label)" : "Show \(section.label)"
    let base = action + Shortcuts.shared.table.hint(for: section.shortcutAction)
    return badged ? "\(base) — working tree has changes" : base
  }
}

/// The notifications bell at the trailing edge of the window footer.
/// Not an `ActivitySection` — it opens a popover listing all notifications rather than driving a
/// pane, so it draws no active strip. A plain click toggles the popover; ⌘-click walks the backlog
/// (opens the oldest pending notification's terminal, mirroring ⇧⌘N). Disabled with no unread; an
/// unread-count badge sits at the glyph's top-trailing corner. Because the bar lives in a normal
/// SwiftUI view (unlike the title-bar accessory), a plain `.popover` anchors reliably — no
/// hand-hosted `NSPopover` needed (contrast the old title-bar bell, which had to hand-host one).
struct NotificationsBarButton: View {
  @EnvironmentObject var store: AppStore
  @EnvironmentObject var notifications: NotificationCenterStore
  /// The one count the Dock badge and the menu bar show too (ADR 0064).
  @ObservedObject private var registry = WindowRegistry.shared
  @State private var showPopover = false
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Button {
      if NSEvent.modifierFlags.contains(.command) {
        store.openOldestNotification()
      } else {
        showPopover.toggle()
      }
    } label: {
      Image(systemName: "bell")
        .railIconGlyph(tokens)
        .overlay(alignment: .topTrailing) {
          UnreadBadge(count: registry.aggregateUnread)
            .padding(.top, 3)
            .padding(.trailing, 5)
        }
    }
    .buttonStyle(.plain)
    .railIconWell()
    // Enabled by what the popover lists, not the count: a request can be listed but not counted.
    .disabled(notifications.items.isEmpty)
    // The popover itself has no key equivalent (⌥⌘N was retired with issue #118), so the tooltip
    // advertises Next Notification's keys, the Go-menu item the ⌘-click mirrors (#148: whatever
    // they are now).
    .help(
      notifications.items.isEmpty
        ? "No notifications"
        : "Show notifications (⌘-click"
          + (Shortcuts.shared.table.label(for: .nextNotification).map { " or \($0)" } ?? "")
          + " for next)"
    )
    .accessibilityLabel(
      registry.aggregateUnread > 0
        ? "Notifications, \(registry.aggregateUnread) unread" : "Notifications"
    )
    .accessibilityIdentifier("activityBar.notifications")
    .popover(isPresented: $showPopover, arrowEdge: .bottom) {
      NotificationsPopover(onActivate: { showPopover = false })
        .environmentObject(store.projectStore)
        .environmentObject(notifications)
        .frame(width: 320, height: 360)
    }
  }
}
