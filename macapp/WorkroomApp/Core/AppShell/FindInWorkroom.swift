import AppKit
import TextEngine

/// A selection in a file tab's text, to tell whether it is the match Find in Workroom just
/// revealed there.
struct FindSelection: Equatable {
  /// The file's path, as its tab's root (or its target's folder) and path give it.
  let file: String
  let text: String
  /// 1-based, counting line feeds only, as git does.
  let line: Int
  /// 1-based UTF-16 offset in the line.
  let column: Int
}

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
    let seed = selectionSeed(in: window)
    let selection = seed == nil ? nil : self.selection(in: window, registry: registry)
    let targetPath = context.scope.target.path
    presenter.toggle(
      in: window, scope: context.scope,
      seed: { model in
        // Opening a result selects its text. Don't replace a saved regex or a differently cased
        // query with the very selection it made.
        guard let selection, isReveal(selection, of: model, targetPath: targetPath) else {
          return seed
        }
        return nil
      }, open: context.open)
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

  /// The selection in the file tab that has the keyboard in `window`, with its file and place.
  static func selection(in window: NSWindow, registry: WindowRegistry = .shared)
    -> FindSelection?
  {
    guard let view = window.firstResponder as? TextView,
      let range = view.selectionManager.textSelections.last?.range, range.length > 0,
      let found = GoToFile.textTab(for: window, in: registry),
      case .file(let file) = found.tab.content
    else { return nil }
    let string = view.textStorage.string as NSString
    guard NSMaxRange(range) <= string.length else { return nil }
    var line = 1
    var lineStart = 0
    while true {
      let feed = string.range(
        of: "\n", options: .literal,
        range: NSRange(location: lineStart, length: range.location - lineStart))
      guard feed.location != NSNotFound else { break }
      line += 1
      lineStart = NSMaxRange(feed)
    }
    return FindSelection(
      file: path(file.path, root: file.root, targetPath: found.target.path),
      text: string.substring(with: range), line: line, column: range.location - lineStart + 1)
  }

  /// Whether `selection` is the match `model` has selected, as opening it left it: the same file,
  /// place and text.
  static func isReveal(
    _ selection: FindSelection, of model: FindInWorkroomModel, targetPath: String
  )
    -> Bool
  {
    guard let row = model.selectedRow, let match = row.match, let highlight = match.ranges.first,
      highlight.upperBound <= match.text.utf16.count
    else { return false }
    let shown = (match.text as NSString).substring(
      with: NSRange(location: highlight.lowerBound, length: highlight.count))
    // A long match's highlight may stop at the end of the line's preview.
    return selection.file == path(row.path, root: model.fileRoot, targetPath: targetPath)
      && selection.line == match.line && selection.column == match.column
      && selection.text.utf16.count == match.length && selection.text.hasPrefix(shown)
  }

  private static func path(_ path: String, root: String?, targetPath: String) -> String {
    ((root ?? targetPath) as NSString).appendingPathComponent(path)
  }

  @discardableResult
  static func step(forward: Bool, in window: NSWindow?, registry: WindowRegistry = .shared) -> Bool
  {
    let presenter = FindInWorkroomPresenter.shared
    if presenter.isShown(in: window), let model = presenter.model {
      model.move(forward ? 1 : -1)
      return true
    }
    guard let context = GoToFile.context(for: window, in: registry) else { return false }
    return presenter.step(forward: forward, scope: context.scope, open: context.open)
  }
}
