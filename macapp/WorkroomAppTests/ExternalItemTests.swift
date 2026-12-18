import Darwin
import XCTest

@testable import Workroom

final class ExternalItemTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: folder) }
    let real = try XCTUnwrap(OpenByPath.Resolved.realPath(folder.path))
    root = URL(fileURLWithPath: real, isDirectory: true)
  }

  private func makeFile(
    _ name: String, contents: Data = Data("#!/bin/sh\n".utf8), permissions: Int = 0o700
  ) throws -> URL {
    let url = root.appendingPathComponent(name)
    try contents.write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    return url
  }

  @discardableResult
  private func assertExecutable(
    _ url: URL, editable: Bool, resolved: URL? = nil, file: StaticString = #filePath,
    line: UInt = #line
  ) -> LocalFiles.FileIdentity? {
    let item = LocalFiles.externalItem(at: url.path)
    guard case .executable(let path, let offersEdit, let identity) = item else {
      XCTFail("Expected an executable, got \(item)", file: file, line: line)
      return nil
    }
    XCTAssertEqual(path, (resolved ?? url).path, file: file, line: line)
    XCTAssertEqual(offersEdit, editable, file: file, line: line)
    return identity
  }

  func testFolderNeedsSearchPermissionButNoTrailingSlash() throws {
    let folder = root.appendingPathComponent("working folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    XCTAssertEqual(LocalFiles.externalItem(at: folder.path), .directory(folder.path))
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    XCTAssertEqual(LocalFiles.externalItem(at: link.path), .directory(folder.path))

    XCTAssertEqual(chmod(folder.path, 0o600), 0)
    defer { chmod(folder.path, 0o700) }
    XCTAssertEqual(LocalFiles.externalItem(at: folder.path), .unavailable)
  }

  func testExecutePermissionNotTheExtensionDeterminesWhetherToAsk() throws {
    let script = try makeFile("it's $HOME; demo")
    assertExecutable(script, editable: true)
    let link = root.appendingPathComponent("alias.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: script)
    assertExecutable(link, editable: true, resolved: script)

    let command = try makeFile("tool.command", permissions: 0o600)
    XCTAssertEqual(LocalFiles.externalItem(at: command.path), .file)
    XCTAssertEqual(chmod(command.path, 0o700), 0)
    assertExecutable(command, editable: true)
    XCTAssertEqual(chmod(command.path, 0), 0)
    XCTAssertEqual(LocalFiles.externalItem(at: command.path), .unavailable)
  }

  func testEditUsesTheFirstEightKiBEvenForACommandFile() throws {
    var bytes = Data(repeating: 65, count: 8191)
    bytes.append(0)
    assertExecutable(try makeFile("binary.command", contents: bytes), editable: false)
    bytes.insert(65, at: 0)
    assertExecutable(try makeFile("text", contents: bytes), editable: true)
  }

  func testDeclaredScriptsStillOfferEditWhenTheyCannotBePreviewed() throws {
    assertExecutable(try makeFile("script.sh", permissions: 0o100), editable: true)
    assertExecutable(try makeFile("tool", permissions: 0o100), editable: false)

    let command = try makeFile("large.command")
    let handle = try FileHandle(forWritingTo: command)
    try handle.truncate(atOffset: UInt64(FileContentLoader.maxBytes + 1))
    try handle.close()
    assertExecutable(command, editable: true)
  }

  func testBothTheIncomingNameAndTheDestinationMustBeSafeToRun() throws {
    let script = try makeFile("safe")
    let hidden = root.appendingPathComponent("name\nwith newline")
    try FileManager.default.createSymbolicLink(at: hidden, withDestinationURL: script)
    XCTAssertEqual(LocalFiles.externalItem(at: hidden.path), .file)
    let scriptWithJoiner = try makeFile("my\u{200D}script.command")
    XCTAssertEqual(LocalFiles.externalItem(at: scriptWithJoiner.path), .file)
    XCTAssertEqual(LocalFiles.externalItem(at: script.path + "\0other"), .unsafePath)

    let disguised = try makeFile("tool\u{202E}txt")
    let link = root.appendingPathComponent("plain")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: disguised)
    XCTAssertEqual(LocalFiles.externalItem(at: link.path), .file)
    let binary = try makeFile("binary\u{200C}tool", contents: Data([0, 1]))
    XCTAssertEqual(LocalFiles.externalItem(at: binary.path), .unsafePath)
  }

  func testReplacementAndInPlaceChangesInvalidateTheConfirmedIdentity() throws {
    let script = try makeFile("script")
    let original = assertExecutable(script, editable: true)
    XCTAssertEqual(assertExecutable(script, editable: true), original)

    let replacement = try makeFile("replacement")
    XCTAssertEqual(rename(replacement.path, script.path), 0)
    let replaced = assertExecutable(script, editable: true)
    XCTAssertNotEqual(replaced, original)

    let date = Date(timeIntervalSince1970: 1)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: script.path)
    XCTAssertNotEqual(assertExecutable(script, editable: true), replaced)
  }

  func testMissingDanglingAndSpecialFilesAreUnavailable() throws {
    let missing = root.appendingPathComponent("gone")
    XCTAssertEqual(LocalFiles.externalItem(at: missing.path), .unavailable)
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missing)
    XCTAssertEqual(LocalFiles.externalItem(at: link.path), .unavailable)

    let pipe = root.appendingPathComponent("pipe.command")
    XCTAssertEqual(mkfifo(pipe.path, 0o700), 0)
    XCTAssertEqual(LocalFiles.externalItem(at: pipe.path), .unavailable)
    XCTAssertEqual(LocalFiles.externalItem(at: "/dev/null"), .unavailable)
  }
}
