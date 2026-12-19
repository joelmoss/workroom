import Foundation
import WorkroomGit
import WorkroomVCS

/// File tree for the inspector's **Files** section: list the selected repo's working tree (honoring
/// VCS ignores), show it as a collapsible tree, and open a file read-only in the main pane. This
/// file is the pure, engine-free core — VCS command construction + output parsing, the flat-list →
/// tree builder, and the tree → visible-rows flattener — all unit-tested without shelling out or a
/// view (`FileTreeTests`). The live data source (`FileTreeModel`) and the SwiftUI panel
/// (`FilesPanel`) build on these.

// MARK: - Content-tab payload

/// The `.file` payload of a content tab: a repo-relative file shown read-only in the main pane.
/// Sibling of `DiffDescriptor` — a value type, so retargeting the preview mutates a copy in place
/// and reassigns it, keeping the tab's id (and thus its strip slot / split position) stable.
struct FileDescriptor: Equatable, Hashable, Sendable {
  /// Repo-relative path (resolved against the workroom directory).
  var path: String
  /// True while this is the target's single preview tab (italic chip, replaced by the next preview);
  /// false once persisted ("Keep Open" / double-click / opened persistently).
  var isPreview: Bool
  /// The folder `path` is relative to when it is not the tab's target's own: a file opened from the
  /// Files tree of a folder a terminal's inspector follows (#809), relative to its repository's
  /// root, or to a plain folder outside one. Nil: the target's.
  var root: String? = nil
  /// A file opened by path (`workroom open`, ⌘-clicking a path in a terminal, #906) that isn't in
  /// its target's working tree, or is inside a `.git/` folder: any file on the target's machine
  /// (ADR 0091). `root` is then the file's folder there, and `path` its name. It is read and saved
  /// on the target's host, never through a followed folder's, and inside `.git/` it can be edited.
  var byPath = false

  /// A file opened by path at `absolutePath`, a path on its target's machine.
  /// The path is taken lexically, never through this Mac's filesystem, since it may be a host's:
  /// `.` and `..` are resolved and repeated slashes dropped.
  static func byPath(_ absolutePath: String) -> FileDescriptor {
    var parts: [Substring] = []
    for part in absolutePath.split(separator: "/", omittingEmptySubsequences: true) {
      switch part {
      case ".": continue
      case "..": _ = parts.popLast()
      default: parts.append(part)
      }
    }
    let name = parts.popLast().map(String.init) ?? ""
    return FileDescriptor(
      path: name, isPreview: false, root: "/" + parts.joined(separator: "/"), byPath: true)
  }

  /// The file's absolute path on its target's machine, for a file opened by path; nil otherwise.
  var absolutePath: String? {
    guard byPath, let root else { return nil }
    return root == "/" ? "/" + path : root + "/" + path
  }

  /// Two descriptors address the *same* file tab when they point at the same file — the identity
  /// used to dedupe (re-select an already-open file) and to retarget the preview. The preview flag is
  /// deliberately excluded, mirroring `DiffDescriptor.sameFile`; the root is not, since one relative
  /// path in two folders is two files.
  func sameFile(as other: FileDescriptor) -> Bool {
    path == other.path && root == other.root && byPath == other.byPath
  }
}

/// Where a file tab's caret goes when it opens (#903): a 1-based line, and a 1-based column on it
/// (nil for its start). With a `length`, that many UTF-16 units from the column are selected
/// (Find in Workroom's match, #904). Each request is its own, so asking for the same line again
/// moves the caret back there. `lineFeedsOnly` counts lines as git does, by line feeds alone, so a
/// CR, U+2028, U+2029 or NEL doesn't start a line; otherwise lines are the editor's.
struct FileReveal: Equatable, Sendable {
  var line: Int
  var column: Int?
  var id = UUID()
  var length: Int? = nil
  var lineFeedsOnly = false
}

extension FileDescriptor: ContentDescriptor {
  func makeTabContent() -> TabContent { .file(self) }
  func matches(_ content: TabContent) -> Bool {
    if case .file(let f) = content { return f.sameFile(as: self) }
    return false
  }
}

// MARK: - Tree model (pure)

/// A node in the repo file tree: a directory (with sorted children) or a file leaf. Built by
/// `FileTreeBuilder`; `children == nil` marks a file leaf (vs. `[]` — an empty directory, which a
/// flat file listing never produces but the type still distinguishes).
struct FileNode: Identifiable, Equatable, Sendable {
  /// The last path component (display name).
  let name: String
  /// The repo-relative path (`"src/app/main.swift"`) — also the stable identity.
  let path: String
  let isDirectory: Bool
  /// Sorted children (directories first, then files; each group alpha, case-insensitive). `nil` for
  /// a file leaf.
  let children: [FileNode]?
  /// Ignored by git (#901): shown dimmed. An ignored DIRECTORY is listed once and never walked, so
  /// its `children` are always `[]`; what it holds is read when the tree opens it
  /// (`FileTreeModel.ignoredFolders`).
  var isIgnored = false
  /// Set on a symbolic link read in an ignored folder (#901): where it leads.
  var link: FileLink? = nil

  var id: String { path }

  /// An ignored folder, whose contents are read only when it is opened.
  var isLazyFolder: Bool { isDirectory && isIgnored }

  /// Whether it opens: anything but a link that leads outside the workroom, or to nothing.
  var opens: Bool { link.map { $0.kind == .inside } ?? true }
}

/// What the tree knows of an ignored folder's contents, read when it opens (#901).
enum IgnoredFolder: Equatable, Sendable {
  /// Being read for the first time: the folder's row shows a spinner.
  case loading
  case loaded([FileNode])
  /// The read failed, and why: shown as a note under the folder.
  case failed(FolderReadFailure)
}

/// Why an ignored folder could not be read (#901), in the words the tree shows. Never the File
/// service's own error text, which names its internals.
enum FolderReadFailure: Equatable, Sendable {
  /// More entries than the File service lists at once.
  case tooMany
  /// The folder is no longer there.
  case gone
  /// The folder is now a file or a link, or leads outside the workroom: it is not opened.
  case refused
  /// Anything of the moment: a timeout, a busy service, a dropped connection to the host.
  case unreadable

  init(_ error: Error) {
    switch error {
    case FileServiceError.listingTruncated: self = .tooMany
    case FileServiceError.notFound: self = .gone
    case FileServiceError.refused: self = .refused
    default: self = .unreadable
    }
  }

  /// Whether the folder will fail the same way until it changes. A re-read that fails this way
  /// replaces what was read before; one that fails for a reason of the moment keeps it.
  var lasts: Bool { self != .unreadable }
}

/// A note under an open ignored folder that shows no entries (#901).
enum FolderNote: Equatable, Sendable {
  case empty
  case failed(FolderReadFailure)

  /// The note's text, where a child's name would be.
  var text: String {
    switch self {
    case .empty: "Empty folder"
    case .failed(.tooMany): "Too many files to list"
    case .failed(.gone): "Folder not found"
    case .failed(.refused): "Can't open this folder"
    case .failed(.unreadable): "Couldn't read this folder"
    }
  }

  /// The note's tooltip, saying why, about `folder`.
  func help(folder: String) -> String {
    switch self {
    case .empty: "\(folder) is empty."
    case .failed(.tooMany): "\(folder) holds more than 20,000 entries, too many to list."
    case .failed(.gone): "\(folder) is no longer there."
    case .failed(.refused):
      "\(folder) is now a file or a link, or leads outside the workroom, so it isn't opened."
    case .failed(.unreadable):
      "Couldn't read \(folder) this time. It's read again when the list refreshes, or when you open "
        + "it again."
    }
  }
}

/// One visible row of the tree: a node plus its indent depth. Produced by flattening the tree
/// against the set of expanded directory paths — the Files panel renders these as an indented list
/// (it lives inside the inspector's own scroll view, so it can't host a `List`/`OutlineGroup`).
struct FileTreeRow: Equatable {
  let node: FileNode
  let depth: Int
  /// Set on a note row under an open ignored folder (`node`) that shows no entries: it is empty,
  /// or could not be read. Nil for a node's own row.
  var note: FolderNote? = nil

  /// Unique among the rows: a note's folder has a row of its own.
  var id: String { note == nil ? node.path : node.path + "\u{0}note" }
}

/// Pure builders for the Files panel: a flat list of repo-relative paths → a sorted `FileNode` tree,
/// and a tree + expansion set → the visible rows. No I/O, no view — unit-tested directly.
enum FileTreeBuilder {
  /// Build the sorted tree from a flat list of repo-relative file paths (as `git ls-files` emits
  /// them). Intermediate directories are synthesised; duplicates collapse; each level is
  /// sorted directories-first then alpha (case-insensitive). Empty / `.`-only components are skipped.
  ///
  /// `ignored` adds the ignored listing's entries (#901), marked `isIgnored`: a file, or a folder
  /// that stays an empty, lazily read directory. A path the main listing names is not ignored, and
  /// an entry inside an ignored folder is dropped (git can name both `a/` and `a/b.log`): the
  /// folder's contents are read when it opens.
  static func build(from relativePaths: [String], ignored: [IgnoredEntry] = []) -> [FileNode] {
    let root = MutableNode(name: "", path: "")
    for raw in relativePaths {
      insert(components(raw), into: root, isLeafDirectory: false, ignored: false)
    }
    // Sorted, so a folder comes before anything git also names inside it.
    for entry in ignored.sorted(by: { $0.path < $1.path }) {
      insert(
        components(entry.path), into: root, isLeafDirectory: entry.isDirectory, ignored: true)
    }
    return root.sortedChildren()
  }

  /// `roots` with an empty folder at each of `folders` the tree doesn't have yet: the folders the
  /// Files tree made (#902), which git lists nothing in until they hold a file. Nothing goes inside
  /// an ignored folder, whose contents are read from disk, or where a file has the folder's name.
  static func adding(folders: Set<String>, to roots: [FileNode]) -> [FileNode] {
    guard !folders.isEmpty else { return roots }
    var roots = roots
    for folder in folders.sorted() {
      roots = adding(components(folder)[...], under: "", to: roots)
    }
    return roots
  }

  private static func adding(
    _ components: ArraySlice<String>, under parent: String, to nodes: [FileNode]
  )
    -> [FileNode]
  {
    guard let name = components.first else { return nodes }
    let path = parent.isEmpty ? name : parent + "/" + name
    let rest = components.dropFirst()
    if let index = nodes.firstIndex(where: { $0.name == name }) {
      let node = nodes[index]
      guard node.isDirectory, !node.isIgnored, !rest.isEmpty else { return nodes }
      var nodes = nodes
      nodes[index] = FileNode(
        name: node.name, path: node.path, isDirectory: true,
        children: adding(rest, under: path, to: node.children ?? []), isIgnored: node.isIgnored,
        link: node.link)
      return nodes
    }
    let folder = FileNode(
      name: name, path: path, isDirectory: true, children: adding(rest, under: path, to: []))
    return sorted(nodes + [folder])
  }

  private static func components(_ raw: String) -> [String] {
    raw.split(separator: "/").map(String.init).filter { $0 != "." && !$0.isEmpty }
  }

  /// Insert one path. An ignored one is only ever a new leaf: whatever the tree already holds at
  /// that path wins, and nothing goes inside an ignored folder.
  private static func insert(
    _ components: [String], into root: MutableNode, isLeafDirectory: Bool, ignored: Bool
  ) {
    guard !components.isEmpty else { return }
    var node = root
    var accumulated = ""
    for (index, component) in components.enumerated() {
      accumulated = accumulated.isEmpty ? component : accumulated + "/" + component
      let isLeaf = index == components.count - 1
      if let existing = node.children[component] {
        // A path already seen as a directory prefix wins over a later "leaf" claim (can't really
        // happen from a flat file list, but keep directories sticky).
        if isLeaf, ignored { return }
        // Nothing is listed inside an ignored folder; its contents are read when it opens.
        if existing.isIgnored { return }
        node = existing
      } else {
        let child = MutableNode(
          name: component, path: accumulated, isFileLeaf: isLeaf && !isLeafDirectory,
          isIgnored: isLeaf && ignored)
        node.children[component] = child
        node = child
      }
    }
  }

  /// Flatten the tree into the rows currently visible, given which directory paths are expanded.
  /// A collapsed directory contributes its own row but none of its descendants. An open ignored
  /// folder shows what `folders` holds for it (#901): its entries once read, a note when it is
  /// empty or could not be read, and nothing while it is first read.
  static func flatten(
    _ roots: [FileNode], expanded: Set<String>, folders: [String: IgnoredFolder] = [:],
    depth: Int = 0
  ) -> [FileTreeRow] {
    var rows: [FileTreeRow] = []
    for node in roots {
      rows.append(FileTreeRow(node: node, depth: depth))
      guard node.isDirectory, expanded.contains(node.path) else { continue }
      guard node.isLazyFolder else {
        if let children = node.children {
          rows.append(
            contentsOf: flatten(children, expanded: expanded, folders: folders, depth: depth + 1))
        }
        continue
      }
      switch folders[node.path] {
      case .loaded(let children) where children.isEmpty:
        rows.append(FileTreeRow(node: node, depth: depth + 1, note: .empty))
      case .loaded(let children):
        rows.append(
          contentsOf: flatten(children, expanded: expanded, folders: folders, depth: depth + 1))
      case .failed(let failure):
        rows.append(FileTreeRow(node: node, depth: depth + 1, note: .failed(failure)))
      case .loading, nil:
        break
      }
    }
    return rows
  }

  /// Mutable scratch node used only while building; converted to the immutable `FileNode` tree.
  private final class MutableNode {
    let name: String
    let path: String
    let isIgnored: Bool
    /// Starts as a file leaf only if created for the last component; gains children → becomes a dir.
    private var isFileLeaf: Bool
    var children: [String: MutableNode] = [:]

    init(name: String, path: String, isFileLeaf: Bool = false, isIgnored: Bool = false) {
      self.name = name
      self.path = path
      self.isFileLeaf = isFileLeaf
      self.isIgnored = isIgnored
    }

    /// A node with children is a directory regardless of how it was first created.
    private var isDirectory: Bool { !children.isEmpty || !isFileLeaf }

    func sortedChildren() -> [FileNode] {
      children.values
        .map { child -> FileNode in
          let dir = child.isDirectory
          return FileNode(
            name: child.name, path: child.path, isDirectory: dir,
            children: dir ? child.sortedChildren() : nil, isIgnored: child.isIgnored)
        }
        .sorted(by: FileTreeBuilder.order)
    }
  }

  /// `nodes` in the tree's order.
  static func sorted(_ nodes: [FileNode]) -> [FileNode] { nodes.sorted(by: order) }

  /// One level of the ignored folder at `folder`, as read on its host, as tree nodes in order: each
  /// ignored, a folder (a link to one inside the workroom too) read when it opens (#901).
  static func ignoredNodes(_ entries: [FileDirectoryEntry], in folder: String) -> [FileNode] {
    sorted(
      entries.map {
        FileNode(
          name: $0.name, path: folder.isEmpty ? $0.name : folder + "/" + $0.name,
          isDirectory: $0.directory, children: $0.directory ? [] : nil, isIgnored: true,
          link: $0.link)
      })
  }

  /// Directories before files; within a group, case-insensitive alphabetical, ties broken by the
  /// exact name so the order is total (stable across runs).
  private static func order(_ a: FileNode, _ b: FileNode) -> Bool {
    if a.isDirectory != b.isDirectory { return a.isDirectory }
    let byName = a.name.localizedCaseInsensitiveCompare(b.name)
    return byName == .orderedSame ? a.name < b.name : byName == .orderedAscending
  }
}

// MARK: - VCS listing (pure)

/// One entry of the ignored listing: a file, or a folder git names once and never walks.
struct IgnoredEntry: Equatable, Sendable {
  let path: String
  let isDirectory: Bool
}

/// Pure command construction + output parsing for the working-tree listing, so the args and the
/// path-cleanup are unit-tested without spawning git.
enum FileListing {
  /// Seconds a listing command may run. `LIST_TIMEOUT` in the daemon's `file.rs` is the same value, so
  /// a slow tree fails the same way on both paths.
  static let timeout: TimeInterval = 10

  /// The executable + args that list the working tree honoring ignore rules: tracked +
  /// untracked-but-not-ignored, NUL-separated (`-z`) so odd filenames survive. `--others` would run a
  /// repository-configured `core.fsmonitor` command; see `GitCommand.hardening`.
  static let command: (executable: String, args: [String]) = (
    "git",
    GitCommand.hardening + [
      "ls-files", "--cached", "--others", "--exclude-standard", "-z",
    ]
  )

  /// The tracked files deleted from the working tree, which `command`'s `--cached` still names
  /// until the deletion is committed (#902). `deleted_listing_command` in the daemon's `file.rs` is
  /// the same command.
  static let deletedCommand: (executable: String, args: [String]) = (
    "git", GitCommand.hardening + ["ls-files", "--deleted", "-z"]
  )

  /// `listed`, NUL-separated, without the paths `deleted` (the same) names.
  /// The paths as git wrote them, as the daemon keeps them, so both paths answer the same text.
  static func without(deleted: String, in listed: String) -> String {
    let gone = Set(deleted.split(separator: "\0", omittingEmptySubsequences: true))
    guard !gone.isEmpty else { return listed }
    return listed.split(separator: "\0", omittingEmptySubsequences: true)
      .filter { !gone.contains($0) }.map { $0 + "\0" }.joined()
  }

  /// The ignored listing (#901): ignored files, and each ignored folder ONCE with a trailing `/`,
  /// never walked (`--directory`), so a big `node_modules` costs one entry. Not
  /// `--no-empty-directory`, which also drops real ignored files inside an untracked folder.
  /// `ignored_listing_command` in the daemon's `file.rs` is the same command.
  static let ignoredCommand: (executable: String, args: [String]) = (
    "git",
    GitCommand.hardening + [
      "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z",
    ]
  )

  /// Parse the ignored listing's stdout: a trailing `/` marks a folder.
  static func parseIgnored(_ stdout: String) -> [IgnoredEntry] {
    parse(stdout).compactMap { raw in
      let isDirectory = raw.hasSuffix("/")
      let path = isDirectory ? String(raw.dropLast()) : raw
      guard !path.isEmpty, !isVCSStore(path) else { return nil }
      return IgnoredEntry(path: path, isDirectory: isDirectory)
    }
  }

  /// Whether `path` is in a version-control store: Jujutsu's `.jj`, which ignores everything in
  /// it with its own `.gitignore` so git names it, or a `.git`. Neither is the user's files, and
  /// the watch never looks at them.
  private static func isVCSStore(_ path: String) -> Bool {
    path.split(separator: "/").contains { $0 == ".jj" || $0 == ".git" }
  }

  /// Parse a listing command's stdout into clean repo-relative paths. git output is NUL-separated
  /// (never split on newlines — a filename may legitimately contain spaces or a newline, which is
  /// exactly why `-z` is used). Empties and a leading `./` are dropped.
  static func parse(_ stdout: String) -> [String] {
    stdout.split(separator: "\0", omittingEmptySubsequences: true)
      .map(String.init)
      .filter { !$0.isEmpty }
      .map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 }
  }
}
