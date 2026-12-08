import CoreGraphics

/// How many laid-out lines have each width, so the widest is known when it gets shorter or is
/// deleted: with wrap off the view is as wide as the widest line. Every change is O(1), except
/// when the last line of the widest width goes, which looks over the widths there are.
struct LineWidths {
  private var counts: [CGFloat: Int] = [:]
  private(set) var widest: CGFloat = 0

  mutating func set(_ line: TextLine, to width: CGFloat) {
    guard line.countedWidth != width else { return }
    remove(line)
    counts[width, default: 0] += 1
    line.countedWidth = width
    widest = max(widest, width)
  }

  mutating func remove(_ line: TextLine) {
    guard let width = line.countedWidth else { return }
    line.countedWidth = nil
    let count = counts[width, default: 1] - 1
    counts[width] = count > 0 ? count : nil
    if count == 0 && width == widest { widest = counts.keys.max() ?? 0 }
  }

  mutating func removeAll() {
    counts.removeAll()
    widest = 0
  }
}
