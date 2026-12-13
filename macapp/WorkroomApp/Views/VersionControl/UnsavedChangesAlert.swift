import AppKit
import DesignSystem
import SwiftUI

/// The alert a `FileCloseGuard.Question` shows (#896, #898): the single-file question, the unsaved
/// changes sheet with its list of files, a file changed on disk, or a failed save.
///
/// It is an `NSAlert`, as a sheet on the window or app-modal with none, so it keys as a Mac
/// document alert does: Return is the default button (Save, Save All, or Cancel on a delete),
/// Escape is Cancel and ⌘D is Don't Save or Discard. VoiceOver reads its title, its count and,
/// on the sheet, each row.
@MainActor
struct UnsavedChangesAlert {
  let alert: NSAlert
  /// What each button answers, in the order they were added.
  private let choices: [FileCloseGuard.Choice]

  func choice(for response: NSApplication.ModalResponse) -> FileCloseGuard.Choice {
    let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    return choices.indices.contains(index) ? choices[index] : .cancel
  }

  /// The sheet's list scrolls past this many rows.
  static let visibleRows = 8

  static func make(_ question: FileCloseGuard.Question) -> UnsavedChangesAlert {
    let alert = NSAlert()
    var choices: [FileCloseGuard.Choice] = []
    func add(_ title: String, _ choice: FileCloseGuard.Choice) -> NSButton {
      choices.append(choice)
      return alert.addButton(withTitle: title)
    }
    switch question {
    case .unsaved(let name, let purpose):
      if purpose.offersSave {
        alert.messageText = "Do you want to save the changes you made to “\(name)”?"
        alert.informativeText = "Your changes will be lost if you don't save them."
        _ = add("Save", .save)
        _ = add("Cancel", .cancel)
        discardKey(add("Don't Save", .dontSave))
      } else {
        alert.messageText = "Discard the changes you made to “\(name)”?"
        alert.informativeText = deleteDetail(purpose, count: 1)
        addDeleteButtons(add)
      }
    case .sheet(let purpose, let rows, let grouped):
      let count = rows.count == 1 ? "1 file has" : "\(rows.count) files have"
      switch purpose {
      case .closeWorkroom(let name):
        alert.messageText = "Close ‘\(name)’?"
        alert.informativeText =
          "This closes all of the workroom's tabs and stops anything running in them. "
          + "\(count) unsaved changes."
        _ = add("Save All & Close", .save)
        _ = add("Cancel", .cancel)
        discardKey(add("Discard & Close", .dontSave))
      case .close, .quit:
        alert.messageText =
          purpose == .quit
          ? "Save your changes before quitting?" : "Save your changes before closing?"
        alert.informativeText =
          "\(count) unsaved changes. They will be lost if you don't save them."
        _ = add("Save All", .save)
        _ = add("Cancel", .cancel)
        discardKey(add("Discard", .dontSave))
      case .delete where rows.contains(where: \.survives):
        // Only its workrooms go: the root checkout's files stay on disk, so they can be saved.
        alert.messageText = "Save your changes before deleting?"
        alert.informativeText =
          "\(count) unsaved changes. Save All saves the files in the project's main checkout, "
          + "which stays on disk. The workrooms' files go with them, so their changes can't be "
          + "saved."
        _ = add("Cancel", .cancel)
        _ = add("Save All", .save)
        let discard = add("Discard", .dontSave)
        discard.hasDestructiveAction = true
        discardKey(discard)
      case .delete, .moveToBin:
        alert.messageText = "Discard unsaved changes?"
        alert.informativeText = "\(count) unsaved changes. " + deleteDetail(purpose, count: 2)
        addDeleteButtons(add)
      }
      let list = UnsavedChangesList(rows: rows, grouped: grouped)
      // The theme's tokens don't cross into a hosting view on their own.
      let host = NSHostingView(rootView: list.themeTokensRoot())
      host.frame = NSRect(origin: .zero, size: list.size)
      host.setAccessibilityIdentifier("unsaved.list")
      alert.accessoryView = host
      alert.window.setAccessibilityIdentifier("unsaved.sheet")
    case .changedOnDisk(let name):
      alert.messageText = "“\(name)” changed on disk since you opened it."
      alert.informativeText = "Overwrite it with your changes, or cancel and keep editing."
      let overwrite = add("Overwrite", .save)
      overwrite.hasDestructiveAction = true
      overwrite.keyEquivalent = ""
      add("Cancel", .cancel).keyEquivalent = "\r"
    case .saveFailed(let name, let message):
      alert.messageText = message
      alert.informativeText = "“\(name)” stays open with your changes."
      _ = add("OK", .cancel)
    }
    return UnsavedChangesAlert(alert: alert, choices: choices)
  }

  /// ⌘D answers Don't Save or Discard, as in every Mac document alert.
  private static func discardKey(_ button: NSButton) {
    button.keyEquivalent = "d"
    button.keyEquivalentModifierMask = [.command]
  }

  /// A delete's buttons: Cancel is the default, and Discard is destructive, on ⌘D.
  private static func addDeleteButtons(
    _ add: (String, FileCloseGuard.Choice) -> NSButton
  ) {
    _ = add("Cancel", .cancel)
    let discard = add("Discard", .dontSave)
    discard.hasDestructiveAction = true
    discardKey(discard)
  }

  private static func deleteDetail(_ purpose: FileCloseGuard.Purpose, count: Int) -> String {
    if purpose == .moveToBin {
      return count == 1
        ? "The file goes to the Bin as it is on disk, without your changes."
        : "The files go to the Bin as they are on disk, without your changes."
    }
    let what = purpose == .delete(project: true) ? "project" : "workroom"
    return count == 1
      ? "The file is in the \(what) you are deleting, so its changes can't be saved."
      : "The files are in the \(what) you are deleting, so their changes can't be saved."
  }
}

/// The unsaved changes sheet's files: each with its file icon, its name and its path in the
/// workroom, dimmed, and why a Save All left it unsaved. A quit's and a project delete's are
/// grouped under their workrooms, a remote one with its host. Scrolls past `visibleRows`.
struct UnsavedChangesList: View {
  let rows: [FileCloseGuard.Row]
  let grouped: Bool
  @Environment(\.themeTokens) private var tokens

  static let width: CGFloat = 320
  private static let rowHeight: CGFloat = 22
  private static let reasonHeight: CGFloat = 14
  private static let headerHeight: CGFloat = 24

  private var sections: [(group: FileCloseGuard.Group?, rows: [FileCloseGuard.Row])] {
    guard grouped else { return [(nil, rows)] }
    var order: [FileCloseGuard.Group?] = []
    var byGroup: [FileCloseGuard.Group?: [FileCloseGuard.Row]] = [:]
    for row in rows {
      if byGroup[row.group] == nil { order.append(row.group) }
      byGroup[row.group, default: []].append(row)
    }
    return order.map { ($0, byGroup[$0] ?? []) }
  }

  /// Its whole height, up to `visibleRows` rows' worth: the rest scrolls.
  var size: CGSize {
    let content = sections.reduce(CGFloat(0)) { total, section in
      total + (section.group == nil ? 0 : Self.headerHeight)
        + section.rows.reduce(0) { $0 + Self.height(of: $1) }
    }
    let cap = CGFloat(UnsavedChangesAlert.visibleRows) * Self.rowHeight + Self.headerHeight
    return CGSize(width: Self.width, height: min(content, cap) + 2 * Spacing.xs)
  }

  private static func height(of row: FileCloseGuard.Row) -> CGFloat {
    rowHeight + (row.reason == nil ? 0 : reasonHeight)
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
          if let group = section.group { header(group) }
          ForEach(section.rows) { row in rowView(row) }
        }
      }
      .padding(.vertical, Spacing.xs)
    }
    .frame(width: Self.width, height: size.height)
    .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
    .clipShape(RoundedRectangle(cornerRadius: Radius.s))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(rows.count == 1 ? "1 unsaved file" : "\(rows.count) unsaved files")
  }

  private func header(_ group: FileCloseGuard.Group) -> some View {
    HStack(spacing: Spacing.xs) {
      Text(group.title).font(.caption.weight(.semibold)).lineLimit(1)
      if let host = group.host {
        HStack(spacing: Spacing.xxs) {
          if let glyph = group.hostGlyph { Image(systemName: glyph) }
          Text(host)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.secondary.opacity(0.15)))
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, Spacing.s)
    .frame(height: Self.headerHeight, alignment: .bottom)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isHeader)
    .accessibilityLabel(group.host.map { "\(group.title), on \($0)" } ?? group.title)
  }

  private func rowView(_ row: FileCloseGuard.Row) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: Spacing.xs) {
        Image(systemName: "doc")
          .font(.system(size: 10))
          .foregroundStyle(.secondary)
          .frame(width: 14)
        Text(row.name).lineLimit(1)
        Text(row.relativePath)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.head)
        Spacer(minLength: 0)
      }
      .frame(height: Self.rowHeight)
      if let reason = row.reason {
        Text(reason)
          .font(.caption)
          .foregroundStyle(tokens.failure)
          .lineLimit(1)
          .truncationMode(.tail)
          .padding(.leading, 14 + Spacing.xs)
          .frame(height: Self.reasonHeight, alignment: .top)
      }
    }
    .font(.callout)
    .padding(.horizontal, Spacing.s)
    .help(row.reason.map { "\(row.relativePath)\n\($0)" } ?? row.relativePath)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      [row.name, row.relativePath, row.reason].compactMap { $0 }.joined(separator: ", ")
    )
    .accessibilityIdentifier("unsaved.row.\(row.relativePath)")
  }
}
