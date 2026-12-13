import Combine
import Foundation

/// What the Files tree's operations (#902) are doing in one window's tree: the New File, New
/// Folder or Rename row it shows, and the rows whose operation is under way. The panel observes it;
/// the name typed in the row is `field`'s, which only the row observes, so a keystroke redraws the
/// row and not the tree.
@MainActor
final class FileTreeEditing: ObservableObject {
  enum Kind: Equatable {
    case file
    case folder
  }

  /// The name row the tree shows.
  enum Draft: Equatable {
    /// An empty row at the top of `folder`'s children (tree-relative, "" for the top).
    case new(folder: String, kind: Kind)
    /// The row of the item at `path`, its name editable in place.
    case rename(path: String, isFolder: Bool)

    /// The folder the name is taken in.
    var folder: String {
      switch self {
      case .new(let folder, _): folder
      case .rename(let path, _): (path as NSString).deletingLastPathComponent
      }
    }
  }

  @Published private(set) var draft: Draft?
  /// The draft is being committed: its row stays, greyed with a spinner, until the operation ends.
  @Published private(set) var committing = false
  /// Rows whose Duplicate or Delete is under way, by tree-relative path: each shows a spinner and
  /// offers nothing more until it ends.
  @Published private(set) var busy: Set<String> = []
  /// Why the tree offers no operations, when it knows: its host's Workroom is too old. Nil when
  /// they are offered.
  @Published var unavailableReason: String?
  /// The name row's text and error.
  let field = FileTreeNameField()

  /// Starts `draft`, unless one is being committed: its reply would end the new one, or show its
  /// error under it. New File, New Folder and Rename are offered again once it ends.
  func begin(_ draft: Draft, name: String = "") {
    guard !committing else { return }
    self.draft = draft
    committing = false
    field.start(name)
  }

  func cancel() {
    guard !committing else { return }
    draft = nil
    field.start("")
  }

  /// The draft's operation starts: the row stays until `finish`.
  func startCommit() {
    committing = true
    field.error = nil
  }

  /// The draft's operation ended: the row goes on success, and stays with `error` shown on a name
  /// the user can fix.
  func finish(error: String?) {
    committing = false
    if let error {
      field.fail(error)
    } else {
      draft = nil
      field.start("")
    }
  }

  func setBusy(_ path: String, _ busy: Bool) {
    if busy { self.busy.insert(path) } else { self.busy.remove(path) }
  }

  /// Whether the item at `path`, or a folder it is in, has an operation under way.
  func isBusy(_ path: String) -> Bool {
    busy.contains { FileDocuments.path(path, isAtOrUnder: $0) }
  }

  /// The tree shows another folder: nothing in progress there is shown here any more.
  /// Bumped by each `reset()`: an operation that started before one finds the tree it changed
  /// is no longer shown, and leaves the tree shown now alone.
  private(set) var session = 0

  /// What the tree says of anything inside `.git`, which Workroom never changes.
  nonisolated static let gitProblem = "Workroom doesn't change anything inside .git."

  func reset() {
    session &+= 1
    draft = nil
    committing = false
    busy = []
    unavailableReason = nil
    field.start("")
  }

  // MARK: Names

  /// Why `name` can't name a new item, or a renamed one when `allowsFolders` is false; nil when it
  /// can. A new item's name may hold slashes, which make the folders on its way.
  nonisolated static func problem(with name: String, allowsFolders: Bool) -> String? {
    if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a name." }
    if name.contains("\0") { return "A name can't contain a null character." }
    if !allowsFolders, name.contains("/") {
      return "A name can't contain “/”. Moving to another folder isn't supported."
    }
    let parts = name.split(separator: "/", omittingEmptySubsequences: true)
    if parts.isEmpty { return "Enter a name." }
    if parts.contains(where: { $0 == "." || $0 == ".." }) {
      return "“.” and “..” can't be used as names."
    }
    if parts.contains(where: { $0.caseInsensitiveCompare(".git") == .orderedSame }) {
      return gitProblem
    }
    if parts.contains(where: { $0.utf8.count > 255 }) { return "That name is too long." }
    return nil
  }

  /// `name` in `folder`, tree-relative, with empty components dropped.
  nonisolated static func path(_ name: String, in folder: String) -> String {
    let trimmed = name.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    return folder.isEmpty ? trimmed : folder + "/" + trimmed
  }
}

/// The name row's text, its error, and the requests to put the keyboard in it.
@MainActor
final class FileTreeNameField: ObservableObject {
  @Published var name = "" {
    didSet { if name != oldValue, error != nil { error = nil } }
  }
  /// Why the name can't be used, shown under the field. Cleared as the name changes.
  @Published var error: String?
  /// Bumped to put the keyboard in the field: when a draft begins, and after an error.
  @Published private(set) var focusRequest = 0

  func start(_ name: String) {
    self.name = name
    error = nil
    focusRequest &+= 1
  }

  func fail(_ error: String) {
    self.error = error
    focusRequest &+= 1
  }
}
