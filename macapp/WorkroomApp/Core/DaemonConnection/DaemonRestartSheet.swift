import AppKit
import Combine
import SwiftUI

/// The menu's restart, shown in an alert on the window it was asked from (`DaemonRestart`): an
/// animated symbol over "Restarting the daemon…" and the step, which becomes a checkmark (or a
/// cross) with the result once it finishes. Its Done button is off until then; it puts the result
/// away (`DaemonRestart.acknowledge`). Nothing closes it on its own. While a question is up the
/// alert is taken down (`hide`), so the question has the window, and put up again after.
@MainActor
final class DaemonRestartSheet: NSObject {
  static let shared = DaemonRestartSheet()

  /// The phase the alert's symbol shows, observed by its SwiftUI accessory.
  private final class SymbolModel: ObservableObject {
    @Published var phase: DaemonRestartSymbol.Phase = .working
  }

  private var alert: NSAlert?
  private weak var parent: NSWindow?
  private weak var restart: DaemonRestart?
  private var watching: AnyCancellable?
  /// Waiting for the alert to be gone; non-empty while it is being taken down.
  private var ending: [CheckedContinuation<Void, Never>] = []
  private let symbol = SymbolModel()

  var progress: DaemonRestart.Progress {
    DaemonRestart.Progress(
      show: { restart, origin in DaemonRestartSheet.shared.show(restart, from: origin) },
      hide: { await DaemonRestartSheet.shared.hide() })
  }

  /// Puts the alert up for a menu restart, on the key window. With no window to hold it, none
  /// shows, and the result comes in an alert of its own (`showResult`).
  func show(_ restart: DaemonRestart, from origin: DaemonRestart.Origin) {
    guard origin == .menu, alert == nil, ending.isEmpty,
      let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible
    else { return }
    let alert = NSAlert()
    alert.alertStyle = .informational
    let done = alert.addButton(withTitle: DaemonRestart.doneButton)
    done.isEnabled = false
    done.setAccessibilityIdentifier("daemonRestart.done")
    let accessory = NSHostingView(rootView: SheetSymbol(model: symbol))
    accessory.frame = NSRect(x: 0, y: 0, width: 200, height: 30)
    alert.accessoryView = accessory
    self.alert = alert
    self.parent = window
    self.restart = restart
    update(restart.state)
    // `@Published` sends the new value before it is stored: it is read from the value sent.
    watching = restart.$state.sink { [weak self] in self?.update($0) }
    alert.beginSheetModal(for: window) { [weak self] _ in self?.ended() }
    // Done puts the result away; the alert's own action would only end the sheet.
    done.target = self
    done.action = #selector(doneClicked)
  }

  /// Takes the alert down; returns once it is gone.
  func hide() async {
    guard let alert else { return }
    guard let parent, parent.attachedSheet == alert.window else {
      ended()
      return
    }
    await withCheckedContinuation { continuation in
      ending.append(continuation)
      // Only the first asks: the sheet is already going for the others.
      if ending.count == 1 { parent.endSheet(alert.window) }
    }
  }

  /// The result of a restart from the menu: the alert already shows it when it is up; else, with
  /// no window to hold it then, it comes in an alert of its own.
  func showResult(_ origin: DaemonRestart.Origin, _ state: DaemonRestart.State) {
    guard origin == .menu else { return }
    if alert != nil, parent?.attachedSheet == alert?.window { return }
    ended()
    guard let (title, detail) = state.headline else { return }
    let alert = NSAlert()
    alert.alertStyle = state.isFinished && !isDone(state) ? .warning : .informational
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: DaemonRestart.doneButton)
    Task {
      _ = await DaemonRestart.present(alert)
      DaemonRestart.shared.acknowledge()
    }
  }

  private func isDone(_ state: DaemonRestart.State) -> Bool {
    if case .done = state { return true }
    return false
  }

  private func update(_ state: DaemonRestart.State) {
    guard let alert, let (title, detail) = state.headline else { return }
    alert.messageText = title
    alert.informativeText = detail
    symbol.phase = state.isRestarting ? .working : isDone(state) ? .done : .failed
    alert.buttons.first?.isEnabled = state.isFinished
    alert.layout()
  }

  @objc private func doneClicked() {
    let restart = restart
    Task {
      await hide()
      restart?.acknowledge()
    }
  }

  /// The alert is gone: forget it, and wake whoever waited for that.
  private func ended() {
    alert = nil
    parent = nil
    watching = nil
    let waiting = ending
    ending = []
    for continuation in waiting { continuation.resume() }
  }

  /// The alert's accessory: the symbol, centred under its texts.
  private struct SheetSymbol: View {
    @ObservedObject var model: SymbolModel

    var body: some View {
      DaemonRestartSymbol(phase: model.phase, size: 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("daemonRestart.symbol")
    }
  }
}

extension DaemonRestart {
  /// A question, as a sheet on the window the restart was asked from (the main window from the
  /// menu, Settings from its row), else an app-modal alert.
  static func presentConfirmation(_ confirmation: Confirmation) async -> Bool {
    let alert = NSAlert()
    alert.alertStyle = confirmation.isDestructive ? .warning : .informational
    alert.messageText = confirmation.title
    alert.informativeText = confirmation.message
    alert.addButton(withTitle: confirmation.confirmButton).hasDestructiveAction =
      confirmation.isDestructive
    alert.addButton(withTitle: "Cancel")
    return await present(alert) == .alertFirstButtonReturn
  }

  static func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
    guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.isVisible,
      window.attachedSheet == nil
    else { return alert.runModal() }
    return await withCheckedContinuation { continuation in
      alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
    }
  }
}
