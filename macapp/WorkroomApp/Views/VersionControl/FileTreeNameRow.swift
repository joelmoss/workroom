import DesignSystem
import SwiftUI

/// The Files tree's name row (#902): a New File or New Folder row at the top of its folder, or a
/// renamed item's row, its name editable in place. Laid out as a tree row, with the field where the
/// name is. Return commits and Escape cancels, as in Finder. Losing the keyboard commits a name
/// that was typed and cancels an empty one. Rename selects the name without its extension. A
/// name the operation refused stays, with why under it; while the operation runs, the row is
/// greyed with a spinner.
struct FileTreeNameRow: View {
  @ObservedObject var field: FileTreeNameField
  let depth: Int
  let isFolder: Bool
  /// Renaming, not making a new item: what the field's label and placeholder say.
  let isRename: Bool
  let committing: Bool
  let commit: () -> Void
  let cancel: () -> Void

  @FocusState private var focused: Bool
  @State private var selection: TextSelection?
  /// Whether the field has had the keys yet: only losing them after that commits.
  @State private var hadFocus = false
  @Environment(\.themeTokens) private var tokens

  private var placeholder: String {
    isRename ? "Name" : (isFolder ? "Folder name" : "File name")
  }

  private var label: String {
    isRename ? "New name" : (isFolder ? "New folder name" : "New file name")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 4) {
        Color.clear.frame(width: CGFloat(depth) * 13, height: 1)
        ZStack {
          if committing {
            ProgressView().controlSize(.mini).scaleEffect(0.7)
          }
        }
        .frame(width: 10, height: 10)
        Image(systemName: isFolder ? "folder" : "doc")
          .font(.system(size: 11))
          .foregroundStyle(isFolder ? tokens.accent : tokens.fgMuted)
          .frame(width: 15, alignment: .center)
        TextField(placeholder, text: $field.name, selection: $selection)
          .textFieldStyle(.plain)
          .font(.callout)
          .focused($focused)
          .disabled(committing)
          .onSubmit(commit)
          .onExitCommand(perform: cancel)
          .padding(.horizontal, 3)
          .background(
            RoundedRectangle(cornerRadius: 3)
              .strokeBorder(field.error == nil ? tokens.accent : tokens.failure, lineWidth: 1)
          )
          .help(
            isRename
              ? "Type a new name, then press Return. Escape keeps the old name."
              : "Type a name, then press Return. A name like “src/app.rb” makes the folders too."
          )
          .accessibilityLabel(label)
          .accessibilityHint(field.error ?? "")
          .accessibilityIdentifier("files.nameField")
      }
      if let error = field.error {
        HStack(spacing: 4) {
          Color.clear.frame(width: CGFloat(depth) * 13 + 33, height: 1)
          Text(error)
            .font(.caption)
            .foregroundStyle(tokens.failure)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("files.nameError")
        }
      }
    }
    .padding(.vertical, 2).padding(.horizontal, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .opacity(committing ? 0.6 : 1)
    .onAppear { requestFocus() }
    .onChange(of: field.focusRequest) { requestFocus() }
    .onChange(of: field.error) { _, error in
      // Said as it appears: the field keeps the keyboard, so VoiceOver wouldn't read it otherwise.
      if let error { AccessibilityNotification.Announcement(error).post() }
    }
    .onChange(of: focused) { _, isFocused in
      if isFocused {
        hadFocus = true
      } else if hadFocus, !committing {
        let typed = !field.name.trimmingCharacters(in: .whitespaces).isEmpty
        if typed, field.error == nil { commit() } else { cancel() }
      }
    }
  }

  /// Puts the keyboard in the field, with a renamed item's name selected up to its extension.
  private func requestFocus() {
    DispatchQueue.main.async {
      focused = true
      let name = field.name
      guard isRename, !name.isEmpty else { return }
      let base = Self.baseNameEnd(name, isFolder: isFolder)
      selection = TextSelection(range: name.startIndex..<base)
    }
  }

  /// Where a name's base ends: before its last extension, as Finder selects it to rename. A
  /// folder, a dotfile (`.env`) or a name with no extension is selected whole.
  nonisolated static func baseNameEnd(_ name: String, isFolder: Bool) -> String.Index {
    guard !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex else {
      return name.endIndex
    }
    return dot
  }
}
