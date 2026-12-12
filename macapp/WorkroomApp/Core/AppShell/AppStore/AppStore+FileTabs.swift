import AppKit
import Defaults
import Foundation

/// View ▸ Zoom In, Zoom Out, Actual Size and Soft Wrap (#895): they act on the focused file tab
/// while it shows its text, and are off otherwise, so in a terminal ⌘+, ⌘- and ⌘0 stay its own.
/// A file tab moved into its own window is the one they act on while that window is key.
extension AppStore {
  /// The focused tab, when it is a file tab showing its text: not a Markdown file's rendered
  /// preview.
  var focusedFileTab: TerminalTab? { focusedFileTabCommands?.tab }

  /// The focused file tab, with what holds it, for the View menu's file items.
  var focusedFileTabCommands: FileTabCommands? {
    guard let target = selectedTarget, let tab = terminals.focusedTab(for: target) else {
      return nil
    }
    return FileTabCommands(store: self, target: target, tab: tab)
  }

  /// The file tab the View menu's file items act on: the key detached window's (#172), which
  /// publishes no focused scene of its own, else `store`'s focused one. Nil when that tab isn't a
  /// file tab showing its text, so a detached terminal keeps ⌘+ and ⌘- for itself.
  static func fileTabCommands(
    store: AppStore?, detachedTabID: TerminalTab.ID?, in registry: WindowRegistry = .shared
  ) -> FileTabCommands? {
    guard let detachedTabID else { return store?.focusedFileTabCommands }
    guard let owner = registry.ownerOf(tabID: detachedTabID),
      let target = owner.targetOwning(detachedTabID),
      let tab = owner.terminals.tab(detachedTabID, for: target)
    else { return nil }
    return FileTabCommands(store: owner, target: target, tab: tab)
  }

  /// Every tab this window holds, popped-out panes included, with the workroom it is in: what
  /// closing the window closes (#896).
  var allHeldTabs: [(tab: TerminalTab, target: TerminalTarget)] {
    terminals.heldTargetIDs.compactMap(terminalTarget(forID:)).flatMap { target in
      terminals.allTabs(for: target).map { ($0, target) }
    }
  }

  /// The buffer File ▸ Save saves (#896): the focused file tab's, the key detached window's
  /// first (#172), whether it shows its text or a Markdown preview. Nil for any other tab, or a
  /// file whose buffer isn't open yet.
  static func fileDocumentToSave(
    store: AppStore?, detachedTabID: TerminalTab.ID?, in registry: WindowRegistry = .shared,
    documents: FileDocuments = .shared
  ) -> (store: AppStore, document: FileDocument)? {
    let found: (AppStore, TerminalTarget, TerminalTab)?
    if let detachedTabID {
      guard let owner = registry.ownerOf(tabID: detachedTabID),
        let target = owner.targetOwning(detachedTabID),
        let tab = owner.terminals.tab(detachedTabID, for: target)
      else { return nil }
      found = (owner, target, tab)
    } else if let store, let target = store.selectedTarget,
      let tab = store.terminals.focusedTab(for: target)
    {
      found = (store, target, tab)
    } else {
      found = nil
    }
    guard let (owner, target, tab) = found, case .file(let file) = tab.content,
      let document = documents.existing(FileDocuments.Key(file: file, in: target))
    else { return nil }
    return (owner, document)
  }

  /// Whether the focused file tab wraps long lines; nil without one.
  var focusedFileTabWraps: Bool? { focusedFileTabCommands?.wraps }

  /// Whether `step` would change the focused file tab's zoom: off without one, at the size range's
  /// ends, and for Actual Size at its own size.
  func canZoomFocusedFileTab(_ step: FileZoomStep) -> Bool {
    focusedFileTabCommands?.canZoom(step) ?? false
  }

  func zoomFocusedFileTab(_ step: FileZoomStep) {
    focusedFileTabCommands?.zoom(step)
  }

  func toggleSoftWrapInFocusedFileTab() {
    focusedFileTabCommands?.toggleSoftWrap()
  }
}

/// A file tab showing its text, and the store and workroom that hold it: what View ▸ Zoom and
/// Soft Wrap act on.
@MainActor
struct FileTabCommands {
  let store: AppStore
  let target: TerminalTarget
  let tab: TerminalTab

  /// Nil unless `tab` is a file tab showing its text: not a Markdown file's rendered preview.
  init?(store: AppStore, target: TerminalTarget, tab: TerminalTab) {
    guard Self.showsText(tab) else { return nil }
    self.store = store
    self.target = target
    self.tab = tab
  }

  /// Whether `tab` is a file tab showing its text: not a Markdown file's rendered preview.
  static func showsText(_ tab: TerminalTab) -> Bool {
    guard case .file(let file) = tab.content else { return false }
    return !PlainFileViewer.isMarkdown(file.path)
      || !(tab.markdownPreviewOverride ?? Defaults[.markdownOpensPreview])
  }

  /// Whether the tab's buffer takes edits: Toggle Comment, Indent and Outdent are off while it
  /// doesn't (#900). Observed: the buffer is.
  var isEditable: Bool {
    guard case .file(let file) = tab.content,
      let document = FileDocuments.shared.existing(FileDocuments.Key(file: file, in: target))
    else { return false }
    return document.isEditable
  }

  /// Sends an editing command (#900) to the text view with the keyboard, the file tab's: the
  /// menu's items are on only while it has it. Beeps when nothing takes it.
  func sendEditingCommand(_ action: Selector) {
    if !NSApp.sendAction(action, to: nil, from: nil) { NSSound.beep() }
  }

  /// Whether the tab wraps long lines: its own choice, else the default.
  var wraps: Bool { tab.softWrapOverride ?? EditorTypography.current.softWrap }

  func canZoom(_ step: FileZoomStep) -> Bool {
    EditorTypography.current.zoom(after: step, from: tab.fileZoom) != tab.fileZoom
  }

  func zoom(_ step: FileZoomStep) {
    let zoom = EditorTypography.current.zoom(after: step, from: tab.fileZoom)
    store.terminals.setFileZoom(zoom, forTab: tab.id, in: target)
  }

  func toggleSoftWrap() {
    store.terminals.setSoftWrap(!wraps, forTab: tab.id, in: target)
  }
}
