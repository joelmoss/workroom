import AppKit
import XCTest

@testable import Workroom

/// `GhosttySurfaceView.isAppShortcut` — which key combinations Workroom keeps for itself instead of
/// letting them reach the terminal.
///
/// This is load-bearing and silently easy to get wrong. A menu shortcut that ISN'T reserved reaches
/// libghostty, and a TUI running in an enhanced keyboard mode (Claude, Codex) consumes it — so the menu
/// item's key equivalent never fires and the shortcut appears simply not to work, but only while an
/// agent is running. That has shipped twice (most recently issue #128). The registry decides now
/// (#148, ADR 0076); these pin what the defaults reserve, and that a rebind moves the reservation.
@MainActor
final class AppShortcutReservationTests: XCTestCase {

  private func reserved(
    _ key: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0,
    table: ShortcutTable = .defaults
  ) -> Bool {
    GhosttySurfaceView.isAppShortcut(
      modifierFlags: flags, keyCode: keyCode, characters: key, table: table)
  }

  // MARK: Room menu's Fetch/Push/Pull (the new ones)

  /// Every Room menu Fetch/Push/Pull shortcut, checked against the menu's own declarations. The
  /// three-modifier ones (Fetch, Pull with Rebase) fail every other branch in the classifier, so
  /// they need their own — which is exactly the kind of gap that has bitten before.
  func testEveryRoomMenuRemoteShortcutIsReserved() {
    let menuShortcuts: [(String, NSEvent.ModifierFlags, String)] = [
      ("f", [.command, .shift, .option], "Fetch"),
      ("p", [.command, .shift], "Push"),
      ("p", [.command, .shift, .option], "Pull with Rebase"),
    ]
    for (key, flags, name) in menuShortcuts {
      XCTAssertTrue(
        reserved(key, flags),
        "\(name)'s shortcut isn't reserved — a focused TUI will swallow it and the menu item will "
          + "look broken only while an agent is running")
    }
  }

  /// Room ▸ Commit… (⌥⌘↩), matched by Return's key code; a bare or ⌘-only Return stays the
  /// terminal's.
  func testCommitShortcutIsReserved() {
    XCTAssertTrue(reserved("\r", [.command, .option], keyCode: 36), "⌥⌘↩")
    XCTAssertFalse(reserved("\r", [], keyCode: 36), "↩")
    XCTAssertFalse(reserved("\r", .option, keyCode: 36), "⌥↩")
  }

  // MARK: Regression guard for the combinations already reserved

  func testExistingShiftCommandShortcutsStayReserved() {
    XCTAssertFalse(reserved("o", [.command, .shift]), "⇧⌘O is unassigned")
    for key in ["d", "f", "g", "k", "l", "m", "n", "r"] {
      XCTAssertTrue(reserved(key, [.command, .shift]), "⇧⌘\(key.uppercased())")
    }
  }

  /// Find in Workroom's Next and Previous Result (#904) step through results from a terminal too.
  func testFindInWorkroomStepShortcutsAreReserved() {
    XCTAssertTrue(reserved("g", [.command, .option]), "⌥⌘G")
    XCTAssertTrue(reserved("g", [.command, .option, .shift]), "⇧⌥⌘G")
  }

  func testExistingOptionCommandShortcutsStayReserved() {
    // ⌥⌘I = Details: a focused TUI would otherwise swallow it. ⌥⌘N/⌥⌘O are the File-menu
    // "…in Split" items (issue #163); ⌥⌘N was un-reserved with issue #118 and deliberately re-taken.
    // ⌥⌘S is macOS's Toggle Sidebar, caught for Projects. (⌥⌘B, a second Projects key, went with
    // #148: an action has one shortcut.) ⌥⌘T is New Standalone Terminal (#655).
    for key in ["r", "i", "c", "f", "y", "p", "s", "n", "o", "t"] {
      XCTAssertTrue(reserved(key, [.command, .option]), "⌥⌘\(key.uppercased())")
    }
  }

  func testExistingCommandOnlyShortcutsStayReserved() {
    for key in ["n", "t", "w", "o", "d", "q", "h", "m", ",", "[", "]", "r", "f", "g", "b"] {
      XCTAssertTrue(reserved(key, .command), "⌘\(key)")
    }
    for digit in 1...9 {
      XCTAssertTrue(reserved("\(digit)", .command), "⌘\(digit)")
    }
  }

  /// ⌥⌘←/→ and ⇧⌥⌘←/→ are matched by key CODE, because `charactersIgnoringModifiers` returns a
  /// function-key sentinel for arrows rather than a letter.
  func testArrowTabNavigationIsReservedByKeyCode() {
    for code: UInt16 in [123, 124] {
      XCTAssertTrue(reserved("\u{F702}", [.command, .option], keyCode: code))
      XCTAssertTrue(reserved("\u{F702}", [.command, .option, .shift], keyCode: code))
    }
  }

  /// ⌃⌘arrows is split-pane focus — monitor-only with no menu item, so it deliberately passes through
  /// to the terminal at a split's edge.
  func testControlCommandArrowsStayUnreserved() {
    for code: UInt16 in [123, 124] {
      XCTAssertFalse(reserved("\u{F702}", [.command, .control], keyCode: code))
    }
  }

  /// ⌃⌘O opens the focused detail panel in its own window (issue #172). It is a Window-menu key
  /// equivalent, so without the reservation a focused TUI in an enhanced keyboard mode eats it and the
  /// menu item never fires — the exact bite the ⌃⌘S sidebar toggle already took.
  func testControlCommandOIsReservedForPopOut() {
    XCTAssertTrue(reserved("o", [.command, .control]))
    XCTAssertFalse(reserved("x", [.command, .control]), "only S, O, T and P are ours on ⌃⌘")
  }

  /// ⌃⌘T and ⌃⌘P show the sidebar's Open Tabs and Projects views (View ▸ Sidebar), so a focused
  /// TUI can't eat them, as ⌃⌘S, Show Sidebar, beside them.
  func testControlCommandTAndPAreReservedForTheSidebarsViews() {
    XCTAssertTrue(reserved("t", [.command, .control]))
    XCTAssertTrue(reserved("p", [.command, .control]))
  }

  /// Tab (keyCode 48) is **deliberately never reserved**, for either quick switcher (issue #132).
  ///
  /// Adding it here was considered and rejected: this classifier is static, but whether the app owns
  /// ⌃Tab depends on runtime state — a workroom with one pane has nothing to switch to, so the key is
  /// left to the terminal. The `AppDelegate` monitor decides instead (it runs inside `NSApp.sendEvent`,
  /// ahead of key-equivalent dispatch, so a switch that *does* happen never leaks the key to the
  /// surface). Same reasoning as ⌃⌘arrows above. Pinned so a future "defence in depth" edit can't
  /// silently make that decision static.
  func testTabIsNeverReservedForAnyModifierCombination() {
    let combos: [NSEvent.ModifierFlags] = [
      [], [.shift], [.option], [.option, .shift], [.control], [.control, .shift],
      [.command], [.command, .shift], [.command, .option], [.command, .control],
    ]
    for flags in combos {
      XCTAssertFalse(
        reserved("\t", flags, keyCode: 48),
        "Tab must stay the terminal's; the quick switcher is monitor-only (issue #132)")
    }
  }

  // MARK: Things that must NOT be reserved

  /// The allowlist is deliberately minimal — anything not a Workroom menu command belongs to the
  /// terminal. Over-reserving is as much a bug as under-reserving: it silently breaks a TUI's own keys.
  func testOrdinaryTerminalKeysArePassedThrough() {
    XCTAssertFalse(reserved("a", []), "plain letters")
    XCTAssertFalse(reserved("c", .command), "⌘C is copy — libghostty's")
    XCTAssertFalse(reserved("v", .command), "⌘V is paste")
    XCTAssertFalse(reserved("z", .command))
    XCTAssertFalse(reserved("c", .control), "⌃C must always reach the terminal")
    XCTAssertFalse(reserved("a", [.command, .shift]))
    XCTAssertFalse(reserved("x", [.command, .shift, .option]), "not a Room menu key")
  }

  func testEmptyCharactersAreNotReserved() {
    XCTAssertFalse(
      GhosttySurfaceView.isAppShortcut(
        modifierFlags: .command, keyCode: 0, characters: nil, table: .defaults))
    XCTAssertFalse(
      GhosttySurfaceView.isAppShortcut(
        modifierFlags: .command, keyCode: 0, characters: "", table: .defaults))
  }

  /// A rebind takes the reservation with it, and Remove gives the keys back (#148).
  func testTheReservationFollowsTheBinding() {
    let table = ShortcutTable(overrides: [
      ShortcutAction.run.rawValue: .bound(.chord(.key("j", .control))),
      ShortcutAction.push.rawValue: .unset,
    ])
    XCTAssertTrue(reserved("j", .control, table: table), "⌃J is Run now")
    XCTAssertFalse(reserved("r", .command, table: table), "⌘R is the terminal's again")
    XCTAssertFalse(reserved("p", [.command, .shift], table: table), "Push has no shortcut")
    XCTAssertTrue(reserved("q", .command, table: table), "Quit is never ours to give away")
  }

  /// Uppercase arrives when Shift is held; the classifier lowercases before matching.
  func testUppercaseCharactersMatch() {
    XCTAssertTrue(reserved("P", [.command, .shift]), "⇧⌘P read as 'P'")
    XCTAssertTrue(reserved("F", [.command, .shift, .option]))
  }

  /// ⌘+ (⇧⌘= on a US layout) makes a terminal's text larger, as the View menu's Zoom In teaches:
  /// libghostty binds only ⌘= and ⌘- (#895).
  func testCommandPlusMakesATerminalsTextLarger() {
    func action(_ flags: NSEvent.ModifierFlags) -> String? {
      GhosttySurfaceView.fontSizeAction(keyCode: 24, modifierFlags: flags, characters: "=")
    }
    XCTAssertEqual(action([.command, .shift]), "increase_font_size:1")
    XCTAssertNil(action(.command), "⌘= is libghostty's own")
    XCTAssertNil(action([.command, .shift, .option]))
  }
}
