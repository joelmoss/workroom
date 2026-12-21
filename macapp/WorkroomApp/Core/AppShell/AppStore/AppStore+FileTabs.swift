import AppKit
import Defaults
import Foundation

extension TerminalTab {
  @MainActor func imageControls(in target: TerminalTarget) -> ImageViewControls? {
    if case .inlineImage(let snapshot) = content {
      return snapshot.image == nil ? nil : snapshot.controls
    }
    guard case .file(let file) = content,
      let document = FileDocuments.shared.existing(.init(file: file, in: target)),
      document.image != nil
    else { return nil }
    return document.imageControls[id]
  }

  /// Both the menu and the keyboard monitor must exclude an image, even between a document
  /// loading and its visible canvas registering the zoom controls.
  @MainActor func showsFileText(in target: TerminalTarget) -> Bool {
    guard case .file(let file) = content else { return false }
    if let document = FileDocuments.shared.existing(.init(file: file, in: target)),
      document.status != .ready && document.status != .loading
    {
      return false
    }
    return !PlainFileViewer.isMarkdown(file.path)
      || !(markdownPreviewOverride ?? Defaults[.markdownOpensPreview])
  }
}

/// View ▸ Zoom acts on images and file text, leaving the terminal its own font shortcuts.
/// A file tab moved into its own window is the one they act on while that window is key.
extension AppStore {
  /// The focused tab, when it is a file tab showing its text: not a Markdown file's rendered
  /// preview.
  var focusedFileTab: TerminalTab? {
    guard let commands = focusedFileTabCommands, commands.image == nil else { return nil }
    return commands.tab
  }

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

  /// A detached pane has no focused scene. Resolve its actual host, including a hidden panel.
  static func detachedTab(_ id: TerminalTab.ID, in registry: WindowRegistry)
    -> (host: PaneHost, modals: ModalState, target: TerminalTarget, tab: TerminalTab)?
  {
    switch registry.paneHolder(ofTab: id) {
    case .window(let store):
      guard let target = store.targetOwning(id), let tab = store.terminals.tab(id, for: target)
      else { return nil }
      return (store, store.modals, target, tab)
    case .quickTerminal(let host):
      guard let tab = host.terminals.tab(id, for: host.target) else { return nil }
      return (host, host.modals, host.target, tab)
    case nil:
      return nil
    }
  }

  /// The tab with the keyboard, and what holds it: the key detached window's, the Quick
  /// Terminal's while its panel is key, else `store`'s focused tab.
  private static func keyTab(
    store: AppStore?, detachedTabID: TerminalTab.ID?, in registry: WindowRegistry
  ) -> (terminals: TerminalPanes, modals: ModalState, target: TerminalTarget, tab: TerminalTab)? {
    if let detachedTabID {
      guard let pane = detachedTab(detachedTabID, in: registry) else { return nil }
      return (pane.host.terminals, pane.modals, pane.target, pane.tab)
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
  var focusedFileTabWraps: Bool? {
    guard let commands = focusedFileTabCommands, commands.image == nil else { return nil }
    return commands.wraps
  }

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

  let image: ImageViewControls?
  var showsText: Bool { image == nil }

  /// A rendered Markdown preview has neither text nor image commands.
  init?(terminals: TerminalPanes, modals: ModalState, target: TerminalTarget, tab: TerminalTab) {
    image = tab.imageControls(in: target)
    guard image != nil || tab.showsFileText(in: target) else { return nil }
    self.terminals = terminals
    self.modals = modals
    self.target = target
    self.tab = tab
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
    if let image { return image.canZoom(step) }
    return EditorTypography.current.zoom(after: step, from: tab.fileZoom) != tab.fileZoom
  }

  func zoom(_ step: FileZoomStep) {
    if let image { return image.zoom(step) }
    let zoom = EditorTypography.current.zoom(after: step, from: tab.fileZoom)
    terminals.setFileZoom(zoom, forTab: tab.id, in: target)
  }

  func toggleSoftWrap() {
    guard image == nil else { return }
    terminals.setSoftWrap(!wraps, forTab: tab.id, in: target)
  }
}
