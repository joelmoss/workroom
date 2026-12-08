import Foundation

/// The text engine spike's fixtures (`docs/designs/file-tab-text-engine-spike/harness/
/// make-fixtures.py`), built in memory: this repo's own Swift sources joined until they reach the
/// size, and a non-ASCII file with a Japanese, Greek and emoji comment on every other line.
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

  /// Every Swift file under `macapp/`, sorted by path, outside hidden and build folders.
  private static let source: Data = {
    let macapp = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // TextEnginePerformanceTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // TextEngine
      .deletingLastPathComponent()  // Packages
      .deletingLastPathComponent()  // macapp
    var paths: [String] = []
    let enumerator = FileManager.default.enumerator(
      at: macapp, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    while let url = enumerator?.nextObject() as? URL {
      if ["DerivedData", "build"].contains(url.lastPathComponent) {
        enumerator?.skipDescendants()
      } else if url.pathExtension == "swift" {
        paths.append(url.path)
      }
    }
    var data = Data()
    for path in paths.sorted() {
      if let contents = FileManager.default.contents(atPath: path) { data.append(contents) }
    }
    precondition(!data.isEmpty, "no Swift sources under \(macapp.path)")
    return data
  }()
}
