import DesignSystem
import SwiftUI
import WorkroomVCS

/// The bar across the top of a file tab whose save failed (#896): why, with Retry and a close
/// button. Every tab of the buffer shows it, until a save succeeds or it is closed.
struct FileSaveFailureBar: View {
  let failure: FileSaveFailure
  let isSaving: Bool
  let onRetry: () -> Void
  let onClose: () -> Void
  @Environment(\.themeTokens) private var tokens

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(tokens.warning)
        .accessibilityHidden(true)
      Text(failure.message)
        .font(.callout)
        .lineLimit(2)
        .truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
      Button("Retry", action: onRetry)
        .controlSize(.small)
        .disabled(isSaving)
        .help("Try saving the file again")
        .accessibilityIdentifier("file.saveFailure.retry")
      Button(action: onClose) {
        Image(systemName: "xmark")
          .font(.system(size: 9, weight: .semibold))
          .frame(width: 16, height: 16)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .help("Close")
      .accessibilityLabel("Close")
      .accessibilityIdentifier("file.saveFailure.close")
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(tokens.warning.opacity(0.12))
    .overlay(alignment: .bottom) { Divider() }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("file.saveFailure")
  }
}

/// The bar across the top of every tab of a buffer whose file another program changed or deleted
/// while it had unsaved changes, or deleted while it was open (#897). No close button and no
/// default button: it stays until the user chooses, and a choice in one tab settles every tab.
struct FileDiskBar: View {
  enum Kind: Equatable {
    /// Changed on disk; `isText` is false for a file that is now binary or too large, which can be
    /// neither compared nor reloaded: reloading would leave no text for Undo to bring back.
    case changed(isText: Bool)
    case deleted
  }

  let kind: Kind
  let isSaving: Bool
  /// Whether VoiceOver hears it appear: the focused tab's bar.
  let announces: Bool
  let onCompare: () -> Void
  let onKeepMine: () -> Void
  let onReload: () -> Void
  let onSave: () -> Void
  let onCloseTab: () -> Void
  @Environment(\.themeTokens) private var tokens

  static let changedTitle = "Changed on disk."
  static let changedDetail = "Another program changed this file since you edited it."
  static let deletedTitle = "Deleted on disk."
  static let deletedDetail = "Save to create it again."

  private var title: String { kind == .deleted ? Self.deletedTitle : Self.changedTitle }
  private var detail: String { kind == .deleted ? Self.deletedDetail : Self.changedDetail }
  /// What VoiceOver says as the bar appears.
  var announcement: String { "\(title) \(detail)" }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: kind == .deleted ? "trash" : "exclamationmark.triangle.fill")
        .foregroundStyle(tokens.warning)
        .accessibilityHidden(true)
      (Text(title).fontWeight(.semibold) + Text(" ") + Text(detail))
        .font(.callout)
        .lineLimit(2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("file.disk.message")
      switch kind {
      case .changed(let isText):
        Button("Compare", action: onCompare)
          .disabled(!isText)
          .help(
            isText
              ? "Show the file on disk beside your unsaved changes"
              : "The file on disk is no longer text Workroom can show"
          )
          .accessibilityIdentifier("file.disk.compare")
        Button("Keep Mine", action: onKeepMine)
          .help("Keep your changes; the next save replaces the file on disk")
          .accessibilityIdentifier("file.disk.keepMine")
        Button("Reload", action: onReload)
          .disabled(!isText || isSaving)
          .help(
            isText
              ? "Replace your changes with the file on disk. Undo brings them back."
              : "The file on disk is no longer text Workroom can show, "
                + "so reloading would lose your changes"
          )
          .accessibilityIdentifier("file.disk.reload")
      case .deleted:
        Button("Save", action: onSave)
          .disabled(isSaving)
          .help("Create the file again with this text")
          .accessibilityIdentifier("file.disk.save")
        Button("Close Tab", action: onCloseTab)
          .help("Close this tab")
          .accessibilityIdentifier("file.disk.closeTab")
      }
    }
    .controlSize(.small)
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(tokens.warning.opacity(0.12))
    .overlay(alignment: .bottom) { Divider() }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier(kind == .deleted ? "file.disk.deleted" : "file.disk.changed")
    .onAppear { announce() }
    .onChange(of: kind) { _, _ in announce() }
  }

  /// Said once, by the focused tab of the buffer, not by each of its tabs.
  private func announce() {
    guard announces else { return }
    AccessibilityNotification.Announcement(announcement).post()
  }
}

/// The note across the top of a file tab that opened read-only because its file isn't UTF-8
/// (#896). It can't be closed: it says why typing does nothing.
struct FileNotUTF8Bar: View {
  @Environment(\.themeTokens) private var tokens

  static let text = "This file isn't UTF-8, so it opens read-only."

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "lock.fill")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text(Self.text)
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(tokens.fgMuted.opacity(0.08))
    .overlay(alignment: .bottom) { Divider() }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("file.notUTF8")
  }
}

extension FileReadOnlyReason {
  /// The read-only lock's tooltip: why Workroom won't write the file.
  var help: String {
    switch self {
    case .filePermission: "Read-only: you don't have permission to write this file"
    case .folderPermission: "Read-only: the file's folder isn't writable"
    case .gitDirectory: "Read-only: the file is inside .git"
    case .outsideWorkroom: "Read-only: the file is a link to a file outside the workroom"
    case .notUTF8: "Read-only: the file isn't UTF-8"
    case .hostTooOld: "Read-only: the host's Workroom is too old to save files"
    }
  }
}
