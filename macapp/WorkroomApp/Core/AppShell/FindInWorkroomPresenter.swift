import AppKit
import DesignSystem
import SwiftUI

@MainActor
final class FindInWorkroomPresenter: ObservableObject {
  static let shared = FindInWorkroomPresenter()
  static let width: CGFloat = 760

  struct Shown {
    weak var window: NSWindow?
    let model: FindInWorkroomModel
    let open: GoToFilePresenter.Open
  }

  @Published private(set) var shown: Shown?
  @Published private(set) var scopesWithResults: Set<GoToFileScope> = []
  private(set) var models: [GoToFileScope: FindInWorkroomModel] = [:]
  private var recent: [GoToFileScope] = []
  private let dismissal = BoxDismissal()
  var boxFrame = CGRect.zero
  var model: FindInWorkroomModel? { shown?.model }

  func isShown(in window: NSWindow?) -> Bool {
    guard let window else { return false }
    return shown?.window === window
  }

  func hasResults(for window: NSWindow?) -> Bool {
    guard let scope = GoToFile.context(for: window)?.scope else { return false }
    return scopesWithResults.contains(scope)
  }

  private func remember(_ scope: GoToFileScope) -> FindInWorkroomModel {
    recent.removeAll { $0 == scope }
    recent.append(scope)
    if let model = models[scope] { return model }
    if recent.count > 8 {
      let oldest = recent.removeFirst()
      models.removeValue(forKey: oldest)
      scopesWithResults.remove(oldest)
    }
    let model = FindInWorkroomModel(scope: scope)
    model.onResultsChanged = { [weak self] available in
      if available {
        self?.scopesWithResults.insert(scope)
      } else {
        self?.scopesWithResults.remove(scope)
      }
    }
    models[scope] = model
    return model
  }

  func toggle(
    in window: NSWindow, scope: GoToFileScope, seed: String?, open: @escaping GoToFilePresenter.Open
  ) {
    if isShown(in: window) { return close() }
    GoToFilePresenter.shared.close()
    close()
    let model = remember(scope)
    if let seed { model.seed(seed) }
    boxFrame = .zero
    shown = Shown(window: window, model: model, open: open)
    dismissal.begin(
      in: window, frame: { [weak self] in self?.boxFrame ?? .zero },
      close: { [weak self] in self?.close(restoringFocus: false) })
    model.start()
  }

  func open(rowID: Int) {
    guard let shown, let result = shown.model.open(rowID: rowID) else { return }
    close()
    shown.open(result.path, shown.model.fileRoot, result.reveal)
  }

  func close(restoringFocus: Bool = true) {
    guard let shown else { return }
    self.shown = nil
    shown.model.stop()
    dismissal.end(window: shown.window, restoringFocus: restoringFocus)
  }

  func handleBoxKey(_ event: NSEvent) -> Bool {
    guard isShown(in: event.window ?? NSApp.keyWindow), let model,
      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .option]
    else { return false }
    switch event.charactersIgnoringModifiers {
    case "c": model.caseSensitive.toggle()
    case "w": model.wholeWord.toggle()
    case "r": model.regex.toggle()
    default: return false
    }
    return true
  }
}

struct FindInWorkroomSlot: View {
  @ObservedObject private var presenter = FindInWorkroomPresenter.shared
  @State private var window: NSWindow?

  var body: some View {
    GeometryReader { proxy in
      if let shown = presenter.shown, let window, shown.window === window {
        FindInWorkroomBox(
          model: shown.model, availableHeight: proxy.size.height - Spacing.m - Spacing.xxl,
          onOpen: { presenter.open(rowID: $0) }, onClose: { presenter.close() },
          onFrame: { presenter.boxFrame = $0 }
        )
        .id(ObjectIdentifier(shown.model))
        .frame(maxWidth: FindInWorkroomPresenter.width)
        .frame(maxWidth: .infinity)
        .padding(.top, Spacing.m)
      }
    }
    // GeometryReader fills the whole window. The AppKit bridge must never intercept a click
    // meant for the content below it, even while the box is closed.
    .background(WindowAccessor { window = $0 }.frame(width: 0, height: 0).allowsHitTesting(false))
  }
}
