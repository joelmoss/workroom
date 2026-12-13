import AppKit
import SwiftUI

/// Icon metrics for the workroom pane header's action group (issue #139). One place, because "every
/// button and every icon the same size" is only enforceable if the numbers aren't scattered across
/// three files. The wells themselves are uniform already — every control here wears
/// `ToolbarIconButtonStyle`, so each gets the same 22pt square.
enum PaneToolbarIcon {
  /// Point size for every SF Symbol in the group — run/stop/restart, the chevron, the ✕. Set on the
  /// group so each glyph inherits it; matches the ambient size these buttons had in the window title
  /// bar, so moving them into the header didn't resize them.
  static let glyph: CGFloat = 13
}

/// The run-command controls for one workroom (issue #7): a Run button that becomes Restart + Stop
/// while the command is running. Reads run-state straight off `AppStore` — `@EnvironmentObject`
/// re-evaluates on `@Published` changes, so the toggle flips live (OV-A). A plain `View` (not
/// `ToolbarContent`) so it composes into its host bar.
///
/// Hosted in the **workroom pane title bar** since issue #139, one per visible workroom, and it acts
/// on `target` rather than the selection — `store.runOrFocusRunCommand(for:)` is the per-target door
/// precisely so pressing Run on a co-displayed split member can't start the run in the *selected*
/// workroom instead.
///
/// Note on the same workroom open in two windows: each window has its own `runStates`, so window B
/// can show Run while A shows Stop. That is pre-existing and is resolved at *press* time, not render
/// time — `runOrFocusRunCommand(for:)`'s `.armed/.none` branch finds the owning window
/// (`RunCommands.runOwner`) and focuses its run terminal instead of forking a second server.
/// Rendering a distinct "focus the owner" button here would need cross-store observation the app
/// doesn't have, so it would go stale rather than help.
struct RunControls: View {
  let target: TerminalTarget
  /// The owning project's path — used to look up the configured command (`hasRunCommand`).
  let projectPath: String
  @EnvironmentObject var store: AppStore
  @EnvironmentObject var runCommand: RunCommandController
  @EnvironmentObject var runCommands: RunCommands

  /// Restart and Stop form a pair. Each well adds 3pt of padding, so the glyphs sit 8pt apart.
  private static let pairSpacing: CGFloat = 2

  /// Width held constant across run states: two wells plus the pair's gap. Without this the group is 1
  /// button wide idle and 2 wide running, and that swing shifts everything to its right AND eats into the
  /// pane title bar's identity label — so the workroom's name would re-truncate the moment a run started
  /// (issue #139). Same reasoning as `WorkroomTabBar`'s opacity-toggled divider: keep the layout, change
  /// the paint. Derived from the style and the spacing rather than restating either, so retuning one
  /// can't leave a gap.
  static let reservedWidth: CGFloat = ToolbarIconButtonStyle.footprint * 2 + pairSpacing

  var body: some View {
    // No `canRunCommand` gate: the header's Run button is shown for any present target, even one whose
    // project has no run command configured (issue #139 follow-up). Pressing it then opens Project
    // Settings with the warning banner — `runOrFocusRunCommand(for:)` has done that since issue #127, it
    // was just unreachable by click while the button hid itself. A button that teaches you how to
    // configure a run command beats no button at all. (The sidebar's per-row button still hides: a list
    // of many workrooms each offering a settings shortcut would be noise.) A remote or container
    // workroom whose panes open here shows it too: its run runs on its host (#522).
    if target.opensTerminals {
      let running = runCommand.isRunCommandRunning(for: target.id)
      // Stop deliberately TRAILS Restart (it used to lead), and the idle Run is trailing-aligned in the
      // reserved box, so Stop lands exactly where Run was: the primary toggle keeps its position under
      // the cursor across a press, and Restart appears in the space that was already reserved for it
      // rather than pushing anything sideways. The idle gap therefore sits on the group's LEADING edge,
      // reading as breathing room after the workroom's name.
      HStack(spacing: Self.pairSpacing) {
        if running {
          Button {
            store.restartRunCommand(for: target)
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .help("Restart the run command" + Shortcuts.shared.table.hint(for: .restart))
          .accessibilityLabel("Restart")
          .accessibilityIdentifier("runCommand.restart")

          Button {
            runCommand.stopRunCommand(for: target)
          } label: {
            Image(systemName: "stop.fill")
          }
          .help("Stop the run command" + Shortcuts.shared.table.hint(for: .stop))
          .accessibilityLabel("Stop")
          .accessibilityIdentifier("runCommand.stop")
        } else {
          // Not running (no run tab, or stopped-but-open). The per-target door starts it, re-runs a
          // stopped pane, or focuses an existing one (OV-B) — always in THIS workroom. With nothing
          // configured it opens Project Settings instead, so say so rather than promising a run that
          // won't happen.
          Button {
            store.runOrFocusRunCommand(for: target)
          } label: {
            Image(systemName: "play.fill")
          }
          .help(
            runCommands.hasRunCommand(forProject: projectPath)
              ? "Run the project command" + Shortcuts.shared.table.hint(for: .run)
              : "No run command configured — set one in Project Settings"
                + Shortcuts.shared.table.hint(for: .run)
          )
          .accessibilityLabel("Run")
          .accessibilityIdentifier("runCommand.run")
        }
      }
      .frame(width: Self.reservedWidth, alignment: .trailing)
    }
  }
}
