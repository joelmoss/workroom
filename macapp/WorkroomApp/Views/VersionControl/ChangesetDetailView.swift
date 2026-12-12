import DesignSystem
import SwiftUI
import WorkroomVCS

/// The changeset (commit detail) content tab (issue #59): a whole commit's metadata, its changed-file
/// list, and the selected file's diff. Read through `VCSProviding.changeset`; the per-file diff reuses
/// the unmodified `DiffViewer` with a `.commit(id)` source, so it inherits the whole diff-rendering +
/// view-mode stack with no new view code. Single-click a file in the list to view its diff — the list
/// retargets local `@State` and the viewer re-fetches (cancelling the prior load).
struct ChangesetDetailView: View {
  let descriptor: ChangesetDescriptor
  /// The workroom directory the VCS reads in.
  let directory: String
  var repositoryLocation: RepositoryLocation? = nil
  /// Whether this pane holds focus — only the focused pane feeds the (shared) find model and shows
  /// the find bar. Mirrors `DiffViewer.isFocused`/`PlainFileViewer.isFocused`.
  var isFocused: Bool = true
  /// The window's shared find state (`contentFind`), threaded through to the internal `DiffViewer`.
  @ObservedObject var find: FileFindModel
  /// A direct reader for the changeset (the UI-test fixture's seeded one); nil reads through
  /// `RepositoryRouter`.
  var vcsReader: (@Sendable (URL) throws -> LocalVCSProviding)? = nil
  /// The fixture's canned diffs, handed to the embedded `DiffViewer`; nil in a live app.
  var cannedDiffs: AppServices.CannedDiffs? = nil
  /// Show a file's diff: nil for the first file. Routed through the tab (which records a
  /// back/forward step), rather than a view-local `@State`.
  let onSelectFile: (String?) -> Void
  /// Where the tab's Edit File puts the caret in the selected file (#906).
  var editPosition: DiffEditPosition? = nil
  /// Edit File in the selected file's diff header: that file in a file tab (#906).
  var onEditFile: ((DiffDescriptor) -> Void)? = nil

  @State private var state: ChangesetLoad = .loading
  /// The id of whichever `.task(id:)` invocation most recently started a load at this
  /// view-identity slot — a generation token, held ALONGSIDE `Task.isCancelled` rather than
  /// instead of it. Retargeting this pane swaps the id value at a stable slot (the view instance is
  /// reused, not recreated), and cancellation delivery for that shape does not measure the same
  /// way everywhere: `AvatarView` measured `Task.isCancelled == false` throughout the outgoing
  /// invocation in the live app (2026-08-13), while this view measured it DELIVERED in a hosted-view harness
  /// (`DiffViewerStaleLoadTests`). The harness is not the app's view tree and the flag's delivery is
  /// an unspecified SwiftUI detail, so the flag is the guard the test proves and the token is the
  /// belt. `@State` survives the slot being reused, so whichever invocation started LAST wins.
  private struct LoadKey: Hashable {
    let location: RepositoryLocation?
    let directory: String
    let commit: String
  }
  private var loadKey: LoadKey {
    LoadKey(location: repositoryLocation, directory: directory, commit: descriptor.commitID)
  }
  @State private var activeCommitID: LoadKey?
  /// Committed width of the file-list pane. Starts intentionally narrow.
  @State private var listWidth: CGFloat = 230
  /// Live width during a divider drag (`nil` when not dragging). Kept in local `@State` so the drag
  /// re-renders only this view; committed to `listWidth` on release.
  @State private var liveWidth: CGFloat?
  /// The width to render right now — the live drag value if dragging, else the committed one.
  private var effectiveListWidth: CGFloat { liveWidth ?? listWidth }
  /// The file whose diff is shown — the tab descriptor's selection (so it's restorable via
  /// back/forward and persists across renders), falling back to the first changed file.
  private var selectedPath: String? {
    if let path = descriptor.selectedPath { return path }
    if case .loaded(let changeset) = state { return changeset.files.first?.path }
    return nil
  }
  /// The diff header's unified/side-by-side choice for this changeset (nil ⇒ follow the global
  /// default). Held here so it persists as the user clicks between files; doesn't touch the global.
  @State private var diffMode: DiffViewMode?
  /// Commit-description disclosure: collapsed shows 2 lines; expanded shows all. The summary is
  /// always shown in full — only the body below it collapses.
  @State private var descriptionExpanded = false
  /// True when the description body doesn't fit in 2 lines (so the Show more/less toggle is offered).
  @State private var descriptionTruncatable = false
  /// The file-list row under the pointer, for its hover highlight.
  @State private var hoveredPath: String?
  @Environment(\.themeTokens) private var tokens

  private static let minListWidth: CGFloat = 180
  private static let maxListWidth: CGFloat = 400

  /// Not the app-wide `LoadState`: a changeset has no empty, binary or too-large state.
  enum ChangesetLoad: Equatable {
    case loading
    case loaded(VCSChangeset)
    case failed(String)
  }

  var body: some View {
    content
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(ThemeFill.background)
      // Fetch on appear + whenever the tab is retargeted to another commit (preview reuse).
      .task(id: loadKey) {
        let myCommitID = descriptor.commitID
        activeCommitID = loadKey
        await load(commitID: myCommitID, key: loadKey)
      }
      // Close find whenever there's nothing to search (loading, failed, empty changeset, or a
      // selection that doesn't match any current file) — otherwise a retarget (history back/forward,
      // no focus change) to a state with no `DiffViewer` on screen would leave stale matches/needle
      // behind with no bar visible, and ⌘G would silently step through them (eng review). `initial:
      // true` also covers arriving already in one of these states.
      .onChange(of: hasSearchableDiff, initial: true) { _, has in
        if !has, isFocused { find.close() }
      }
  }

  /// Whether `diffPane` will actually render a `DiffViewer` right now.
  private var hasSearchableDiff: Bool {
    Self.diffPaneHasContent(state: state, selectedPath: selectedPath)
  }

  /// Pure form of `hasSearchableDiff` — unit-testable without hosting a live view. `false` for
  /// loading/failed/empty states, or a `selectedPath` that doesn't match any current file (a stale selection after a
  /// retarget) — every case where `diffPane` falls back to its "no file" message instead of a
  /// `DiffViewer`.
  static func diffPaneHasContent(state: ChangesetLoad, selectedPath: String?) -> Bool {
    guard case .loaded(let changeset) = state, !changeset.files.isEmpty, let path = selectedPath
    else { return false }
    return changeset.files.contains { $0.path == path }
  }

  @ViewBuilder private var content: some View {
    switch state {
    case .loading:
      ProgressView().controlSize(.small)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    case .failed(let reason):
      MessageState("Changeset unavailable", systemImage: "exclamationmark.triangle", detail: reason)
    case .loaded(let changeset):
      loaded(changeset)
    }
  }

  private func loaded(_ changeset: VCSChangeset) -> some View {
    VStack(spacing: 0) {
      header(changeset)
      Divider()
      if changeset.files.isEmpty {
        MessageState("No file changes", systemImage: "doc")
      } else {
        // A hand-rolled split (not `HSplitView`) so the divider shows a reliable resize cursor and
        // the list starts narrow. Live resize is driven by the AppKit `InspectorResizeHandle` (the
        // same smooth, cursor-bearing handle the sidebar/inspector use), not a SwiftUI gesture.
        HStack(spacing: 0) {
          fileList(changeset.files)
            .frame(width: effectiveListWidth)
          resizeHandle
          diffPane(changeset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
    }
  }

  private func load(commitID: String, key: LoadKey) async {
    state = .loading
    let root = URL(fileURLWithPath: directory, isDirectory: true)
    do {
      let changeset: VCSChangeset
      if let vcsReader {
        // A direct reader (the UI-test fixture's seeded one).
        changeset = try await vcsReader(root).changeset(root: root, commitID: commitID)
      } else {
        // The provider self-offloads its blocking read to GCD (`runBlocking`), so a plain await here
        // stays off the cooperative pool — no `Task.detached` wrapper needed.
        let location: RepositoryLocation
        if let repositoryLocation {
          location = repositoryLocation
        } else {
          location = try await RepositoryLocation.local(root.path)
        }
        changeset = try await RepositoryRouter.shared.reader(for: location).changeset(
          commitID: commitID)
      }
      // Stale-write guard (see `activeCommitID`). Worth more here than anywhere else: a stale
      // changeset doesn't just show the wrong commit, it also drives `selectedPath`'s
      // first-file fallback, so the embedded `DiffViewer` is retargeted at the wrong commit's file
      // too.
      guard !Task.isCancelled, activeCommitID == key else { return }
      state = .loaded(changeset)
    } catch {
      guard !Task.isCancelled, activeCommitID == key else { return }
      state = .failed("\(error)")
    }
  }

  // MARK: Header

  private func header(_ changeset: VCSChangeset) -> some View {
    let commit = changeset.commit
    return VStack(alignment: .leading, spacing: 5) {
      Text(commit.summary.isEmpty ? "(no description)" : commit.summary)
        .font(.headline)
        .foregroundStyle(commit.summary.isEmpty ? .secondary : .primary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 10) {
        // Identity: the commit-id (blue), monospaced — rather than a `#`-prefixed short id — as the
        // History row shows it.
        Text(commit.shortID)
          .font(.system(.caption, design: .monospaced))
          .foregroundStyle(.blue)
          .help("Commit ID")
        // Branches/tags, as the same gray capsules the History list rows use, and in the same
        // reading order as the identity that precedes them — left of the author rather than pushed to
        // the far right, so a commit's refs sit beside the ids they belong to in both surfaces.
        ForEach(commit.refs, id: \.self) { ref in
          Text(ref)
            .font(.caption2)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
            .help("Branch / tag")
        }
        if !commit.authorNamesDisplay.isEmpty {
          Label {
            Text(commit.authorNamesDisplay)
          } icon: {
            AvatarStack(
              subjects: commit.authors.map { AvatarSubject(author: $0, pixelSize: 54) }, size: 18)
          }
        }
        Label(Self.dateFormatter.string(from: commit.timestamp), systemImage: "clock")
        if changeset.isMerge {
          Label("Merge", systemImage: "arrow.triangle.merge")
        }
        diffStat(changeset)
        if commit.showsUnpushedBadge {
          // Its own accessibility element, so VoiceOver reads one "Not pushed" rather than the icon and
          // text apart. It exposes as an element (not a static text) labelled "Not pushed", carrying
          // the header's `ChangesetDetail` id: the container id below propagates onto every leaf and
          // overrides any id set here (measured 2026-10-06), so tests match it by that id + label.
          Label("Not pushed", systemImage: "arrow.up")
            .foregroundStyle(tokens.warning)
            .help(VCSPushScope.unpushedHelp(changeset.pushScope))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Not pushed")
        }
        Spacer(minLength: 0)
      }
      .font(.caption).foregroundStyle(.secondary).lineLimit(1)
      if let body = Self.messageBody(changeset.fullMessage), !body.isEmpty {
        VStack(alignment: .leading, spacing: 3) {
          Text(body)
            .font(.callout).foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(descriptionExpanded ? nil : 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(descriptionTruncationProbe(body))
            .onPreferenceChange(DescriptionTruncationKey.self) { descriptionTruncatable = $0 }
            .animation(.easeInOut(duration: 0.12), value: descriptionExpanded)
          if descriptionTruncatable {
            Button(descriptionExpanded ? "Show less" : "Show more") {
              descriptionExpanded.toggle()
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
            .foregroundStyle(.tint)
            .help(descriptionExpanded ? "Collapse the description" : "Show the full description")
          }
        }
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 10)
    .frame(maxWidth: .infinity, alignment: .leading)
    // The detail's presence marker lives on the header (not the outer container), so it doesn't
    // propagate onto and clobber the `ChangesetFileRow` / `diff.line` leaves in the sibling HSplitView.
    .accessibilityIdentifier("ChangesetDetail")
  }

  /// The changeset's `+N −M` line-count summary, coloured like the diff gutter (green add / red
  /// remove). Rendered only when the backend resolved counts (`insertions`/`deletions` non-nil) — an
  /// unresolved changeset simply omits it rather than showing a misleading `+0 −0`.
  @ViewBuilder private func diffStat(_ changeset: VCSChangeset) -> some View {
    if let insertions = changeset.insertions, let deletions = changeset.deletions {
      HStack(spacing: 5) {
        Text("+\(insertions)").foregroundStyle(tokens.success)
        Text("−\(deletions)").foregroundStyle(tokens.failure)
      }
      .font(.system(.caption, design: .monospaced))
      // Combine the +/- into one element with a spoken label. No a11y identifier: the header's
      // `ChangesetDetail` id absorbs its descendant leaves (see the header note), so this element's
      // own id wouldn't survive — its label still merges into the header's, which the UITest matches.
      .accessibilityElement(children: .combine)
      .accessibilityLabel("\(insertions) insertions, \(deletions) deletions")
      .help("\(insertions) insertions, \(deletions) deletions")
    }
  }

  /// The commit message minus its first line (the summary already shown), trimmed. `nil` when the
  /// message is a single line.
  private static func messageBody(_ full: String) -> String? {
    let lines = full.split(separator: "\n", omittingEmptySubsequences: false)
    guard lines.count > 1 else { return nil }
    return lines.dropFirst().joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// A hidden two-copy measure of the description at the body's width — a 2-line-capped copy vs an
  /// unlimited copy — reporting `DescriptionTruncationKey = true` when the full text is taller. It
  /// measures both cap and full regardless of the current expansion, so the toggle survives expand.
  private func descriptionTruncationProbe(_ text: String) -> some View {
    Text(text)
      .font(.callout)
      .lineLimit(2)
      .hidden()
      .overlay(
        GeometryReader { twoLine in
          Text(text)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: twoLine.size.width, alignment: .leading)
            .hidden()
            .background(
              GeometryReader { full in
                Color.clear.preference(
                  key: DescriptionTruncationKey.self,
                  value: full.size.height > twoLine.size.height + 1)
              })
        }
      )
      .allowsHitTesting(false)
  }

  // MARK: File list

  private func fileList(_ files: [VCSChangedFile]) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(files) { file in
          // `isFirst` is what lets the row canonicalise its tap: an empty selection renders the first
          // file, so the first file must always be recorded as an empty selection rather than by name.
          fileRow(file, isFirst: file.path == files.first?.path)
        }
      }
      .padding(.vertical, 4)
    }
    .accessibilityIdentifier("ChangesetFileList")
  }

  private func fileRow(_ file: VCSChangedFile, isFirst: Bool) -> some View {
    let isSelected = (selectedPath ?? "") == file.path
    return HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(Self.badge(file.kind))
        .font(.system(.caption2, design: .monospaced).weight(.bold))
        .foregroundStyle(ChangeBadge.color(Self.change(file.kind), tokens))
        .frame(width: 14)
      VStack(alignment: .leading, spacing: 1) {
        // File name on top, the full relative path dimmed beneath it — so a row reads even when the
        // list is narrow. The path truncates from the middle, keeping the leading dirs + the name.
        // A moved file's line reads `old → new`: the two paths are one row, so this is the only place
        // the rename is visible at all.
        Text((file.path as NSString).lastPathComponent)
          .lineLimit(1).truncationMode(.middle)
        Text(ChangeBadge.pathLine(path: file.path, oldPath: file.oldPath))
          .font(.system(.caption, design: .monospaced)).foregroundStyle(.tertiary)
          .lineLimit(1).truncationMode(.middle)
      }
      Spacer(minLength: 0)
    }
    .font(.callout)
    .padding(.horizontal, 8).padding(.vertical, 5)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      isSelected
        ? Color.accentColor.opacity(0.18)
        : (hoveredPath == file.path ? tokens.rowHover : Color.clear)
    )
    .contentShape(Rectangle())
    .onHover { inside in
      if inside {
        hoveredPath = file.path
      } else if hoveredPath == file.path {
        hoveredPath = nil
      }
    }
    // The first file is reported as `nil` — the single canonical spelling of "the default selection",
    // since that is what this view renders when the descriptor's selection is empty. Recording it by
    // name instead would make two history entries that render identically, and Back would spend a press
    // going nowhere visible. With one spelling, `setChangesetSelectedPath`'s own "did it change" guard
    // is enough; no view-level tap guard is needed.
    .onTapGesture { onSelectFile(isFirst ? nil : file.path) }
    .help(ChangeBadge.pathLine(path: file.path, oldPath: file.oldPath))
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("ChangesetFileRow")
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  /// The draggable divider between the file list and the diff: a 1pt visible line with a 10pt AppKit
  /// hit strip (`InspectorResizeHandle`) overlaid. The handle drives a LIVE resize — each mouse-moved
  /// delta updates `liveWidth` so both panes track the cursor — and shows a reliable resize cursor
  /// (`addCursorRect`). This is the same AppKit-backed handle the sidebar/inspector use, so it's as
  /// smooth as those; a SwiftUI `DragGesture` here was janky. The width commits to `listWidth` on end.
  private var resizeHandle: some View {
    Rectangle()
      .fill(tokens.border)
      .frame(width: 1)
      .frame(maxHeight: .infinity)
      .overlay {
        InspectorResizeHandle(
          identity: .changesetFileList,
          onDrag: { dx in
            liveWidth = min(
              max(effectiveListWidth + dx, Self.minListWidth), Self.maxListWidth)
          },
          onEnd: {
            if let final = liveWidth {
              listWidth = final
              liveWidth = nil
            }
          }
        )
        .frame(width: 10)
        // The AppKit handle's `addCursorRect` doesn't fire reliably outside an NSSplitView context,
        // so drive the resize cursor at the SwiftUI layer too (the AppKit view still handles drags).
        .pointerStyle(.columnResize)
      }
      .accessibilityHidden(true)
  }

  // MARK: Diff

  @ViewBuilder private func diffPane(_ changeset: VCSChangeset) -> some View {
    if let path = selectedPath ?? changeset.files.first?.path,
      let file = changeset.files.first(where: { $0.path == path })
    {
      // Reuse the diff viewer unchanged: a `.commit` source routes through VCSProviding.fileDiff.
      // Retargeting `selectedPath` hands it a new descriptor; its own `.task(id:)` cancels the prior
      // load and re-fetches, so no bespoke cancellation is needed here.
      let diff = DiffDescriptor(
        path: file.path, change: Self.change(file.kind),
        source: .commit(descriptor.commitID), isPreview: false,
        repositoryRoot: descriptor.repositoryRoot)
      DiffViewer(
        descriptor: diff,
        directory: directory, repositoryLocation: repositoryLocation,
        showsFileHeader: true,
        headerModeBinding: $diffMode,
        isFocused: isFocused, find: find, cannedDiffs: cannedDiffs,
        editPosition: editPosition,
        onEditFile: onEditFile.map { edit in { edit(diff) } })
    } else {
      MessageState("Select a file", systemImage: "sidebar.left")
    }
  }

  // MARK: Change-kind styling

  private static let dateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    return f
  }()

  private static func badge(_ kind: VCSChangeKind) -> String {
    switch kind {
    case .added: return "A"
    case .modified: return "M"
    case .deleted: return "D"
    case .renamed: return "R"
    case .copied: return "C"
    case .conflicted: return "!"
    case .other: return "•"
    }
  }

  /// Map the app-native change kind onto the `DiffDescriptor.change` the viewer expects. Unused for a
  /// `.commit` diff (which routes through the backend regardless), but kept exact for clarity.
  private static func change(_ kind: VCSChangeKind) -> ChangedFile.Change {
    switch kind {
    case .added: return .added
    case .modified: return .modified
    case .deleted: return .deleted
    case .renamed, .copied: return .renamed
    case .conflicted: return .conflicted
    case .other: return .other
    }
  }
}

/// True when the changeset description body overflows its collapsed 2-line height (⇒ offer expand).
private struct DescriptionTruncationKey: PreferenceKey {
  static let defaultValue = false
  static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

#if DEBUG
  #Preview("Changeset") {
    ChangesetDetailView(
      descriptor: ChangesetDescriptor(
        commitID: "fixturecommit1", title: "Fixture commit 1", isPreview: false),
      directory: "/tmp/workroom-preview", find: FileFindModel(),
      vcsReader: { _ in UITestFixture.vcsProvider },
      cannedDiffs: AppServices.CannedDiffs(
        diff: UITestFixture.diff(for:), fileContent: UITestFixture.fileContent(for:)),
      onSelectFile: { _ in }
    )
    .frame(width: 900, height: 560)
  }
#endif
