import AppKit

/// Text runs by the colour they draw in, for accessibility, which reads text's style (#894).
extension ColourTable {
  /// A run of text in one colour: nil is no colour from this table, the text's own.
  struct Run: Equatable {
    var range: NSRange
    var colour: NSColor?
  }

  /// The runs that cover `range`, in order and with no gaps. Runs next to each other in the same
  /// colour are one.
  func runs(in range: NSRange) -> [Run] {
    guard let lineStorage = layoutManager?.lineStorage, range.length > 0,
      var position = lineStorage.getLine(atOffset: range.location)
    else { return range.length > 0 ? [Run(range: range, colour: nil)] : [] }
    var runs: [Run] = []
    func append(_ run: Run) {
      guard run.range.length > 0 else { return }
      if let last = runs.last, last.colour == run.colour, last.range.max == run.range.location {
        runs[runs.count - 1].range.length += run.range.length
      } else {
        runs.append(run)
      }
    }
    while true {
      if let part = range.intersection(position.range), part.length > 0 {
        let lineStart = position.range.location
        var at = part.location
        let inLine = NSRange(location: part.location - lineStart, length: part.length)
        for span in spans(of: position.data, overlapping: inLine) {
          let start = max(span.start + lineStart, part.location)
          let end = min(span.end + lineStart, part.max)
          guard end > start else { continue }
          append(Run(range: NSRange(location: at, length: start - at), colour: nil))
          append(Run(range: NSRange(location: start, length: end - start), colour: span.colour))
          at = end
        }
        append(Run(range: NSRange(location: at, length: part.max - at), colour: nil))
      }
      guard position.range.max < range.max,
        let next = lineStorage.getLine(atIndex: position.index + 1)
      else { break }
      position = next
    }
    return runs
  }

  /// The run around `offset` in one colour, over as many lines as it runs, as `NSTextView` finds
  /// a style's range. Nil past the end of the text.
  func run(at offset: Int) -> Run? {
    guard let lineStorage = layoutManager?.lineStorage, offset >= 0, offset < lineStorage.length,
      let position = lineStorage.getLine(atOffset: offset)
    else { return nil }
    if let lastRun, NSLocationInRange(offset, lastRun.range) { return lastRun }
    let found = longestRun(at: offset, in: position, of: lineStorage)
    lastRun = found
    return found
  }

  private func longestRun(
    at offset: Int, in position: TextLineStorage<TextLine>.TextLinePosition,
    of lineStorage: TextLineStorage<TextLine>
  ) -> Run? {
    let lineRuns = runs(in: position.range)
    guard var run = lineRuns.first(where: { NSLocationInRange(offset, $0.range) }) else {
      return nil
    }
    // Backwards, while a line ends in the same colour, then forwards while one starts in it,
    // stepping from line to line in the tree: in text with no colour the run is all of it, and
    // finding each line from the root took 110 ms over 8 MB.
    guard let start = lineStorage.search(for: position.range.location) else { return run }
    if run.range.location == position.range.location {
      var cursor = start
      while let previous = lineStorage.position(before: cursor) {
        let line = TextLineStorage<TextLine>.TextLinePosition(position: previous)
        guard let last = edgeRun(of: line, last: true), last.colour == run.colour else { break }
        run.range = NSRange(
          location: last.range.location, length: run.range.max - last.range.location)
        if last.range.location != line.range.location { break }
        cursor = previous
      }
    }
    if run.range.max == position.range.max {
      var cursor = start
      while let next = lineStorage.position(after: cursor) {
        let line = TextLineStorage<TextLine>.TextLinePosition(position: next)
        guard let first = edgeRun(of: line, last: false), first.colour == run.colour else { break }
        run.range.length = first.range.max - run.range.location
        if first.range.max != line.range.max { break }
        cursor = next
      }
    }
    return run
  }

  /// A line's first or last run: the whole line for one with no colour, without listing its runs.
  private func edgeRun(of line: TextLineStorage<TextLine>.TextLinePosition, last: Bool) -> Run? {
    if line.data.colour.hasNoSpans(generation: generation) {
      return Run(range: line.range, colour: nil)
    }
    let lineRuns = runs(in: line.range)
    return last ? lineRuns.last : lineRuns.first
  }
}
