import AppKit

/// Asks before the last tab of a file with unsaved changes closes (#896): Save, Don't Save or
/// Cancel, as a Mac app asks before it closes a document. A buffer that another tab, split or
/// window still shows closes nothing, so it isn't asked about.
@MainActor
enum FileCloseGuard {
  /// What the person chose for one file.
  enum Choice {
    case save
    case dontSave
    case cancel
  }

  /// Shows the question for `name` and answers it. The app's is `ask`; a test's answers at once.
  typealias Asker = @MainActor (_ name: String) async -> Choice

  /// The buffers with unsaved changes that only the tabs in `closing` show, among every tab of
  /// every window (`stores`) and the tabs being closed themselves.
  ///
  /// `open`: tabs to count as open besides every window's, such as the rest of the closing tabs'
  /// own target in a host no window registry knows.
  static func unsaved(
    closing: [(tab: TerminalTab, target: TerminalTarget)],
    open: [(tab: TerminalTab, target: TerminalTarget)] = [],
    stores: [AppStore] = WindowRegistry.shared.allStores,
    documents: FileDocuments = .shared
  ) -> [FileDocument] {
    let closingIDs = Set(closing.map(\.tab.id))
    var keys: [FileDocuments.Key] = []
    for (tab, target) in closing {
      guard let key = key(of: tab, in: target) else { continue }
      if documents.isDirty(key), !keys.contains(key) { keys.append(key) }
    }
    guard !keys.isEmpty else { return [] }
    var shown = open
    for store in stores {
      for targetID in store.terminals.heldTargetIDs {
        guard let target = store.terminalTarget(forID: targetID) else { continue }
        shown += store.terminals.allTabs(for: target).map { ($0, target) }
      }
    }
    let stillShown = Set(
      shown.filter { !closingIDs.contains($0.tab.id) }.compactMap { key(of: $0.tab, in: $0.target) }
    )
    return keys.filter { !stillShown.contains($0) }.compactMap(documents.existing)
  }

  private static func key(of tab: TerminalTab, in target: TerminalTarget) -> FileDocuments.Key? {
    guard case .file(let descriptor) = tab.content else { return nil }
    return FileDocuments.Key(file: descriptor, in: target)
  }

  /// Asks about each of `unsaved` in turn, and says whether the close goes ahead. Save saves the
  /// file and goes on only once the save is confirmed: a failed or conflicting save leaves its tab
  /// open, with the save's banner or sheet. Don't Save forgets the changes, once the whole close
  /// goes ahead: a Cancel on a later file keeps them. Cancel stops the close.
  static func resolve(
    _ unsaved: [FileDocument], documents: FileDocuments = .shared,
    ask: Asker = { await FileCloseGuard.ask($0) }
  ) async -> Bool {
    var forgotten: [FileDocuments.Key] = []
    for document in unsaved where document.isDirty {
      let name = (document.key.path as NSString).lastPathComponent
      switch await ask(name) {
      case .cancel:
        return false
      case .dontSave:
        forgotten.append(document.key)
      case .save:
        await document.save()?.value
        guard !document.isDirty else { return false }
      }
    }
    for key in forgotten { documents.discard(key) }
    return true
  }

  /// The question, as a sheet on `window`, else the key window (an app-modal alert when there is
  /// none): Save is the default button, Cancel answers Escape.
  static func ask(_ name: String, in window: NSWindow? = nil) async -> Choice {
    let alert = NSAlert()
    alert.messageText = "Do you want to save the changes you made to “\(name)”?"
    alert.informativeText = "Your changes will be lost if you don't save them."
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    let dontSave = alert.addButton(withTitle: "Don't Save")
    dontSave.keyEquivalent = "d"
    dontSave.keyEquivalentModifierMask = [.command]
    let response: NSApplication.ModalResponse
    if let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow {
      response = await alert.beginSheetModal(for: window)
    } else {
      response = alert.runModal()
    }
    switch response {
    case .alertFirstButtonReturn: return .save
    case .alertThirdButtonReturn: return .dontSave
    default: return .cancel
    }
  }
}
