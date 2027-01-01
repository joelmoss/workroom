import AppKit
import SwiftUI

/// Layout constants for the custom title bar, which `TitlebarAccessoryHost` puts in the window's own.
enum WorkroomTitlebar {
  /// The height of the system's title bar with no toolbar, and the least height the bar can have.
  @MainActor static let systemHeight = NSWindow.frameRect(
    forContentRect: .zero, styleMask: [.titled]
  ).height
  /// The bar's height: what two-line tabs need, whichever tabs it shows, so that switching between
  /// flat and grouped tabs moves nothing below it.
  @MainActor static let height = max(TwoLineTab.barHeight, systemHeight)
  /// How much more room two-line tabs have above than below. Everything in the bar, traffic lights
  /// included, is centred in what is below it, so all of it is on one line.
  static let topInset = TwoLineTab.topMargin - TwoLineTab.bottomMargin
  /// The bar of a window at `frame`, all its height, from `minX` to `maxX`, on screen.
  @MainActor static func rect(in frame: CGRect, from minX: CGFloat, to maxX: CGFloat) -> CGRect {
    CGRect(x: minX, y: frame.maxY - height, width: max(maxX - minX, 0), height: height)
  }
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

// The title bar's leading and trailing controls, either side of its tabs in one bar
// (`RootView.accessoryBarContent`), which `TitlebarAccessoryHost` puts in the window's title bar.
//
// Why not `.toolbar`: SwiftUI's placement is column-scoped in a `NavigationSplitView`
// (`.primaryAction` docks to a column, not the window edge), and its items render with the
// framework's own chrome. Plain SwiftUI views give every control one shared style and exact
// placement, independent of the split's columns.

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
    // Centred in the bar, as the tabs and the traffic lights are.
    .frame(maxHeight: .infinity)
  }
}

/// Trailing title-bar controls: the update pill, **window-level** and shown only while an update
/// waits. Everything else has left: notifications moved to the window footer, inspector visibility
/// to the activity bar, and issue #139 moved the selected target's run actions into each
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
    // Centred in the bar, as the tabs and their buttons are.
    .frame(maxHeight: .infinity)
  }
}
