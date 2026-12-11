import Foundation
import WorkroomDomain

/// The deletes that ask about unsaved changes first (#898), as the last question before the delete:
/// a workroom's, and a project's in each of its scopes. Each asks through `closeFlow.askUnsaved`,
/// the window's test seam, and hands the lifecycle the buffers to discard, which it forgets only
/// once nothing can refuse the delete.
extension AppStore {
  /// Every window's stores, this one among them, even before it registers.
  private var storesForUnsaved: [AppStore] {
    let all = WindowRegistry.shared.allStores
    return all.contains { $0 === self } ? all : all + [self]
  }

  /// The dirty buffers that closing every tab of `targets`, in every window, would drop.
  func unsavedClosing(_ targets: Set<TerminalTarget.ID>) -> [FileCloseGuard.Entry] {
    let stores = storesForUnsaved
    return FileCloseGuard.unsaved(
      closing: FileCloseGuard.tabs(of: targets, in: stores), stores: stores)
  }

  /// Deletes `workroom` (its confirm's Delete), first asking Discard or Cancel about its files'
  /// unsaved changes: there is no Save, since the files go with it.
  func deleteWorkroomAskingUnsaved(_ workroom: Workroom, in project: Project) {
    let unsaved = unsavedClosing([.workroom(project: project.path, name: workroom.name)])
    guard !unsaved.isEmpty else {
      return lifecycle.deleteWorkroom(workroom, in: project, from: self)
    }
    let ask = closeFlow.askUnsaved
    Task { [weak self] in
      guard
        let discarding = await FileCloseGuard.decide(
          unsaved, for: .delete(project: false), ask: ask),
        let self
      else { return }
      self.lifecycle.deleteWorkroom(
        workroom, in: project, discardingUnsaved: discarding, from: self)
    }
  }

  /// Deletes `project` in `scope` (the Delete Project sheet's button), first asking about the
  /// unsaved changes of every one of its targets' files, grouped by workroom. A delete that takes
  /// workrooms off the disk asks Discard or Cancel; a config-only delete keeps the files, so it
  /// asks as a close does, with Save All.
  func deleteProjectAskingUnsaved(_ project: Project, scope: DeleteProjectScope) {
    let targets: Set<TerminalTarget.ID> = Set(
      [TargetID.root(project: project.path)]
        + project.workrooms.map { TargetID.workroom(project: project.path, name: $0.name) })
    let unsaved = unsavedClosing(targets)
    guard !unsaved.isEmpty else {
      return lifecycle.deleteProject(project, scope: scope, from: self)
    }
    let purpose: FileCloseGuard.Purpose = scope == .configOnly ? .close : .delete(project: true)
    let ask = closeFlow.askUnsaved
    Task { [weak self] in
      guard
        let discarding = await FileCloseGuard.decide(
          unsaved, for: purpose, grouped: true, ask: ask),
        let self
      else { return }
      self.lifecycle.deleteProject(
        project, scope: scope, discardingUnsaved: discarding, from: self)
    }
  }
}
