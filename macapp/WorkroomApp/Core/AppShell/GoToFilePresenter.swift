import AppKit
import DesignSystem
import SwiftUI

/// Shows Go to File's box (#903) at the top centre of a window: the main window, the Quick
/// Terminal's panel or a detached pane's window, never a window of its own. One box at a time.
/// Each of those windows' SwiftUI roots holds a `GoToFileSlot`, which draws the box while it is
/// that window's (an AppKit view added to a SwiftUI window's hosting view is neither drawn nor
/// kept). It closes on Esc, ⌘P again, a click outside it, the window losing the keyboard, or a
/// file opening.
@MainActor
final class GoToFilePresenter: ObservableObject {
  static let shared = GoToFilePresenter()

  /// What opens a file Go to File found: its path, the folder it is relative to when that isn't
  /// the target's own, and where its caret goes.
  typealias Open = (_ path: String, _ root: String?, _ reveal: FileReveal?) -> Void

  /// The box shown, and the window it is in.
  struct Shown {
    weak var window: NSWindow?
    let model: GoToFileModel
    let open: Open
  }
  @Published private(set) var shown: Shown?

  private weak var previousResponder: NSResponder?
  private var monitor: Any?
  private var observers: [NSObjectProtocol] = []
  /// The box's frame in its window's content view, top-left origin, as its slot last laid it out.
  var boxFrame: CGRect = .zero

  /// Whether the box is open in `window`.
  func isShown(in window: NSWindow?) -> Bool {
    guard let window, let shown else { return false }
    return shown.window === window
  }

  /// The model of the box shown, for tests.
  var model: GoToFileModel? { shown?.model }

  /// Open the box in `window` for `scope`, or close it when it is open there already. `query` is
  /// what its field starts with: `:` for Go to Line (#900), which `goToLine` carries out.
  func toggle(
    in window: NSWindow, scope: GoToFileScope, query: String = "",
    goToLine: ((FileReveal) -> Void)? = nil, open: @escaping Open
  ) {
    if isShown(in: window) { return close() }
    close()
    let model = GoToFileModel(scope: scope, query: query, goToLine: goToLine)
    previousResponder = window.firstResponder
    boxFrame = .zero
    shown = Shown(window: window, model: model, open: open)
    // A click anywhere but the box closes it, and goes on to whatever it was on.
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
      [weak self] event in
      MainActor.assumeIsolated {
        guard let self, let window = self.shown?.window else { return }
        if event.window !== window || !self.contains(event.locationInWindow, in: window) {
          self.close(restoringFocus: false)
        }
      }
      return event
    }
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSWindow.didResignKeyNotification, object: window, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.close(restoringFocus: false) }
      })
    model.start()
  }

  /// ⌘L (#900): opens Go to Line's box, with `:` typed. Over it, closes it; over Go to File's,
  /// turns it into Go to Line's.
  func toggleGoToLine(
    in window: NSWindow, scope: GoToFileScope, goToLine: @escaping (FileReveal) -> Void,
    open: @escaping Open
  ) {
    if isShown(in: window) {
      let wasGoToLine = shown?.model.isGoToLine ?? false
      close()
      if wasGoToLine { return }
    }
    toggle(in: window, scope: scope, query: ":", goToLine: goToLine, open: open)
  }

  /// Open the file the box chose, closing the box first.
  func open(_ path: String) {
    guard let shown else { return }
    let reveal = shown.model.reveal
    let root = shown.model.fileRoot
    close()
    shown.open(path, root, reveal)
  }

  /// Go to Line's Return (#900): closes the box, giving the keyboard back to the file tab, and
  /// moves its caret to the line asked for.
  func goToLine() {
    guard let shown, let reveal = shown.model.lineReveal, let goToLine = shown.model.goToLine
    else { return }
    close()
    goToLine(reveal)
  }

  /// Close the box, giving the keyboard back to what had it.
  func close(restoringFocus: Bool = true) {
    guard let shown else { return }
    self.shown = nil
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    if restoringFocus, let window = shown.window, let previousResponder {
      window.makeFirstResponder(previousResponder)
    }
    previousResponder = nil
  }

  /// Whether `point`, in `window`'s coordinates, is on the box.
  private func contains(_ point: NSPoint, in window: NSWindow) -> Bool {
    guard let content = window.contentView else { return false }
    var local = content.convert(point, from: nil)
    if !content.isFlipped { local.y = content.bounds.height - local.y }
    return boxFrame.contains(local)
  }

  /// The box's width, where the window is wide enough.
  static let width: CGFloat = 640
}

/// Where a window draws Go to File's box: at its top centre, while the box is that window's.
/// Each window that can show the box puts one over its root (`.overlay(alignment: .top)`).
struct GoToFileSlot: View {
  @ObservedObject private var presenter = GoToFilePresenter.shared
  @State private var window: NSWindow?

  var body: some View {
    ZStack(alignment: .top) {
      if let shown = presenter.shown, let window, shown.window === window {
        GoToFileBox(
          model: shown.model,
          onOpen: { presenter.open($0) },
          onGoToLine: { presenter.goToLine() },
          onClose: { presenter.close() },
          onFrame: { presenter.boxFrame = $0 }
        )
        // A box opened in the same turn another closed (⌘L over ⌘P's) is a new one: its field
        // takes the keyboard back from the tab the close gave it to.
        .id(ObjectIdentifier(shown.model))
        .frame(maxWidth: GoToFilePresenter.width)
        .padding(.top, Spacing.m)
      }
    }
    .frame(maxWidth: .infinity)
    .background(WindowAccessor { window = $0 })
  }
}
