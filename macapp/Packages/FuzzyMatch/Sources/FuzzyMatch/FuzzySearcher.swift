import Foundation

/// One path that matched a query.
public struct FuzzyMatch: Sendable, Equatable {
  /// The path's index in the corpus.
  public let index: Int
  /// The sum of each term's best alignment score. Higher is better.
  public let score: Int
  /// The matched characters, as sorted, unique offsets into the path's `unicodeScalars`: the
  /// union of every term's best alignment.
  public let positions: [Int]

  public init(index: Int, score: Int, positions: [Int]) {
    self.index = index
    self.score = score
    self.positions = positions
  }
}

/// The best matches for a query, and how many paths matched in all.
public struct FuzzyResults: Sendable, Equatable {
  /// The best matches, best first, at most the `limit` asked for.
  public let matches: [FuzzyMatch]
  /// How many paths matched, including those beyond `matches`.
  public let total: Int

  public init(matches: [FuzzyMatch], total: Int) {
    self.matches = matches
    self.total = total
  }

  /// No matches.
  public static let empty = FuzzyResults(matches: [], total: 0)
}

/// Searches one corpus as the user types.
///
/// The searcher keeps every path the previous query matched. When the next query can only match a
/// subset of those, as it can when it adds a character to a term, only they are checked again.
/// It is not thread-safe: use it from one actor. A large search fans out across cores itself.
public final class FuzzySearcher {
  /// The corpus being searched.
  public let corpus: FuzzyCorpus

  private var previous: PreparedQuery?
  private var previousMatches: [Int32] = []
  private var scratches: [Scratch] = []

  public init(corpus: FuzzyCorpus) {
    self.corpus = corpus
  }

  /// Ranks every path that matches `query` and returns the best `limit` of them.
  ///
  /// Matches are ordered by score, highest first. Equal scores are ordered by `recency`, which
  /// maps a corpus index to its rank, 0 being the most recently opened; a path missing from it
  /// comes after every path in it. Then the shorter path comes first, counted in Unicode
  /// scalars, and then the one whose scalars sort first, so the order is total. An empty query
  /// matches nothing.
  public func search(
    _ query: FuzzyQuery, limit: Int = 50, recency: [Int: Int] = [:]
  ) -> FuzzyResults {
    guard !query.isEmpty else { return .empty }
    let prepared = PreparedQuery(query)
    let matched = matchingIndices(prepared)
    previous = prepared
    previousMatches = matched.indices

    let order = Ranking(
      corpus: corpus, indices: matched.indices, scores: matched.scores,
      ranks: denseRecency(recency))
    let best = order.best(limit: limit)
    let scratch = scratches.first ?? Scratch()
    let matches = best.map { slot in
      let index = Int(matched.indices[slot])
      var positions = [Int]()
      let score = Int(matched.scores[slot])
      let aligned = prepared.score(index, in: corpus, scratch: scratch, positions: &positions)
      assert(aligned == score, "The aligning pass must score as the ranking pass did.")
      positions.sort()
      var unique = [Int]()
      unique.reserveCapacity(positions.count)
      for position in positions where unique.last != position { unique.append(position) }
      return FuzzyMatch(index: index, score: score, positions: unique)
    }
    return FuzzyResults(matches: matches, total: matched.indices.count)
  }

  /// The indices of every path that matches, in corpus order, with their scores.
  private func matchingIndices(_ query: PreparedQuery) -> (indices: [Int32], scores: [Int32]) {
    let candidates: [Int32]? =
      previous.map { query.narrows($0) } == true ? previousMatches : nil
    let count = candidates?.count ?? corpus.count
    guard count > 0 else { return ([], []) }
    var scores = [Int32](repeating: 0, count: count)

    // A path takes a fraction of a microsecond, so a large search is split across cores: 100,000
    // paths take about 20 ms on one core of an M-series Mac, past the frame Go to File has.
    let chunks = (count + ScoringJob.chunkSize - 1) / ScoringJob.chunkSize
    while scratches.count < max(chunks, 1) { scratches.append(Scratch()) }
    scores.withUnsafeMutableBufferPointer { output in
      let job = ScoringJob(
        query: query, corpus: corpus, candidates: candidates, count: count,
        scratches: scratches, output: output.baseAddress!)
      if chunks > 1 {
        DispatchQueue.concurrentPerform(iterations: chunks) { job.run(chunk: $0) }
      } else if chunks == 1 {
        job.run(chunk: 0)
      }
    }

    var indices = [Int32]()
    var kept = [Int32]()
    indices.reserveCapacity(count / 2)
    kept.reserveCapacity(count / 2)
    for slot in 0..<count where scores[slot] != .min {
      indices.append(candidates.map { $0[slot] } ?? Int32(slot))
      kept.append(scores[slot])
    }
    return (indices, kept)
  }

  /// `recency` as one rank per corpus index, `Int32.max` for a path it does not name.
  private func denseRecency(_ recency: [Int: Int]) -> [Int32]? {
    guard !recency.isEmpty else { return nil }
    var ranks = [Int32](repeating: .max, count: corpus.count)
    for (index, rank) in recency where corpus.paths.indices.contains(index) {
      ranks[index] = Int32(clamping: rank)
    }
    return ranks
  }
}

/// The order matches are returned in: score, then recency, then length, then scalars. A slot
/// indexes the matched paths: `indices` gives its corpus index and `scores` its score.
struct Ranking {
  let corpus: FuzzyCorpus
  let indices: [Int32]
  let scores: [Int32]
  /// Each corpus index's recency rank, or nil when the caller gave none.
  let ranks: [Int32]?

  /// The slots of the best `limit` matches, best first, without sorting them all.
  func best(limit: Int) -> [Int] {
    guard limit > 0 else { return [] }
    let count = indices.count
    var top = [Int]()
    top.reserveCapacity(min(limit, count) + 1)
    for slot in 0..<count {
      if top.count == limit {
        guard precedes(slot, top[limit - 1]) else { continue }
        top.removeLast()
      }
      var low = 0
      var high = top.count
      while low < high {
        let middle = (low + high) / 2
        if precedes(top[middle], slot) { low = middle + 1 } else { high = middle }
      }
      top.insert(slot, at: low)
    }
    return top
  }

  private func precedes(_ a: Int, _ b: Int) -> Bool {
    if scores[a] != scores[b] { return scores[a] > scores[b] }
    let indexA = Int(indices[a])
    let indexB = Int(indices[b])
    if let ranks, ranks[indexA] != ranks[indexB] { return ranks[indexA] < ranks[indexB] }
    let lengthA = corpus.lengths[indexA]
    let lengthB = corpus.lengths[indexB]
    if lengthA != lengthB { return lengthA < lengthB }
    return corpus.scalarsPrecede(indexA, indexB)
  }
}
