import AppKit

/// Asks before a close, quit or delete drops unsaved changes (#896, #898). One dirty buffer gets
/// the single-file question (Save, Don't Save or Cancel); two or more get one unsaved changes sheet
/// that lists them all (Save All, Discard or Cancel). A delete never offers to save. A buffer that
/// another tab, split or window still shows closes nothing, so it isn't asked about.
@MainActor
enum FileCloseGuard {
  /// What the person chose. On the sheet `save` is Save All and `dontSave` is Discard; to
  /// `changedOnDisk`, `save` is Overwrite.
  enum Choice {
    case save
    case dontSave
    case cancel
  }

  /// Why the question is asked, which sets its words and buttons.
  enum Purpose: Equatable {
    /// Closing tabs or a window, or a delete that keeps the files (a config-only project delete).
    case close
    /// Closing a workroom (its chip's Close): the sheet stands in for its "Close ‘x’?" confirm,
    /// even for one file. Its associated value is the workroom's name.
    case closeWorkroom(String)
    case quit
    /// Deleting a workroom, or a project with its workrooms: the files go, so there is no Save.
    case delete(project: Bool)
    /// Moving a file or folder to the Bin from the Files tree (#902): the Bin takes the file as it
    /// is on disk, so there is no Save.
    case moveToBin

    var offersSave: Bool {
      switch self {
      case .delete, .moveToBin: false
      default: true
      }
    }

    /// Whether one file gets the sheet too: closing a workroom, whose sheet is its confirm.
    var alwaysSheet: Bool {
      if case .closeWorkroom = self { return true }
      return false
    }
  }

  /// The workroom a file is in, as the sheet's group header names it.
  struct Group: Hashable {
    let title: String
    /// A remote workroom's host: its kind ("exe.dev") and the glyph its rows show.
    var host: String?
    var hostGlyph: String?
    /// Which workroom it is, so two that share a title stay two groups. Not shown.
    var target: TerminalTarget.ID?
  }

  /// One dirty buffer, as the sheet lists it.
  struct Row: Equatable, Identifiable {
    let key: FileDocuments.Key
    var group: Group?
    /// Why the last Save All left it unsaved.
    var reason: String?
    /// A delete leaves its file on disk (a project's root checkout when only its workrooms go),
    /// so Save All saves it.
    var survives = false

    var id: FileDocuments.Key { key }
    var name: String { (key.path as NSString).lastPathComponent }
    /// Its path relative to the workroom.
    var relativePath: String { key.path }
  }

  /// What a close asks: about one file's unsaved changes, about several in one sheet, about a file
  /// changed on disk since it was opened (when Save meets one), or why a save failed.
  enum Question: Equatable {
    case unsaved(name: String, purpose: Purpose)
    case sheet(purpose: Purpose, rows: [Row], grouped: Bool)
    case changedOnDisk(name: String)
    case saveFailed(name: String, message: String)
  }

  /// Shows `question` and answers it. The app's is `ask`; a test's answers at once.
  typealias Asker = @MainActor (_ question: Question) async -> Choice

  /// A dirty buffer a flow would drop, and the workroom it is in.
  struct Entry {
    let document: FileDocument
    var group: Group?
    /// A delete leaves its file on disk (`Row.survives`).
    var survives = false

    @MainActor var key: FileDocuments.Key { document.key }
  }

  // MARK: What would be dropped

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
  ) -> [Entry] {
    let closingIDs = Set(closing.map(\.tab.id))
    var keys: [FileDocuments.Key] = []
    var groups: [FileDocuments.Key: Group] = [:]
    for (tab, target) in closing {
      guard let key = key(of: tab, in: target) else { continue }
      if documents.isDirty(key), !keys.contains(key) {
        keys.append(key)
        groups[key] = group(of: target)
      }
    }
    guard !keys.isEmpty else { return [] }
    let shown = open + stores.flatMap(\.allHeldTabs)
    let stillShown = Set(
      shown.filter { !closingIDs.contains($0.tab.id) }.compactMap { key(of: $0.tab, in: $0.target) }
    )
    return keys.filter { !stillShown.contains($0) }.compactMap { key in
      documents.existing(key).map { Entry(document: $0, group: groups[key]) }
    }
  }

  /// Every buffer with unsaved changes, as a quit drops them, each in the workroom a tab of
  /// `tabs` shows it in, else under its folder's name.
  static func everyUnsaved(
    tabs: [(tab: TerminalTab, target: TerminalTarget)] = WindowRegistry.shared.allStores
      .flatMap(\.allHeldTabs),
    documents: FileDocuments = .shared
  ) -> [Entry] {
    var groups: [FileDocuments.Key: Group] = [:]
    for (tab, target) in tabs {
      guard let key = key(of: tab, in: target), groups[key] == nil else { continue }
      groups[key] = group(of: target)
    }
    return documents.dirty.map { document in
      Entry(
        document: document,
        group: groups[document.key]
          ?? Group(title: (document.key.directory as NSString).lastPathComponent))
    }
    .sorted { ($0.group?.title ?? "", $0.key.path) < ($1.group?.title ?? "", $1.key.path) }
  }

  /// The tabs of `targets` held by any of `stores`, with the target each is in.
  static func tabs(
    of targets: Set<TerminalTarget.ID>, in stores: [AppStore] = WindowRegistry.shared.allStores
  ) -> [(tab: TerminalTab, target: TerminalTarget)] {
    stores.flatMap(\.allHeldTabs).filter { targets.contains($0.target.id) }
  }

  static func group(of target: TerminalTarget) -> Group {
    let remote = target.isRemoteWorkroom
    // A workroom under its project's name, since two projects can each have a `main`.
    var title = target.title
    if case .workroom(let project, _) = target.id {
      title = "\((project as NSString).lastPathComponent) / \(target.title)"
    }
    return Group(
      title: title, host: remote ? (target.hostKind ?? "Remote host") : nil,
      hostGlyph: remote ? target.workroomGlyph : nil, target: target.id)
  }

  private static func key(of tab: TerminalTab, in target: TerminalTarget) -> FileDocuments.Key? {
    guard case .file(let descriptor) = tab.content else { return nil }
    return FileDocuments.Key(file: descriptor, in: target)
  }

  // MARK: Asking

  /// Asks about `unsaved` for `purpose` and says whether the flow goes ahead, forgetting the
  /// changes of each Don't Save or Discard once it does. A flow that can still refuse after the
  /// question (a delete) uses `decide` and discards itself.
  static func resolve(
    _ unsaved: [Entry], for purpose: Purpose = .close, grouped: Bool = false,
    documents: FileDocuments = .shared, ask: Asker = { await FileCloseGuard.ask($0) }
  ) async -> Bool {
    guard let discarding = await decide(unsaved, for: purpose, grouped: grouped, ask: ask) else {
      return false
    }
    for key in discarding { documents.discard(key) }
    return true
  }

  /// Asks about `unsaved` for `purpose`: nil when the person cancels, else the buffers whose
  /// changes they chose to drop, for the caller to discard (`FileDocuments.discard`) once the flow
  /// is certain. Save saves first, and goes ahead only once every save is confirmed.
  ///
  /// One file gets the single-file question, unless `purpose` always shows the sheet; two or more
  /// get the sheet. After a Save All that left any file unsaved (a failure, or Cancel to a file
  /// changed on disk), the sheet comes back listing only those, each with why.
  static func decide(
    _ unsaved: [Entry], for purpose: Purpose, grouped: Bool = false,
    ask: Asker = { await FileCloseGuard.ask($0) }
  ) async -> [FileDocuments.Key]? {
    let discarding = await choose(unsaved, for: purpose, grouped: grouped, ask: ask)
    // Auto save leaves the dropped changes alone until the caller discards them (#931).
    for entry in unsaved where discarding?.contains(entry.key) == true {
      entry.document.isDiscardChosen = true
    }
    return discarding
  }

  /// `decide`'s questions and saves.
  private static func choose(
    _ unsaved: [Entry], for purpose: Purpose, grouped: Bool, ask: Asker
  ) async -> [FileDocuments.Key]? {
    var remaining: [Entry] = []
    for entry in unsaved {
      // A save already running (⌘S, then a close) may settle the question.
      await entry.document.saveSettled()
      if entry.document.isDirty { remaining.append(entry) }
    }
    guard !remaining.isEmpty else { return [] }
    // A delete that leaves every one of these files on disk asks as a close does.
    let purpose = purpose.offersSave || remaining.contains { !$0.survives } ? purpose : .close
    var reasons: [FileDocuments.Key: String] = [:]
    // On Focus Change auto save (#931): a close saves, as leaving the tab would, rather than ask.
    // A file changed or deleted on disk is asked about, as auto save leaves it alone.
    if purpose == .close {
      let saving = remaining.map(\.document).filter(\.autoSavesOnClose)
      if !saving.isEmpty {
        reasons = await autoSave(saving)
        remaining = remaining.filter(\.document.isDirty)
        guard !remaining.isEmpty else { return [] }
      }
    }
    // A sheet takes the keyboard, which would auto save a file before its Don't Save.
    let asked = remaining.map(\.document)
    for document in asked { document.isClosing = true }
    defer { for document in asked { document.isClosing = false } }
    if remaining.count == 1, !purpose.alwaysSheet {
      let document = remaining[0].document
      let name = (document.key.path as NSString).lastPathComponent
      switch await ask(.unsaved(name: name, purpose: purpose)) {
      case .cancel: return nil
      case .dontSave: return [document.key]
      case .save:
        guard purpose.offersSave else { return nil }
        return await save(document, named: name, ask: ask) ? [] : nil
      }
    }
    while true {
      let rows = remaining.map {
        Row(
          key: $0.key, group: $0.group,
          reason: reasons[$0.key] ?? diskReason($0.document), survives: $0.survives)
      }
      switch await ask(.sheet(purpose: purpose, rows: rows, grouped: grouped)) {
      case .cancel: return nil
      case .dontSave: return remaining.map(\.key)
      case .save:
        // A delete saves only the files it leaves on disk; the rest go with it.
        let saving = purpose.offersSave ? remaining : remaining.filter(\.survives)
        guard !saving.isEmpty else { return nil }
        reasons = await saveAll(saving.map(\.document), ask: ask)
        let unsaved = saving.filter(\.document.isDirty)
        let goes = purpose.offersSave ? [] : remaining.filter { !$0.survives }
        if unsaved.isEmpty { return goes.map(\.key) }
        // Ask again about the files still unsaved, with the files the delete takes.
        remaining = unsaved + goes
      }
    }
  }

  /// A close's saves under On Focus Change (#931), as auto save makes them: they ask nothing and
  /// create nothing, so a file found changed or deleted on disk as it saves is asked about with
  /// the rest, its tabs' bar saying which. Gives why each one left unsaved failed.
  private static func autoSave(_ documents: [FileDocument]) async -> [FileDocuments.Key: String] {
    var reasons: [FileDocuments.Key: String] = [:]
    for document in documents {
      await document.save()?.value
      // A change the watch hadn't seen yet: its bar, and the question's row, say so.
      if document.conflict != nil { await document.checkDisk() }
      if let failure = document.saveFailure { reasons[document.key] = failure.message }
    }
    return reasons
  }

  /// A row's reason before any save (#897): its file changed or went on disk. Save All asks
  /// Overwrite for a changed file unless Keep Mine was chosen, and creates a deleted one again.
  static func diskReason(_ document: FileDocument) -> String? {
    switch document.disk {
    case .changed: "Changed on disk"
    case .deleted: "Deleted on disk"
    case .inStep: nil
    }
  }

  /// Saves `documents` in order, for a close or the commit sheet's Save All, and says why each one
  /// left unsaved is: a failed save, or a file changed on disk that the person chose not to
  /// overwrite. It goes on past a failure, so every file that can be saved is.
  static func saveAll(_ documents: [FileDocument], ask: Asker) async -> [FileDocuments.Key: String]
  {
    var reasons: [FileDocuments.Key: String] = [:]
    for document in documents {
      await document.saveSettled()
      guard document.isDirty else { continue }
      let name = (document.key.path as NSString).lastPathComponent
      if let reason = await saveForClose(document, named: name, ask: ask) {
        reasons[document.key] = reason
      }
    }
    return reasons
  }

  /// Saves `document` for a close, and says whether it is saved. The close asks about a file
  /// changed on disk itself, since the tab that would ask may not be on screen, and says why a
  /// save failed; the buffer stays dirty, with its tabs' banner, when it isn't saved.
  private static func save(_ document: FileDocument, named name: String, ask: Asker) async
    -> Bool
  {
    let reason = await saveForClose(document, named: name, ask: ask)
    if let failure = document.saveFailure, reason == failure.message {
      _ = await ask(.saveFailed(name: name, message: failure.message))
    }
    return reason == nil
  }

  /// Saves `document`, asking Overwrite or Cancel when the file changed on disk, and gives why it
  /// is still dirty, or nil once it is saved.
  private static func saveForClose(_ document: FileDocument, named name: String, ask: Asker)
    async -> String?
  {
    // Inside `decide`, which holds the flag for its questions.
    let wasClosing = document.isClosing
    document.isClosing = true
    defer { document.isClosing = wasClosing }
    await document.save()?.value
    // Deleted before the watch said so: the save found no file, so it creates it, as Save All
    // does for a file known to be deleted (#897 review).
    if document.disk == .deleted, document.isDirty, document.saveFailure == nil {
      await document.save()?.value
    }
    while let disk = document.conflict {
      guard await ask(.changedOnDisk(name: name)) == .save else {
        document.dismissConflict()
        return "Not saved: it changed on disk"
      }
      await document.save(overwriting: disk)?.value
    }
    if let failure = document.saveFailure { return failure.message }
    if !document.isEditable { return "Couldn't save: the file is read-only" }
    return document.isDirty ? "Changed again while saving" : nil
  }

  // MARK: The app's questions

  /// The question, as a sheet on `window`, else the key window (an app-modal alert when there is
  /// none).
  static func ask(_ question: Question, in window: NSWindow? = nil) async -> Choice {
    let alert = UnsavedChangesAlert.make(question)
    let response: NSApplication.ModalResponse
    if let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow {
      response = await alert.alert.beginSheetModal(for: window)
    } else {
      response = alert.alert.runModal()
    }
    return alert.choice(for: response)
  }
}
