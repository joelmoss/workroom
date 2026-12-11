import Defaults
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// Closing a file tab with unsaved changes (#896): only the last tab of a buffer asks, and the
/// answer decides the close. The questions are answered by the test seam; the saves themselves are
/// `FileDocumentsIntegrationTests`'.
@MainActor
final class FileCloseGuardTests: XCTestCase {
  private let projects = ProjectStore()
  private let section = TerminalsSection()
  private let root = SidebarID.root(project: "/p")
  private var savedSelection: String?
  private var keys: [FileDocuments.Key] = []

  override func setUp() async throws {
    try await super.setUp()
    savedSelection = Defaults[.sidebarSelection]
    projects.projects = [Project(path: "/p", vcs: "git", workrooms: [])]
  }

  override func tearDown() async throws {
    for key in keys { FileDocuments.shared.discard(key) }
    keys = []
    Defaults[.sidebarSelection] = savedSelection
    try await super.tearDown()
  }

  private func store() throws -> (AppStore, TerminalTarget) {
    let store = AppStore(projectStore: projects, terminalsSection: section)
    store.confirmOnCloseOverrideForTesting = false
    isolate(store.terminals, service: isolatedPaneSessionService())
    return (store, try XCTUnwrap(store.target(for: root)))
  }

  /// A shared buffer for `path` in `target`, with an unsaved edit.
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

  func testClosingTheLastTabAsksAndCancelKeepsItOpen() async throws {
    let (store, target) = try store()
    _ = dirty("a.txt", in: target)
    let tab = store.terminals.openFilePreview(
      FileDescriptor(path: "a.txt", isPreview: true), for: target)
    var asked: [String] = []
    store.closeFlow.askUnsavedForTesting = { name, _ in
      asked.append(name)
      return .cancel
    }

    store.requestCloseTerminalTab(tab, for: target)
    try await waitUntil { !asked.isEmpty && !store.closeFlow.isPresentingCloseConfirm }
    XCTAssertEqual(asked, ["a.txt"])
    XCTAssertNotNil(store.terminals.tab(tab, for: target), "Cancel keeps the tab")

    store.closeFlow.askUnsavedForTesting = { _, _ in .dontSave }
    store.requestCloseTerminalTab(tab, for: target)
    try await waitUntil { store.terminals.tab(tab, for: target) == nil }
    XCTAssertFalse(FileDocuments.shared.isDirty(keys[0]), "Don't Save forgets the changes")
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition() {
      if Date() > deadline { return XCTFail("timed out") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
