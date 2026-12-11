import Foundation
import WorkroomDomain
import WorkroomVCS

/// What a workroom tab shows, wherever it is drawn: its title-bar chip (`WorkroomTabChip`) and its
/// Open Tabs view row (#819) read these, so the two cannot drift.
extension AppStore {
  func workroomTabPresentation(sid: SidebarID, target: TerminalTarget) -> WorkroomTabPresentation {
    let primaryLabel: String
    var workroomName: String?
    switch sid {
    case .workroom(let project, let name):
      primaryLabel = (project as NSString).lastPathComponent
      // The display label when one is set (issue #41).
      workroomName = displayName(forWorkroom: name, inProject: project)
    case .root(let project), .project(let project), .creation(let project, _):
      primaryLabel = (project as NSString).lastPathComponent
    case .standalone, .terminalGroup:
      // A standalone terminal's tab is its terminal's name, a group's its own (ADR 0077).
      primaryLabel = target.title
    }
    let glyph: String
    switch sid {
    case .root: glyph = "house"
    // A standalone Agents tab is marked as the tab is (#754).
    case .standalone where isAgentsStandalone(target.id): glyph = AgentsIcon.systemImage
    case .standalone, .terminalGroup: glyph = sid.terminalsGlyph ?? TerminalGroup.glyph
    case .project, .workroom, .creation: glyph = target.workroomGlyph
    }
    var standaloneTitle: TerminalTitle?
    var isPoppedOut = false
    if case .standalone = sid, let id = sid.targetID {
      standaloneTitle = terminalsSection.terminalTitles(of: id).first
      // Its one terminal is in a window of its own (issue #172), from this window's panes.
      isPoppedOut =
        terminals.allTabs(for: target).first.map { terminals.detachedTabIDs.contains($0.id) }
        ?? false
    }
    return WorkroomTabPresentation(
      glyph: glyph, primaryLabel: primaryLabel, workroomName: workroomName,
      standaloneTitle: standaloneTitle, isPoppedOut: isPoppedOut,
      // Nil while a create's run lasts (#483): it has no terminals to close then.
      closeName: lifecycle.isCreationBlocking(target.id) ? nil : workroomName ?? primaryLabel)
  }

  func workroomTabMarks(sid: SidebarID, target: TerminalTarget) -> WorkroomTabMarks {
    let id = target.id
    let run: WorkroomTabMarks.Run? =
      runCommand.runTabID(for: id) == nil
      ? nil
      : runCommand.isRunCommandRunning(for: id)
        ? .running : runCommand.runFailed(for: id) ? .failed : nil
    let summary = terminals.statusSummary(forTargetID: id)
    // `failed` counts a stopped error and a working command's error alike; only the first is a
    // program error, and with none it is the working command's.
    let hasProgramError = summary.failed && terminals.hasProgramError(forTargetID: id)
    // One line at a time: waiting, then a stopped error, then a working command.
    let busy: PaneIndicator =
      summary.waiting > 0
      ? .blocked
      : hasProgramError
        ? .error : summary.running ? .running(failed: summary.failed) : .none
    return WorkroomTabMarks(
      vcs: vcsStatus.workroomStatuses[sid] ?? .unresolved,
      unavailability: target.terminalUnavailability,
      hasUnread: notifications.count(target: id) > 0,
      waitingCount: summary.waiting, waitingStale: summary.allWaitingStale,
      reportedError: summary.failed, busy: busy, run: run,
      unsavedFiles: unsavedFileCount(in: target))
  }

  /// How many files with unsaved changes `target`'s tabs show (#898), in any of its panes. Reads
  /// `FileDocuments.dirtyKeys`, so a view that draws it redraws as a buffer gets or loses changes.
  func unsavedFileCount(in target: TerminalTarget) -> Int {
    let dirty = FileDocuments.shared.dirtyKeys
    guard !dirty.isEmpty else { return 0 }
    var keys: Set<FileDocuments.Key> = []
    for tab in terminals.allTabs(for: target) {
      guard case .file(let descriptor) = tab.content else { continue }
      let key = FileDocuments.Key(file: descriptor, in: target)
      if dirty.contains(key) { keys.insert(key) }
    }
    return keys.count
  }
}

/// A workroom tab's names and glyph.
struct WorkroomTabPresentation: Equatable {
  /// A house for a project root, a terminal or a group's glyph, else the workroom's.
  let glyph: String
  /// The project name, or a standalone terminal's or group's title.
  let primaryLabel: String
  /// A workroom's own name (its display label), drawn after the project's; nil for anything else.
  let workroomName: String?
  /// A standalone terminal's title in its parts, so its folder can fade; nil for anything else.
  let standaloneTitle: TerminalTitle?
  /// A standalone terminal whose terminal is popped out into a window of its own (issue #172):
  /// its title is led by the pop-out mark and goes secondary.
  var isPoppedOut = false
  /// The name Close asks about; nil while a create's run lasts, which nothing closes.
  let closeName: String?

  /// The full, untruncated title.
  var fullTitle: String { WorkroomLabel(project: primaryLabel, workroom: workroomName).full }

  /// It under its project's header in the Open Tabs view, which names the project: the
  /// workroom's name alone.
  var underItsProject: WorkroomTabPresentation {
    WorkroomTabPresentation(
      glyph: glyph, primaryLabel: workroomName ?? primaryLabel, workroomName: nil,
      standaloneTitle: standaloneTitle, isPoppedOut: isPoppedOut, closeName: closeName)
  }
}

/// A workroom tab's state marks.
struct WorkroomTabMarks: Equatable {
  enum Run: Equatable { case running, failed }

  /// Tints the glyph with the VCS dirty state.
  let vcs: WorkroomStatus
  /// Why it can't open terminals, shown as a warning.
  let unavailability: TerminalTarget.Unavailability?
  /// Unread notifications: the title takes the accent.
  let hasUnread: Bool
  /// How many of its terminals wait on the user (the blocked glyph).
  let waitingCount: Int
  let waitingStale: Bool
  /// A terminal reported an error (OSC 9;4 ERROR or a stopped program).
  let reportedError: Bool
  /// The one base line it shows: `.blocked`, `.error`, `.running(failed:)` or `.none`.
  let busy: PaneIndicator
  /// The run command's state, when it has a run tab and it is running or failed.
  let run: Run?
  /// How many of its files have unsaved changes (#898): the unsaved dot.
  var unsavedFiles = 0

  var isWaiting: Bool { waitingCount > 0 }
}
