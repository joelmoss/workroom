import Defaults
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// Every flow that would drop unsaved changes asks first (#896, #898): one file gets the
/// single-file question, two or more the unsaved changes sheet, and a delete never offers Save.
/// The questions are answered by the window's test seam (`askUnsavedForTesting`); the saves
/// themselves are `FileDocumentsIntegrationTests`'.
@MainActor
final class FileCloseGuardTests: XCTestCase {
  private let projects = ProjectStore()
  private let section = TerminalsSection()
  private let root = SidebarID.root(project: "/p")
  private let workroom = SidebarID.workroom(project: "/p", name: "w")
  private var savedSelection: String?
  private var keys: [FileDocuments.Key] = []

  override func setUp() async throws {
    try await super.setUp()
    savedSelection = Defaults[.sidebarSelection]
    projects.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [Workroom(name: "w", path: "/p/w", vcsName: "w", warnings: [])])
    ]
  }

  override func tearDown() async throws {
    for key in keys { FileDocuments.shared.discard(key) }
    keys = []
    Defaults[.sidebarSelection] = savedSelection
    try await super.tearDown()
  }

  /// A window whose questions are answered by `answer`, each one recorded in `asked`.
  private final class Answers {
    var asked: [FileCloseGuard.Question] = []
    var answer: (FileCloseGuard.Question) -> FileCloseGuard.Choice = { _ in .cancel }
  }

  private func store(_ answers: Answers? = nil) throws -> (AppStore, TerminalTarget) {
    let store = AppStore(projectStore: projects, terminalsSection: section)
    store.confirmOnCloseOverrideForTesting = false
    isolate(store.terminals, service: isolatedPaneSessionService())
    if let answers {
      store.closeFlow.askUnsavedForTesting = { question in
        answers.asked.append(question)
        return answers.answer(question)
      }
    }
    return (store, try XCTUnwrap(store.target(for: root)))
  }

  /// A file tab for `path` in `target`, with an unsaved edit in its shared buffer.
  @discardableResult
  private func dirtyTab(_ path: String, in target: TerminalTarget, of store: AppStore)
    -> TerminalTab.ID
  {
    let tab = store.terminals.openFilePersistent(
      FileDescriptor(path: path, isPreview: false), for: target)
    dirty(path, in: target)
    return tab
  }

  /// A shared buffer for `path` in `target`, with an unsaved edit.
  @discardableResult
  private func dirty(_ path: String, in target: TerminalTarget) -> FileDocument {
    let key = FileDocuments.Key(
      file: FileDescriptor(path: path, isPreview: false), in: target)
    keys.append(key)
    let document = FileDocuments.shared.document(for: key)
    document.apply(FileContents(data: Data("text\n".utf8), access: .writable))
    document.edit(in: NSRange(location: 0, length: 0), with: "more ")
    XCTAssertTrue(document.isDirty)
    return document
  }

  private func key(_ path: String, in target: TerminalTarget) -> FileDocuments.Key {
    FileDocuments.Key(file: FileDescriptor(path: path, isPreview: false), in: target)
  }

  // MARK: Which buffers a close drops

  func testOnlyTheLastTabOfABufferIsAskedAbout() throws {
    let (_, target) = try store()
    let document = dirty("a.txt", in: target)
    let tab = TerminalTab.file(FileDescriptor(path: "a.txt", isPreview: false))
    let other = TerminalTab.file(FileDescriptor(path: "a.txt", isPreview: false))
    let clean = TerminalTab.file(FileDescriptor(path: "b.txt", isPreview: false))

    XCTAssertTrue(
      FileCloseGuard.unsaved(
        closing: [(tab, target)], open: [(tab, target), (other, target)], stores: []
      ).isEmpty, "another tab still shows the buffer")
    XCTAssertTrue(
      FileCloseGuard.unsaved(closing: [(clean, target)], stores: []).isEmpty,
      "a clean file asks nothing")
    let asked = FileCloseGuard.unsaved(
      closing: [(tab, target), (other, target)], open: [(tab, target), (other, target)],
      stores: [])
    XCTAssertEqual(asked.map(\.key), [document.key], "both closing: asked once")
  }

  // MARK: Closing tabs

  func testClosingTheLastTabAsksAndCancelKeepsItOpen() async throws {
    let answers = Answers()
    let (store, target) = try store(answers)
    _ = dirty("a.txt", in: target)
    let tab = store.terminals.openFilePreview(
      FileDescriptor(path: "a.txt", isPreview: true), for: target)

    store.requestCloseTerminalTab(tab, for: target)
    try await waitUntil { !answers.asked.isEmpty && !store.closeFlow.isPresentingCloseConfirm }
    XCTAssertEqual(answers.asked, [.unsaved(name: "a.txt", purpose: .close)])
    XCTAssertNotNil(store.terminals.tab(tab, for: target), "Cancel keeps the tab")

    answers.answer = { _ in .dontSave }
    store.requestCloseTerminalTab(tab, for: target)
    try await waitUntil { store.terminals.tab(tab, for: target) == nil }
    XCTAssertFalse(FileDocuments.shared.isDirty(keys[0]), "Don't Save forgets the changes")
  }

  /// Close All with two dirty buffers: one sheet, not an alert per file. Discard closes the tabs
  /// and forgets both.
  func testClosingSeveralTabsAsksOnceWithTheSheet() async throws {
    let answers = Answers()
    let (store, target) = try store(answers)
    let a = dirtyTab("a.txt", in: target, of: store)
    let b = dirtyTab("src/b.txt", in: target, of: store)

    store.requestCloseAllTerminalTabs(for: target)
    try await waitUntil { !answers.asked.isEmpty && !store.closeFlow.isPresentingCloseConfirm }
    let group = FileCloseGuard.group(of: target)
    XCTAssertEqual(
      answers.asked,
      [
        .sheet(
          purpose: .close,
          rows: [
            .init(key: key("a.txt", in: target), group: group),
            .init(key: key("src/b.txt", in: target), group: group),
          ], grouped: false)
      ])
    XCTAssertNotNil(store.terminals.tab(a, for: target), "Cancel closes nothing")

    answers.answer = { _ in .dontSave }
    store.requestCloseAllTerminalTabs(for: target)
    try await waitUntil {
      store.terminals.tab(a, for: target) == nil && store.terminals.tab(b, for: target) == nil
    }
    XCTAssertTrue(FileDocuments.shared.dirtyKeys.isDisjoint(with: keys), "Discard forgets both")
  }

  // MARK: Closing a workroom

  /// A workroom with unsaved files: its Close asks one sheet in place of "Close ‘x’?", even for
  /// one file. Without them, the confirm asks as before.
  func testClosingAWorkroomWithUnsavedFilesAsksWithItsOwnSheet() async throws {
    let answers = Answers()
    let (store, target) = try store(answers)
    let tab = dirtyTab("a.txt", in: target, of: store)

    store.requestCloseWorkroom(target, name: "p")
    try await waitUntil { !answers.asked.isEmpty && !store.closeFlow.isPresentingCloseConfirm }
    XCTAssertEqual(
      answers.asked,
      [
        .sheet(
          purpose: .closeWorkroom("p"),
          rows: [.init(key: key("a.txt", in: target), group: FileCloseGuard.group(of: target))],
          grouped: false)
      ])
    XCTAssertNil(store.modals.pendingWorkroomClose, "the sheet is the confirm")
    XCTAssertNotNil(store.terminals.tab(tab, for: target), "Cancel closes nothing")

    answers.answer = { _ in .dontSave }
    store.requestCloseWorkroom(target, name: "p")
    try await waitUntil { store.terminals.allTabs(for: target).isEmpty }
    XCTAssertFalse(FileDocuments.shared.isDirty(keys[0]), "Discard & Close forgets the changes")

    store.terminals.openFilePersistent(FileDescriptor(path: "c.txt", isPreview: false), for: target)
    store.requestCloseWorkroom(target, name: "p")
    XCTAssertNotNil(store.modals.pendingWorkroomClose, "nothing unsaved: the usual confirm")
    XCTAssertEqual(answers.asked.count, 2)
  }

  // MARK: Deleting

  /// A delete never offers Save: one file asks Discard or Cancel, two the sheet with Discard and
  /// Cancel. Cancel keeps the workroom, its tabs and the changes.
  func testDeletingAWorkroomOffersNoSave() async throws {
    let answers = Answers()
    let (store, _) = try store(answers)
    let target = try XCTUnwrap(store.target(for: workroom))
    let tab = dirtyTab("a.txt", in: target, of: store)
    let (w, project) = try XCTUnwrap(store.workroomAndProject(for: workroom))

    store.deleteWorkroomAskingUnsaved(w, in: project)
    try await waitUntil { !answers.asked.isEmpty }
    XCTAssertEqual(answers.asked, [.unsaved(name: "a.txt", purpose: .delete(project: false))])

    dirtyTab("b.txt", in: target, of: store)
    store.deleteWorkroomAskingUnsaved(w, in: project)
    try await waitUntil { answers.asked.count == 2 }
    guard case .sheet(.delete(project: false), let rows, false) = answers.asked[1] else {
      return XCTFail("two files: the delete sheet, got \(answers.asked[1])")
    }
    XCTAssertEqual(rows.count, 2)
    XCTAssertNotNil(store.terminals.tab(tab, for: target), "Cancel deletes nothing")
    XCTAssertNotNil(store.workroomAndProject(for: workroom))
    XCTAssertTrue(FileDocuments.shared.isDirty(keys[0]))

    let entry = FileCloseGuard.Entry(
      document: try XCTUnwrap(FileDocuments.shared.existing(keys[0])))
    let saved = await FileCloseGuard.decide([entry], for: .delete(project: false)) { _ in .save }
    XCTAssertNil(saved, "a delete has no Save to answer")
  }

  /// Deleting a project lists every one of its targets' unsaved files in one sheet, grouped by
  /// workroom: Discard or Cancel when files go, the close sheet with Save All for config-only.
  func testDeletingAProjectAsksAboutEveryWorkroomGrouped() async throws {
    let answers = Answers()
    let (store, rootTarget) = try store(answers)
    let target = try XCTUnwrap(store.target(for: workroom))
    dirtyTab("a.txt", in: rootTarget, of: store)
    dirtyTab("b.txt", in: target, of: store)
    let project = try XCTUnwrap(projects.project(at: "/p"))

    store.deleteProjectAskingUnsaved(project, scope: .fromDisk)
    try await waitUntil { !answers.asked.isEmpty }
    let rows: [FileCloseGuard.Row] = [
      .init(key: key("a.txt", in: rootTarget), group: FileCloseGuard.group(of: rootTarget)),
      .init(key: key("b.txt", in: target), group: FileCloseGuard.group(of: target)),
    ]
    XCTAssertEqual(
      answers.asked.map { question -> FileCloseGuard.Question in
        guard case .sheet(let purpose, let asked, let grouped) = question else { return question }
        return .sheet(
          purpose: purpose, rows: asked.sorted { $0.key.path < $1.key.path },
          grouped: grouped)
      },
      [.sheet(purpose: .delete(project: true), rows: rows, grouped: true)])

    store.deleteProjectAskingUnsaved(project, scope: .configOnly)
    try await waitUntil { answers.asked.count == 2 }
    guard case .sheet(.close, _, true) = answers.asked[1] else {
      return XCTFail("config-only keeps the files: the close sheet, got \(answers.asked[1])")
    }

    // Delete Project & N Workrooms keeps the root checkout: its files can be saved, the
    // workroom's can't, in the one delete sheet.
    store.deleteProjectAskingUnsaved(project, scope: .workrooms)
    try await waitUntil { answers.asked.count == 3 }
    guard case .sheet(.delete(project: true), let mixed, true) = answers.asked[2] else {
      return XCTFail("the delete sheet, got \(answers.asked[2])")
    }
    XCTAssertEqual(
      Dictionary(uniqueKeysWithValues: mixed.map { ($0.key.path, $0.survives) }),
      ["a.txt": true, "b.txt": false], "only the root checkout's file survives")
    XCTAssertNotNil(projects.project(at: "/p"), "Cancel deletes nothing")

    // Every scope destroys a remote workroom, config-only too: its files can't be saved.
    let remote = Project(
      path: "/p", vcs: "git",
      workrooms: [
        Workroom(
          name: "w", path: "/p/w", vcsName: "w", warnings: [],
          host: HostDescriptor(driver: "container", id: UUID()))
      ])
    store.deleteProjectAskingUnsaved(remote, scope: .configOnly)
    try await waitUntil { answers.asked.count == 4 }
    guard case .sheet(.delete(project: true), let configOnly, true) = answers.asked[3] else {
      return XCTFail("a remote workroom's files go: the delete sheet, got \(answers.asked[3])")
    }
    XCTAssertEqual(
      Dictionary(uniqueKeysWithValues: configOnly.map { ($0.key.path, $0.survives) }),
      ["a.txt": true, "b.txt": false], "the remote workroom's file goes")
  }

  /// Two projects' same-named workrooms are two groups, each under its project's name.
  func testSameNamedWorkroomsInTwoProjectsAreTwoGroups() {
    let one = TerminalTarget(
      id: .workroom(project: "/src/one", name: "main"), title: "main", path: "/src/one/main",
      unavailability: nil)
    let two = TerminalTarget(
      id: .workroom(project: "/src/two", name: "main"), title: "main", path: "/src/two/main",
      unavailability: nil)
    XCTAssertNotEqual(FileCloseGuard.group(of: one), FileCloseGuard.group(of: two))
    XCTAssertEqual(FileCloseGuard.group(of: one).title, "one / main")
  }

  // MARK: Quitting

  /// A quit asks about every buffer with unsaved changes, grouped by the workroom its tab is in.
  func testQuitAsksAboutEveryBufferGroupedByWorkroom() async throws {
    let (store, rootTarget) = try store()
    let target = try XCTUnwrap(store.target(for: workroom))
    dirtyTab("a.txt", in: rootTarget, of: store)
    dirtyTab("b.txt", in: target, of: store)

    let unsaved = FileCloseGuard.everyUnsaved(tabs: store.allHeldTabs)
      .filter { keys.contains($0.key) }
    XCTAssertEqual(
      Set(unsaved.compactMap(\.group)),
      [FileCloseGuard.group(of: rootTarget), FileCloseGuard.group(of: target)])
    var asked: [FileCloseGuard.Question] = []
    let quits = await FileCloseGuard.resolve(unsaved, for: .quit, grouped: true) {
      asked.append($0)
      return .cancel
    }
    XCTAssertFalse(quits, "Cancel stops the quit")
    guard case .sheet(.quit, let rows, true) = asked.first else {
      return XCTFail("the grouped quit sheet, got \(asked)")
    }
    XCTAssertEqual(rows.count, 2)
  }

  // MARK: Previews

  /// A single-click never replaces a preview whose buffer is dirty: it becomes a normal tab, and
  /// the new preview opens next to it.
  func testADirtyPreviewIsKeptAndTheNewPreviewOpensBesideIt() throws {
    let (store, target) = try store()
    let preview = store.terminals.openFilePreview(
      FileDescriptor(path: "a.txt", isPreview: true), for: target)
    dirty("a.txt", in: target)

    let next = store.terminals.openFilePreview(
      FileDescriptor(path: "b.txt", isPreview: true), for: target)
    XCTAssertNotEqual(next, preview, "a new preview tab")
    let kept = try XCTUnwrap(store.terminals.tab(preview, for: target))
    XCTAssertEqual(kept.filePath, "a.txt")
    XCTAssertFalse(kept.isPreview, "the dirty preview became a normal tab")
    let order = store.terminals.allTabs(for: target).map(\.id)
    XCTAssertEqual(order.firstIndex(of: next), order.firstIndex(of: preview).map { $0 + 1 })
    XCTAssertTrue(try XCTUnwrap(store.terminals.tab(next, for: target)).isPreview)
  }

  // MARK: Removed outside the app

  /// A workroom deleted outside the app (`workroom delete` in a terminal, or its host gone) drops
  /// out of the project list, but its dirty file tabs stay open with their buffers.
  func testAWorkroomRemovedOutsideTheAppKeepsItsDirtyTabs() throws {
    let (store, _) = try store()
    let target = try XCTUnwrap(store.target(for: workroom))
    let tab = dirtyTab("a.txt", in: target, of: store)

    projects.projects = [Project(path: "/p", vcs: "git", workrooms: [])]
    XCTAssertNotNil(store.terminals.tab(tab, for: target), "its tab stays")
    XCTAssertTrue(FileDocuments.shared.isDirty(keys[0]), "with its changes")
  }

  // MARK: Markers

  /// The chip and the Open view row count a workroom's files with unsaved changes; a folded
  /// project's header sums its targets'.
  func testTheWorkroomMarksCountItsUnsavedFiles() throws {
    let (store, rootTarget) = try store()
    let target = try XCTUnwrap(store.target(for: workroom))
    XCTAssertEqual(store.workroomTabMarks(sid: workroom, target: target).unsavedFiles, 0)
    dirtyTab("a.txt", in: target, of: store)
    dirtyTab("b.txt", in: target, of: store)
    store.terminals.openFilePersistent(FileDescriptor(path: "a.txt", isPreview: false), for: target)

    XCTAssertEqual(
      store.workroomTabMarks(sid: workroom, target: target).unsavedFiles, 2,
      "two files, however many tabs show them")
    XCTAssertEqual(store.workroomTabMarks(sid: root, target: rootTarget).unsavedFiles, 0)
    FileDocuments.shared.discard(keys[0])
    XCTAssertEqual(store.workroomTabMarks(sid: workroom, target: target).unsavedFiles, 1)
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
      if Date() > deadline { return XCTFail("timed out") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
