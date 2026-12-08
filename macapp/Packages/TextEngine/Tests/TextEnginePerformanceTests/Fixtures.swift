import Foundation

/// The text engine spike's fixtures (`docs/designs/file-tab-text-engine-spike/harness/
/// make-fixtures.py`), built in memory: this repo's own Swift sources at a pinned commit, joined
/// until they reach the size, and a non-ASCII file with a Japanese, Greek and emoji comment on
/// every other line.
enum Fixtures {
  enum Kind: String, CaseIterable, CustomStringConvertible {
    case swift1MB = "swift_1mb"
    case swift8MB = "swift_8mb"
    case nonASCII1MB = "nonascii_1mb"
    case nonASCII8MB = "nonascii_8mb"

    var description: String { rawValue }
  }

  static func text(_ kind: Kind) -> String {
    switch kind {
    case .swift1MB: fill(1 << 20)
    case .swift8MB: fill(8 << 20)
    case .nonASCII1MB: nonASCII(lines: 700_000)
    case .nonASCII8MB: nonASCII(lines: 5_600_000)
    }
  }

  /// `make-fixtures.py`'s non-ASCII file: about 700 KB of source, split into lines, with the
  /// comment on every other one. `bytes` scales it.
  private static func nonASCII(lines bytes: Int) -> String {
    let comment = "  // 日本語のコメント 🚀 émigré Ελληνικά ✅"
    return fill(bytes).split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
      $0.offset % 2 == 0 ? $0.element + comment : $0.element
    }.joined(separator: "\n")
  }

  /// The sources joined and repeated to `bytes` of UTF-8, cut at a whole character.
  private static func fill(_ bytes: Int) -> String {
    var data = Data()
    while data.count < bytes { data.append(source) }
    var cut = data.prefix(bytes)
    while String(data: cut, encoding: .utf8) == nil { cut = cut.dropLast() }
    return String(data: cut, encoding: .utf8)!
  }

  /// The commit whose sources make the fixtures. Read from the checkout's sources, the fixtures
  /// changed with every commit, and the numbers with them: one jump went from 7 ms to 12 ms because
  /// a commit added Arabic test strings where it landed. A master commit, so it survives the
  /// rebase-merge of the branch that pinned it.
  static let commit = "f61f5c985"

  /// Every Swift file under `macapp/` at `commit`, in path order: about 14 MB.
  private static let source: Data = {
    let repo = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // TextEnginePerformanceTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // TextEngine
      .deletingLastPathComponent()  // Packages
      .deletingLastPathComponent()  // macapp
      .deletingLastPathComponent()
    let listing = git(["ls-tree", "-r", "-z", commit, "--", "macapp"], in: repo)
    // Each entry: "<mode> blob <oid>\t<path>".
    let blobs = listing.split(separator: 0).compactMap { entry -> String? in
      let line = String(decoding: entry, as: UTF8.self)
      guard let tab = line.firstIndex(of: "\t"), line.hasSuffix(".swift") else { return nil }
      let fields = line[..<tab].split(separator: " ")
      return fields.count == 3 && fields[1] == "blob" ? String(fields[2]) : nil
    }
    let batch = git(
      ["cat-file", "--batch"], in: repo,
      input: Data(blobs.map { $0 + "\n" }.joined().utf8))
    // Each object: "<oid> blob <size>\n<contents>\n".
    var data = Data()
    var index = batch.startIndex
    while let newline = batch[index...].firstIndex(of: UInt8(ascii: "\n")) {
      let header = String(decoding: batch[index..<newline], as: UTF8.self).split(separator: " ")
      guard header.count == 3, let size = Int(header[2]) else { break }
      let start = newline + 1
      data.append(batch[start..<start + size])
      index = start + size + 1
    }
    precondition(data.count > 8 << 20, "\(commit)'s sources are missing: fetch it")
    return data
  }()

  private static func git(_ arguments: [String], in repo: URL, input: Data? = nil) -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", repo.path] + arguments
    let output = Pipe()
    process.standardOutput = output
    let stdin = Pipe()
    if input != nil { process.standardInput = stdin }
    try! process.run()
    if let input {
      // Written from another thread: git's output would fill its pipe while this one blocks.
      DispatchQueue.global().async {
        stdin.fileHandleForWriting.write(input)
        try? stdin.fileHandleForWriting.close()
      }
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0, "git \(arguments.joined(separator: " ")) failed")
    return data
  }
}
