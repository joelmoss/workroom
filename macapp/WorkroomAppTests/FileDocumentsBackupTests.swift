import TextEngine
import WorkroomDomain
import WorkroomVCS
import XCTest

@testable import Workroom

/// Backups of unsaved buffers (#899): what is written, what a relaunch restores, and what is left
/// alone.
@MainActor
final class FileDocumentsBackupTests: FileDocumentsTestCase {
  /// A backup folder of the test's own.
  private func backupStore() throws -> FileBackupStore {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("backups-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    return FileBackupStore(folder: folder)
  }

  /// The app launched again: a new set of buffers, over the same files and backups.
  private func relaunch(_ documents: FileDocuments, _ store: FileBackupStore) -> FileDocuments {
    FileDocuments(router: documents.router, backups: store, backupInterval: .milliseconds(100))
  }

  private func backedUp(_ store: FileBackupStore) async -> [FileBackup] {
    await Task.detached { store.load() }.value
  }

  func testBackupCapturesTheRequestedRevisionBeforeFurtherTyping() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 3, length: 0), with: "😀")
    document.backUpNow()
    document.edit(in: NSRange(location: 3, length: 2), with: "two")
    XCTAssertTrue(store.flush())
    XCTAssertEqual(store.load().first?.text, "one😀")
    XCTAssertTrue(documents.flushBackups())
    XCTAssertEqual(store.load().first?.text, "onetwo")
    document.backUpNow()
    document.edit(in: NSRange(location: 3, length: 3), with: "")
    XCTAssertTrue(store.flush())
    XCTAssertTrue(store.load().isEmpty)
  }

  func testADirtyBufferComesBackAfterARelaunchAndUndoTakesItBackToTheFile() async throws {
    for route in [Route.local, .host] {
      let store = try backupStore()
      let (documents, root, location) = try await documents(
        ["a.txt": Data("one\ntwo\n".utf8)], route: route, backups: store)
      let document = await open("a.txt", documents, root, location)
      document.edit(in: NSRange(location: 4, length: 3), with: "2")
      let written = await waitUntil { await self.backedUp(store).count == 1 }
      XCTAssertTrue(written, "\(route)")
      let found = await backedUp(store)
      let backup = try XCTUnwrap(found.first)
      XCTAssertEqual(backup.text, "one\n2\n")
      XCTAssertEqual(backup.key, key("a.txt", root, location))

      let again = relaunch(documents, store)
      let restored = await again.restoreBackups { { _ in .restore } }.value
      XCTAssertEqual(restored, [key("a.txt", root, location)], "\(route)")
      let back = await open("a.txt", again, root, location)
      XCTAssertEqual(back.text as String, "one\n2\n", "\(route)")
      XCTAssertTrue(back.isDirty)
      XCTAssertEqual(back.disk, .inStep)
      XCTAssertGreaterThan(back.edits, 0, "a restored tab is no preview")

      let view = View(back)
      view.textView.perform(NSSelectorFromString("undo:"), with: nil)
      XCTAssertEqual(back.text as String, "one\ntwo\n", "\(route)")
      XCTAssertFalse(back.isDirty)
      XCTAssertTrue(store.flush())
      let removed = await backedUp(store)
      XCTAssertEqual(removed, [], "clean again: the backup goes")
      withExtendedLifetime(view) {}
    }
  }

  func testABackupWaitsForTheIntervalAndFlushWritesItAtOnce() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let slow = FileDocuments(
      router: documents.router, backups: store, backupInterval: .seconds(60))
    let document = await open("a.txt", slow, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertTrue(store.flush())
    let early = await backedUp(store)
    XCTAssertEqual(early, [], "nothing until the interval has passed")
    XCTAssertTrue(slow.flushBackups())
    let flushed = await backedUp(store)
    XCTAssertEqual(flushed.map(\.text), ["xone\n"])
  }

  func testSavingOrDiscardingABufferRemovesItsBackup() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8), "b.txt": Data("two\n".utf8)], route: .local, backups: store)
    let a = await open("a.txt", documents, root, location)
    let b = await open("b.txt", documents, root, location)
    a.edit(in: NSRange(location: 0, length: 0), with: "x")
    b.edit(in: NSRange(location: 0, length: 0), with: "y")
    XCTAssertTrue(documents.flushBackups())
    let both = await backedUp(store)
    XCTAssertEqual(both.count, 2)
    await a.save()?.value
    documents.discard(b.key)
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  func testABackupWhoseWorkroomIsGoneIsRemovedNotRestored() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertTrue(documents.flushBackups())
    let again = relaunch(documents, store)
    // The workrooms never loaded: nothing is known, so nothing goes.
    let unknown = await again.restoreBackups { nil }.value
    XCTAssertEqual(unknown, [])
    XCTAssertTrue(store.flush())
    let kept = await backedUp(store)
    XCTAssertEqual(kept.count, 1)

    // Its workroom can't be judged now (a volume not mounted): kept, and not restored.
    let held = relaunch(documents, store)
    let notYet = await held.restoreBackups { { _ in .keep } }.value
    XCTAssertEqual(notYet, [])
    XCTAssertNil(held.existing(document.key))
    XCTAssertTrue(store.flush())
    let stillKept = await backedUp(store)
    XCTAssertEqual(stillKept.count, 1)

    let restored = await relaunch(documents, store).restoreBackups { { _ in .remove } }.value
    XCTAssertEqual(restored, [])
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  /// A buffer let go with Don't Save while still dirty backs up nothing more: its edits don't
  /// come back on the next launch (#899 review).
  func testABufferLetGoWritesNoBackup() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    documents.discard(document.key)
    // Still dirty, as after a save that failed once the tab was closed.
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  /// What isn't a backup of this build's, at a backup's name, is never replaced or removed; the
  /// backup counts as not written, so a quit that relies on it asks (#899 review).
  func testABackupNeverReplacesOrRemovesWhatIsntOurs() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
    let foreign = store.folder.appendingPathComponent(FileBackupStore.fileName(for: document.key))
    try Data(#"{"format":99}"#.utf8).write(to: foreign)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertFalse(documents.flushBackups(), "the backup couldn't be written")
    documents.discard(document.key)
    XCTAssertTrue(store.flush())
    XCTAssertEqual(try Data(contentsOf: foreign), Data(#"{"format":99}"#.utf8))
  }

  /// A local backup's folder: there, it is restored; gone, it is removed, unless its workroom is
  /// still listed or its volume isn't mounted, when it is kept (#899 review).
  func testALocalBackupIsRemovedOnlyWhenItsFolderIsSurelyGone() throws {
    let root = try gitRepo()
    func verdict(_ directory: String, _ projects: [Project] = [], volumes: String = "/Volumes")
      -> FileBackupVerdict
    {
      LaunchBackups.verdict(
        on: FileDocuments.Key(directory: directory, path: "a.txt", location: nil), in: projects,
        volumes: volumes)
    }
    XCTAssertEqual(verdict(root.path), .restore)
    let gone = root.appendingPathComponent("gone").path
    XCTAssertEqual(verdict(gone), .remove)
    XCTAssertEqual(verdict(gone, [Project(path: gone, vcs: "git", workrooms: [])]), .keep)
    // On a volume: its mount point there means the folder is gone; not there, not mounted yet.
    XCTAssertEqual(
      verdict(root.path + "/gone", volumes: root.deletingLastPathComponent().path),
      .remove)
    XCTAssertEqual(verdict("/Volumes/NoSuchDrive-\(UUID())/work"), .keep)
  }

  /// The file changed, or went, while the app was gone: the restored buffer says so, as #897's
  /// banners do, and a file that now holds the backed-up text makes it clean.
  func testARestoreOverAChangedOrDeletedFileShowsItOnDisk() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8), "b.txt": Data("two\n".utf8), "c.txt": Data("three\n".utf8)],
      route: .local, backups: store)
    for path in ["a.txt", "b.txt", "c.txt"] {
      let document = await open(path, documents, root, location)
      document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    }
    XCTAssertTrue(documents.flushBackups())
    try write("theirs\n", to: "a.txt", in: root)
    try FileManager.default.removeItem(at: root.appendingPathComponent("b.txt"))
    try write("mine three\n", to: "c.txt", in: root)

    let again = relaunch(documents, store)
    _ = await again.restoreBackups { { _ in .restore } }.value
    let a = await open("a.txt", again, root, location)
    XCTAssertEqual(a.text as String, "mine one\n")
    XCTAssertEqual(a.disk, .changed(FileContents.sha256(of: Data("theirs\n".utf8))))
    XCTAssertEqual(a.diskText, "theirs\n")
    XCTAssertTrue(a.isDirty)
    let b = await open("b.txt", again, root, location)
    XCTAssertEqual(b.text as String, "mine two\n")
    XCTAssertEqual(b.disk, .deleted)
    XCTAssertTrue(b.isDirty)
    await b.save()?.value
    XCTAssertEqual(try disk("b.txt", in: root), "mine two\n", "Save creates it again")
    let c = await open("c.txt", again, root, location)
    XCTAssertFalse(c.isDirty, "the file holds the backed-up text")
    XCTAssertEqual(c.disk, .inStep)

    // Keep Mine, then save: the changed file is replaced.
    a.keepMine()
    await a.save()?.value
    XCTAssertEqual(try disk("a.txt", in: root), "mine one\n")
    XCTAssertTrue(store.flush())
    let none = await backedUp(store)
    XCTAssertEqual(none, [])
  }

  func testTextKeptOverBinaryContentsStillSavesAfterRestore() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .local, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "mine ")
    let binary = Data([0, 1, 2])
    try binary.write(to: root.appendingPathComponent("a.txt"))
    await document.checkDisk()
    XCTAssertEqual(document.disk, .changed(FileContents.sha256(of: binary)))
    document.keepMine()
    XCTAssertTrue(documents.flushBackups())

    let again = relaunch(documents, store)
    _ = await again.restoreBackups { { _ in .restore } }.value
    let restored = await open("a.txt", again, root, location)
    XCTAssertTrue(restored.isEditable)
    XCTAssertTrue(restored.isDirty)
    XCTAssertEqual(restored.disk, .inStep)
    await saved(restored)
    XCTAssertFalse(restored.isDirty)
    XCTAssertEqual(try disk("a.txt", in: root), "mine one\n")
  }

  /// A host that can't be reached at launch: the text comes back, dirty, and is checked against
  /// the file once it can be read.
  func testARestoreThatCantReadTheFileShowsTheTextDirty() async throws {
    let store = try backupStore()
    let (documents, root, location) = try await documents(
      ["a.txt": Data("one\n".utf8)], route: .host, backups: store)
    let document = await open("a.txt", documents, root, location)
    document.edit(in: NSRange(location: 0, length: 0), with: "x")
    XCTAssertTrue(documents.flushBackups())
    // A router that knows no host: every read fails as for one offline.
    let again = FileDocuments(
      router: RepositoryRouter(connections: HostConnectionManager()),
      backups: store, backupInterval: .milliseconds(100))
    _ = await again.restoreBackups { { _ in .restore } }.value
    let back = await open("a.txt", again, root, location)
    XCTAssertEqual(back.status, .ready)
    XCTAssertEqual(back.text as String, "xone\n")
    XCTAssertTrue(back.isDirty)
    XCTAssertEqual(back.disk, .inStep)
  }
}
