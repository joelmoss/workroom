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
    return FileTabCommands(terminals: terminals, modals: modals, target: target, tab: tab)
  }

  /// The file tab the View and Editor menus' file items act on: the key detached window's (#172)
  /// or the Quick Terminal's while its panel is key, neither of which publishes a focused scene,
  /// else `store`'s focused one. Nil when that tab isn't a file tab showing its text, so a
  /// terminal keeps ⌘+ and ⌘- for itself.
  static func fileTabCommands(
    store: AppStore?, detachedTabID: TerminalTab.ID?, in registry: WindowRegistry = .shared
  ) -> FileTabCommands? {
    guard let key = keyTab(store: store, detachedTabID: detachedTabID, in: registry) else {
      return nil
    }
    return FileTabCommands(
      terminals: key.terminals, modals: key.modals, target: key.target, tab: key.tab)
  }

  /// The tab with the keyboard, and what holds it: the key detached window's, the Quick
  /// Terminal's while its panel is key, else `store`'s focused tab.
  private static func keyTab(
    store: AppStore?, detachedTabID: TerminalTab.ID?, in registry: WindowRegistry
  ) -> (terminals: TerminalPanes, modals: ModalState, target: TerminalTarget, tab: TerminalTab)? {
    if let detachedTabID {
      guard let owner = registry.ownerOf(tabID: detachedTabID),
        let target = owner.targetOwning(detachedTabID),
        let tab = owner.terminals.tab(detachedTabID, for: target)
      else { return nil }
      return (owner.terminals, owner.modals, target, tab)
    }
    if let host = registry.keyQuickTerminal {
      guard let tab = host.terminals.focusedTab(for: host.target) else { return nil }
      return (host.terminals, host.modals, host.target, tab)
    }
    guard let store, let target = store.selectedTarget,
      let tab = store.terminals.focusedTab(for: target)
    else { return nil }
    return (store.terminals, store.modals, target, tab)
  }

  /// Every tab this window holds, popped-out panes included, with the workroom it is in: what
  /// closing the window closes (#896).
  var allHeldTabs: [(tab: TerminalTab, target: TerminalTarget)] {
    terminals.heldTargetIDs.compactMap(terminalTarget(forID:)).flatMap { target in
      terminals.allTabs(for: target).map { ($0, target) }
    }
  }

  /// The buffer File ▸ Save saves (#896): the focused file tab's, the key detached window's
  /// (#172) or Quick Terminal's first, whether it shows its text or a Markdown preview, with the
  /// modals of the window it is in. Nil for any other tab, or a file whose buffer isn't open yet.
  static func fileDocumentToSave(
    store: AppStore?, detachedTabID: TerminalTab.ID?, in registry: WindowRegistry = .shared,
    documents: FileDocuments = .shared
  ) -> (modals: ModalState, document: FileDocument)? {
    guard let key = keyTab(store: store, detachedTabID: detachedTabID, in: registry),
      case .file(let file) = key.tab.content,
      let document = documents.existing(FileDocuments.Key(file: file, in: key.target))
    else { return nil }
    return (key.modals, document)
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

/// A file tab showing its text, the panes and workroom that hold it, and the modals of the window
/// it is in: what View ▸ Zoom and Soft Wrap and the Editor menu act on.
@MainActor
struct FileTabCommands {
  let terminals: TerminalPanes
  let modals: ModalState
  let target: TerminalTarget
  let tab: TerminalTab

  /// Nil unless `tab` is a file tab showing its text: not a Markdown file's rendered preview.
  init?(terminals: TerminalPanes, modals: ModalState, target: TerminalTarget, tab: TerminalTab) {
    guard Self.showsText(tab) else { return nil }
    self.terminals = terminals
    self.modals = modals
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
    terminals.setFileZoom(zoom, forTab: tab.id, in: target)
  }

  func toggleSoftWrap() {
    terminals.setSoftWrap(!wraps, forTab: tab.id, in: target)
  }
}
