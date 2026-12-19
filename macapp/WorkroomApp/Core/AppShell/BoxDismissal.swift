import AppKit

/// What closes a box shown over a window (Go to File, Find in Workroom): a click anywhere but the
/// box, which goes on to whatever it was on, and the window losing the keyboard. Remembers what
/// had the keyboard when the box opened, to give it back when the box closes.
@MainActor
final class BoxDismissal {
  private weak var previousResponder: NSResponder?
  private var monitor: Any?
  private var observers: [NSObjectProtocol] = []

  /// Start watching `window`. `frame` is the box's frame in the window's content view, top-left
  /// origin; `close` closes the box without giving the keyboard back.
  func begin(
    in window: NSWindow, frame: @escaping @MainActor () -> CGRect,
    close: @escaping @MainActor () -> Void
  ) {
    previousResponder = window.firstResponder
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak window] event in
      MainActor.assumeIsolated {
        guard let window else { return }
        if event.window !== window || !Self.contains(event.locationInWindow, in: window, frame()) {
          close()
        }
      }
      return event
    }
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSWindow.didResignKeyNotification, object: window, queue: .main
      ) { _ in
        MainActor.assumeIsolated { close() }
      })
  }

  /// Stop watching, and give the keyboard back to what had it when `restoringFocus`.
  func end(window: NSWindow?, restoringFocus: Bool) {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    if restoringFocus, let window, let previousResponder {
      window.makeFirstResponder(previousResponder)
    }
    previousResponder = nil
  }

  /// Whether `point`, in `window`'s coordinates, is on `box`.
  private static func contains(_ point: NSPoint, in window: NSWindow, _ box: CGRect) -> Bool {
    guard let content = window.contentView else { return false }
    var local = content.convert(point, from: nil)
    if !content.isFlipped { local.y = content.bounds.height - local.y }
    return box.contains(local)
  }
}
