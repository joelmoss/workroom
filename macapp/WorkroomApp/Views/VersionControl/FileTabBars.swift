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
