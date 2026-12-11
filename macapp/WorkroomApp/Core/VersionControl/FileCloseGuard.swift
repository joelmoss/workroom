import AppKit

/// Asks before the last tab of a file with unsaved changes closes (#896): Save, Don't Save or
/// Cancel, as a Mac app asks before it closes a document. A buffer that another tab, split or
/// window still shows closes nothing, so it isn't asked about.
@MainActor
enum FileCloseGuard {
  /// What the person chose for one file. To `changedOnDisk`, `save` is Overwrite.
  enum Choice {
    case save
    case dontSave
    case cancel
  }

  /// What a close asks about one file: its unsaved changes, then, if Save meets them, a file
  /// changed on disk since it was opened or a save that failed (which only reports why).
  enum Question: Equatable {
    case unsaved
    case changedOnDisk
    case saveFailed(String)
  }

  /// Shows `question` about the file `name` and answers it. The app's is `ask`; a test's answers
  /// at once.
  typealias Asker = @MainActor (_ name: String, _ question: Question) async -> Choice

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
    let shown = open + stores.flatMap(\.allHeldTabs)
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
    ask: Asker = { await FileCloseGuard.ask($0, $1) }
  ) async -> Bool {
    var forgotten: [FileDocuments.Key] = []
    for document in unsaved {
      // A save already running (⌘S, then a close) may settle the question.
      await document.saveSettled()
      guard document.isDirty else { continue }
      let name = (document.key.path as NSString).lastPathComponent
      switch await ask(name, .unsaved) {
      case .cancel:
        return false
      case .dontSave:
        forgotten.append(document.key)
      case .save:
        guard await save(document, named: name, ask: ask) else { return false }
      }
    }
    for key in forgotten { documents.discard(key) }
    return true
  }

  /// Saves `document` for a close, and says whether it is saved. The close asks about a file
  /// changed on disk itself, since the tab that would ask may not be on screen, and says why a
  /// save failed; the buffer stays dirty, with its tabs' banner, when it isn't saved.
  private static func save(_ document: FileDocument, named name: String, ask: Asker) async
    -> Bool
  {
    document.isClosing = true
    defer { document.isClosing = false }
    await document.save()?.value
    while let disk = document.conflict {
      guard await ask(name, .changedOnDisk) == .save else {
        document.dismissConflict()
        return false
      }
      await document.save(overwriting: disk)?.value
    }
    if let failure = document.saveFailure {
      _ = await ask(name, .saveFailed(failure.message))
    }
    return !document.isDirty
  }

  /// The question, as a sheet on `window`, else the key window (an app-modal alert when there is
  /// none). For unsaved changes Save is the default button and Cancel answers Escape; for a file
  /// changed on disk Cancel is the default, as on a file tab.
  static func ask(_ name: String, _ question: Question, in window: NSWindow? = nil) async
    -> Choice
  {
    let alert = NSAlert()
    switch question {
    case .unsaved:
      alert.messageText = "Do you want to save the changes you made to “\(name)”?"
      alert.informativeText = "Your changes will be lost if you don't save them."
      alert.addButton(withTitle: "Save")
      alert.addButton(withTitle: "Cancel")
      let dontSave = alert.addButton(withTitle: "Don't Save")
      dontSave.keyEquivalent = "d"
      dontSave.keyEquivalentModifierMask = [.command]
    case .changedOnDisk:
      alert.messageText = "“\(name)” changed on disk since you opened it."
      alert.informativeText = "Overwrite it with your changes, or cancel and keep editing."
      let overwrite = alert.addButton(withTitle: "Overwrite")
      overwrite.hasDestructiveAction = true
      overwrite.keyEquivalent = ""
      alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
    case .saveFailed(let message):
      alert.messageText = message
      alert.informativeText = "“\(name)” stays open with your changes."
      alert.addButton(withTitle: "OK")
    }
    let response: NSApplication.ModalResponse
    if let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow {
      response = await alert.beginSheetModal(for: window)
    } else {
      response = alert.runModal()
    }
    switch (question, response) {
    case (.unsaved, .alertFirstButtonReturn), (.changedOnDisk, .alertFirstButtonReturn):
      return .save
    case (.unsaved, .alertThirdButtonReturn): return .dontSave
    default: return .cancel
    }
  }
}
