import Foundation
import Observation

/// How long an Agents row has been in its state (#762), as its time column and VoiceOver say it.
/// Pure: the time to measure to is passed in, read from `AgentsTicker.now`.
enum AgentDuration {
  /// "6s", "6m", "1h 4m": whole seconds, minutes, then hours and minutes. A start in the future (a
  /// clock that moved) reads "0s".
  static func short(from start: Date, to now: Date) -> String {
    let seconds = elapsed(from: start, to: now)
    if seconds < 60 { return "\(seconds)s" }
    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes)m" }
    return "\(minutes / 60)h \(minutes % 60)m"
  }

  /// The same, spoken: "6 seconds", "1 minute", "1 hour 4 minutes".
  static func spoken(from start: Date, to now: Date) -> String {
    let seconds = elapsed(from: start, to: now)
    func unit(_ count: Int, _ name: String) -> String { "\(count) \(name)\(count == 1 ? "" : "s")" }
    if seconds < 60 { return unit(seconds, "second") }
    let minutes = seconds / 60
    if minutes < 60 { return unit(minutes, "minute") }
    let hours = unit(minutes / 60, "hour")
    return minutes % 60 == 0 ? hours : "\(hours) \(unit(minutes % 60, "minute"))"
  }

  private static func elapsed(from start: Date, to now: Date) -> Int {
    max(0, Int(now.timeIntervalSince(start).rounded(.down)))
  }
}

/// The one clock every Agents row's time reads (`now`), ticking once a second while any surface
/// shows rows: one timer for the app, never one per row. A surface calls `begin()` as it appears
/// and `end()` as it goes.
@MainActor
@Observable
final class AgentsTicker {
  static let shared = AgentsTicker()

  /// The time every row measures to; moves once a tick.
  private(set) var now: Date

  /// Read for each tick. A seam for tests.
  @ObservationIgnored var clock: () -> Date
  /// Waits one tick. A seam for tests.
  @ObservationIgnored var sleep: @Sendable () async throws -> Void
  @ObservationIgnored private(set) var viewers = 0
  @ObservationIgnored private var ticking: Task<Void, Never>?

  init(
    clock: @escaping () -> Date = Date.init,
    sleep: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
  ) {
    self.clock = clock
    self.sleep = sleep
    now = clock()
  }

  /// Whether the timer runs: some surface shows rows.
  var isTicking: Bool { ticking != nil }

  /// A surface shows rows: the clock reads now and ticks while it does.
  func begin() {
    viewers += 1
    guard ticking == nil else { return }
    tick()
    ticking = Task { [weak self] in
      while !Task.isCancelled {
        guard let sleep = self?.sleep else { return }
        do { try await sleep() } catch { return }
        guard !Task.isCancelled, let self else { return }
        self.tick()
      }
    }
  }

  /// A surface stopped showing rows; the last one stops the timer.
  func end() {
    guard viewers > 0 else { return }
    viewers -= 1
    guard viewers == 0 else { return }
    ticking?.cancel()
    ticking = nil
  }

  /// Reads the clock now.
  func tick() {
    let time = clock()
    if time != now { now = time }
  }
}
