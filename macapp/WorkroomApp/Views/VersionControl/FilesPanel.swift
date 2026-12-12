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
  @Environment(\.themeTokens) private var tokens
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
          if model.roots.isEmpty {
            InlineMessage(followed ? "Empty folder" : "No files", systemImage: "folder")
          } else {
            let rows = model.rows
            ScrollViewReader { proxy in
              ScrollView { fileList(rows) }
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
    return LazyVStack(alignment: .leading, spacing: 0) {
      ForEach(capped, id: \.id) { row in
        if let note = row.note {
          FileTreeNoteRow(note: note, depth: row.depth, folder: row.node.path)
        } else {
          let path = row.node.path
          FileTreeRowView(
            row: row, isExpanded: model.expanded.contains(path),
            isReading: row.node.isLazyFolder && model.isReadingFolder(path),
            isSelected: path == selected,
            onToggle: {
              model.userSelected(path)
              model.toggle(row.node)
            },
            onOpenPreview: {
              model.userSelected(path)
              store.openFilePreview(path: path)
            },
            onOpenPersistent: {
              model.userSelected(path)
              store.openFilePersistent(path: path)
            },
            onOpenInEditor: {
              model.userSelected(path)
              store.openFileInEditor(path: path)
            },
            canOpenInEditor: canOpenInEditor
          )
          .equatable()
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
  let onToggle: () -> Void
  let onOpenPreview: () -> Void
  let onOpenPersistent: () -> Void
  let onOpenInEditor: () -> Void
  /// False for a target whose files aren't on this Mac, such as a remote workroom's.
  let canOpenInEditor: Bool
  @State private var hovering = false
  @Environment(\.themeTokens) private var tokens

  private var node: FileNode { row.node }

  /// The closures are excluded (same reasoning as `HistoryRow.open`): `FilesPanel` builds them from
  /// `[store, row.node]`, so two rows differing only in closure identity are behaviourally identical.
  nonisolated static func == (lhs: FileTreeRowView, rhs: FileTreeRowView) -> Bool {
    lhs.row == rhs.row && lhs.isExpanded == rhs.isExpanded && lhs.isReading == rhs.isReading
      && lhs.isSelected == rhs.isSelected && lhs.canOpenInEditor == rhs.canOpenInEditor
  }

  /// Ignored by git (#901): the name and icon take the theme's tertiary text colour, as an editor
  /// shows ignored files, and stay readable.
  private var isIgnored: Bool { node.isIgnored }

  private var iconColor: Color { Self.iconColor(for: node, tokens: tokens) }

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
          .foregroundStyle(.secondary)
          .rotationEffect(.degrees(isExpanded ? 90 : 0))
          .opacity(node.isDirectory && !isReading ? 1 : 0)
        if isReading {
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
          Self.nameColor(for: node, tokens: tokens).map { AnyShapeStyle($0) }
            ?? AnyShapeStyle(.primary)
        )
        .lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 0)
    }
    .padding(.vertical, 3).padding(.horizontal, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      // The selection and hover fills of the inspector's other rows (Changes, History).
      Rectangle()
        .fill(isSelected ? tokens.rowSelection : (hovering ? tokens.rowHover : .clear))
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
    }
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    .accessibilityIdentifier(
      "files.\(node.isDirectory ? "dir" : "file").\(node.path)"
    )
    .accessibilityLabel(accessibilityText)
    .accessibilityValue(isReading ? "Reading" : "")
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
