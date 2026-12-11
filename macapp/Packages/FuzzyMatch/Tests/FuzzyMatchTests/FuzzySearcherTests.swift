import XCTest

@testable import FuzzyMatch

final class FuzzySearcherTests: XCTestCase {
  private func search(
    _ query: String, in paths: [String], limit: Int = 50, recency: [Int: Int] = [:]
  ) -> FuzzyResults {
    FuzzySearcher(corpus: FuzzyCorpus(paths)).search(
      FuzzyQuery(query), limit: limit, recency: recency)
  }

  private func ranked(_ query: String, in paths: [String], recency: [Int: Int] = [:]) -> [String] {
    search(query, in: paths, recency: recency).matches.map { paths[$0.index] }
  }

  // MARK: - Matching

  func testCharactersMustAppearInOrderButNeedNotTouch() {
    let paths = ["a/b/c.txt", "c/b/a.txt", "abc"]
    XCTAssertEqual(Set(ranked("abc", in: paths)), ["a/b/c.txt", "abc"])
  }

  func testALowercaseQueryIgnoresCase() {
    let paths = ["App/Store.swift", "app/store.swift"]
    XCTAssertEqual(Set(ranked("store", in: paths)), Set(paths))
  }

  func testACapitalMakesTheWholeQueryCaseSensitive() {
    let paths = ["App/Store.swift", "app/store.swift", "App/store.swift"]
    XCTAssertEqual(ranked("Store", in: paths), ["App/Store.swift"])
    // The capital in one term makes the other term sensitive too.
    XCTAssertEqual(ranked("app Store", in: paths), [])
  }

  func testEveryTermMustMatchAnywhereInThePath() {
    let paths = ["views/app/main.swift", "views/main.swift", "app/views.txt"]
    XCTAssertEqual(ranked("swift app", in: paths), ["views/app/main.swift"])
  }

  func testHighlightsAreTheUnionOfEveryTermsPositionsSortedAndUnique() throws {
    let match = try XCTUnwrap(search("cd ab", in: ["abcd"]).matches.first)
    XCTAssertEqual(match.positions, [0, 1, 2, 3])
    let overlapping = try XCTUnwrap(search("ab ab", in: ["abcd"]).matches.first)
    XCTAssertEqual(overlapping.positions, [0, 1])
  }

  func testPositionsAreUnicodeScalarOffsets() throws {
    // A combining accent and an emoji come before the match, so scalar, UTF-8 and Character
    // offsets all differ.
    let path = "日本/e\u{301}👍🏽/Ünïcode.txt"
    let scalars = Array(path.unicodeScalars)
    let offsetOfU = try XCTUnwrap(scalars.firstIndex(of: "Ü"))

    let folded = try XCTUnwrap(search("ücod", in: [path]).matches.first)
    XCTAssertEqual(folded.positions, [offsetOfU, offsetOfU + 3, offsetOfU + 4, offsetOfU + 5])
    let sensitive = try XCTUnwrap(search("Üï", in: [path]).matches.first)
    XCTAssertEqual(sensitive.positions, [offsetOfU, offsetOfU + 2])
    XCTAssertEqual(search("üÏ", in: [path]).total, 0)
  }

  func testANonASCIIQueryCharacterNeverMatchesAPartOfAnotherCharacter() {
    // "é" is two UTF-8 bytes, 0xC3 0xA9. Neither path holds it.
    XCTAssertEqual(search("é", in: ["\u{C3}\u{A9}", "e\u{301}"]).total, 0)
    XCTAssertEqual(search("é", in: ["café"]).total, 1)
  }

  func testAnEmptyQueryMatchesNothing() {
    XCTAssertEqual(search("", in: ["a"]), .empty)
    XCTAssertEqual(search(":42", in: ["a", "42"]), .empty)
  }

  func testAnEmptyCorpusMatchesNothing() {
    XCTAssertEqual(search("a", in: []), .empty)
  }

  // MARK: - Ranking

  func testScatteredLettersRankBelowTheFileNameTheyStart() {
    let paths = [
      "macapp/WorkroomApp/Core/AppShell/AppStore/AppStore.swift",
      "macapp/Packages/WorkroomSystem/Sources/WorkroomSystem/AccessPolicyStore.swift",
      "apps/web/src/pages/settings/toggle.tsx",
      "a/p/s/t/o.txt",
      "macapp/WorkroomApp/Views/AppShell/SettingsToolbar.swift",
    ]
    XCTAssertEqual(ranked("apsto", in: paths).first, paths[0])
  }

  func testCamelCaseInTheFileNameBeatsWordStartsScatteredAcrossFolders() {
    let paths = [
      "foo/models/x.txt",
      "macapp/WorkroomApp/Views/FileTree/FileTreeModel.swift",
      "fixtures/model/default.json",
    ]
    XCTAssertEqual(ranked("fmodel", in: paths).first, paths[1])
  }

  func testAFileNameMatchBeatsTheSameLettersInAFolder() {
    XCTAssertEqual(
      ranked("store", in: ["store/x.swift", "x/store.swift"]),
      [
        "x/store.swift", "store/x.swift",
      ])
  }

  func testWordStartsAndConsecutiveRunsBeatScatteredLetters() {
    XCTAssertEqual(ranked("view", in: ["avxixexw.txt", "src/view.txt"]).first, "src/view.txt")
    XCTAssertEqual(ranked("ts", in: ["outset.md", "tree-sitter.md"]).first, "tree-sitter.md")
  }

  func testCamelCaseBoundariesScoreABonus() {
    XCTAssertEqual(ranked("tm", in: ["atomic.txt", "treeModel.txt"]).first, "treeModel.txt")
  }

  func testGapsCost() {
    XCTAssertEqual(ranked("ab", in: ["axxxxb", "axb"]), ["axb", "axxxxb"])
  }

  func testRecencyBreaksOnlyAScoreTie() {
    let paths = ["src/old.swift", "src/new.swift", "src/view.swift"]
    // old and new score alike for "swift"; the recent one comes first.
    XCTAssertEqual(
      ranked("swift", in: paths, recency: [1: 0, 0: 1]).prefix(2),
      [
        "src/new.swift", "src/old.swift",
      ])
    // A recent path never beats a better score.
    XCTAssertEqual(ranked("view", in: paths, recency: [1: 0]).first, "src/view.swift")
  }

  func testAPathMissingFromRecencyComesAfterTheRecentOnes() {
    let paths = ["b/x.txt", "a/x.txt", "c/x.txt"]
    XCTAssertEqual(ranked("x", in: paths, recency: [2: 5]), ["c/x.txt", "a/x.txt", "b/x.txt"])
  }

  func testTheShorterPathThenTheLexicographicallyFirstBreaksTheRest() {
    let paths = ["bb/x.txt", "aa/x.txt", "a/x.txt"]
    XCTAssertEqual(ranked("x", in: paths), ["a/x.txt", "aa/x.txt", "bb/x.txt"])
  }

  // MARK: - Limit

  func testOnlyTheBestLimitAreReturnedWithTheTotal() {
    let paths = (0..<120).map { "dir/file\($0).txt" }
    let results = search("file", in: paths, limit: 10)
    XCTAssertEqual(results.matches.count, 10)
    XCTAssertEqual(results.total, 120)
    let all = search("file", in: paths, limit: 500).matches
    XCTAssertEqual(results.matches, Array(all.prefix(10)))
  }

  func testALimitOfZeroStillCounts() {
    let results = search("x", in: ["x", "xx"], limit: 0)
    XCTAssertEqual(results.matches, [])
    XCTAssertEqual(results.total, 2)
  }

  // MARK: - Alignment

  /// Every alignment of `term` in `path`, scored by the rules `Scoring` documents, and the best.
  /// `path` is as given, and `term` and `folded` are folded to lowercase.
  private func bruteForceBest(_ term: [UInt32], _ path: [UInt32], _ folded: [UInt32]) -> Int? {
    let fileNameStart = (path.lastIndex(of: 0x2F) ?? -1) + 1
    var best: Int?
    func visit(_ row: Int, _ from: Int, _ previous: Int?, _ score: Int) {
      if row == term.count {
        best = max(best ?? .min, score)
        return
      }
      guard from < path.count else { return }
      for at in from..<path.count where folded[at] == term[row] {
        let boundary = Scoring.boundary(previous: at == 0 ? 0x2F : path[at - 1], current: path[at])
        var gain = Scoring.match + (at >= fileNameStart ? Scoring.fileName : 0)
        if let previous {
          if at == previous + 1 {
            gain += max(boundary, Scoring.consecutive)
          } else {
            gain += boundary + Scoring.gapStart + Scoring.gapExtension * (at - previous - 2)
          }
        } else {
          gain += boundary * Scoring.firstCharacterMultiplier
        }
        visit(row + 1, at + 1, at, score + gain)
      }
    }
    visit(0, 0, nil, 0)
    return best
  }

  func testTheScoreIsTheBestAlignmentsAndThePositionsAchieveIt() {
    var generator = SeededGenerator(seed: 7)
    let alphabet = Array("abAB/_-.c")
    for _ in 0..<3000 {
      let path = String(
        (0..<Int.random(in: 1...12, using: &generator)).map { _ in
          alphabet.randomElement(using: &generator)!
        })
      let terms = (0..<Int.random(in: 1...2, using: &generator)).map { _ in
        String(
          (0..<Int.random(in: 1...4, using: &generator)).map { _ in
            "abc".randomElement(using: &generator)!
          })
      }
      let original = path.unicodeScalars.map(\.value)
      let folded = original.map(foldCase)
      let best = terms.map { bruteForceBest($0.unicodeScalars.map(\.value), original, folded) }
      let expected = best.contains(nil) ? nil : best.reduce(0) { $0 + $1! }
      let query = terms.joined(separator: " ")
      let results = search(query, in: [path])
      XCTAssertEqual(results.matches.first?.score, expected, "\(query) in \(path)")

      // With one term, the highlighted positions are an alignment that earns the score.
      guard terms.count == 1, let match = results.matches.first else { continue }
      let term = terms[0].unicodeScalars.map(\.value)
      XCTAssertEqual(match.positions.map { folded[$0] }, term, "\(query) in \(path)")
      XCTAssertEqual(
        alignmentScore(match.positions, original), match.score, "\(query) in \(path)")
    }
  }

  /// The score of matching at `positions` in `path`, by the rules `Scoring` documents.
  private func alignmentScore(_ positions: [Int], _ path: [UInt32]) -> Int {
    let fileNameStart = (path.lastIndex(of: 0x2F) ?? -1) + 1
    var score = 0
    for (row, at) in positions.enumerated() {
      let boundary = Scoring.boundary(previous: at == 0 ? 0x2F : path[at - 1], current: path[at])
      score += Scoring.match + (at >= fileNameStart ? Scoring.fileName : 0)
      if row == 0 {
        score += boundary * Scoring.firstCharacterMultiplier
      } else if at == positions[row - 1] + 1 {
        score += max(boundary, Scoring.consecutive)
      } else {
        let gap = at - positions[row - 1] - 1
        score += boundary + Scoring.gapStart + Scoring.gapExtension * (gap - 1)
      }
    }
    return score
  }

  // MARK: - Incremental search

  func testEveryKeystrokeReturnsWhatAFreshSearchWould() {
    var generator = SeededGenerator(seed: 11)
    let paths = PathGenerator.paths(count: 3000, using: &generator)
    let corpus = FuzzyCorpus(paths)
    let sequences = [
      ["f", "fo", "foo", "foo:", "foo:1", "foo:12"],
      ["a", "ab", "a b", "ab", "aB", "ab", "a"],
      ["s", "sr", "src", "src ", "src v", "src vi", "src view", "src View", "src view"],
      ["c", "co", "con", "conf", "con", "co", "comp"],
      ["m", "mo", "mod", "mod ", "mod t", "mod ts", "ts mod"],
      // Nothing matches, then the next keystroke narrows an empty set.
      ["zq", "zqx", "zqxj", "zqx", "z"],
    ]
    let recency = [5: 0, 17: 1, 400: 2]
    for sequence in sequences {
      let searcher = FuzzySearcher(corpus: corpus)
      for (step, raw) in sequence.enumerated() {
        let limit = step.isMultiple(of: 2) ? 50 : 7
        let ranks = step.isMultiple(of: 3) ? recency : [:]
        let incremental = searcher.search(FuzzyQuery(raw), limit: limit, recency: ranks)
        let fresh = FuzzySearcher(corpus: corpus).search(
          FuzzyQuery(raw), limit: limit, recency: ranks)
        XCTAssertEqual(incremental, fresh, "\(sequence) at \(raw)")
      }
    }
  }
}
