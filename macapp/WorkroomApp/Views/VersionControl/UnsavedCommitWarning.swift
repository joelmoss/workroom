import DesignSystem
import SwiftUI
import WorkroomVCS

/// The commit sheet's warning of files with unsaved changes (#898): a commit records what is on
/// disk, so their edits would be left out. It lists every dirty buffer in the working copy, not
/// only files in the change list, with Save All. It blocks nothing: Commit stays on. Once every
/// file saves it goes away and the change list refreshes, so the saved files can be included; a
/// file that didn't save stays listed with why.
struct UnsavedCommitWarning: View {
  let documents: [FileDocument]
  /// Runs once a Save All ends, to refresh the change list.
  let onSaved: () -> Void

  @Environment(\.themeTokens) private var tokens
  @State private var saving = false
  @State private var reasons: [FileDocuments.Key: String] = [:]

  private static let visibleRows = 4
  private static let rowHeight: CGFloat = 18

  var body: some View {
    Notice {
      Text(
        documents.count == 1
          ? "1 file has unsaved changes" : "\(documents.count) files have unsaved changes"
      )
      .font(FontRole.noticeTitle)
      .accessibilityIdentifier("commit.unsaved.title")
      Text("A commit records what is on disk, so these edits are left out until you save them.")
        .font(FontRole.noticeBody).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(documents, id: \.key) { row($0) }
        }
      }
      .frame(maxHeight: CGFloat(Self.visibleRows) * Self.rowHeight + rowsExtra)
    } accessory: {
      HStack {
        Spacer(minLength: 0)
        if saving { ProgressView().controlSize(.small) }
        Button("Save All") { saveAll() }
          .disabled(saving)
          .help("Save every file listed")
          .accessibilityIdentifier("commit.unsaved.saveAll")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("commit.unsaved")
  }

  /// Room for the reasons under rows, so a failure doesn't push a row out of sight.
  private var rowsExtra: CGFloat {
    CGFloat(documents.prefix(Self.visibleRows).filter { reasons[$0.key] != nil }.count) * 14
  }

  private func row(_ document: FileDocument) -> some View {
    let path = document.key.path
    let reason = reasons[document.key]
    return VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: Spacing.xs) {
        Image(systemName: "doc").font(.system(size: 9)).foregroundStyle(.secondary)
        Text((path as NSString).lastPathComponent).lineLimit(1)
        Text(path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
      }
      .font(.caption)
      .frame(height: Self.rowHeight)
      if let reason {
        Text(reason).font(.caption2).foregroundStyle(tokens.failure).lineLimit(1)
      }
    }
    .help(reason.map { "\(path)\n\($0)" } ?? path)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel([path, reason].compactMap { $0 }.joined(separator: ", "))
    .accessibilityIdentifier("commit.unsaved.row.\(path)")
  }

  private func saveAll() {
    saving = true
    let documents = documents
    Task { @MainActor in
      reasons = await FileCloseGuard.saveAll(documents) { await FileCloseGuard.ask($0) }
      saving = false
      onSaved()
    }
  }
}
