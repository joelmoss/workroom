import AppKit
import DesignSystem
import SwiftUI

/// The inspector's **Files** section body: the selected repo's working tree as a collapsible,
/// indented list (it lives inside the inspector's own scroll view, so it flattens the tree to rows
/// itself rather than hosting a `List`/`OutlineGroup`). A single click on a file opens it read-only
/// in the main pane (preview), a quick second click persists it, and ⌘-click opens it in the
/// external editor — mirroring the Changes panel. Directory rows toggle expansion.
///
/// For a folder a terminal's inspector follows (#809) the tree is rooted at that folder, and a
/// breadcrumb pinned above it (`FilesBreadcrumbBar`) walks from its repository's root, or `~`, down
/// to it. The pane hosts this body in fill mode, so the list scrolls under the breadcrumb.
struct FilesPanel: View {
  @EnvironmentObject var store: AppStore
  @ObservedObject var model: FileTreeModel
  /// The tree's New File, New Folder, Rename, Duplicate and Delete (#902): its name row and busy
  /// rows.
  @ObservedObject private var editing: FileTreeEditing
  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The tree has the keyboard: arrows move the selection, Return opens, ⌘⌫ deletes (#902).
  @FocusState private var treeFocused: Bool
  /// The row VoiceOver is on, moved to the item an operation made or renamed (#902, Q15).
  @AccessibilityFocusState private var accessibilityRow: String?

  init(model: FileTreeModel) {
    self.model = model
    editing = model.editing
  }

  var body: some View {
    let breadcrumb = store.filesBreadcrumb
    VStack(spacing: 0) {
      if let breadcrumb {
        FilesBreadcrumbBar(breadcrumb: breadcrumb) { store.browseFiles(toSegment: $0) }
      }
      content(followed: breadcrumb != nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    // Fill the pane (hosted in fill mode) so the list's own `ScrollView` has a bounded height.
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    // Point the tree at the inspector's subject (nothing once all its tabs close → the tree
    // clears), only while Files is the active activity-bar section. Re-runs on either change, and
    // for a followed folder on every folder change and breadcrumb browse; `activate` no-ops when
    // already on a local path, so re-selecting the same target is instant; a remote tree has no
    // watcher, so it is listed again. While Files isn't shown (another section, or the inspector
    // hidden, which unmounts this) the tree stops watching, and it catches up once on its return.
    .task(id: activationKey) {
      guard store.activeInspectorSection == .files else { return model.pause() }
      store.activateFileTree()
      model.resume()
    }
    .onDisappear { model.pause() }
    // Whether the tree's host can do its operations, for the items it disables (#902).
    .task(id: model.operationLocation) { await store.checkFileTreeOperations() }
    .onChange(of: model.focusedAfterReveal) { _, path in
      guard let path else { return }
      model.focusedAfterReveal = nil
      treeFocused = true
      accessibilityRow = path
    }
  }

  /// The section's loader: while the tree lists, and once a followed folder's repository has been
  /// pending a moment.
  private var listingIndicator: some View {
    HStack(spacing: 6) {
      ProgressView().controlSize(.small)
      Text("Listing files…").font(.callout).foregroundStyle(.secondary)
    }
    .padding(.vertical, 6).padding(.horizontal, 8)
    .help("Listing files")
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Listing files")
  }

  @ViewBuilder private func content(followed: Bool) -> some View {
    Group {
      if case .followed(let followed) = store.inspectorSubject, followed.repositoryPending {
        // The folder's repository is still resolving, which decides how it lists: wait rather
        // than list it twice. Blank at first, so a fast answer never flashes a loader, then the
        // section's own loader.
        if store.followedFolderLoaderShown {
          listingIndicator.accessibilityIdentifier(pendingRepositoryLoaderID)
        } else {
          EmptyView()
        }
      } else if store.inspectorSubject == .nothing {
        // No active workspace (nothing selected, or the selected workroom has no open tabs) — empty
        // out to match the detail pane's "No terminal" state rather than list a stale workroom.
        InlineMessage("No open terminal", systemImage: "folder")
      } else {
        switch model.state {
        case .idle:
          InlineMessage(
            followed ? "No open terminal" : "No workroom selected", systemImage: "folder")
        case .loading:
          listingIndicator
        case .failed(let message, let retryable):
          VStack(alignment: .leading, spacing: 0) {
            InlineMessage(message, systemImage: "exclamationmark.triangle")
            if retryable {
              Button("Try Again") { model.retry() }
                .controlSize(.small)
                .help("List the files again")
                .accessibilityIdentifier("files.tryAgain")
                .padding(.horizontal, Spacing.m)
            }
          }
        case .unavailable:
          // A followed folder lists with or without a repository, so for one this means the
          // folder is gone or unreadable.
          InlineMessage(
            followed ? "Folder unavailable" : "Not a repository",
            systemImage: "folder.badge.questionmark")
        case .loaded:
          if model.roots.isEmpty, editing.draft == nil {
            InlineMessage(followed ? "Empty folder" : "No files", systemImage: "folder")
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
              .contentShape(Rectangle())
              .contextMenu { emptySpaceMenu }
          } else {
            let rows = model.rows
            ScrollViewReader { proxy in
              ScrollView {
                fileList(rows)
                  .focusable()
                  .focused($treeFocused)
                  .focusEffectDisabled()
                  .onKeyPress(phases: .down) { press in
                    handleKey(press, rows: rows, proxy: proxy) ? .handled : .ignored
                  }
                  .background { if treeFocused { deleteKey(rows) } }
                // Empty space below the rows: New File and New Folder at the tree's top.
                Color.clear
                  .frame(maxWidth: .infinity, minHeight: 60)
                  .contentShape(Rectangle())
                  .contextMenu { emptySpaceMenu }
                  .accessibilityHidden(true)
              }
              .inspectorScrollMemory(
                key: store.inspectorMemoryKey(for: .files), in: store.inspectorScrollMemory
              )
              // Reveal in Files (#906): to the revealed row once it shows, which may be a read
              // or a listing after the reveal.
              .task(id: revealScroll(in: rows)) {
                guard let scroll = revealScroll(in: rows) else { return }
                // After the scroll memory's own restore, which runs a yield after the view
                // shows a tree, so the restore doesn't undo it.
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                  proxy.scrollTo(scroll.path, anchor: .center)
                }
                model.didScrollToReveal(scroll)
              }
              // A name row starts where it may be scrolled away (the top of a long tree, the first
              // child of a folder far above): it is brought into view, so the list builds it and
              // it takes the keyboard.
              .onChange(of: editing.draft) { _, draft in
                guard let draft else { return }
                let (target, anchor) = Self.nameRowScroll(draft, shownFolder: model.shownFolder)
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                  proxy.scrollTo(target, anchor: anchor)
                }
              }
            }
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var activationKey: FilesActivation { store.filesActivationKey }

  /// The revealed row to scroll to, once it is among the rows the list renders.
  private func revealScroll(in rows: [FileTreeRow]) -> FileTreeModel.RevealScroll? {
    guard let scroll = model.revealScroll else { return nil }
    let rendered = rows.prefix(FileTreeModel.renderCap)
    return rendered.contains { $0.note == nil && $0.node.path == scroll.path } ? scroll : nil
  }

  /// `LazyVStack`, not `VStack`: rows are fixed-height (single-line, truncated — no soft-wrap, unlike
  /// `DiffViewer`'s lines, where lazy would cache a wrong estimate for a not-yet-materialized wrapping
  /// row — see that type's doc for when lazy is wrong), and this already lives inside the inspector's
  /// own `ScrollView` (see the type doc), which is what makes a `LazyVStack` here lazy at all instead
  /// of behaving like `VStack` with no viewport to bound against.
  private func fileList(_ rows: [FileTreeRow]) -> some View {
    // Once per list, not per row: resolving the target can stat its directory. A followed folder
    // is always this Mac's.
    let canOpenInEditor =
      store.filesFileRoot != nil || store.inspectorTarget?.isMissing == false
    let capped = Array(rows.prefix(FileTreeModel.renderCap))
    let selected = model.selectedPath
    let draft = editing.draft
    let operations = FileTreeRowOperations.Values(
      deletesToBin: store.fileTreeDeletesToBin, unavailableReason: editing.unavailableReason,
      naming: editing.committing)
    return LazyVStack(alignment: .leading, spacing: 0) {
      // A new item in the tree's top folder: its row comes first.
      if case .new(let folder, let kind) = draft, folder == model.shownFolder {
        nameRow(depth: 0, isFolder: kind == .folder, isRename: false)
          .id(Self.topNameRowID)
      }
      ForEach(capped, id: \.id) { row in
        if let note = row.note {
          FileTreeNoteRow(note: note, depth: row.depth, folder: row.node.path)
        } else if case .rename(let path, let isFolder) = draft, path == row.node.path {
          nameRow(depth: row.depth, isFolder: isFolder, isRename: true)
        } else {
          let path = row.node.path
          FileTreeRowView(
            row: row, isExpanded: model.expanded.contains(path),
            isReading: row.node.isLazyFolder && model.isReadingFolder(path),
            isSelected: path == selected, hasKeyboard: treeFocused,
            onToggle: {
              select(path)
              model.toggle(row.node)
            },
            onOpenPreview: {
              select(path)
              store.openFilePreview(path: path)
            },
            onOpenPersistent: {
              select(path)
              store.openFilePersistent(path: path)
            },
            onOpenInEditor: {
              select(path)
              store.openFileInEditor(path: path)
            },
            canOpenInEditor: canOpenInEditor,
            isBusy: editing.isBusy(path),
            operations: rowOperations(for: row.node, values: operations)
          )
          .equatable()
          .accessibilityFocused($accessibilityRow, equals: path)
          // A new item in this folder: its row is the folder's first child.
          if case .new(let folder, let kind) = draft, folder == path, row.node.isDirectory {
            nameRow(depth: row.depth + 1, isFolder: kind == .folder, isRename: false)
          }
        }
      }
      if rows.count > capped.count {
        Text("+\(rows.count - capped.count) more — narrow the tree or open in your editor.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.vertical, 4).padding(.horizontal, 8)
      }
    }
    .padding(.vertical, 2)
  }

  // MARK: Operations (#902)

  /// The id of a new item's name row at the tree's top: no listed row has it, as no path is empty.
  static let topNameRowID = ""

  /// Where the list scrolls when `draft` starts: its name row at the tree's top, the folder whose
  /// first child it is, or the row it renames.
  nonisolated static func nameRowScroll(_ draft: FileTreeEditing.Draft, shownFolder: String)
    -> (id: String, anchor: UnitPoint)
  {
    switch draft {
    case .new(let folder, _) where folder == shownFolder: (topNameRowID, .top)
    case .new(let folder, _): (folder, .center)
    case .rename(let path, _): (path, .center)
    }
  }

  /// A click selects the row and gives the tree the keyboard.
  private func select(_ path: String) {
    model.userSelected(path)
    treeFocused = true
  }

  private func nameRow(depth: Int, isFolder: Bool, isRename: Bool) -> some View {
    FileTreeNameRow(
      field: editing.field, depth: depth, isFolder: isFolder, isRename: isRename,
      committing: editing.committing,
      commit: { store.commitFileTreeDraft() },
      cancel: {
        editing.cancel()
        treeFocused = true
      })
  }

  /// What a row's menu offers, and what each item does to the row's item.
  private func rowOperations(for node: FileNode, values: FileTreeRowOperations.Values)
    -> FileTreeRowOperations
  {
    // New File and New Folder make the item in a folder's own row, else beside the file.
    let folder = node.isDirectory ? node.path : (node.path as NSString).deletingLastPathComponent
    return FileTreeRowOperations(
      values: values,
      newFile: { store.beginNewFileTreeItem(.file, in: folder) },
      newFolder: { store.beginNewFileTreeItem(.folder, in: folder) },
      rename: { store.beginRenameInFileTree(node) },
      duplicate: { store.duplicateInFileTree(node) },
      delete: { store.deleteInFileTree(node) })
  }

  /// The menu of the tree's empty space: a new item at its top.
  @ViewBuilder private var emptySpaceMenu: some View {
    let reason =
      editing.unavailableReason ?? (editing.committing ? FileTreeRowOperations.namingProblem : nil)
    let top = model.shownFolder
    Button {
      store.beginNewFileTreeItem(.file, in: top)
    } label: {
      Label("New File", systemImage: "doc.badge.plus")
    }
    .disabled(reason != nil)
    .help(reason ?? "Make a new file here")
    .accessibilityIdentifier("files.menu.newFile")
    Button {
      store.beginNewFileTreeItem(.folder, in: top)
    } label: {
      Label("New Folder", systemImage: "folder.badge.plus")
    }
    .disabled(reason != nil)
    .help(reason ?? "Make a new folder here")
    .accessibilityIdentifier("files.menu.newFolder")
  }

  /// ⌘⌫ while the tree has the keyboard: a key equivalent, which reaches the window's buttons and
  /// menus, never `onKeyPress`. Shown only while the tree is focused, so a terminal or a file tab
  /// keeps its own ⌘⌫.
  private func deleteKey(_ rows: [FileTreeRow]) -> some View {
    Button("Delete Selected Item") {
      guard editing.draft == nil, editing.unavailableReason == nil,
        let path = model.selectedPath,
        let node = rows.first(where: { $0.note == nil && $0.node.path == path })?.node,
        FileTreeRowOperations.canChange(node), !editing.isBusy(path)
      else { return NSSound.beep() }
      store.deleteInFileTree(node)
    }
    .keyboardShortcut(.delete, modifiers: .command)
    .frame(width: 0, height: 0)
    .opacity(0)
    .accessibilityHidden(true)
  }

  /// The tree's keys while it has the keyboard: ↑ and ↓ move the selection, → opens a folder and
  /// ← closes it (or goes to its folder), Return opens the selected file or folder (⌘⌫ is
  /// `deleteKey`). Not shortcuts in the registry: they act only on the tree with the keyboard, as
  /// Finder's do on its list (#902).
  private func handleKey(_ press: KeyPress, rows: [FileTreeRow], proxy: ScrollViewProxy) -> Bool {
    guard editing.draft == nil else { return false }
    let items = rows.filter { $0.note == nil }
    let index = model.selectedPath.flatMap { path in items.firstIndex { $0.node.path == path } }
    func move(to row: FileTreeRow) {
      model.userSelected(row.node.path)
      proxy.scrollTo(row.id)
    }
    // An arrow's press carries the function and numeric pad flags: only ⌘, ⌥, ⌃ and ⇧ count.
    let plain = press.modifiers.isDisjoint(with: [.command, .option, .control, .shift])
    switch press.key {
    case .downArrow where plain:
      guard let next = index.map({ $0 + 1 }) ?? (items.isEmpty ? nil : 0), next < items.count
      else { return true }
      move(to: items[next])
      return true
    case .upArrow where plain:
      guard let index, index > 0 else { return true }
      move(to: items[index - 1])
      return true
    case .rightArrow where plain:
      guard let index, items[index].node.isDirectory, items[index].node.opens else { return true }
      if !model.expanded.contains(items[index].node.path) { model.toggle(items[index].node) }
      return true
    case .leftArrow where plain:
      guard let index else { return true }
      let node = items[index].node
      if node.isDirectory, model.expanded.contains(node.path) {
        model.toggle(node)
      } else {
        let parent = (node.path as NSString).deletingLastPathComponent
        if let row = items.first(where: { $0.node.path == parent }) { move(to: row) }
      }
      return true
    case .return where plain:
      guard let index, items[index].node.opens else { return true }
      let node = items[index].node
      if node.isDirectory { model.toggle(node) } else { store.openFilePersistent(path: node.path) }
      return true
    default:
      return false
    }
  }
}

/// The Files tree's operations on one row (#902): what its menu offers, and the store's actions
/// for its item, as plain closures so the row observes nothing.
struct FileTreeRowOperations {
  /// What decides the menu: the same for every row of a tree at one moment.
  struct Values: Equatable {
    /// This Mac's files go to the Bin; a host's are deleted for good.
    var deletesToBin: Bool
    /// Why nothing is offered: the host's Workroom is too old.
    var unavailableReason: String?
    /// A new or changed name is being saved: no other name row starts until it is
    /// (`FileTreeEditing.begin`).
    var naming = false
  }

  static let namingProblem = "Wait for the name being saved."

  let values: Values
  let newFile: () -> Void
  let newFolder: () -> Void
  let rename: () -> Void
  let duplicate: () -> Void
  let delete: () -> Void

  /// Whether Workroom changes the item at all: never inside `.git`.
  nonisolated static func canChange(_ node: FileNode) -> Bool {
    !node.path.split(separator: "/").contains {
      $0.caseInsensitiveCompare(".git") == .orderedSame
    }
  }

  /// Why New File and New Folder are off on `node`'s row, or nil when they're on: a link to a
  /// folder, through which Workroom makes nothing.
  nonisolated static func newItemProblem(_ node: FileNode) -> String? {
    guard node.isDirectory, node.link != nil else { return nil }
    return "“\(node.name)” is a link to a folder. New files and folders aren't made through links."
  }

  static let gitProblem = FileTreeEditing.gitProblem
}

/// One row of the Files tree: an indented directory (with a disclosure chevron) or file. Its own
/// view so hover + the click-timing state stay per-row.
///
/// Deliberately `internal`, not `private` (same reason `HistoryRow`/`ChangedFileRow` are): this WAS a
/// WORKROOM-2B eager-stack-plus-per-row-observation candidate (`FilesPanelInvalidationTests` proved it
/// — an unrelated `AppStore` publish rebuilt all 200 visible rows), fixed the same way those two were:
/// no `@EnvironmentObject`/`@ObservedObject` here at all. `FilesPanel` hoists `isExpanded` out of
/// `FileTreeModel` and passes plain closures for the store-dependent actions, so this row observes
/// NOTHING and `.equatable()` at the call site actually has something to gate on.
struct FileTreeRowView: View, Equatable {
  let row: FileTreeRow
  let isExpanded: Bool
  /// An ignored folder being read for the first time: a spinner stands in for its chevron.
  let isReading: Bool
  /// The row Reveal in Files selected (#906).
  var isSelected = false
  /// The tree has the keyboard: a selected row wears the accent (`InspectorRowHighlight`).
  var hasKeyboard = false
  let onToggle: () -> Void
  let onOpenPreview: () -> Void
  let onOpenPersistent: () -> Void
  let onOpenInEditor: () -> Void
  /// False for a target whose files aren't on this Mac, such as a remote workroom's.
  let canOpenInEditor: Bool
  /// A Duplicate or Delete of the item, or of a folder it is in, is under way (#902): a spinner
  /// stands in for its chevron, and its menu offers nothing more.
  var isBusy = false
  /// New File, New Folder, Rename, Duplicate and Delete (#902); nil offers none.
  var operations: FileTreeRowOperations?
  @State private var hovering = false
  @Environment(\.themeTokens) private var tokens

  private var node: FileNode { row.node }

  /// The closures are excluded (same reasoning as `HistoryRow.open`): `FilesPanel` builds them from
  /// `[store, row.node]`, so two rows differing only in closure identity are behaviourally identical.
  nonisolated static func == (lhs: FileTreeRowView, rhs: FileTreeRowView) -> Bool {
    lhs.row == rhs.row && lhs.isExpanded == rhs.isExpanded && lhs.isReading == rhs.isReading
      && lhs.isSelected == rhs.isSelected && lhs.hasKeyboard == rhs.hasKeyboard
      && lhs.canOpenInEditor == rhs.canOpenInEditor
      && lhs.isBusy == rhs.isBusy && lhs.operations?.values == rhs.operations?.values
  }

  /// Ignored by git (#901): the name and icon take the theme's tertiary text colour, as an editor
  /// shows ignored files, and stay readable.
  private var isIgnored: Bool { node.isIgnored }

  private var highlight: InspectorRowHighlight {
    InspectorRowHighlight(selected: isSelected, hasKeyboard: hasKeyboard, hovering: hovering)
  }

  private var iconColor: Color {
    highlight.foreground(tokens) ?? Self.iconColor(for: node, tokens: tokens)
  }

  /// The row's icon colour: the theme's tertiary text colour for an ignored entry, else the accent
  /// for a folder and secondary text for a file.
  nonisolated static func iconColor(for node: FileNode, tokens: ThemeTokens) -> Color {
    if node.isIgnored { return tokens.fgDim }
    return node.isDirectory ? tokens.accent : tokens.fgMuted
  }

  /// The name's colour: tertiary text for an ignored entry, nil (the primary style) otherwise.
  nonisolated static func nameColor(for node: FileNode, tokens: ThemeTokens) -> Color? {
    node.isIgnored ? tokens.fgDim : nil
  }

  private var tooltip: String { Self.tooltip(for: node) }

  /// The row's tooltip: what a click does, and for an ignored entry or a link, what it is (#901).
  nonisolated static func tooltip(for node: FileNode) -> String {
    if let link = node.link {
      switch link.kind {
      case .inside:
        let what = "a link to \(link.target), ignored by git"
        return node.isDirectory ? "\(node.path) — \(what)" : "Open \(node.path) — \(what)"
      case .outside:
        return "\(node.path) is a link to \(link.target), outside the workroom, so it doesn't open."
      case .broken:
        return "\(node.path) is a link to \(link.target), which doesn't exist, so it doesn't open."
      }
    }
    switch (node.isDirectory, node.isIgnored) {
    case (true, true): return "\(node.path) — ignored by git"
    case (true, false): return node.path
    case (false, true): return "Open \(node.path) — ignored by git"
    case (false, false): return "Open \(node.path)"
    }
  }

  /// The row's icon: a link that doesn't open is a link; anything else is a folder or a file, with
  /// a link's arrow badge drawn over it (`showsLinkBadge`).
  nonisolated static func iconName(for node: FileNode) -> String {
    if !node.opens { return "link" }
    return node.isDirectory ? "folder" : "doc"
  }

  /// A link that opens wears an arrow on its icon, as Finder marks an alias.
  nonisolated static func showsLinkBadge(for node: FileNode) -> Bool {
    node.link != nil && node.opens
  }

  private var accessibilityText: String {
    let ignored = isIgnored ? ", ignored" : ""
    let link = node.link == nil ? "" : ", link"
    if !node.opens { return "\(node.name)\(link)\(ignored), doesn't open" }
    return node.isDirectory
      ? "\(node.name), folder\(link)\(ignored), \(isExpanded ? "expanded" : "collapsed")"
      : "\(node.name), file\(link)\(ignored), open"
  }

  /// The row's icon. A link that opens wears an arrow in a gap cut from the icon's corner, as
  /// Finder marks an alias, so the two outlines never cross (#901).
  @ViewBuilder private var icon: some View {
    let glyph = Image(systemName: Self.iconName(for: node))
      .font(.system(size: 11))
      .foregroundStyle(iconColor)
      .frame(width: 15, alignment: .center)
    if Self.showsLinkBadge(for: node) {
      glyph
        .mask {
          Rectangle()
            .overlay(alignment: .bottomTrailing) {
              Circle().frame(width: 9, height: 9).offset(x: 1, y: 2).blendMode(.destinationOut)
            }
            .compositingGroup()
        }
        .overlay(alignment: .bottomTrailing) {
          Image(systemName: "arrow.up.right")
            .font(.system(size: 6.5, weight: .bold))
            .foregroundStyle(iconColor)
            .frame(width: 9, height: 9)
            .offset(x: 1, y: 2)
        }
    } else {
      glyph
    }
  }

  #if DEBUG
    /// How many times ANY row's body has been evaluated this process — the measurement behind
    /// `FilesPanelInvalidationTests` (WORKROOM-2B follow-up). Debug-only.
    static var bodyPasses = 0
  #endif

  var body: some View {
    #if DEBUG
      Self.bodyPasses += 1
    #endif
    return HStack(spacing: 4) {
      Color.clear.frame(width: CGFloat(row.depth) * 13, height: 1)
      ZStack {
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(highlight.style(.secondary, tokens))
          .rotationEffect(.degrees(isExpanded ? 90 : 0))
          .opacity(node.isDirectory && !isReading && !isBusy ? 1 : 0)
        if isReading || isBusy {
          ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.7)
        }
      }
      .frame(width: 10, height: 10)
      icon
      Text(node.name)
        .font(.callout)
        .foregroundStyle(
          (highlight.foreground(tokens) ?? Self.nameColor(for: node, tokens: tokens))
            .map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary)
        )
        .lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 0)
    }
    .padding(.vertical, 3).padding(.horizontal, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      // The selection and hover fills of the inspector's other rows (Changes, History).
      Rectangle()
        .fill(highlight.fill(tokens))
        .padding(.horizontal, -12)
    )
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .onTapGesture { handleTap() }
    .help(tooltip)
    .contextMenu {
      if !node.isDirectory, node.opens, canOpenInEditor {
        Button {
          onOpenInEditor()
        } label: {
          Label("Open in \(ExternalEditor.remembered?.name ?? "Editor")", systemImage: "doc.text")
        }
      }
      if let operations {
        if !node.isDirectory, node.opens, canOpenInEditor { Divider() }
        operationItems(operations)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier(
      "files.\(node.isDirectory ? "dir" : "file").\(node.path)"
    )
    .accessibilityLabel(accessibilityText)
    .accessibilityValue(isReading ? "Reading" : (isBusy ? "Busy" : ""))
  }

  /// The row's New File, New Folder, Rename, Duplicate and Delete (#902), each off with a tooltip
  /// saying why when it can't be done here.
  @ViewBuilder private func operationItems(_ operations: FileTreeRowOperations) -> some View {
    let canChange = FileTreeRowOperations.canChange(node)
    // Why everything is off, if it is: the host, `.git`, or an operation already under way.
    let blocked =
      operations.values.unavailableReason
      ?? (canChange ? nil : FileTreeRowOperations.gitProblem)
      ?? (isBusy ? "Wait for the operation on “\(node.name)” to finish." : nil)
    let naming = operations.values.naming ? FileTreeRowOperations.namingProblem : nil
    let newItemProblem = blocked ?? naming ?? FileTreeRowOperations.newItemProblem(node)
    let renameProblem = blocked ?? naming
    Button(action: operations.newFile) {
      Label("New File", systemImage: "doc.badge.plus")
    }
    .disabled(newItemProblem != nil)
    .help(newItemProblem ?? "Make a new file in \(newItemFolderName)")
    .accessibilityIdentifier("files.menu.newFile")
    Button(action: operations.newFolder) {
      Label("New Folder", systemImage: "folder.badge.plus")
    }
    .disabled(newItemProblem != nil)
    .help(newItemProblem ?? "Make a new folder in \(newItemFolderName)")
    .accessibilityIdentifier("files.menu.newFolder")
    Divider()
    Button(action: operations.rename) {
      Label("Rename", systemImage: "pencil")
    }
    .disabled(renameProblem != nil)
    .help(renameProblem ?? "Rename “\(node.name)”")
    .accessibilityIdentifier("files.menu.rename")
    Button(action: operations.duplicate) {
      Label("Duplicate", systemImage: "plus.square.on.square")
    }
    .disabled(blocked != nil)
    .help(blocked ?? "Make a copy of “\(node.name)” beside it")
    .accessibilityIdentifier("files.menu.duplicate")
    Divider()
    let toBin = operations.values.deletesToBin
    Button(role: .destructive, action: operations.delete) {
      Label(toBin ? "Move to Bin" : "Delete…", systemImage: "trash")
    }
    .keyboardShortcut(.delete, modifiers: .command)
    .disabled(blocked != nil)
    .help(
      blocked
        ?? (toBin
          ? "Move “\(node.name)” to the Bin. Finder's Put Back restores it."
          : "Delete “\(node.name)” from the host for good, after asking.")
    )
    .accessibilityIdentifier("files.menu.delete")
  }

  /// The folder New File and New Folder make the item in, by name: the row's own, or the file's.
  private var newItemFolderName: String {
    if node.isDirectory { return "“\(node.name)”" }
    let parent = (node.path as NSString).deletingLastPathComponent
    return parent.isEmpty ? "the top folder" : "“\((parent as NSString).lastPathComponent)”"
  }

  private func handleTap() {
    // A link out of the workroom, or to nothing (#901): its tooltip says why.
    guard node.opens else { return }
    if node.isDirectory {
      onToggle()
      return
    }
    if NSEvent.modifierFlags.contains(.command) {
      onOpenInEditor()  // ⌘-click → external editor, not the in-app viewer
      return
    }
    // Eager: the first click shows the read-only preview immediately; a double-click's second click
    // persists it (the `RepeatClick` gate the Changes panel uses).
    if RepeatClick.isCurrentRepeat { onOpenPersistent() } else { onOpenPreview() }
  }
}

/// A note under an open ignored folder that shows no entries (#901): it is empty, or could not be
/// read. Laid out as one of the folder's children, its text where a child's name starts.
struct FileTreeNoteRow: View {
  let note: FolderNote
  let depth: Int
  /// The folder it is a note on, repository-relative.
  let folder: String
  @Environment(\.themeTokens) private var tokens

  private var isEmptyNote: Bool { note == .empty }

  var body: some View {
    HStack(spacing: 4) {
      // The same three slots as a file row (indent, chevron, icon), so the text lines up with
      // its siblings' names.
      Color.clear.frame(width: CGFloat(depth) * 13, height: 1)
      Color.clear.frame(width: 10, height: 1)
      Group {
        if isEmptyNote {
          Color.clear
        } else {
          Image(systemName: "exclamationmark.triangle")
            .font(.system(size: 10))
            .foregroundStyle(tokens.fgDim)
        }
      }
      .frame(width: 15, height: 1, alignment: .center)
      Text(note.text)
        .font(.callout)
        .italic()
        .foregroundStyle(tokens.fgDim)
        .lineLimit(1).truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.vertical, 3).padding(.horizontal, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .help(note.help(folder: folder))
    .accessibilityElement(children: .ignore)
    .accessibilityIdentifier("files.note.\(folder)")
    .accessibilityLabel(note.text)
  }
}
