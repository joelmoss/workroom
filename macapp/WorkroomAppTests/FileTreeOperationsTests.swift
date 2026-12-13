import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// The Files tree's operations (#902), through a scripted `FileOperating` and a recording Trash:
/// what each asks the host to do, what it does to the tree's name row, and how it keeps file tabs
/// and their buffers (`FileDocuments`) in step. The daemon's side is `file.rs`'s tests; the real
/// round trip is `DaemonFileIntegrationTests`.
@MainActor
final class FileTreeOperationsTests: XCTestCase {
  /// Records each call and answers it with `answer`.
  private final class Operator: FileOperating, @unchecked Sendable {
    var calls: [String] = []
    var canOperate = true
    var answer: (String) throws -> String = { $0.components(separatedBy: " ").last ?? "" }
    /// Runs before each answer: a slow host.
    var gate: (@MainActor () async -> Void)?

    @MainActor private func call(_ text: String) async throws -> String {
      calls.append(text)
      await gate?()
      return try answer(text)
    }
    func createFile(path: String) async throws -> String { try await call("createFile \(path)") }
    func createDirectory(path: String) async throws -> String {
      try await call("createDirectory \(path)")
    }
    func rename(path: String, to: String) async throws -> String {
      try await call("rename \(path) \(to)")
    }
    func duplicate(path: String) async throws -> String { try await call("duplicate \(path)") }
    func delete(path: String) async throws -> String { try await call("delete \(path)") }
  }

  private final class Tabs: FileTreeTabs {
    var retargeted: [(String, String)] = []
    var closed: [String] = []
    func retarget(in scope: FileTreeScope, from old: String, to new: String) {
      retargeted.append((old, new))
    }
    func close(in scope: FileTreeScope, at path: String) { closed.append(path) }
  }

  private final class Trasher: Trashing, @unchecked Sendable {
    var trashed: [URL] = []
    func trash(_ url: URL) throws { trashed.append(url) }
  }

  private var root: URL!
  private let host = Operator()
  private let tabs = Tabs()
  private let trasher = Trasher()
  private let documents = FileDocuments(router: RepositoryRouter())
  private var asked: [FileCloseGuard.Question] = []
  private var unsavedAnswer: FileCloseGuard.Choice = .cancel
  private var deleteQuestions: [FileDeleteQuestion] = []
  private var deleteAnswer = false
  private var errors: [(String, String)] = []
  private var announced: [String] = []
  private var movedBuffers: [(from: FileDocuments.Key, to: FileDocuments.Key)] = []
  private var opened: [String] = []
  private var tree: FileTreeModel!
  private var localLocation: RepositoryLocation!
  private var operations: FileTreeOperations!

  override func setUp() async throws {
    try await super.setUp()
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("FileTreeOperationsTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
    try Data("a\n".utf8).write(to: root.appendingPathComponent("src/a.rb"))
    localLocation = try await RepositoryLocation.local(root.path)
    tree = FileTreeModel()
    var environment = FileTreeOperations.Environment()
    environment.fileOperator = { [host] _ in host }
    environment.trasher = trasher
    environment.documents = documents
    environment.tabs = tabs
    environment.movedBuffers = { [weak self] in self?.movedBuffers += $0 }
    environment.askUnsaved = { [weak self] question in
      self?.asked.append(question)
      return self?.unsavedAnswer ?? .cancel
    }
    environment.confirmDelete = { [weak self] question in
      self?.deleteQuestions.append(question)
      return self?.deleteAnswer ?? false
    }
    environment.showError = { [weak self] in self?.errors.append(($0, $1)) }
    environment.announce = { [weak self] in self?.announced.append($0) }
    environment.openFile = { [weak self] path, _ in self?.opened.append(path) }
    operations = FileTreeOperations(tree: tree, environment: environment)
    // The tree shows the files each test acts on, as the window's does (`fileTreeScope`).
    tree.activate(location: localLocation)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: root)
    try await super.tearDown()
  }

  private var local: FileTreeScope {
    FileTreeScope(location: localLocation, documentDirectory: root.path, documentLocation: nil)
  }

  private let remoteHost = UUID()

  private var remote: FileTreeScope {
    let location = try! RepositoryLocation.remote(host: remoteHost, path: "/srv/app")
    return FileTreeScope(
      location: location, documentDirectory: "/srv/app", documentLocation: location)
  }

  /// A buffer of `path` with an unsaved edit.
  @discardableResult
  private func dirty(_ path: String, in scope: FileTreeScope) -> FileDocument {
    let document = documents.document(for: scope.key(path))
    document.apply(FileContents(data: Data("text\n".utf8), access: .writable))
    document.edit(in: NSRange(location: 0, length: 0), with: "more ")
    XCTAssertTrue(document.isDirty)
    return document
  }

  private func clean(_ path: String, in scope: FileTreeScope) -> FileDocument {
    let document = documents.document(for: scope.key(path))
    document.apply(FileContents(data: Data("text\n".utf8), access: .writable))
    return document
  }

  // MARK: New File and New Folder

  func testNewFileMakesItInItsFolderAndOpensIt() async {
    tree.editing.begin(.new(folder: "src", kind: .file))
    tree.editing.field.name = "b.rb"
    await operations.commitDraft(local)
    XCTAssertEqual(host.calls, ["createFile src/b.rb"])
    XCTAssertEqual(opened, ["src/b.rb"], "a new file opens in a file tab")
    XCTAssertNil(tree.editing.draft, "the name row goes")
    XCTAssertEqual(announced, ["Created b.rb"])
  }

  /// A name with slashes makes the folders on its way (Q11).
  func testANewNameWithSlashesMakesItsFolders() async {
    tree.editing.begin(.new(folder: "", kind: .folder))
    tree.editing.field.name = "lib//tasks/"
    await operations.commitDraft(local)
    XCTAssertEqual(host.calls, ["createDirectory lib/tasks"])
    XCTAssertEqual(opened, [], "a folder opens no tab")
  }

  func testATakenNameStaysWithItsErrorUnderTheField() async {
    host.answer = { _ in throw FileServiceError.exists("src/a.rb") }
    tree.editing.begin(.new(folder: "src", kind: .file))
    tree.editing.field.name = "a.rb"
    await operations.commitDraft(local)
    XCTAssertEqual(tree.editing.draft, .new(folder: "src", kind: .file), "the row stays")
    XCTAssertEqual(tree.editing.field.error, "“a.rb” already exists. Choose another name.")
    XCTAssertEqual(errors.count, 0, "a name the user can fix is no alert")
    XCTAssertEqual(opened, [])
  }

  func testANameThatCantBeUsedIsNeverSent() async {
    for name in ["", "  ", "..", "a/../b", ".git", "x/.GIT/y"] {
      tree.editing.begin(.new(folder: "", kind: .file))
      tree.editing.field.name = name
      await operations.commitDraft(local)
      XCTAssertNotNil(tree.editing.field.error, name)
    }
    XCTAssertEqual(host.calls, [])
  }

  /// A failure that isn't the name's is an alert, and the row goes.
  /// The daemon's refusals read as sentences, not as its wire text.
  func testTheDaemonsRefusalsReadAsSentences() {
    XCTAssertEqual(
      FileTreeOperations.message(for: FileServiceError.refused("tree/locked is not readable")),
      "You don't have permission to read “tree/locked”.")
    XCTAssertEqual(
      FileTreeOperations.message(
        for: FileServiceError.refused(
          "this volume can't rename without risking replacing a file")),
      "Its volume can't rename without risking replacing another file, so Workroom doesn't "
        + "rename there.")
    XCTAssertEqual(
      FileTreeOperations.message(for: FileServiceError.refused("not writable")),
      "You don't have permission to change it.")
  }

  func testAnOfflineHostIsAnAlert() async {
    host.answer = { _ in throw FileSaveFailure.hostOffline }
    tree.activate(location: remote.location)
    tree.editing.begin(.new(folder: "", kind: .file))
    tree.editing.field.name = "b.rb"
    await operations.commitDraft(remote)
    XCTAssertNil(tree.editing.draft)
    XCTAssertEqual(errors.map(\.0), ["Couldn't create the file"])
    XCTAssertEqual(errors.first?.1, "The host is offline. Try again once it's connected.")
  }

  // MARK: Rename

  /// A renamed file's buffer moves with its unsaved changes, and its tabs follow (Q7).
  func testRenameMovesTheBufferWithItsUnsavedChanges() async {
    let document = dirty("src/a.rb", in: local)
    tree.editing.begin(.rename(path: "src/a.rb", isFolder: false), name: "a.rb")
    tree.editing.field.name = "b.py"
    await operations.commitDraft(local)
    XCTAssertEqual(host.calls, ["rename src/a.rb src/b.py"])
    XCTAssertTrue(documents.isDirty(local.key("src/b.py")), "the changes moved")
    XCTAssertFalse(documents.isDirty(local.key("src/a.rb")))
    XCTAssertTrue(documents.existing(local.key("src/b.py")) === document, "one buffer, moved")
    XCTAssertEqual(document.key.path, "src/b.py")
    XCTAssertEqual(document.grammar, .python, "it colours by its new name (Q16)")
    XCTAssertEqual(tabs.retargeted.map(\.0), ["src/a.rb"])
    XCTAssertEqual(tabs.retargeted.map(\.1), ["src/b.py"])
    XCTAssertEqual(movedBuffers.map(\.to), [local.key("src/b.py")], "the waits on it follow")
    XCTAssertEqual(announced, ["Renamed to b.py"])
    documents.discard(local.key("src/b.py"))
  }

  /// A buffer opened from a subfolder's tree (a breadcrumb away from the tree that renames it) is
  /// the same file, so it follows the rename; one opened under the renamed folder itself has that
  /// folder move under it (Codex on #945).
  func testRenameFindsBuffersOpenedFromAnotherFolderOfTheTree() async {
    func key(_ directory: String, _ path: String) -> FileDocuments.Key {
      FileDocuments.Key(directory: directory, path: path, location: nil)
    }
    let sub = root.path + "/src"
    let fromSubfolder = documents.document(for: key(sub, "a.rb"))
    fromSubfolder.apply(FileContents(data: Data("text\n".utf8), access: .writable))
    fromSubfolder.edit(in: NSRange(location: 0, length: 0), with: "more ")
    tree.editing.begin(.rename(path: "src/a.rb", isFolder: false), name: "a.rb")
    tree.editing.field.name = "b.rb"
    await operations.commitDraft(local)
    XCTAssertTrue(documents.isDirty(key(sub, "b.rb")), "the subfolder's buffer moved")
    XCTAssertEqual(fromSubfolder.key, key(sub, "b.rb"))

    tree.editing.begin(.rename(path: "src", isFolder: true), name: "src")
    tree.editing.field.name = "lib"
    await operations.commitDraft(local)
    XCTAssertEqual(fromSubfolder.key, key(root.path + "/lib", "b.rb"), "its folder moved with it")
    documents.discard(fromSubfolder.key)
  }

  /// The key of a file opened from a folder follows a rename of the file, of a folder it is in,
  /// and of the folder its path is relative to.
  func testAKeyFollowsARenameFromAnyFolder() {
    let file = FileDocuments.Key(directory: "/s/sub", path: "a.txt", location: nil)
    XCTAssertEqual(file.moved(from: "/s/sub/a.txt", to: "/s/sub/b.txt")?.path, "b.txt")
    XCTAssertEqual(file.moved(from: "/s/sub", to: "/s/top")?.directory, "/s/top")
    XCTAssertNil(file.moved(from: "/s/subway", to: "/s/x"), "a name that only starts the same")
    XCTAssertNil(file.moved(from: "/s/sub/a.txt.bak", to: "/s/x"))
  }

  /// A renamed folder takes every buffer inside it along.
  func testRenamingAFolderMovesEveryBufferInIt() async {
    dirty("src/a.rb", in: local)
    _ = clean("src/lib/c.rb", in: local)
    _ = clean("srcs/d.rb", in: local)
    tree.editing.begin(.rename(path: "src", isFolder: true), name: "src")
    tree.editing.field.name = "app"
    await operations.commitDraft(local)
    XCTAssertEqual(
      documents.keys(at: "app", in: root.path, location: nil).map(\.path),
      ["app/a.rb", "app/lib/c.rb"])
    XCTAssertNotNil(documents.existing(local.key("srcs/d.rb")), "a sibling's name only starts so")
    XCTAssertTrue(documents.isDirty(local.key("app/a.rb")))
    for key in documents.keys(at: "", in: root.path, location: nil) { documents.discard(key) }
  }

  /// A buffer with unsaved changes already at the new name refuses it, before anything moves.
  func testRenameOntoAnUnsavedBufferIsRefused() async {
    dirty("src/b.rb", in: local)
    tree.editing.begin(.rename(path: "src/a.rb", isFolder: false), name: "a.rb")
    tree.editing.field.name = "b.rb"
    await operations.commitDraft(local)
    XCTAssertEqual(
      tree.editing.field.error,
      "“b.rb” has unsaved changes in an open tab. Close it, or choose another name.")
    XCTAssertEqual(host.calls, [])
    documents.discard(local.key("src/b.rb"))
  }

  /// The user moves to another workroom while a host makes the file: the file is made there, but
  /// the tree shown now, its name row and its tabs are left alone.
  func testMovingToAnotherTreeMidOperationLeavesItAlone() async throws {
    var release: CheckedContinuation<Void, Never>?
    host.gate = { await withCheckedContinuation { release = $0 } }
    tree.editing.begin(.new(folder: "src", kind: .file))
    tree.editing.field.name = "b.rb"
    let commit = Task { await operations.commitDraft(local) }
    while release == nil { await Task.yield() }

    let other = FileManager.default.temporaryDirectory
      .appendingPathComponent("FileTreeOperationsTests-other-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: other) }
    tree.activate(location: try await RepositoryLocation.local(other.path))
    tree.editing.begin(.new(folder: "", kind: .folder))
    tree.editing.field.name = "half-typed"
    release?.resume()
    await commit.value

    XCTAssertEqual(host.calls, ["createFile src/b.rb"])
    XCTAssertEqual(opened, [], "no tab opens in the other workroom")
    XCTAssertEqual(tree.editing.draft, .new(folder: "", kind: .folder), "its draft stays")
    XCTAssertEqual(tree.editing.field.name, "half-typed")
    XCTAssertEqual(announced, ["Created b.rb"])
  }

  func testRenameRefusesASlashAndKeepsAnUnchangedName() async {
    tree.editing.begin(.rename(path: "src/a.rb", isFolder: false), name: "a.rb")
    tree.editing.field.name = "lib/a.rb"
    await operations.commitDraft(local)
    XCTAssertEqual(
      tree.editing.field.error,
      "A name can't contain “/”. Moving to another folder isn't supported.")
    tree.editing.field.name = "a.rb"
    await operations.commitDraft(local)
    XCTAssertNil(tree.editing.draft, "the same name renames nothing")
    XCTAssertEqual(host.calls, [])
  }

  // MARK: Duplicate

  func testDuplicateTakesTheNameTheHostPicked() async {
    host.answer = { _ in "src/a copy.rb" }
    await operations.duplicate("src/a.rb", local)
    XCTAssertEqual(host.calls, ["duplicate src/a.rb"])
    XCTAssertEqual(announced, ["Created a copy.rb"])
    XCTAssertFalse(tree.editing.isBusy("src/a.rb"), "busy only while it runs")
  }

  // MARK: Delete on this Mac: the Bin

  func testMoveToBinAsksNothingWhenNothingIsUnsaved() async throws {
    let document = clean("src/a.rb", in: local)
    await operations.delete("src/a.rb", isFolder: false, local)
    XCTAssertEqual(asked, [], "Put Back can undo it")
    XCTAssertEqual(
      trasher.trashed.map(\.lastPathComponent), ["a.rb"], "to the Bin, not the daemon")
    XCTAssertEqual(host.calls, [])
    XCTAssertEqual(tabs.closed, ["src/a.rb"])
    XCTAssertNil(documents.existing(local.key("src/a.rb")), "its buffer goes")
    XCTAssertTrue(document.isEvictable, "let go")
    XCTAssertEqual(announced, ["Moved a.rb to the Bin"])
  }

  /// Unsaved changes get Discard or Cancel, never Save (Q7).
  func testMoveToBinAsksAboutUnsavedChangesWithoutSave() async {
    dirty("src/a.rb", in: local)
    unsavedAnswer = .cancel
    await operations.delete("src", isFolder: true, local)
    XCTAssertEqual(asked, [.unsaved(name: "a.rb", purpose: .moveToBin)])
    XCTAssertEqual(trasher.trashed, [], "Cancel keeps it")
    XCTAssertTrue(documents.isDirty(local.key("src/a.rb")))
    unsavedAnswer = .dontSave
    await operations.delete("src", isFolder: true, local)
    XCTAssertEqual(trasher.trashed.map(\.lastPathComponent), ["src"])
    XCTAssertNil(documents.existing(local.key("src/a.rb")), "Discard drops the changes")
  }

  func testAFailedMoveKeepsTheBuffers() async {
    dirty("src/a.rb", in: local)
    unsavedAnswer = .dontSave
    await operations.delete("src/gone.rb", isFolder: false, local)
    XCTAssertEqual(errors.map(\.0), ["Couldn't delete “gone.rb”"])
    XCTAssertTrue(documents.isDirty(local.key("src/a.rb")))
    documents.discard(local.key("src/a.rb"))
  }

  // MARK: Delete on a host: for good, after one question

  /// One question, which lists the unsaved files the delete drops (Q6, Q18).
  func testAHostDeleteAsksOnceListingUnsavedFiles() async {
    tree.activate(location: remote.location)
    dirty("src/a.rb", in: remote)
    deleteAnswer = false
    await operations.delete("src", isFolder: true, remote)
    XCTAssertEqual(deleteQuestions.map(\.name), ["src"])
    XCTAssertEqual(deleteQuestions.first?.isFolder, true)
    XCTAssertEqual(deleteQuestions.first?.unsaved.map(\.key.path), ["src/a.rb"])
    XCTAssertEqual(asked, [], "no second question")
    XCTAssertEqual(host.calls, [], "Cancel deletes nothing")
    deleteAnswer = true
    await operations.delete("src", isFolder: true, remote)
    XCTAssertEqual(host.calls, ["delete src"])
    XCTAssertEqual(trasher.trashed, [], "a host has no Bin")
    XCTAssertNil(documents.existing(remote.key("src/a.rb")))
    XCTAssertEqual(announced, ["Deleted src"])
  }

  // MARK: Availability

  func testAnOldHostIsSaidToBeTooOld() async {
    host.canOperate = false
    tree.activate(location: localLocation)
    await operations.checkAvailability(local)
    XCTAssertEqual(
      tree.editing.unavailableReason,
      "The host's Workroom is too old to change files. Update Workroom on the host.")
  }
}
