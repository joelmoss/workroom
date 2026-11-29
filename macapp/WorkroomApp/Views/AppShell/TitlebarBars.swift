import AppKit
import SwiftUI

/// Layout constants for the custom title bar. The bar is drawn as the top strip of the window's
/// (full-size) content rather than in an `NSTitlebarAccessoryViewController` — a leading accessory
/// is clamped to the native ~32pt title-bar height and can't be made taller (verified), so the
/// Chrome/Arc approach is used instead: `.fullSizeContentView` + draw the bar in content at any
/// height. Tune `height` to taste.
enum WorkroomTitlebar {
  /// Standard title-bar height. The custom bar is now a `.left` titlebar accessory, which AppKit
  /// clamps to the standard title-bar height; this constant is used as the reorder-vs-drop threshold
  /// in `RootView.workroomChipLocal` (a chip drag staying within the bar strip is a reorder). ~28pt.
  static let height: CGFloat = 28
  /// Leading inset so the bar's first control clears the traffic-light cluster.
  static let trafficLightInset: CGFloat = 80
  /// The accessory row's own outer inset (`RootView.accessoryBarContent`), charged against the window
  /// edges.
  static let outerInset: CGFloat = 8
}

/// Toggles the window's `isMovable` to gate AppKit's automatic title-bar drag. The custom title bar
/// (issue #23) is drawn in the window's full-size content, where AppKit's title-bar drag ignores the
/// content views' `mouseDownCanMoveWindow` (verified) — so a drag anywhere in the bar, including on a
/// workroom tab chip, moves the whole *window* and steals the chip's reorder `DragGesture`. `isMovable`
/// is the one lever that actually disables that drag, but it's window-wide, so we flip it by hover:
/// the bar passes `movable = false` only while the cursor is over (or dragging) a chip, and `true`
/// otherwise — so the chips reorder while the empty bar still drags the window. Hover fires before the
/// press, so the flag is already set when the drag begins.
struct WindowMovableController: NSViewRepresentable {
  let movable: Bool

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    DispatchQueue.main.async { [weak view] in view?.window?.isMovable = movable }
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    nsView.window?.isMovable = movable
  }
}

/// The single unified title-bar toolbar, split into a leading and a trailing half hosted as
/// `NSTitlebarAccessoryViewController`s (see `TitlebarAccessory`). They sit in the window's *one*
/// title-bar row — the leading half right after the traffic lights, the trailing half at the
/// window's true trailing edge — so together they span the full width with the draggable title-bar
/// gap between them.
///
/// Why accessories rather than `.toolbar`: SwiftUI's `.toolbar` placement is column-scoped in a
/// `NavigationSplitView` (`.primaryAction` docks to a column, not the window edge), and `.toolbar`
/// items render with the framework's own chrome. Hosting plain SwiftUI `HStack`s in title-bar
/// accessories instead gives every control one shared `.borderless` style and exact placement,
/// independent of the split's columns.

/// A hairline group separator shared by the title-bar bars.
struct TitlebarDivider: View {
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    Rectangle()
      .fill(tokens.border)
      .frame(width: 1, height: 14)
      .padding(.horizontal, 4)
  }
}

/// Leading title-bar controls: sidebar toggle + history nav (issue #26). Our
/// own sidebar toggle (leftmost, right after the traffic lights) replaces NavigationSplitView's auto
/// one. `.toolbar(removing:)` is meant to drop it, but doesn't fully take, so the window toolbar is
/// hidden outright in `WindowBackgroundThemer` to kill its "more toolbar items" overflow chevron.
struct LeadingTitlebarBar: View {
  @EnvironmentObject var store: AppStore
  @EnvironmentObject var projectStore: ProjectStore

  var body: some View {
    HStack(spacing: 6) {
      // Nothing to list (no projects, no terminals): no sidebar to show, so no button for it.
      if store.sidebarHasContent {
        Button {
          store.toggleSidebar()
        } label: {
          Image(systemName: "sidebar.left")
        }
        .help(
          (store.sidebarVisible ? "Hide sidebar" : "Show sidebar")
            + Shortcuts.shared.table.hint(for: .projects)
        )
        .accessibilityLabel("Toggle sidebar")
        .accessibilityIdentifier("toolbar.toggleSidebar")
        // Hovering this button (while the sidebar is collapsed) peeks the sidebar via the edge-reveal
        // overlay (issue #74) — the trigger is the button alone, never the toolbar strip that used to
        // sit above the workroom tabs. Only report while collapsed so a hover with the sidebar pinned
        // doesn't churn reveal state.
        .onHover { hovering in
          if !store.sidebarVisible { store.hoveringLeftToggle = hovering }
        }

        TitlebarDivider()
      }

      // The two identifiers below are a deliberate hook with no test behind them yet: the nav UI test
      // drives ⌘[/⌘] instead, because these buttons live in an AppKit titlebar accessory that no
      // XCUITest has ever queried, and a tap on a `.disabled` one fails silently (a green test proving
      // nothing). Kept so a future titlebar test has a handle. `accessibilityLabel` is what assistive
      // tech actually reads.
      Button {
        store.navigateBack()
      } label: {
        Image(systemName: "chevron.left")
      }
      .help("Back" + Shortcuts.shared.table.hint(for: .back))
      .accessibilityLabel("Back")
      .accessibilityIdentifier("toolbar.navigateBack")
      .disabled(!store.canGoBack)

      Button {
        store.navigateForward()
      } label: {
        Image(systemName: "chevron.right")
      }
      .help("Forward" + Shortcuts.shared.table.hint(for: .forward))
      .accessibilityLabel("Forward")
      .accessibilityIdentifier("toolbar.navigateForward")
      .disabled(!store.canGoForward)
    }
    .buttonStyle(ToolbarIconButtonStyle())
    .padding(.horizontal, 10)
    // The titlebar accessory host is the full title-bar height (52pt — NOT 28), and NSHostingView
    // top-aligns a fixed-height root inside it, so the icons sat high. Fill the host and let the HStack
    // centre its buttons on the traffic-light line (the close button centres at y=26 of the 52pt host).
    .frame(maxHeight: .infinity)
  }
}

/// Trailing title-bar controls: the update pill, **window-level** and shown only while an update
/// waits. Everything else has left: notifications moved to the window footer, inspector visibility
/// to the activity bar, and issue #139 moved the selected target's run/open-in actions into each
/// workroom pane's own title bar, where a co-displayed split member's are reachable too. The
/// appearance and theme controls moved to the activity bar too (`ActivityBarAppearanceControls`),
/// above its Settings gear, and so did Quick Terminal, above those, over a divider, and Agents, at
/// the rail's top.
struct TrailingTitlebarBar: View {
  @EnvironmentObject var updater: Updater

  var body: some View {
    HStack(spacing: 6) {
      // A newer version is waiting (Sparkle gentle reminder). Self-hides when no update is pending.
      // It lives here, not in the leading bar, because there it overran the sidebar and sat on the
      // NavigationSplitView's sidebar/detail divider, whose full-height resize grab zone stole the
      // cursor (and a drag resized the sidebar). At the window's trailing edge it's nowhere near
      // that divider. It sits at the accessory row's own outer inset from the window's edge.
      if updater.availableVersionString != nil {
        UpdateAvailableButton()
      }
    }
    // Fill the full-height (52pt) accessory host so the HStack centres its pill — see
    // LeadingTitlebarBar.
    .frame(maxHeight: .infinity)
  }
}
