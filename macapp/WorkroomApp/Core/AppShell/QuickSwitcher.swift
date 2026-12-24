import AppKit
import Defaults
import SwiftUI

/// Which of the two quick switchers a keystroke opened (issue #132).
enum QuickSwitcherKind: Equatable {
  /// ⌥Tab — open workrooms, across every window.
  case workrooms
  /// ⌃Tab — the key window's current workroom's panes, or every pane in it with flat tabs on (#1005).
  case panes
}

/// What the key monitor should do with a quick-switcher keystroke aimed at a particular window
/// (issue #132) — see `AppDelegate.switcherGate(for:in:)`, which decides it.
enum SwitcherGate {
  /// Not one of our windows: the key belongs to whatever is focused there.
  case passThrough
  /// One of ours, but with a modal up: eat the key rather than retarget a live dialog's subject.
  case swallow
  /// Go ahead on this store.
  case act(AppStore)
}

/// The keystroke → switcher decision, as a pure function of what an `NSEvent` contributes plus the
/// two configured modifiers (issue #132).
///
/// Deliberately **not** added to `GhosttySurfaceView.isAppShortcut`. That list is a static allowlist,
/// and whether Tab belongs to the app depends on runtime state — a workroom with one pane has nothing
/// to switch to, so ⌃Tab is left to the terminal. It never reaches a TUI: Ghostty's default `next_tab`
/// binding consumes it, and unbinding that would put junk on a shell prompt (#555). ⌃⌘arrows is
/// unreserved the same way, and libghostty's own default binding takes that too when there is no
/// other pane. The `AppDelegate` monitor runs inside `NSApp.sendEvent` *before* key-equivalent dispatch, so when the switcher does
/// act the surface never sees the key regardless.
enum QuickSwitcherKey {
  /// Tab. Matched by keyCode, not characters, so it is layout-stable (and ⇧Tab still reads as Tab).
  static let tabKeyCode: UInt16 = 48

  /// The switcher this keystroke triggers, and whether ⇧ makes it step backwards. `nil` for anything
  /// that isn't Tab with a switcher's modifiers (⇧ aside). The modifiers are each switcher's
  /// shortcut (#148): retunable because a global hotkey grabber like AltTab takes ⌥Tab before the
  /// app sees it, and can't be detected. A tie goes to Workrooms, the first in the catalog.
  nonisolated static func classify(
    keyCode: UInt16, flags: NSEvent.ModifierFlags, table: ShortcutTable = Shortcuts.current
  ) -> (kind: QuickSwitcherKind, reverse: Bool)? {
    guard keyCode == tabKeyCode,
      let match = table.match(.named(Int(keyCode), KeyModifiers(flags)))
    else { return nil }
    switch match.action {
    case .lastUsedWorkroom: return (.workrooms, match.reverse)
    case .lastUsedPane: return (.panes, match.reverse)
    default: return nil
    }
  }
}

/// The quick switcher itself (issue #132), stage 1: every press commits immediately, ordered by
/// most-recent use rather than position.
///
/// ```
///   ⌥Tab      items (MRU):  [ current  prev  older … ]  → commit items[1]
///   ⇧⌥Tab                                               → commit items[count - 1]
/// ```
///
/// Stage 2 adds the held-modifier rail on top of the same item collection, and moves the commit to
/// modifier release.
@MainActor
enum QuickSwitcher {
  /// Act on a switcher keystroke. Returns whether it actually switched — the key monitor consumes the
  /// event only then, so a workroom with nothing to switch to leaves ⌃Tab to the terminal.
  @discardableResult
  static func step(
    _ kind: QuickSwitcherKind, reverse: Bool, in store: AppStore,
    registry: WindowRegistry = .shared, recency: SwitcherRecency = .shared
  ) -> Bool {
    stepDescribing(kind, reverse: reverse, in: store, registry: registry, recency: recency).switched
  }

  /// `step`, plus what to say out loud. The VoiceOver path (D16) has no rail, so the announcement is
  /// the whole interface — and it has to name the **destination**, which for a cross-window switch is
  /// not something the origin store can be asked for: its own selection never moves, so reading it back
  /// announced the workroom the user just left.
  static func stepDescribing(
    _ kind: QuickSwitcherKind, reverse: Bool, in store: AppStore,
    registry: WindowRegistry = .shared, recency: SwitcherRecency = .shared
  ) -> (switched: Bool, spoken: String?) {
    switch kind {
    case .workrooms:
      return stepWorkrooms(reverse: reverse, in: store, registry: registry, recency: recency)
    case .panes: return stepPanes(reverse: reverse, in: store, recency: recency)
    }
  }

  // MARK: The Go-menu path (D11)

  /// Switch from a Go-menu item rather than a keystroke (D11 — the shortcut is otherwise invisible, and
  /// mouse-only users can't reach the feature at all).
  ///
  /// Resolved through the monitor's own gate on the **key window**, not through the `Commands` body's
  /// `@FocusedObject` store, for two reasons. A `focusedSceneValue` survives an aux window or the quick
  /// terminal becoming key, so a menu-fired switch could otherwise retarget a background workroom
  /// window the user isn't looking at; and the gate is what encodes "not one of our windows" and "a
  /// modal is up" — the exact cases where this must do nothing. No session and no rail: a menu click
  /// has no modifier to hold, so this is always the stage-1 immediate flip.
  ///
  /// There is no double-fire with the monitor: it runs inside `NSApp.sendEvent` ahead of menu
  /// key-equivalent dispatch and consumes the event whenever it switched, so the menu's key equivalent
  /// is only ever reached in the pass-through cases — where this returns false and changes nothing.
  @discardableResult
  static func stepFromKeyWindow(
    _ kind: QuickSwitcherKind, reverse: Bool = false, window: NSWindow? = NSApp.keyWindow,
    registry: WindowRegistry = .shared, recency: SwitcherRecency = .shared
  ) -> Bool {
    guard case .act(let store) = AppDelegate.switcherGate(for: window, in: registry) else {
      return false
    }
    return step(kind, reverse: reverse, in: store, registry: registry, recency: recency)
  }

  /// Whether ⌥Tab has anywhere to go — the enablement for its Go-menu item, and load-bearing rather
  /// than cosmetic: **a disabled menu item drops its key equivalent**, which is what stops the item
  /// swallowing a Tab the monitor deliberately passed through.
  ///
  /// Counts rather than building `workroomSlots()`: this is recomputed on every `MenuStateAdapter`
  /// pass, and the MRU ordering it would do is irrelevant to "is there more than one".
  static func canSwitchWorkrooms(registry: WindowRegistry = .shared) -> Bool {
    var count = 0
    for store in registry.allStores where !store.modals.hasModalPresentation {
      count += store.orderedWorkroomTargets().count
      if count > 1 { return true }
    }
    return false
  }

  // MARK: Workrooms (⌥Tab, every window)

  /// Every window's open workrooms, MRU-ordered. Windows with a sheet/dialog up are excluded: raising
  /// one and moving its selection would leave its own modal describing a workroom the app is no longer
  /// pointed at — for the commit sheet, that is a wrong-target VCS write.
  static func workroomSlots(
    registry: WindowRegistry = .shared, recency: SwitcherRecency = .shared
  ) -> [WorkroomSlot] {
    let slots = registry.allStores
      .filter { !$0.modals.hasModalPresentation }
      .flatMap { store in
        store.displayedWorkroomTargets().map {
          WorkroomSlot(store: store, sid: $0.sid, target: $0.target)
        }
      }
    return recency.workroomOrder(slots)
  }

  private static func stepWorkrooms(
    reverse: Bool, in store: AppStore, registry: WindowRegistry, recency: SwitcherRecency
  ) -> (switched: Bool, spoken: String?) {
    let slots = workroomSlots(registry: registry, recency: recency)
    guard slots.count > 1 else { return (false, nil) }
    let current = store.selectedTargetID.flatMap { sid in
      slots.firstIndex { $0.store === store && $0.sid == sid }
    }
    let next = destination(from: current, count: slots.count, reverse: reverse)
    let slot = slots[next]
    guard commit(slot, from: store) else { return (false, nil) }
    return (true, slot.store?.label(for: slot.sid).full ?? slot.target.title)
  }

  /// Switch to one workroom slot. Shared by the tap-only path above and the held-modifier session's
  /// release commit (T10), so the two can't diverge on the raise-then-select ordering.
  @discardableResult
  static func commit(_ slot: WorkroomSlot, from store: AppStore) -> Bool {
    guard let target = slot.store, target !== store || slot.sid != store.selectedTargetID else {
      return false  // already here: no raise, no selection write, no history entry
    }
    // Re-checked HERE, not just when the session opened. A sheet going up posts no notification the
    // session watches, so a window that was clean at open can be modal by the time the modifier is
    // released — and this is the write the monitor's `.swallow` gate exists to prevent: a raise plus a
    // selection change underneath a dialog that is already acting on a different workroom.
    guard !target.modals.hasModalPresentation else { return false }
    if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    // Raise first, then select: `AppStore.persistsSidebarPrefs` keys on being `lastActiveStore`, so
    // the registry's didBecomeKey observer must have run before the selection write.
    //
    // That raise makes the destination window key, which fires the registry's own recency hook and
    // would record the selection the window is *about to leave* — putting a workroom the user never
    // visited at MRU[1] and breaking the ⌥Tab⌥Tab ping-pong. Suppressed across the raise; the
    // `openExisting` below records the real destination.
    SwitcherRecency.shared.suppressingRecord {
      target.hostWindow?.makeKeyAndOrderFront(nil)
    }
    target.openExisting(slot.sid)
    return true
  }

  // MARK: Panes (⌃Tab)

  /// The panes ⌃Tab goes through, in MRU order: the selected workroom's, or with flat tabs on every
  /// one in the window, as the title bar has them (#1005), the one the user is in first.
  static func paneSlots(in store: AppStore, recency: SwitcherRecency = .shared) -> [SwitcherPane] {
    if store.showsFlatTabs {
      let shown = store.flatTabs()
      let contexts = store.flatTabContexts(shown)
      let slots = shown.compactMap { item -> SwitcherPane? in
        guard item.target.opensTerminals, let id = item.tabID,
          let tab = store.terminals.tab(id, for: item.target)
        else { return nil }
        return SwitcherPane(
          sid: item.sid, target: item.target, tab: tab, place: contexts[item.sid]?.spoken)
      }
      var ordered = recency.paneOrder(slots)
      if let current = currentPane(among: ordered, in: store) {
        ordered.insert(ordered.remove(at: current), at: 0)
      }
      return ordered
    }
    guard let sid = store.selectedTargetID, let target = store.selectedTarget,
      target.opensTerminals
    else { return [] }
    return recency.paneOrder(
      store.terminals.tabs(for: target).map { SwitcherPane(sid: sid, target: target, tab: $0) })
  }

  /// Which of `slots` the user is in. Nil in a workroom still being created, which has no pane.
  static func currentPane(among slots: [SwitcherPane], in store: AppStore) -> Int? {
    let current: FlatTabSlot? =
      if store.showsFlatTabs {
        store.selectedFlatTab
      } else {
        store.selectedTarget.flatMap { store.terminals.activeTab(for: $0) }.map { .tab($0.id) }
      }
    return slots.firstIndex { .tab($0.tab.id) == current }
  }

  /// Whether ⌃Tab has anywhere to go with flat tabs on, for its Go-menu item: as
  /// `canSwitchWorkrooms`, an item that is on takes a key the monitor passed through. Reads the
  /// layouts alone.
  static func canSwitchFlatPanes(in store: AppStore) -> Bool {
    let panes = store.flatTabs().filter { $0.tabID != nil && $0.target.opensTerminals }
    let isInOne = panes.contains { $0.slot == store.selectedFlatTab }
    return panes.count > (isInOne ? 1 : 0)
  }

  private static func stepPanes(
    reverse: Bool, in store: AppStore, recency: SwitcherRecency
  ) -> (switched: Bool, spoken: String?) {
    let slots = paneSlots(in: store, recency: recency)
    let current = currentPane(among: slots, in: store)
    guard slots.count > (current == nil ? 0 : 1) else { return (false, nil) }
    let slot = slots[destination(from: current, count: slots.count, reverse: reverse)]
    guard commit(slot, in: store) else { return (false, nil) }
    return (true, slot.place.map { "\(slot.tab.title) in \($0)" } ?? slot.tab.title)
  }

  /// Switch to one pane in its own workroom. Shared with the held-modifier session's release commit
  /// (T10), whose slots froze that workroom at open: read then instead, a mid-gesture selection
  /// change would write the pane into the wrong one.
  @discardableResult
  static func commit(_ slot: SwitcherPane, in store: AppStore) -> Bool {
    guard slot.isAlive(in: store), !store.modals.hasModalPresentation else { return false }
    if store.showsFlatTabs {
      guard store.selectedFlatTab != .tab(slot.tab.id) else { return false }
      // Its workroom and it, as one step in the history.
      store.revealTerminal(slot.tab.id, at: slot.sid)
      return true
    }
    guard store.terminals.activeTab(for: slot.target)?.id != slot.tab.id else { return false }
    // `select`, not `focus`: it also promotes the owning workroom in a split and takes keyboard focus.
    store.terminals.select(slot.tab.id, for: slot.target)
    return true
  }

  // MARK: Stepping

  /// The item a single press lands on. From the head of an MRU list, forward is "the one before this"
  /// and backward is the least-recently-used — so a tap flips to where you just were, and tapping
  /// again flips back (the commit re-orders MRU). When the current place isn't in the list at all (a
  /// root with no terminals, a window with a modal), enter at the most recent / least recent end.
  nonisolated static func destination(from current: Int?, count: Int, reverse: Bool) -> Int {
    guard let current else { return reverse ? count - 1 : 0 }
    return AppStore.wrapped(index: current, by: reverse ? -1 : 1, count: count)
  }
}
