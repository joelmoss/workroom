import XCTest

@testable import Workroom

/// A file tab shows a file it has read before in its first frame (#895): switching back to a tab,
/// or pointing the preview tab at a file again, shows no blank frame while the file is read again.
@MainActor
final class FileTextCacheTests: XCTestCase {
  private var directory: URL!

  override func setUp() async throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("FileTextCacheTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try write("a.swift", "let a = 1\n")
    try write("b.swift", "let b = 2\n")
  }

  override func tearDown() async throws {
    try FileManager.default.removeItem(at: directory)
  }

  private func write(_ name: String, _ text: String) throws {
    try Data(text.utf8).write(to: directory.appendingPathComponent(name))
  }

  private func key(_ path: String) -> FileTextCache.Key {
    FileTextCache.Key(directory: directory.path, path: path, location: nil)
  }

  private func load(_ path: String, in loader: FileContentLoader) async {
    _ = await loader.load(path: path, directory: directory.path, location: nil)
  }

  private func text(_ state: LoadState<FileContentLoader.Text>) -> FileContentLoader.Text? {
    if case .loaded(let text) = state { return text }
    return nil
  }

  func testAFileNotReadYetShowsLoading() {
    let loader = FileContentLoader(cache: FileTextCache())
    XCTAssertNil(text(loader.shown(for: key("a.swift"))))
  }

  func testAFileReadBeforeShowsAtOnce() async throws {
    let cache = FileTextCache()
    await load("a.swift", in: FileContentLoader(cache: cache))

    // A tab switched back to: a new viewer, with nothing read yet.
    let loader = FileContentLoader(cache: cache)
    XCTAssertEqual(text(loader.shown(for: key("a.swift")))?.content, "let a = 1\n")

    // The preview tab pointed at another file, then back: a.swift shows before it is read again.
    await load("b.swift", in: loader)
    let shown = try XCTUnwrap(text(loader.shown(for: key("a.swift"))))
    XCTAssertEqual(shown.content, "let a = 1\n")

    // Read again and unchanged: the same text, so the view doesn't set it again.
    await load("a.swift", in: loader)
    XCTAssertTrue(text(loader.shown(for: key("a.swift"))) === shown)
  }

  func testAFileChangedOnDiskShowsItsNewText() async throws {
    let cache = FileTextCache()
    let loader = FileContentLoader(cache: cache)
    await load("a.swift", in: loader)
    let old = try XCTUnwrap(text(loader.state))
    try write("a.swift", "let a = 3\n")
    await load("a.swift", in: loader)
    let new = try XCTUnwrap(text(loader.state))
    XCTAssertFalse(new === old)
    XCTAssertEqual(new.content, "let a = 3\n")
    XCTAssertTrue(text(FileContentLoader(cache: cache).shown(for: key("a.swift"))) === new)
  }

  func testAFileThatIsNoLongerTextLeavesTheCache() async throws {
    let cache = FileTextCache()
    await load("a.swift", in: FileContentLoader(cache: cache))
    try write("a.swift", "")
    let loader = FileContentLoader(cache: cache)
    await load("a.swift", in: loader)
    guard case .empty = loader.state else { return XCTFail("an emptied file shows as empty") }
    XCTAssertNil(text(FileContentLoader(cache: cache).shown(for: key("a.swift"))))
  }

  func testTheCacheKeepsTheFilesReadMostRecentlyWithinItsBudget() {
    let cache = FileTextCache(byteBudget: 25)
    func store(_ path: String) {
      cache.store(FileContentLoader.Text(content: "0123456789", grammar: nil), for: key(path))
    }
    store("a")
    store("b")
    _ = cache.text(for: key("a"))  // read: a is now newer than b
    store("c")
    XCTAssertNotNil(cache.text(for: key("a")))
    XCTAssertNil(cache.text(for: key("b")), "the least recently read file goes first")
    XCTAssertNotNil(cache.text(for: key("c")))
  }
}
