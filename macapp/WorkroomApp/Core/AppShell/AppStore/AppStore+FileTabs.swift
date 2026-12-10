import Foundation

/// View ▸ Zoom In, Zoom Out, Actual Size and Soft Wrap (#895): they act on the focused file tab
/// while it shows its text, and are off otherwise, so in a terminal ⌘+, ⌘- and ⌘0 stay its own.
extension AppStore {
  /// The focused tab, when it is a file tab showing its text: not a Markdown file's rendered
  /// preview.
  var focusedFileTab: TerminalTab? {
    guard let target = selectedTarget, let tab = terminals.focusedTab(for: target),
      case .file(let file) = tab.content
    else { return nil }
    if PlainFileViewer.isMarkdown(file.path), tab.markdownPreviewOverride ?? true { return nil }
    return tab
  }

  /// Whether the focused file tab wraps long lines; nil without one.
  var focusedFileTabWraps: Bool? {
    focusedFileTab.map { $0.softWrapOverride ?? EditorTypography.current.softWrap }
  }

  /// Whether `step` would change the focused file tab's zoom: off without one, at the size range's
  /// ends, and for Actual Size at its own size.
  func canZoomFocusedFileTab(_ step: FileZoomStep) -> Bool {
    guard let tab = focusedFileTab else { return false }
    return EditorTypography.current.zoom(after: step, from: tab.fileZoom) != tab.fileZoom
  }

  func zoomFocusedFileTab(_ step: FileZoomStep) {
    guard let target = selectedTarget, let tab = focusedFileTab else { return }
    let zoom = EditorTypography.current.zoom(after: step, from: tab.fileZoom)
    terminals.setFileZoom(zoom, forTab: tab.id, in: target)
  }

  func toggleSoftWrapInFocusedFileTab() {
    guard let target = selectedTarget, let tab = focusedFileTab, let wraps = focusedFileTabWraps
    else { return }
    terminals.setSoftWrap(!wraps, forTab: tab.id, in: target)
  }
}
