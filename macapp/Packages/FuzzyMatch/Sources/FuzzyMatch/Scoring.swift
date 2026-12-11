import Foundation

/// The points a match earns and the points a gap costs.
///
/// Every matched character earns `match`, plus a boundary bonus where a name or word starts: after
/// `/` or at the start of the path, after another separator such as `_`, `-`, `.` or a space, and
/// at a camelCase step from lower to upper case. The first character of a term earns its boundary
/// bonus twice. A character that follows the one before it earns the larger of its boundary bonus
/// and `consecutive`. A character in the file name, the path's last component, earns `fileName`
/// on top. The characters skipped between two matched ones cost `gapStart` for the first and
/// `gapExtension` for each one after it; characters before the first match and after the last are
/// free. A term's score is that of its best alignment, and a query's is the sum of its terms'.
enum Scoring {
  static let match = 16
  static let gapStart = -3
  static let gapExtension = -1
  static let consecutive = 4
  static let firstCharacterMultiplier = 2
  static let fileName = 4
  static let afterSlash = 9
  static let afterSeparator = 8
  static let camelCase = 7

  /// The boundary bonus for a match at `current` when `previous` comes before it.
  static func boundary(previous: UInt32, current: UInt32) -> Int {
    let currentKind = kind(current)
    guard currentKind != .other else { return 0 }
    switch kind(previous) {
    case .slash: return afterSlash
    case .other: return afterSeparator
    case .lower where currentKind == .upper: return camelCase
    default: return 0
    }
  }

  private enum Kind { case slash, lower, upper, digit, other }

  private static func kind(_ value: UInt32) -> Kind {
    if value == 0x2F { return .slash }
    if value < 0x80 {
      switch value {
      case 0x61...0x7A: return .lower
      case 0x41...0x5A: return .upper
      case 0x30...0x39: return .digit
      default: return .other
      }
    }
    guard let scalar = Unicode.Scalar(value) else { return .other }
    let properties = scalar.properties
    if properties.isUppercase { return .upper }
    if properties.isAlphabetic { return .lower }
    if properties.numericType != nil { return .digit }
    return .other
  }
}

/// Reusable buffers for `align`, one set per thread.
///
/// Each term character has a row of the places it can match: `columns` holds where, `scores` the
/// best score of an alignment ending there, and `from` the entry in the row above it came from.
final class Scratch {
  private(set) var columns: UnsafeMutablePointer<Int32>
  private(set) var scores: UnsafeMutablePointer<Int32>
  private(set) var from: UnsafeMutablePointer<Int32>
  private(set) var rowCounts: UnsafeMutablePointer<Int>
  private(set) var first: UnsafeMutablePointer<Int>
  private(set) var last: UnsafeMutablePointer<Int>
  /// Per-row state for `Tables.scoreInOnePass`, which handles at most 64 rows.
  let latestColumn = UnsafeMutablePointer<Int>.allocate(capacity: 64)
  let latestScore = UnsafeMutablePointer<Int>.allocate(capacity: 64)
  let gapKey = UnsafeMutablePointer<Int>.allocate(capacity: 64)
  let bestScore = UnsafeMutablePointer<Int>.allocate(capacity: 64)
  private var cellCapacity = 4096
  private var rowCapacity = 64

  init() {
    columns = .allocate(capacity: cellCapacity)
    scores = .allocate(capacity: cellCapacity)
    from = .allocate(capacity: cellCapacity)
    rowCounts = .allocate(capacity: rowCapacity)
    first = .allocate(capacity: rowCapacity)
    last = .allocate(capacity: rowCapacity)
  }

  deinit {
    for buffer in [latestColumn, latestScore, gapKey, bestScore] { buffer.deallocate() }
    columns.deallocate()
    scores.deallocate()
    from.deallocate()
    rowCounts.deallocate()
    first.deallocate()
    last.deallocate()
  }

  /// Makes room for a term of `rows` characters against a path of `length` scalars.
  @inline(__always)
  func reserve(rows: Int, length: Int) {
    if rows > rowCapacity {
      rowCapacity = rows * 2
      for buffer in [rowCounts, first, last] { buffer.deallocate() }
      rowCounts = .allocate(capacity: rowCapacity)
      first = .allocate(capacity: rowCapacity)
      last = .allocate(capacity: rowCapacity)
    }
    let cells = rows * length
    if cells > cellCapacity {
      cellCapacity = cells * 2
      columns.deallocate()
      scores.deallocate()
      from.deallocate()
      columns = .allocate(capacity: cellCapacity)
      scores = .allocate(capacity: cellCapacity)
      from = .allocate(capacity: cellCapacity)
    }
  }
}

/// The first offset in `start..<end` whose unit is `wanted`, or `end` when there is none.
@inline(__always)
private func find<Unit: FixedWidthInteger & UnsignedInteger>(
  _ wanted: UInt32, in text: UnsafePointer<Unit>, from start: Int, to end: Int
) -> Int {
  guard start < end else { return end }
  if Unit.self == UInt8.self {
    guard wanted < 0x80 else { return end }
    let raw = UnsafeRawPointer(text)
    guard let found = memchr(raw + start, Int32(wanted), end - start) else { return end }
    return raw.distance(to: UnsafeRawPointer(found))
  }
  var at = start
  while at < end, UInt32(text[at]) != wanted { at += 1 }
  return at
}

/// Finds the best alignment of `term` in `text`, the `count` scalars of one path, and returns its
/// score, or nil when the term's characters do not all appear in order. When `positions` is given,
/// the matched offsets of that best alignment are appended to it.
///
/// This scores every alignment as a Smith-Waterman-style pass would, as fzf's v2 algorithm does,
/// but only visits the places where each term character occurs. Each row only spans the columns
/// its character can take: from where a greedy forward scan first finds it to where a greedy
/// backward scan last finds it. Because a gap costs the same for each character after its first,
/// the best place to jump from is a running maximum over the row above, so each row costs the
/// number of matches in it and the row above, not the length of the path.
@inline(__always)
func align<Unit: FixedWidthInteger & UnsignedInteger>(
  term: UnsafeBufferPointer<UInt32>,
  text: UnsafePointer<Unit>,
  bonus: UnsafePointer<UInt8>,
  count: Int,
  scratch: Scratch,
  positions: UnsafeMutablePointer<[Int]>? = nil
) -> Int? {
  let rows = term.count
  guard rows > 0, rows <= count else { return rows == 0 ? 0 : nil }
  scratch.reserve(rows: rows, length: count)
  let first = scratch.first
  let last = scratch.last

  var column = 0
  for row in 0..<rows {
    column = find(term[row], in: text, from: column, to: count)
    if column == count { return nil }
    first[row] = column
    column += 1
  }
  column = count - 1
  for row in stride(from: rows - 1, through: 0, by: -1) {
    let wanted = term[row]
    while UInt32(text[column]) != wanted { column -= 1 }
    last[row] = column
    column -= 1
  }

  @inline(__always) func boundary(_ at: Int) -> Int { Int(bonus[at] & 0x0F) }
  @inline(__always) func fileName(_ at: Int) -> Int { Int(bonus[at] >> 7) &* Scoring.fileName }
  @inline(__always) func opening(_ at: Int) -> Int {
    Scoring.match &+ boundary(at) &* Scoring.firstCharacterMultiplier &+ fileName(at)
  }

  if rows == 1 {
    let wanted = term[0]
    let end = last[0] + 1
    var at = first[0]
    var best = Int.min
    var bestAt = at
    while at < end {
      let score = opening(at)
      if score > best {
        best = score
        bestAt = at
      }
      at = find(wanted, in: text, from: at + 1, to: end)
    }
    positions?.pointee.append(bestAt)
    return best
  }

  let columns = scratch.columns
  let scores = scratch.scores
  let from = scratch.from
  let rowCounts = scratch.rowCounts

  var entries = 0
  do {
    let wanted = term[0]
    let end = last[0] + 1
    var at = first[0]
    while at < end {
      columns[entries] = Int32(at)
      scores[entries] = Int32(opening(at))
      entries += 1
      at = find(wanted, in: text, from: at + 1, to: end)
    }
    rowCounts[0] = entries
  }

  for row in 1..<rows {
    let wanted = term[row]
    let above = (row - 1) * count
    let aboveCount = rowCounts[row - 1]
    let here = row * count
    entries = 0
    // The best entry above at least two columns back, keyed so that a later column's gap cost
    // only needs adding: score + (gapStart - gapExtension * column) + gapExtension * (at - 2).
    var gapKey = Int.min
    var gapFrom = -1
    var next = 0
    let end = last[row] + 1
    var at = find(wanted, in: text, from: max(first[row], Int(columns[above]) + 1), to: end)
    while at < end {
      while next < aboveCount, Int(columns[above + next]) <= at - 2 {
        let key = Int(scores[above + next]) &- Scoring.gapExtension &* Int(columns[above + next])
        if key > gapKey {
          gapKey = key
          gapFrom = next
        }
        next += 1
      }
      let base = Scoring.match &+ fileName(at)
      let bonusHere = boundary(at)
      var best = Int.min
      var bestFrom = -1
      if gapKey != Int.min {
        best = gapKey &+ Scoring.gapStart &+ Scoring.gapExtension &* (at - 2) &+ base &+ bonusHere
        bestFrom = gapFrom
      }
      if next < aboveCount, Int(columns[above + next]) == at - 1 {
        let followed =
          Int(scores[above + next]) &+ base &+ max(bonusHere, Scoring.consecutive)
        if followed >= best {
          best = followed
          bestFrom = next
        }
      }
      if bestFrom >= 0 {
        columns[here + entries] = Int32(at)
        scores[here + entries] = Int32(clamping: best)
        from[here + entries] = Int32(bestFrom)
        entries += 1
      }
      at = find(wanted, in: text, from: at + 1, to: end)
    }
    if entries == 0 { return nil }
    rowCounts[row] = entries
  }

  let lastRow = (rows - 1) * count
  var best = Int32.min
  var bestEntry = 0
  for entry in 0..<rowCounts[rows - 1] where scores[lastRow + entry] > best {
    best = scores[lastRow + entry]
    bestEntry = entry
  }

  if let positions {
    let start = positions.pointee.count
    var entry = bestEntry
    for row in stride(from: rows - 1, through: 0, by: -1) {
      positions.pointee.append(Int(columns[row * count + entry]))
      if row > 0 { entry = Int(from[row * count + entry]) }
    }
    positions.pointee[start...].reverse()
  }
  return Int(best)
}

/// A query's terms as scalars, folded when matching ignores case, with their character masks.
///
/// It lives in this file with `align` so that the optimiser can specialise and inline `align`
/// into the loop over every path, which it cannot do across files in a debug build.
struct PreparedQuery: Sendable {
  let terms: [[UInt32]]
  let masks: [UInt64]
  let isCaseSensitive: Bool

  init(_ query: FuzzyQuery) {
    isCaseSensitive = query.isCaseSensitive
    terms = query.terms.map { term in
      term.unicodeScalars.map { query.isCaseSensitive ? $0.value : foldCase($0.value) }
    }
    masks = terms.map { term in term.reduce(0) { $0 | characterMask(foldCase($1)) } }
  }

  /// Whether every path this query matches is sure to have matched `earlier` too, so that only
  /// the paths `earlier` matched need checking. That holds when each of `earlier`'s terms is a
  /// subsequence of one of this query's terms, compared as `earlier` matched.
  func narrows(_ earlier: PreparedQuery) -> Bool {
    if earlier.isCaseSensitive && !isCaseSensitive { return false }
    let mine = earlier.isCaseSensitive ? terms : terms.map { $0.map(foldCase) }
    return earlier.terms.allSatisfy { old in
      mine.contains { new in
        var next = new.startIndex
        for value in old {
          guard let found = new[next...].firstIndex(of: value) else { return false }
          next = found + 1
        }
        return true
      }
    }
  }

  /// The path at `index`'s score, appending each term's matched offsets to `positions`.
  func score(
    _ index: Int, in corpus: FuzzyCorpus, scratch: Scratch, positions: inout [Int]
  ) -> Int? {
    withUnsafeMutablePointer(to: &positions) { positions in
      withTables(corpus) { $0.score(index, scratch: scratch, positions: positions) }
    }
  }

  /// Calls `body` with the corpus's and this query's arrays as pointers, so that scoring many
  /// paths touches no reference counts.
  func withTables<Result>(_ corpus: FuzzyCorpus, _ body: (Tables) -> Result) -> Result {
    let flat = terms.flatMap { $0 }
    var ends = [Int]()
    for term in terms { ends.append((ends.last ?? 0) + term.count) }
    let narrowText = isCaseSensitive ? corpus.narrow.original : corpus.narrow.folded
    let wideText = isCaseSensitive ? corpus.wide.original : corpus.wide.folded
    let rows = OneByteRows(terms: terms)
    return flat.withUnsafeBufferPointer { flat in
      ends.withUnsafeBufferPointer { ends in
        masks.withUnsafeBufferPointer { termMasks in
          corpus.masks.withUnsafeBufferPointer { masks in
            corpus.offsets.withUnsafeBufferPointer { offsets in
              corpus.lengths.withUnsafeBufferPointer { lengths in
                corpus.isWide.withUnsafeBufferPointer { isWide in
                  narrowText.withUnsafeBufferPointer { narrowText in
                    corpus.narrow.bonus.withUnsafeBufferPointer { narrowBonus in
                      wideText.withUnsafeBufferPointer { wideText in
                        corpus.wide.bonus.withUnsafeBufferPointer { wideBonus in
                          body(
                            Tables(
                              terms: flat, termEnds: ends, termMasks: termMasks, masks: masks,
                              offsets: offsets, lengths: lengths, isWide: isWide,
                              narrowText: narrowText.baseAddress,
                              narrowBonus: narrowBonus.baseAddress,
                              wideText: wideText.baseAddress, wideBonus: wideBonus.baseAddress,
                              rows: rows))
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}

/// A query and a corpus as pointers, valid only inside `PreparedQuery.withTables`.
struct Tables {
  /// Every term's scalars, end to end; `termEnds` says where each ends.
  let terms: UnsafeBufferPointer<UInt32>
  let termEnds: UnsafeBufferPointer<Int>
  let termMasks: UnsafeBufferPointer<UInt64>
  let masks: UnsafeBufferPointer<UInt64>
  let offsets: UnsafeBufferPointer<Int>
  let lengths: UnsafeBufferPointer<Int32>
  let isWide: UnsafeBufferPointer<Bool>
  let narrowText: UnsafePointer<UInt8>?
  let narrowBonus: UnsafePointer<UInt8>?
  let wideText: UnsafePointer<UInt32>?
  let wideBonus: UnsafePointer<UInt8>?
  /// The query's rows for `scoreInOnePass`, or nil when it cannot score this query.
  let rows: OneByteRows?

  /// The path at `index`'s score, the sum of every term's, or nil when a term does not match.
  /// When `positions` is given, each term's matched offsets are appended to it.
  @inline(__always)
  func score(
    _ index: Int, scratch: Scratch, positions: UnsafeMutablePointer<[Int]>? = nil
  ) -> Int? {
    let mask = masks[index]
    for termMask in termMasks where termMask & mask != termMask { return nil }
    let offset = offsets[index]
    let count = Int(lengths[index])
    if positions == nil, !isWide[index], let rows {
      return scoreInOnePass(
        narrowText! + offset, narrowBonus! + offset, count, rows, scratch)
    }
    if isWide[index] {
      return score(wideText! + offset, wideBonus! + offset, count, scratch, positions)
    }
    return score(narrowText! + offset, narrowBonus! + offset, count, scratch, positions)
  }

  @inline(__always)
  private func score<Unit: FixedWidthInteger & UnsignedInteger>(
    _ text: UnsafePointer<Unit>, _ bonus: UnsafePointer<UInt8>, _ count: Int,
    _ scratch: Scratch, _ positions: UnsafeMutablePointer<[Int]>?
  ) -> Int? {
    var total = 0
    var start = 0
    for end in termEnds {
      let term = UnsafeBufferPointer(rebasing: terms[start..<end])
      guard
        let score = align(
          term: term, text: text, bonus: bonus, count: count, scratch: scratch,
          positions: positions)
      else { return nil }
      total += score
      start = end
    }
    return total
  }

  /// Scores the same alignments as `align` does for every term, but in one pass along the path,
  /// for ranking. It gives the same score and no positions.
  ///
  /// At each scalar, every row whose character it is takes the best way to end there: from the
  /// row above's entry one column back, or by a gap from its best entry further back. Rows are
  /// visited from the last to the first, so a row reads the row above as it stood before this
  /// column. Only the latest entry in a row is kept apart; older ones fold into a running best
  /// keyed as `align` keys them, because a later column can only reach them by a gap.
  @inline(__always)
  private func scoreInOnePass(
    _ text: UnsafePointer<UInt8>, _ bonus: UnsafePointer<UInt8>, _ count: Int,
    _ rows: OneByteRows, _ scratch: Scratch
  ) -> Int? {
    let latestColumn = scratch.latestColumn
    let latestScore = scratch.latestScore
    let gapKey = scratch.gapKey
    let bestScore = scratch.bestScore
    for row in 0..<rows.count {
      latestColumn[row] = Int.min / 2
      latestScore[row] = Int.min
      gapKey[row] = Int.min
      bestScore[row] = Int.min
    }
    let firstRows = rows.firstRows
    let lastRows = rows.lastRows
    rows.table.withUnsafeBufferPointer { table in
      // Nothing can match before the first scalar that starts a term, or after the last one
      // that ends a term.
      var start = 0
      while start < count, table[Int(text[start])] & firstRows == 0 { start += 1 }
      var end = count
      while end > start, table[Int(text[end - 1])] & lastRows == 0 { end -= 1 }
      for at in start..<end {
        var wanting = table[Int(text[at])]
        guard wanting != 0 else { continue }
        let boundary = Int(bonus[at] & 0x0F)
        let base = Scoring.match &+ Int(bonus[at] >> 7) &* Scoring.fileName
        while wanting != 0 {
          let row = 63 &- wanting.leadingZeroBitCount
          wanting &= ~(1 << UInt64(row))
          var score: Int
          if firstRows & (1 << UInt64(row)) != 0 {
            score = base &+ boundary &* Scoring.firstCharacterMultiplier
          } else {
            let above = row &- 1
            let aboveColumn = latestColumn[above]
            var key = gapKey[above]
            if aboveColumn <= at &- 2, latestScore[above] != Int.min {
              key = max(key, latestScore[above] &- Scoring.gapExtension &* aboveColumn)
            }
            score = Int.min
            if key != Int.min {
              score =
                key &+ Scoring.gapStart &+ Scoring.gapExtension &* (at &- 2) &+ base
                &+ boundary
            }
            if aboveColumn == at &- 1 {
              score = max(
                score, latestScore[above] &+ base &+ max(boundary, Scoring.consecutive))
            }
            if score == Int.min { continue }
          }
          if latestScore[row] != Int.min {
            gapKey[row] = max(
              gapKey[row], latestScore[row] &- Scoring.gapExtension &* latestColumn[row])
          }
          latestColumn[row] = at
          latestScore[row] = score
          bestScore[row] = max(bestScore[row], score)
        }
      }
    }
    var total = 0
    for row in 0..<rows.count where rows.lastRows & (1 << UInt64(row)) != 0 {
      guard bestScore[row] != Int.min else { return nil }
      total += bestScore[row]
    }
    return total
  }
}

/// A query whose terms are all ASCII and 64 characters or fewer in all, as rows numbered across
/// its terms, for `Tables.scoreInOnePass`.
struct OneByteRows {
  /// For each byte, the rows whose character it is, a bit per row.
  let table: [UInt64]
  /// The rows that start a term.
  let firstRows: UInt64
  /// The rows that end a term.
  let lastRows: UInt64
  let count: Int

  init?(terms: [[UInt32]]) {
    var table = [UInt64](repeating: 0, count: 256)
    var firstRows: UInt64 = 0
    var lastRows: UInt64 = 0
    var row = 0
    for term in terms {
      for (offset, value) in term.enumerated() {
        guard value < 0x80, row < 64 else { return nil }
        table[Int(value)] |= 1 << UInt64(row)
        if offset == 0 { firstRows |= 1 << UInt64(row) }
        if offset == term.count - 1 { lastRows |= 1 << UInt64(row) }
        row += 1
      }
    }
    self.table = table
    self.firstRows = firstRows
    self.lastRows = lastRows
    count = row
  }
}

/// Scores one search's candidates, a chunk at a time, into `output`: `Int32.min` for a path that
/// does not match. Chunks may run at once on different threads; each writes only its own slots
/// and uses only its own scratch, which is why sharing the pointer and scratches is safe.
struct ScoringJob: @unchecked Sendable {
  static let chunkSize = 8192

  let query: PreparedQuery
  let corpus: FuzzyCorpus
  /// The corpus indices to check, or nil to check every path.
  let candidates: [Int32]?
  let count: Int
  let scratches: [Scratch]
  let output: UnsafeMutablePointer<Int32>

  func run(chunk: Int) {
    let scratch = scratches[chunk]
    let range = (chunk * Self.chunkSize)..<min(count, (chunk + 1) * Self.chunkSize)
    query.withTables(corpus) { tables in
      if let candidates {
        candidates.withUnsafeBufferPointer { candidates in
          for slot in range {
            let score = tables.score(Int(candidates[slot]), scratch: scratch)
            output[slot] = score.map { Int32(clamping: $0) } ?? .min
          }
        }
      } else {
        for slot in range {
          let score = tables.score(slot, scratch: scratch)
          output[slot] = score.map { Int32(clamping: $0) } ?? .min
        }
      }
    }
  }
}
