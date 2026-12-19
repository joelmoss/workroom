import AppKit
import TextEngine

@MainActor
enum FindInWorkroom {
  @discardableResult
  static func toggle(in window: NSWindow?, registry: WindowRegistry = .shared) -> Bool {
    guard let window else { return false }
    let presenter = FindInWorkroomPresenter.shared
    if presenter.isShown(in: window) {
      presenter.close()
      return true
    }
    guard let context = GoToFile.context(for: window, in: registry) else { return false }
    // Opening a result selects its text. Don't replace a saved regex or a differently cased
    // query with the very selection we just made.
    let model = presenter.models[context.scope]
    let seed = selectionSeed(in: window)
    let revealed =
      (window.firstResponder as? TextView).map { view in
        guard let match = model?.selectedRow?.match,
          let range = view.selectionManager.textSelections.last?.range,
          range.length == match.length,
          let line = view.layoutManager?.textLineForOffset(range.location)
        else { return false }
        return line.index + 1 == match.line
          && range.location - line.range.location + 1 == match.column
      } ?? false
    presenter.toggle(
      in: window, scope: context.scope, seed: revealed ? nil : seed, open: context.open)
    return true
  }

  static func selectionSeed(in window: NSWindow) -> String? {
    let seed: String
    if let view = window.firstResponder as? TextView,
      let range = view.selectionManager.textSelections.last?.range, (1...200).contains(range.length)
    {
      seed = (view.textStorage.string as NSString).substring(with: range)
    } else if let surface = window.firstResponder as? GhosttySurfaceView,
      let text = surface.readSelectionText(), (1...200).contains(text.utf16.count)
    {
      seed = text
    } else {
      return nil
    }
    return seed.rangeOfCharacter(from: .newlines) == nil ? seed : nil
  }

  @discardableResult
  static func step(forward: Bool, in window: NSWindow?, registry: WindowRegistry = .shared) -> Bool
  {
    let presenter = FindInWorkroomPresenter.shared
    if presenter.isShown(in: window), let model = presenter.model {
      model.move(forward ? 1 : -1)
      return true
    }
    guard let context = GoToFile.context(for: window, in: registry),
      let model = presenter.models[context.scope], let result = model.step(forward)
    else { return false }
    context.open(result.path, model.fileRoot, result.reveal)
    return true
  }
}
