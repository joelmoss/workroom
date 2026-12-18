import AppKit
import Combine
import SwiftUI

extension View {
  /// Attach once at each window root. A hidden Quick Terminal keeps its SwiftUI tree alive, so
  /// `onDisappear` alone would keep the schedule running after its panel orders out.
  func dashboardVisibility(_ monitor: CodingAgentUsageMonitor) -> some View {
    background {
      if monitor.schedulesDashboard {
        DashboardWindowObserver(monitor: monitor)
      }
    }
  }
}

private struct DashboardWindowObserver: NSViewRepresentable {
  let monitor: CodingAgentUsageMonitor

  func makeNSView(context: Context) -> Observer {
    let view = Observer()
    view.monitor = monitor
    return view
  }

  func updateNSView(_ view: Observer, context: Context) {}

  static func dismantleNSView(_ view: Observer, coordinator: ()) {
    view.detach()
  }

  final class Observer: NSView {
    weak var monitor: CodingAgentUsageMonitor?
    private let id = UUID()
    private var observation: AnyCancellable?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window else {
        detach()
        return
      }
      let center = NotificationCenter.default
      observation = Publishers.MergeMany(
        [
          NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
          NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
        ].map { center.publisher(for: $0, object: window) }
      ).receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateVisibility() }
      DispatchQueue.main.async { [weak self] in self?.updateVisibility() }
    }

    private func updateVisibility() {
      guard observation != nil, let window else { return }
      let visible =
        window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
      monitor?.setDashboardWindow(id, visible: visible)
    }

    func detach() {
      observation = nil
      let id = id
      DispatchQueue.main.async { [weak monitor] in monitor?.setDashboardWindow(id, visible: false) }
    }
  }
}
