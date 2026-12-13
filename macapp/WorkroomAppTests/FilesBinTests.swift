import WorkroomVCS
import XCTest

@testable import Workroom

/// Move to Bin from the Files tree on this Mac (#902): what it hands the Trash, and what it refuses.
/// A recorder stands in for the Trash, so nothing here touches the user's.
final class FilesBinTests: XCTestCase {
  private final class RecordingTrasher: Trashing, @unchecked Sendable {
    var trashed: [URL] = []
    func trash(_ url: URL) throws { trashed.append(url) }
  }

  private var root: URL!
  private var outside: URL!
  private let trasher = RecordingTrasher()

  override func setUpWithError() throws {
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("FilesBinTests-\(UUID().uuidString)")
    root = base.appendingPathComponent("repo")
    outside = base.appendingPathComponent("outside")
    for folder in ["src", ".git"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("a".utf8).write(to: root.appendingPathComponent("src/a.rb"))
    try Data("b".utf8).write(to: outside.appendingPathComponent("b.rb"))
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("away"), withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("link.rb"),
      withDestinationURL: outside.appendingPathComponent("b.rb"))
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
  }

  private func bin() -> FilesBin { FilesBin(root: root.path, trasher: trasher) }

  private func real(_ relative: String) -> String {
    root.resolvingSymlinksInPath().appendingPathComponent(relative).path
  }

  func testAFileAndAFolderGoToTheBin() throws {
    try bin().moveToBin(path: "src/a.rb")
    try bin().moveToBin(path: "src")
    XCTAssertEqual(trasher.trashed.map(\.path), [real("src/a.rb"), real("src")])
  }

  /// A link goes itself, never what it points at.
  func testALinkGoesItselfNotItsTarget() throws {
    try bin().moveToBin(path: "link.rb")
    try bin().moveToBin(path: "away")
    XCTAssertEqual(trasher.trashed.map(\.path), [real("link.rb"), real("away")])
  }

  func testNothingOutsideTheRootOrInGitGoes() {
    for path in [
      "", "/etc/hosts", "../outside/b.rb", "src/../../outside/b.rb", ".git", ".git/config",
      ".GIT/config", "src/.git", "away/b.rb",
    ] {
      XCTAssertThrowsError(try bin().moveToBin(path: path), path)
    }
    XCTAssertEqual(trasher.trashed, [])
  }

  func testAMissingItemIsNotFound() {
    XCTAssertThrowsError(try bin().moveToBin(path: "src/gone.rb")) {
      guard case FileServiceError.notFound = $0 else { return XCTFail("\($0)") }
    }
    XCTAssertEqual(trasher.trashed, [])
  }
}
