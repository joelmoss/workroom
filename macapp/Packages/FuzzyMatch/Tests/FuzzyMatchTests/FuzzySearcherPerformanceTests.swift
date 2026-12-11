import FuzzyMatch
import XCTest

/// Go to File's budget: typing over 100,000 paths, no keystroke may take longer than a frame.
final class FuzzySearcherPerformanceTests: XCTestCase {
  private static let budget = Duration.milliseconds(16)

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
      print("FuzzyMatch: worst keystroke for \"\(typed)\" took \(worst)")
      XCTAssertLessThan(worst, Self.budget, "A keystroke for \"\(typed)\" took \(worst)")
    }
  }
}
