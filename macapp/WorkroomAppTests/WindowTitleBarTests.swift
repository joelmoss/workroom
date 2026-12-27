import AppKit
import SwiftUI
import XCTest

@testable import Workroom

/// What the main window keeps right in its title bar as AppKit and SwiftUI change it: checked before
/// the next frame is drawn, since a frame that was wrong is the bug.
@MainActor
final class WindowTitleBarTests: XCTestCase {
  /// SwiftUI shows the window's title again each time the window's name changes, as it does going
  /// from a workroom to a standalone terminal. It must be hidden by the time the change returns.
  func testATitleShownIsHiddenAtOnce() {
    let store = AppStore(projectStore: ProjectStore())
    let window = makeWindow()
    store.attachWindow(window)
    XCTAssertEqual(window.titleVisibility, .hidden)

    window.title = "zsh ~"
    window.titleVisibility = .visible
    XCTAssertEqual(window.titleVisibility, .hidden)
  }

  /// AppKit puts the traffic lights back in its own row as it lays the title bar out. The next layout
  /// must have all three on the bar's line, with no window update in between.
  func testTheTrafficLightsAreOnTheBarsLineInEveryLayout() throws {
    let window = makeWindow()
    window.titleVisibility = .hidden
    window.contentView = NSHostingView(
      rootView: Color.clear.background(
        TitlebarAccessoryHost(height: 43, topInset: 3) { Color.clear }))
    showTestWindow(window)
    defer { window.close() }

    func lines() -> [CGFloat] {
      window.layoutIfNeeded()
      return window.trafficLights.map { light in
        window.frame.height - light.convert(light.bounds, to: nil).midY
      }
    }
    let deadline = Date().addingTimeInterval(3)
    while lines() != [23, 23, 23], Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    XCTAssertEqual(lines(), [23, 23, 23], "once the bar is in the window")

    window.titleVisibility = .visible
    XCTAssertEqual(lines(), [23, 23, 23], "a title shown")
    window.titleVisibility = .hidden
    XCTAssertEqual(lines(), [23, 23, 23], "and hidden")
    window.isDocumentEdited = true
    XCTAssertEqual(lines(), [23, 23, 23], "an edited window")
    window.setContentSize(NSSize(width: 700, height: 400))
    XCTAssertEqual(lines(), [23, 23, 23], "a resize")
  }

  private func makeWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 560),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false  // ARC owns it; see PaneRenderingTests.host
    window.titlebarAppearsTransparent = true
    return window
  }
}
