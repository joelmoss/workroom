import AppKit
import SwiftUI

/// Hosts a SwiftUI view as the window's custom title-bar bar, to the RIGHT of the traffic lights
/// (Chrome-style). Unlike SwiftUI's `.toolbar` items, it is a raw view we fully control: it never
/// collapses into an overflow `»`, so the tabs (a horizontal `ScrollView`) simply scroll when space is
/// tight and the controls stay put.
///
/// The bar may be taller than the system's title bar (`height`). AppKit clamps a `.left` accessory to
/// the traffic lights' own row, and a toolbar, which would make that row taller, is ruled out
/// (`WindowBackgroundThemer`). So an empty `.bottom` accessory grows the title bar under that row, and
/// the bar is a subview of the title bar's view, over both. The traffic lights stay where AppKit puts
/// them, in the top row.
///
/// We keep a single `NSHostingController` and refresh its `rootView` each SwiftUI update so
/// environment/bindings stay live; it is installed once per window. The hosted tree is a SwiftUI root
/// of its own, so the theme is injected here, and the window's Glass appearance forwarded.
struct TitlebarAccessoryHost<Content: View>: NSViewRepresentable {
  /// The bar's height. The system's own is the least it can be.
  private let height: CGFloat
  private let content: Content

  init(height: CGFloat, @ViewBuilder content: () -> Content) {
    self.height = height
    self.content = content()
  }

  func makeNSView(context: Context) -> NSView {
    let probe = NSView(frame: .zero)
    context.coordinator.height = height
    context.coordinator.hosting.rootView = content.hostedRoot(
      glass: context.environment.glassAppearance)
    DispatchQueue.main.async { [weak probe] in context.coordinator.install(on: probe?.window) }
    return probe
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.hosting.rootView = content.hostedRoot(
      glass: context.environment.glassAppearance)
    context.coordinator.install(on: nsView.window)
    context.coordinator.setHeight(height)
    // Re-assert transparency: NSHostingController resets its view's backing to opaque when the content
    // re-renders (e.g. adding a workroom tab), which brought back the solid block. Reapply each update.
    context.coordinator.applyTransparency()
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  @MainActor final class Coordinator {
    let hosting = NSHostingController(rootView: AnyView(EmptyView()))
    var height = WorkroomTitlebar.systemHeight
    /// The empty accessory that makes the title bar taller than the system's.
    private let spacer = NSTitlebarAccessoryViewController()
    private var installed = false
    private weak var window: NSWindow?
    // `nonisolated(unsafe)`: appended on the main actor, and read again only in `deinit`, which
    // runs once nothing else holds the coordinator.
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    deinit {
      for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func install(on window: NSWindow?) {
      guard let window, !installed else { return }
      installed = true
      self.window = window
      applyTransparency()
      // It is in the title bar, so the title bar is no inset to it.
      hosting.safeAreaRegions = []
      spacer.layoutAttribute = .bottom
      spacer.automaticallyAdjustsSize = false
      spacer.view = NSView(frame: NSRect(x: 0, y: 0, width: window.frame.width, height: 0))
      spacer.isHidden = true
      window.addTitlebarAccessoryViewController(spacer)
      // The frames are ours to keep in step with the window: with its width, so the tabs scroll as it
      // narrows (`didResize`), and with whatever AppKit lays out again (`didUpdate`, after every window
      // update cycle: it gives a new spacer a height of its own). `updateFrame` writes only on a real
      // change, so the frequent `didUpdate` is cheap.
      for name in [NSWindow.didResizeNotification, NSWindow.didUpdateNotification] {
        observers.append(
          NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.updateFrame() }
          })
      }
      updateFrame()
    }

    func setHeight(_ height: CGFloat) {
      guard height != self.height else { return }
      self.height = height
      updateFrame()
    }

    /// Make the hosting view transparent so the window's panel bg shows through (matches the strip
    /// behind the traffic lights); an opaque hosting view otherwise paints a solid block that
    /// mismatches the titlebar. NSHostingController re-asserts an opaque backing whenever its content
    /// re-renders (e.g. adding a workroom tab), so this must run on every SwiftUI update, not once.
    func applyTransparency() {
      hosting.view.wantsLayer = true
      hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
    }

    /// Give the title bar its height, and fill it to the right of the traffic lights. Idempotent.
    private func updateFrame() {
      guard installed, let window, let titlebar = window.titlebarView else { return }
      let extra = max(0, height - WorkroomTitlebar.systemHeight)
      if spacer.isHidden != (extra == 0) { spacer.isHidden = extra == 0 }
      if extra > 0, spacer.view.frame.height != extra {
        spacer.view.setFrameSize(NSSize(width: spacer.view.frame.width, height: extra))
      }
      if hosting.view.superview !== titlebar { titlebar.addSubview(hosting.view) }
      let frame = NSRect(
        x: WorkroomTitlebar.trafficLightInset - 2, y: 0,
        width: max(window.frame.width - WorkroomTitlebar.trafficLightInset, 120),
        height: titlebar.frame.height)
      if hosting.view.frame != frame { hosting.view.frame = frame }
    }
  }
}
