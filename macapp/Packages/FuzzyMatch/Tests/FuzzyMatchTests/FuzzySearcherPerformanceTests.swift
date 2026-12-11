import FuzzyMatch
import XCTest

/// Go to File's speed: typing over 100,000 paths. The aim is a frame (16 ms) a keystroke, which
/// this Mac's run prints (about 4 ms on an M-series Mac). The assertion is far looser: CI's macOS
/// runners run every package's tests at once, and there a keystroke took over 100 ms
/// (CODING_STANDARDS.md, Tests). It still fails a search that grows worse than linear.
final class FuzzySearcherPerformanceTests: XCTestCase {
  private static let frame = Duration.milliseconds(16)
  private static let budget = Duration.seconds(1)

  func testEveryKeystrokeOverAHundredThousandPathsFitsInAFrame() {
    var generator = SeededGenerator(seed: 903)
    let paths = PathGenerator.paths(count: 100_000, using: &generator)
    let clock = ContinuousClock()
    var corpus: FuzzyCorpus!
    let prepare = clock.measure { corpus = FuzzyCorpus(paths) }
    print("FuzzyMatch: preparing \(paths.count) paths took \(prepare)")
    // Recent files the app would pass, so their lookup is part of what is timed.
    let recency = Dictionary(uniqueKeysWithValues: (0..<50).map { ($0 * 1_999, $0) })

    // Its first letters match nearly every path, which is the slow case.
    for typed in ["scontrolle", "s config t"] {
      // One untimed pass, so the first timed keystroke does not pay for warming caches.
      _ = FuzzySearcher(corpus: corpus).search(FuzzyQuery(typed), recency: recency)

      let searcher = FuzzySearcher(corpus: corpus)
      var worst = Duration.zero
      for length in 1...typed.count {
        let query = FuzzyQuery(String(typed.prefix(length)))
        var results = FuzzyResults.empty
        let elapsed = clock.measure { results = searcher.search(query, recency: recency) }
        worst = max(worst, elapsed)
        print(
          "FuzzyMatch: \"\(typed.prefix(length))\" matched \(results.total) in \(elapsed)")
      }
      print(
        "FuzzyMatch: worst keystroke for \"\(typed)\" took \(worst)"
          + (worst < Self.frame ? "" : ", over the \(Self.frame) frame"))
      XCTAssertLessThan(worst, Self.budget, "A keystroke for \"\(typed)\" took \(worst)")
    }
  }
}
