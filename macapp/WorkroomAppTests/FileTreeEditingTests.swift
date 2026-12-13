import WorkroomDomain
import XCTest

@testable import Workroom

/// The pieces of the Files tree's operations (#902) that need no host: names, the empty folders a
/// listing can't show, what Rename selects, and the file tabs a rename or delete changes.
@MainActor
final class FileTreeEditingTests: XCTestCase {
  func testNamesThatCantBeUsed() {
    XCTAssertNil(FileTreeEditing.problem(with: "app.rb", allowsFolders: false))
    XCTAssertNil(FileTreeEditing.problem(with: ".env", allowsFolders: false))
    XCTAssertNil(FileTreeEditing.problem(with: "a/b/c.rb", allowsFolders: true))
    XCTAssertNotNil(FileTreeEditing.problem(with: "a/b", allowsFolders: false))
    for name in [
      "", " ", "/", ".", "..", "a/./b", ".git", "a/.Git", String(repeating: "x", count: 256),
    ] {
      XCTAssertNotNil(FileTreeEditing.problem(with: name, allowsFolders: true), name)
    }
    XCTAssertEqual(FileTreeEditing.path("/a//b/", in: "src"), "src/a/b")
    XCTAssertEqual(FileTreeEditing.path("a", in: ""), "a")
  }

  /// Rename selects the name up to its extension, as Finder does.
  func testRenameSelectsTheBaseName() {
    func base(_ name: String, folder: Bool = false) -> String {
      String(name[..<FileTreeNameRow.baseNameEnd(name, isFolder: folder)])
    }
    XCTAssertEqual(base("app.rb"), "app")
    XCTAssertEqual(base("a.tar.gz"), "a.tar")
    XCTAssertEqual(base(".env"), ".env")
    XCTAssertEqual(base("Makefile"), "Makefile")
    XCTAssertEqual(base("v1.2", folder: true), "v1.2")
  }

  /// A folder the tree made shows though git lists nothing in it, and never inside an ignored
  /// folder or over a file.
  func testFoldersTheTreeMadeShowEmpty() {
    let roots = FileTreeBuilder.build(
      from: ["src/a.rb", "README"], ignored: [IgnoredEntry(path: "build", isDirectory: true)])
    let added = FileTreeBuilder.adding(
      folders: ["src/new", "lib/tasks", "build/x", "README/y"], to: roots)
    let paths = FileTreeBuilder.flatten(
      added, expanded: ["src", "lib", "lib/tasks", "build", "README"]
    ).map(\.node.path)
    XCTAssertEqual(paths, ["build", "lib", "lib/tasks", "src", "src/new", "src/a.rb", "README"])
    XCTAssertEqual(FileTreeBuilder.adding(folders: [], to: roots), roots)
  }

  /// A rename keeps the folders open in it open, under their new paths.
  func testRenameKeepsFoldersOpen() {
    let tree = FileTreeModel()
    tree.expanded = ["src", "src/lib", "srcs"]
    tree.userSelected("src/lib/a.rb")
    tree.noteRenamed(from: "src", to: "app")
    XCTAssertEqual(tree.expanded, ["app", "app/lib", "srcs"])
    XCTAssertEqual(tree.selectedPath, "app/lib/a.rb")
    tree.noteDeleted("app")
    XCTAssertEqual(tree.expanded, ["srcs"])
    XCTAssertNil(tree.selectedPath)
  }

  /// No name row starts while another's name is being saved: the first reply would end the new
  /// one, or show its error under it.
  func testNoNameRowStartsWhileOneIsBeingSaved() {
    let editing = FileTreeEditing()
    editing.begin(.rename(path: "a.rb", isFolder: false), name: "b.rb")
    editing.startCommit()
    editing.begin(.new(folder: "src", kind: .file))
    XCTAssertEqual(editing.draft, .rename(path: "a.rb", isFolder: false))
    XCTAssertEqual(editing.field.name, "b.rb")
    editing.finish(error: nil)
    editing.begin(.new(folder: "src", kind: .file))
    XCTAssertEqual(editing.draft, .new(folder: "src", kind: .file))
  }

  /// A name row starting scrolls to where it shows: the tree's top, its folder, or the row renamed.
  func testANameRowScrollsIntoView() {
    XCTAssertEqual(
      FilesPanel.nameRowScroll(.new(folder: "", kind: .file), shownFolder: "").id,
      FilesPanel.topNameRowID)
    XCTAssertEqual(
      FilesPanel.nameRowScroll(.new(folder: "src", kind: .folder), shownFolder: "").id, "src")
    XCTAssertEqual(
      FilesPanel.nameRowScroll(.rename(path: "src/a.rb", isFolder: false), shownFolder: "src").id,
      "src/a.rb")
  }

  /// A deleted item's selection goes to the row after it and everything in it, or else the row
  /// before it, so ⌘⌫ again deletes the next item.
  func testADeletedItemsSelectionGoesToItsNeighbour() {
    let roots = FileTreeBuilder.build(
      from: ["lib/x.rb", "src/a.rb", "src/b.rb", "README"], ignored: [])
    let rows = FileTreeBuilder.flatten(roots, expanded: ["src"])
    XCTAssertEqual(FileTreeModel.neighbour(of: "src", in: rows), "README")
    XCTAssertEqual(FileTreeModel.neighbour(of: "src/a.rb", in: rows), "src/b.rb")
    XCTAssertEqual(FileTreeModel.neighbour(of: "README", in: rows), "src/b.rb")
    XCTAssertEqual(FileTreeModel.neighbour(of: "lib", in: rows), "src")
    let one = FileTreeBuilder.flatten(
      FileTreeBuilder.build(from: ["only"], ignored: []), expanded: [])
    XCTAssertNil(FileTreeModel.neighbour(of: "only", in: one))
  }

  // MARK: File tabs in every window

  func testRenameRetargetsAndDeleteClosesTheTabsOfThatFolder() throws {
    let projects = ProjectStore()
    projects.projects = [Project(path: "/p", vcs: "git", workrooms: [])]
    let store = AppStore(projectStore: projects, terminalsSection: TerminalsSection())
    isolate(store.terminals, service: isolatedPaneSessionService())
    let target = try XCTUnwrap(store.target(for: .root(project: "/p")))
    let inside = store.terminals.openFilePersistent(
      FileDescriptor(path: "src/a.rb", isPreview: false), for: target)
    let nested = store.terminals.openFilePersistent(
      FileDescriptor(path: "src/lib/b.rb", isPreview: false), for: target)
    let sibling = store.terminals.openFilePersistent(
      FileDescriptor(path: "srcs/c.rb", isPreview: false), for: target)
    let tabs = WindowFileTabs(holders: { [store] })
    let scope = FileTreeScope(
      location: try .remote(host: UUID(), path: "/p"), documentDirectory: "/p",
      documentLocation: nil)
    func path(_ id: TerminalTab.ID) -> String? {
      guard case .file(let file)? = store.terminals.tab(id, for: target)?.content else {
        return nil
      }
      return file.path
    }
    tabs.retarget(in: scope, from: "src", to: "app")
    XCTAssertEqual(path(inside), "app/a.rb", "the same tab, pointed at the new path")
    XCTAssertEqual(path(nested), "app/lib/b.rb")
    XCTAssertEqual(path(sibling), "srcs/c.rb")
    tabs.close(in: scope, at: "app")
    XCTAssertNil(store.terminals.tab(inside, for: target))
    XCTAssertNil(store.terminals.tab(nested, for: target))
    XCTAssertNotNil(store.terminals.tab(sibling, for: target))
  }
}
