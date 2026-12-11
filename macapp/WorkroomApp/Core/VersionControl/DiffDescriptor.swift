import Foundation
import WorkroomVCS

/// Where a changed-file row's diff comes from — picks the VCS revision the `DiffResolver` diffs
/// against (issue #66); each row carries its source, so a click always opens the *right* diff:
///   - `.gitWorktree`    — a git worktree's uncommitted changes vs `HEAD`.
///   - `.commit(id)`     — an arbitrary commit's *own* changes (vs its first parent), addressed by a
///     stable commit id, used by the changeset detail (issue #59); resolved structurally via
///     `VCSProviding.fileDiff`, not by shelling. The revision is part of the diff's tab identity.
enum DiffSource: Equatable, Hashable, Sendable {
  case gitWorktree
  case commit(String)
  /// A buffer changed on disk (#897): the file on disk against the buffer's unsaved text, both as
  /// they are now. Compare's tab: never restored, since the buffer isn't.
  case unsaved
}

/// The `.diff` payload of a content tab (issue #66): which file, its change kind, where its diff
/// comes from, and whether the tab is still in VS-Code-style "preview" mode (italic title, replaced
/// by the next previewed file). A value type — retargeting the preview mutates a copy in place and
/// reassigns it, keeping the tab's id (and so its strip slot / split position) stable.
struct DiffDescriptor: Equatable, Hashable, Sendable {
  /// Repo-relative path (resolved against the workroom directory).
  var path: String
  var change: ChangedFile.Change
  var source: DiffSource
  /// True while this is the single preview tab for its target; false once persisted ("Keep Open",
  /// double-click, or opened persistently from the start).
  var isPreview: Bool
  /// The repository the file is in, when it is not the tab's target's own folder: a change listed
  /// for the repository a terminal's inspector follows (#807). Nil: the target's. Part of the
  /// identity: one terminal can follow several repositories, each with its own `src/a.txt`.
  var repositoryRoot: String? = nil

  /// Two descriptors address the *same* diff tab when they point at the same file from the same
  /// revision of the same repository — the identity used to dedupe (re-select an already-open file)
  /// and to decide whether a preview can be retargeted in place. The preview flag is deliberately
  /// excluded.
  func sameFile(as other: DiffDescriptor) -> Bool {
    path == other.path && source == other.source && repositoryRoot == other.repositoryRoot
  }
}

extension DiffDescriptor: ContentDescriptor {
  func makeTabContent() -> TabContent { .diff(self) }
  func matches(_ content: TabContent) -> Bool {
    if case .diff(let d) = content { return d.sameFile(as: self) }
    return false
  }
}
