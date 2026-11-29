import AppKit
import SwiftUI

/// The Agents panel's window (#764): a floating, borderless, non-activating panel that **does**
/// become key, unlike the switcher rail's (`SwitcherPanel`), so its filter field takes typing.
/// Non-activating, as the Quick Terminal's is: summoned over another app it takes the keyboard
/// without bringing Workroom's windows forward, and closing it leaves that app where it was.
final class AgentsPanel: NSPanel {
  /// Escape the filter field didn't take: what the panel does with it.
  var onCancel: (() -> Void)?

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Owns the Agents panel: summoned by ⌥⌘A from any app (`ShortcutAction.agentsPanel`, a global
/// shortcut while Agents is on in Settings ▸ Labs), by **Go ▸ Agents Panel** and by the menu bar's
/// **Show All Agents…**. It comes up centred near the top of the screen the pointer is on.
///
/// It closes three ways, which differ in where the keyboard goes next:
/// - `.dismissed` (Escape, ⌥⌘A again, ⌘W): back to where the user was. Over another app that app
///   keeps the keyboard, and is brought forward again should Workroom have come forward meanwhile;
///   over Workroom, the window that was key before is again.
/// - `.chose`: a row's terminal was opened, which brought Workroom forward to it.
/// - `.resignedKey`: the user clicked elsewhere, which chose where the keyboard goes. A window of
///   the panel's own taking the keyboard (the request's popover) is not elsewhere: it stays.
@MainActor
final class AgentsPanelController: NSObject, NSWindowDelegate {
  static let shared = AgentsPanelController()

  enum CloseReason: Equatable {
    case dismissed, chose, resignedKey
  }

  /// What a Workroom shortcut does while the panel is key (`AppDelegate`'s key monitor).
  enum KeyEquivalent: Equatable {
    /// Close the panel, as Close Tab closes any other window that has no tabs.
    case close
    /// On to the menus: the panel's own shortcut, whose menu item toggles it.
    case pass
    /// Held back: the menus would act on a workroom behind the panel.
    case swallow
  }

  nonisolated static func keyEquivalent(_ action: ShortcutAction) -> KeyEquivalent {
    switch action {
    case .closeTab: .close
    case .agentsPanel: .pass
    default: .swallow
    }
  }

  /// The slab's size, from the prototype's variant C, shrunk to fit a small screen.
  nonisolated static let size = NSSize(width: 860, height: 520)

  /// Where the slab goes on a screen whose visible frame is `visible`: centred across it, its top a
  /// tenth of the way down, and no larger than most of it.
  nonisolated static func slabFrame(in visible: NSRect) -> NSRect {
    let width = min(size.width, (visible.width * 0.94).rounded(.down))
    let height = min(size.height, (visible.height * 0.72).rounded(.down))
    let top = visible.maxY - (visible.height * 0.1).rounded()
    return NSRect(
      x: (visible.midX - width / 2).rounded(), y: top - height, width: width, height: height)
  }

  let model: AgentsPanelModel
  private var panel: AgentsPanel?
  private(set) var isOpen = false
  /// Workroom was the active app when the panel came up.
  private var wasActive = false
  /// The app that was frontmost when it came up, when that wasn't Workroom.
  private var previousApp: NSRunningApplication?
  /// Workroom's key window when it came up, if it had one.
  private weak var previousKeyWindow: NSWindow?
  /// Set while a row's terminal opens: the key change that brings is the choosing, not a click
  /// away.
  private var choosing = false
  private var labObservation: Task<Void, Never>?
  private var appHideObserver: NSObjectProtocol?
  /// Hears a window of the panel's own, such as the request's popover, give up the keyboard.
  private var ownWindowResignObserver: NSObjectProtocol?

  /// Opens a session's terminal, bringing Workroom forward. A seam for tests.
  var opener: (UUID) -> Bool = { AgentsNavigator.shared.open(sessionID: $0) }
  /// Whether Agents is on in Labs. A seam for tests.
  var labIsOn: () -> Bool = { AgentsLab.shared.isOn }
  /// Whether it draws a window: off in tests, which drive the model alone.
  var showsWindow = true
  /// Whether the Labs switch turning off closes it: off in tests, whose lab is `labIsOn`.
  var followsLab = true

  init(model: AgentsPanelModel = AgentsPanelModel()) {
    self.model = model
    super.init()
  }

  // MARK: Showing

  /// ⌥⌘A: up if it isn't, away if it is.
  func toggle() {
    if isOpen { close(.dismissed) } else { show() }
  }

  /// Brings the panel up, focused on its filter; nothing while Agents is off in Labs.
  func show() {
    guard labIsOn() else { return }
    followLab()
    if isOpen {
      panel?.makeKeyAndOrderFront(nil)
      return
    }
    isOpen = true
    wasActive = NSApp.isActive
    let front = NSWorkspace.shared.frontmostApplication
    previousApp =
      front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
    previousKeyWindow = NSApp.keyWindow
    model.opened()
    guard showsWindow else { return }
    let panel = ensurePanel()
    let screen =
      NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let margin = SwitcherRailLayout.shadowMargin
    panel.setFrame(Self.slabFrame(in: visible).insetBy(dx: -margin, dy: -margin), display: false)
    // No `NSApp.activate`: that would bring every Workroom window forward with it.
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    panel.makeKey()
    fade(panel, to: 1, duration: 0.14)
  }

  /// Takes the panel away, and the keyboard back to where `reason` says.
  func close(_ reason: CloseReason) {
    guard isOpen else { return }
    isOpen = false
    model.closed()
    guard let panel else { return }
    if reason == .dismissed {
      fade(panel, to: 0, duration: 0.1) { [weak panel] in panel?.orderOut(nil) }
      returnFocus()
    } else {
      panel.orderOut(nil)
    }
    previousApp = nil
    previousKeyWindow = nil
  }

  /// Goes to `id`'s terminal: Workroom comes forward to it and the panel closes. When it can't
  /// (the session ended, or no window can show it) the panel stays, and beeps.
  func choose(_ id: UUID) {
    guard isOpen else { return }
    choosing = true
    let opened = opener(id)
    choosing = false
    if opened {
      close(.chose)
    } else {
      NSSound.beep()
    }
  }

  /// After a dismissal: over another app, that app again; over Workroom, its window that was key.
  private func returnFocus() {
    if !wasActive {
      if NSApp.isActive, let previousApp, !previousApp.isTerminated {
        previousApp.activate()
      }
    } else if let previousKeyWindow, previousKeyWindow.isVisible {
      previousKeyWindow.makeKey()
    }
  }

  // MARK: The window

  private func ensurePanel() -> AgentsPanel {
    if let panel { return panel }
    let panel = AgentsPanel(
      contentRect: NSRect(origin: .zero, size: Self.size),
      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .floating
    panel.becomesKeyOnlyIfNeeded = false
    // Shown over other apps: a panel hides as its app deactivates unless told not to. And shown
    // while Workroom is hidden (⌘§) without unhiding its windows, as the Quick Terminal is; ⌘H
    // closes it instead (`appHideObserver`).
    panel.hidesOnDeactivate = false
    panel.canHide = false
    appHideObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willHideNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.close(.resignedKey) }
    }
    ownWindowResignObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let window = note.object as? NSWindow else { return }
      MainActor.assumeIsolated { self?.ownWindowDidResignKey(window) }
    }
    panel.collectionBehavior = [
      .moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle,
    ]
    // Clear and non-opaque, so the terminals behind it keep drawing (`SwitcherPanel`'s reason),
    // and it casts its own shadow, as the rail does: a borderless panel casts none.
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.isReleasedWhenClosed = false
    panel.isExcludedFromWindowsMenu = true
    panel.animationBehavior = .none
    panel.title = "Agents"
    panel.setAccessibilityIdentifier("agents.panel")
    panel.delegate = self
    panel.onCancel = { [weak self] in
      // As the filter's Escape: the request's popover goes first.
      guard let self, model.handle(.escape) == .close else { return }
      close(.dismissed)
    }

    let content = HaloContentView()
    let host = NSHostingView(
      rootView: AgentsPanelView(model: model, controller: self).themeTokensRoot())
    host.autoresizingMask = [.width, .height]
    host.frame = content.bounds
    content.addSubview(host)
    panel.contentView = content
    self.panel = panel
    return panel
  }

  private func fade(
    _ panel: NSPanel, to alpha: CGFloat, duration: TimeInterval,
    completion: (@MainActor () -> Void)? = nil
  ) {
    let instant = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    NSAnimationContext.runAnimationGroup { context in
      context.duration = instant ? 0 : duration
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = alpha
    } completionHandler: {
      MainActor.assumeIsolated {
        // Summoned again while it faded out: it stays.
        if alpha == 0, self.isOpen { return }
        completion?()
      }
    }
  }

  /// Turning Agents off in Labs closes the panel.
  private func followLab() {
    guard followsLab, labObservation == nil else { return }
    labObservation = Task { [weak self] in
      for await on in AgentsLab.shared.updates() where !on {
        self?.close(.dismissed)
      }
    }
  }

  // MARK: NSWindowDelegate

  func windowDidResignKey(_ notification: Notification) {
    guard isOpen else { return }
    if choosing {
      close(.chose)
      return
    }
    closeUnlessKeyStaysWithin()
  }

  /// A window of the panel's own (the request's popover, once the user clicks into its text) gave
  /// up the keyboard: as the panel giving it up.
  private func ownWindowDidResignKey(_ window: NSWindow) {
    guard isOpen, let panel, window !== panel, Self.window(window, belongsTo: panel) else {
      return
    }
    closeUnlessKeyStaysWithin()
  }

  /// Closes the panel as a click away, unless the keyboard went to the panel or a window of its
  /// own. Decided a turn later: while a window resigns key the next key window isn't set yet.
  private func closeUnlessKeyStaysWithin() {
    DispatchQueue.main.async { [weak self] in
      guard let self, isOpen, let panel else { return }
      if let key = NSApp.keyWindow, Self.window(key, belongsTo: panel) { return }
      close(.resignedKey)
    }
  }

  /// `window` is `owner` or hangs off it: a child window (a popover's), or a sheet.
  static func window(_ window: NSWindow, belongsTo owner: NSWindow) -> Bool {
    var current: NSWindow? = window
    while let candidate = current {
      if candidate === owner { return true }
      current = candidate.parent ?? candidate.sheetParent
    }
    return false
  }
}
