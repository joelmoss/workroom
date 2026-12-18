import AppKit
import Combine
import Foundation

/// Synthetic snapshots only. The current dashboard command can prompt and must stay one-shot.
struct DashboardSource {
  enum Mode {
    case cached, live, sharingDisabled

    var interval: TimeInterval { self == .cached ? 60 : 180 }
  }

  struct Request {
    let mode: Mode
    let manual: Bool
    /// Which details requested the refresh. The source still returns a whole dashboard.
    let entry: DashboardFooter.Entry.ID?
  }

  struct Check {
    enum Outcome { case success, failed, timedOut }
    let request: Request
    let date: Date
    let outcome: Outcome
  }

  struct Pending {
    static let timeout: TimeInterval = 30
    let id = UUID()
    let request: Request
    let started: Date
    let generation: UUID
    var deadline: Date { started.addingTimeInterval(Self.timeout) }
  }

  typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> AnyCancellable
  let mode: Mode
  let schedule: Schedule
  let read: @MainActor (Request) async -> CodexBarDashboard?

  init(
    mode: Mode,
    schedule: @escaping Schedule = { delay, fire in
      let task = Task { @MainActor in
        try await Task.sleep(for: .seconds(delay))
        if !Task.isCancelled { fire() }
      }
      return AnyCancellable { task.cancel() }
    },
    read: @escaping @MainActor (Request) async -> CodexBarDashboard?
  ) {
    self.mode = mode
    self.schedule = schedule
    self.read = read
  }

  @MainActor
  static func observeResume(_ refresh: @escaping @MainActor () -> Void) -> AnyCancellable {
    let wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
    let active = NotificationCenter.default.publisher(
      for: NSApplication.didBecomeActiveNotification)
    return wake.merge(with: active).receive(on: DispatchQueue.main).sink { _ in refresh() }
  }
}
