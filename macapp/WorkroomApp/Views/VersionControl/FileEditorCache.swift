import AppKit
import SyntaxHighlighting

/// Recently hidden file tabs. Only the detached editor survives a switch: no view in a window,
/// document attachment, shared undo stack, SwiftUI coordinator or active highlighting.
@MainActor
final class FileEditorCache {
  private struct Entry {
    let tab: UUID
    weak var document: FileDocument?
    let revision: Int
    let grammar: GrammarID?
    let theme: Int
    let container: FileTextContainerView
  }

  // Bound both storage and line indexes. A file full of newlines is small but has many lines.
  private let maxUnits = 8_000_000
  private let maxLines = 250_000
  private var parked: [Entry] = []
  private var mounted: [UUID: ObjectIdentifier] = [:]

  func take(
    _ tab: UUID, for document: FileDocument, theme: Int, owner: FileTextView.Coordinator
  ) -> FileTextContainerView? {
    mounted[tab] = ObjectIdentifier(owner)
    guard let index = parked.firstIndex(where: { $0.tab == tab }) else { return nil }
    let entry = parked.remove(at: index)
    guard entry.document === document, entry.revision == document.revision,
      entry.grammar == document.grammar, entry.theme == theme, document.status == .ready
    else { return nil }
    // The last highlighter may have stopped mid-query, or a parse finished while hidden.
    // Keep the existing colours through typing until a replacement parse is ready.
    if document.syntax != nil {
      entry.container.textView.layoutManager.colourTable.invalidateColours()
    }
    return entry.container
  }

  func park(_ tab: UUID, owner: FileTextView.Coordinator) {
    // A window hand-off may mount the new view before the old one leaves. A closed tab has
    // already forgotten its owner. Neither should accept a late return.
    guard mounted[tab] == ObjectIdentifier(owner) else { return }
    mounted[tab] = nil
    guard let document = owner.document, document.status == .ready,
      let container = owner.container, !container.textView.hasMarkedText()
    else { return }
    let entry = Entry(
      tab: tab, document: document, revision: document.revision, grammar: document.grammar,
      theme: owner.themeGeneration, container: container)
    guard container.textView.documentRange.length <= maxUnits,
      container.textView.layoutManager.lineCount <= maxLines
    else { return }
    parked.removeAll { $0.document == nil }
    parked.append(entry)
    while parked.count > 4
      || parked.reduce(0, { $0 + $1.container.textView.documentRange.length }) > maxUnits
      || parked.reduce(0, { $0 + $1.container.textView.layoutManager.lineCount }) > maxLines
    {
      parked.removeFirst()
    }
  }

  func remove(_ tab: UUID) {
    mounted[tab] = nil
    parked.removeAll { $0.tab == tab }
  }
}
