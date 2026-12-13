import AppKit
import DesignSystem
import SwiftUI

/// The question a Files tree Delete asks on a host, which has no Bin (#902, Q6 and Q18): one
/// alert, which also lists the files whose unsaved changes the delete drops. Cancel is the default
/// button, so Return never deletes; Delete is destructive.
@MainActor
enum FileDeleteAlert {
  static func make(_ question: FileDeleteQuestion) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText =
      question.isFolder
      ? "Delete “\(question.name)” and everything in it?" : "Delete “\(question.name)”?"
    var detail = "This can't be undone."
    if !question.unsaved.isEmpty {
      detail +=
        question.unsaved.count == 1
        ? " The unsaved changes in this file will be lost too:"
        : " The unsaved changes in these \(question.unsaved.count) files will be lost too:"
      let list = UnsavedChangesList(rows: question.unsaved, grouped: false)
      let host = NSHostingView(rootView: list.themeTokensRoot())
      host.frame = NSRect(origin: .zero, size: list.size)
      host.setAccessibilityIdentifier("files.delete.unsaved")
      alert.accessoryView = host
    }
    alert.informativeText = detail
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
    let delete = alert.addButton(withTitle: "Delete")
    delete.hasDestructiveAction = true
    delete.keyEquivalent = ""
    alert.window.setAccessibilityIdentifier("files.delete.alert")
    return alert
  }

  /// Asks, as a sheet on the key window: true for Delete.
  static func ask(_ question: FileDeleteQuestion) async -> Bool {
    let alert = make(question)
    let response: NSApplication.ModalResponse
    if let window = NSApp.keyWindow ?? NSApp.mainWindow {
      response = await alert.beginSheetModal(for: window)
    } else {
      response = alert.runModal()
    }
    return response == .alertSecondButtonReturn
  }
}
