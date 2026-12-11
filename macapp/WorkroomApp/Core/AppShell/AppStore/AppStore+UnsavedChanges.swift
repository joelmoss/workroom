import Foundation
import WorkroomDomain

/// The deletes that ask about unsaved changes first (#898), as the last question before the delete:
/// a workroom's, and a project's in each of its scopes. Each asks through `closeFlow.askUnsaved`,
/// the window's test seam, and hands the lifecycle the buffers to discard, which it forgets only
/// once the delete succeeds: a failed one keeps them, for the workroom that stays.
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

  /// What asks a delete's question: the test seam's, else an alert on this window itself. Never
  /// the key window, which is still the confirm or sheet that is closing as the question starts.
  private var askUnsavedOnWindow: FileCloseGuard.Asker {
    closeFlow.askUnsavedForTesting ?? { [weak self] in
      await FileCloseGuard.ask($0, in: self?.hostWindow)
    }
  }

  /// Deletes `workroom` (its confirm's Delete), first asking Discard or Cancel about its files'
  /// unsaved changes: there is no Save, since the files go with it.
  func deleteWorkroomAskingUnsaved(_ workroom: Workroom, in project: Project) {
    let unsaved = unsavedClosing([.workroom(project: project.path, name: workroom.name)])
    guard !unsaved.isEmpty else {
      return lifecycle.deleteWorkroom(workroom, in: project, from: self)
    }
    let ask = askUnsavedOnWindow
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
  /// asks as a close does, with Save All. Delete Project & N Workrooms keeps the root checkout,
  /// so Save All saves its files, in the same sheet.
  func deleteProjectAskingUnsaved(_ project: Project, scope: DeleteProjectScope) {
    let root = TargetID.root(project: project.path)
    let targets: Set<TerminalTarget.ID> = Set(
      [root] + project.workrooms.map { TargetID.workroom(project: project.path, name: $0.name) })
    var unsaved = unsavedClosing(targets)
    guard !unsaved.isEmpty else {
      return lifecycle.deleteProject(project, scope: scope, from: self)
    }
    if scope == .workrooms {
      for index in unsaved.indices where unsaved[index].group?.target == root {
        unsaved[index].survives = true
      }
    }
    let purpose: FileCloseGuard.Purpose = scope == .configOnly ? .close : .delete(project: true)
    let ask = askUnsavedOnWindow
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
