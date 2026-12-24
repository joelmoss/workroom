import Defaults
import Foundation
import Observation

/// Settings ▸ Labs ▸ Agents (#754): the one place the app asks whether the Agents feature is on.
/// Off by default, app-wide (one `Defaults` key, not per window). Every part of the feature gates
/// on it: `isOn` now, observed by SwiftUI, and `updates()` to follow it.
///
/// The Labs switch writes through `set(_:)`, so `isOn` changes on the click. A write from elsewhere
/// (another process's `defaults write`, the UI-test fixture mirroring
/// `-WorkroomUITestAgentsLab` at launch) reaches it through the key's observation.
@MainActor
@Observable
final class AgentsLab {
  static let shared = AgentsLab()

  /// Whether the Agents feature is on.
  private(set) var isOn: Bool

  @ObservationIgnored private let key: Defaults.Key<Bool>
  @ObservationIgnored private var observation: Defaults.Observation?
  @ObservationIgnored private var continuations: [UUID: AsyncStream<Bool>.Continuation] = [:]

  /// `key` is the app's `.agentsLab`; tests pass one on a throwaway suite, so parallel test
  /// workers, which share the app's defaults domain, never see each other's writes.
  init(key: Defaults.Key<Bool> = .agentsLab) {
    self.key = key
    isOn = Defaults[key]
    observation = Defaults.observe(key, options: []) { @Sendable [weak self] _ in
      if Thread.isMainThread {
        MainActor.assumeIsolated { self?.sync() }
      } else {
        Task { @MainActor in self?.sync() }
      }
    }
  }

  /// Turns the feature on or off, as the Labs switch does.
  func set(_ on: Bool) {
    Defaults[key] = on
    sync()
  }

  /// Each change of the switch, starting with its value now.
  func updates() -> AsyncStream<Bool> {
    let (stream, continuation) = AsyncStream<Bool>.makeStream()
    let id = UUID()
    continuations[id] = continuation
    continuation.onTermination = { [weak self] _ in
      Task { @MainActor in self?.continuations[id] = nil }
    }
    continuation.yield(isOn)
    return stream
  }

  /// Takes the stored value, and tells `updates()` streams when it differs from what they had.
  private func sync() {
    let value = Defaults[key]
    guard value != isOn else { return }
    isOn = value
    for continuation in continuations.values { continuation.yield(value) }
  }
}
