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
/// the bar is a subview of the title bar's view, over both. AppKit keeps the traffic lights in its
/// own row, so the bar moves them to the line its content is on (`TitlebarBarView.layout`).
///
/// We keep a single `NSHostingController` and refresh its `rootView` each SwiftUI update so
/// environment/bindings stay live; it is installed once per window. The hosted tree is a SwiftUI root
/// of its own, so the theme is injected here, and the window's Glass appearance forwarded.
struct TitlebarAccessoryHost<Content: View>: NSViewRepresentable {
  /// The bar's height. The system's own is the least it can be.
  private let height: CGFloat
  /// The room at the bar's top that its content isn't centred in.
  private let topInset: CGFloat
  private let content: Content

  init(height: CGFloat, topInset: CGFloat, @ViewBuilder content: () -> Content) {
    self.height = height
    self.topInset = topInset
    self.content = content()
  }

  func makeNSView(context: Context) -> NSView {
    let probe = NSView(frame: .zero)
    context.coordinator.height = height
    context.coordinator.topInset = topInset
    context.coordinator.hosting.rootView = content.hostedRoot(
      glass: context.environment.glassAppearance)
    DispatchQueue.main.async { [weak probe] in context.coordinator.install(on: probe?.window) }
    return probe
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.hosting.rootView = content.hostedRoot(
      glass: context.environment.glassAppearance)
    context.coordinator.install(on: nsView.window)
    context.coordinator.setHeight(height, topInset: topInset)
    // Re-assert transparency: NSHostingController resets its view's backing to opaque when the content
    // re-renders (e.g. adding a workroom tab), which brought back the solid block. Reapply each update.
    context.coordinator.applyTransparency()
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  @MainActor final class Coordinator {
    let hosting = NSHostingController(rootView: AnyView(EmptyView()))
    var height = WorkroomTitlebar.systemHeight
    var topInset: CGFloat = 0
    private let bar = TitlebarBarView()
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
      bar.host = window
      applyTransparency()
      // It is in the title bar, so the title bar is no inset to it.
      hosting.safeAreaRegions = []
      hosting.view.autoresizingMask = [.width, .height]
      hosting.view.frame = bar.bounds
      bar.addSubview(hosting.view)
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
      // AppKit puts the traffic lights back whenever it lays the title bar out, and again if one is
      // moved from here. So this only asks for the bar's layout, which moves them once AppKit is
      // done and before anything is drawn.
      for button in window.trafficLights {
        observers.append(
          NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: button, queue: nil
          ) { [weak self] _ in MainActor.assumeIsolated { self?.bar.needsLayout = true } })
      }
      updateFrame()
    }

    func setHeight(_ height: CGFloat, topInset: CGFloat) {
      guard height != self.height || topInset != self.topInset else { return }
      self.height = height
      self.topInset = topInset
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
      if bar.superview !== titlebar { titlebar.addSubview(bar) }
      bar.extra = extra
      bar.contentLine = (height - topInset) / 2
      let frame = NSRect(
        x: WorkroomTitlebar.trafficLightInset - 2, y: 0,
        width: max(window.frame.width - WorkroomTitlebar.trafficLightInset, 120),
        // In full screen AppKit folds the spacer away as it hides the title bar. A bar as short as
        // that would let the tabs hang over its bottom edge, onto the screen.
        height: max(titlebar.frame.height, height))
      if bar.frame != frame { bar.frame = frame }
    }
  }
}

/// The bar itself, in the title bar. It keeps the traffic lights on its content's line. AppKit
/// answers a double-click there only in the system's own row, so this answers one in the `extra`
/// height below it, as System Settings says to.
private final class TitlebarBarView: NSView {
  /// The window whose lights they are: in full screen the title bar is in a window of its own.
  weak var host: NSWindow?
  var extra: CGFloat = 0
  /// The line the content is centred on, from the bar's bottom edge, which is the title bar's
  /// however much of it full screen shows.
  var contentLine: CGFloat = 0 {
    didSet { if contentLine != oldValue { needsLayout = true } }
  }

  override func layout() {
    super.layout()
    for button in host?.trafficLights ?? [] {
      let y = contentLine - button.frame.height / 2
      if button.frame.minY != y { button.setFrameOrigin(NSPoint(x: button.frame.minX, y: y)) }
    }
  }

  override func mouseUp(with event: NSEvent) {
    guard event.clickCount == 2, let window,
      (0..<extra).contains(convert(event.locationInWindow, from: nil).y)
    else { return super.mouseUp(with: event) }
    switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
    case "None": break
    case "Minimize": window.performMiniaturize(nil)
    // Unlike a zoom, a second one doesn't undo the first.
    case "Fill" where window.isZoomed: break
    default: window.performZoom(nil)
    }
  }
}
