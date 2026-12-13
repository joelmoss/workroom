import Combine
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// A file opened to work on asks for the keyboard on its tab (`TerminalTab.takesKeyboard`): a
/// deliberate open does, a single-click preview in the Files tree doesn't. The request stays until
/// the text takes the keyboard, however long the file takes to load, and goes when focus moves to
/// another tab, so it never takes the keyboard later.
@MainActor
final class FileTabKeyboardTests: XCTestCase {
  private let room = TerminalTarget(
    id: .workroom(project: "/p", name: "main"), title: "main", path: "/p/main",
    unavailability: nil)

  private func panes() -> TerminalPanes {
    let panes = TerminalPanes()
    panes.recentFiles = RecentFiles(load: { nil }, didChange: {})
    return panes
  }

  private func file(_ path: String, preview: Bool = false) -> FileDescriptor {
    FileDescriptor(path: path, isPreview: preview)
  }

  // MARK: The tab's request

  /// The request waits on the tab, with no time limit, until the view says it took the keyboard.
  func testARequestStaysUntilTheTextTakesTheKeyboard() {
    let panes = panes()
    let id = panes.openFilePersistent(file("a.swift"), takesKeyboard: true, for: room)
    XCTAssertEqual(panes.tab(id, for: room)?.takesKeyboard, true)

    panes.setTakesKeyboard(false, forTab: id, in: room)
    XCTAssertEqual(panes.tab(id, for: room)?.takesKeyboard, false)
  }

  /// Opening the file whose tab is already focused still asks, as a change to the tab, so a view
  /// already on screen redraws and takes it.
  func testOpeningTheFocusedFileAgainAsksAgain() {
    let panes = panes()
    let id = panes.openFilePersistent(file("a.swift"), takesKeyboard: true, for: room)
    panes.setTakesKeyboard(false, forTab: id, in: room)
    XCTAssertEqual(panes.focusedTab(for: room)?.id, id)

    let changed = expectation(description: "the panes change")
    changed.assertForOverFulfill = false
    let watch = panes.paneWillChange.sink { changed.fulfill() }
    defer { watch.cancel() }
    XCTAssertEqual(panes.openFilePersistent(file("a.swift"), takesKeyboard: true, for: room), id)
    wait(for: [changed], timeout: 1)
    XCTAssertEqual(panes.tab(id, for: room)?.takesKeyboard, true)
  }

  /// Focus moving to another tab drops a request the tab never used (a Markdown preview, a file
  /// left while it loaded): coming back to it later doesn't take the keyboard.
  func testFocusMovingAwayDropsTheRequest() {
    let panes = panes()
    let first = panes.openFilePersistent(file("a.md"), takesKeyboard: true, for: room)
    let second = panes.openFilePersistent(file("b.swift"), for: room)
    XCTAssertEqual(panes.tab(first, for: room)?.takesKeyboard, false)
    XCTAssertEqual(panes.tab(second, for: room)?.takesKeyboard, false)

    panes.focus(first, for: room)
    XCTAssertEqual(panes.tab(first, for: room)?.takesKeyboard, false)
  }

  /// A preview that replaces one whose request was never used (Changes' Open File on a Markdown
  /// file, which opens rendered) doesn't inherit it: a single click in Files then leaves the
  /// keyboard in the tree.
  func testAPreviewReplacingAnUnusedRequestDropsIt() {
    let panes = panes()
    let id = panes.openFilePreview(
      file("README.md", preview: true), takesKeyboard: true, for: room)
    XCTAssertEqual(panes.tab(id, for: room)?.takesKeyboard, true)

    XCTAssertEqual(panes.openFilePreview(file("a.swift", preview: true), for: room), id)
    XCTAssertEqual(panes.tab(id, for: room)?.takesKeyboard, false)
  }

  /// A preview opened without asking leaves the keyboard alone.
  func testAPreviewWithoutTheRequestDoesNotAsk() {
    let panes = panes()
    let id = panes.openFilePreview(file("a.swift", preview: true), for: room)
    XCTAssertEqual(panes.tab(id, for: room)?.takesKeyboard, false)
  }

  /// `workroom open` and ⌘-click ask only when they focus the tab.
  func testOpenByPathAsksOnlyWhenItFocuses() {
    let panes = panes()
    let focused = panes.openFileByPath(
      file("a.swift"), beside: nil, on: nil, focus: true, reveal: nil, for: room
    ).tab
    XCTAssertEqual(panes.tab(focused, for: room)?.takesKeyboard, true)
    let background = panes.openFileByPath(
      file("b.swift"), beside: nil, on: nil, focus: false, reveal: nil, for: room
    ).tab
    XCTAssertEqual(panes.tab(background, for: room)?.takesKeyboard, false)
  }

  // MARK: The openers

  private func makeStore() -> AppStore {
    let store = AppStore()
    store.terminals.makeView = { _, cwd, _ in GhosttySurfaceView(workingDirectory: cwd) }
    store.projectStore.projects = [
      Project(
        path: "/p", vcs: "git",
        workrooms: [Workroom(name: "main", path: "/p/main", vcsName: "git", warnings: [])])
    ]
    store.selectedTargetID = .workroom(project: "/p", name: "main")
    return store
  }

  /// Whether the store's focused tab is a file tab showing `path` that asks for the keyboard.
  private func focusedFileAsks(_ path: String, in store: AppStore) throws -> Bool {
    let target = try XCTUnwrap(store.selectedTarget)
    let tab = try XCTUnwrap(store.terminals.focusedTab(for: target))
    XCTAssertEqual(tab.filePath, path)
    return tab.takesKeyboard
  }

  func testGoToFileAsks() throws {
    let store = makeStore()
    let target = try XCTUnwrap(store.selectedTarget)
    store.openFoundFile(path: "a.swift", root: nil, reveal: nil, in: target)
    XCTAssertTrue(try focusedFileAsks("a.swift", in: store))
  }

  func testOpeningFromFilesToKeepAsks() throws {
    let store = makeStore()
    store.openFilePersistent(path: "a.swift")
    XCTAssertTrue(try focusedFileAsks("a.swift", in: store))
  }

  func testOpenFileFromChangesAsks() throws {
    let store = makeStore()
    store.openChangedFileInApp(ChangedFile(path: "a.swift", change: .modified))
    XCTAssertTrue(try focusedFileAsks("a.swift", in: store))
  }

  /// A single click in the Files tree previews the file and leaves the keyboard in the tree, so
  /// the arrow keys go on moving through it.
  func testAPreviewFromFilesDoesNotAsk() throws {
    let store = makeStore()
    store.openFilePreview(path: "a.swift")
    XCTAssertFalse(try focusedFileAsks("a.swift", in: store))
  }
}
