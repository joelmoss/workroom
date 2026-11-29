import Combine
import Foundation

/// Keeps an Agents list's "no tab open" true (#761): its rows are rebuilt (`AgentsList.refresh`)
/// once after any window's or the Quick Terminal's tabs change, and as windows come and go. The
/// panes say they will change before they do (`TerminalPanes.paneWillChange`), so the rebuild waits
/// a turn, and a burst of changes rebuilds once.
@MainActor
final class AgentsTabsFollower {
  private let list: AgentsList
  /// Every holder of tabs. A seam for tests.
  var holders: () -> [any NotifyingHost] = { WindowRegistry.shared.notifyingHosts }
  /// Ticks as windows open and close. A seam for tests.
  var windowsChanged: () -> AnyPublisher<Void, Never> = {
    WindowRegistry.shared.$windowsChanged.dropFirst().map { _ in () }.eraseToAnyPublisher()
  }

  private var windows: AnyCancellable?
  private var panes: [AnyCancellable] = []
  private var pending = false

  init(list: AgentsList) { self.list = list }

  func start() {
    guard windows == nil else { return }
    windows = windowsChanged().sink { [weak self] in
      self?.followHolders()
      self?.scheduleRefresh()
    }
    followHolders()
  }

  func stop() {
    windows = nil
    panes = []
  }

  private func followHolders() {
    panes = holders().map {
      $0.terminals.paneWillChange.sink { [weak self] in self?.scheduleRefresh() }
    }
  }

  private func scheduleRefresh() {
    guard !pending else { return }
    pending = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.pending = false
      guard self.windows != nil else { return }
      self.list.refresh()
    }
  }
}
