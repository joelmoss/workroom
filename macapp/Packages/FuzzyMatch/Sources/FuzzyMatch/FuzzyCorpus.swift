/// The paths of one listing, prepared once so that every keystroke only scans flat arrays.
///
/// Each path is kept as its Unicode scalars, as typed and folded to lowercase, beside a bonus per
/// scalar for where a word starts. A path that is all ASCII is kept a byte per scalar; any other
/// path is kept four bytes per scalar. Both are indexed by scalar, so a match position is an
/// offset into the path's `unicodeScalars` either way.
public struct FuzzyCorpus: Sendable {
  let paths: [String]
  /// Where each path starts in `narrow` or `wide`, whichever `isWide` names.
  let offsets: [Int]
  /// Each path's length in Unicode scalars.
  let lengths: [Int32]
  /// Whether each path is kept in `wide`, because it has a scalar outside ASCII.
  let isWide: [Bool]
  /// The scalar offset at which each path's last component, its file name, starts.
  let fileNameStarts: [Int32]
  /// Which characters each path holds once folded, as `characterMask` sets them.
  let masks: [UInt64]
  let narrow: Storage<UInt8>
  let wide: Storage<UInt32>

  /// Prepares `paths` for searching. A path is a string of `/`-separated components.
  public init(_ paths: [String]) {
    self.paths = paths
    var offsets = [Int]()
    var lengths = [Int32]()
    var isWide = [Bool]()
    var fileNameStarts = [Int32]()
    var masks = [UInt64]()
    offsets.reserveCapacity(paths.count)
    lengths.reserveCapacity(paths.count)
    isWide.reserveCapacity(paths.count)
    fileNameStarts.reserveCapacity(paths.count)
    masks.reserveCapacity(paths.count)
    var narrow = Storage<UInt8>()
    var wide = Storage<UInt32>()
    var scalars = [UInt32]()

    for path in paths {
      scalars.removeAll(keepingCapacity: true)
      var ascii = true
      for scalar in path.unicodeScalars {
        scalars.append(scalar.value)
        if scalar.value >= 0x80 { ascii = false }
      }
      let fileNameStart = (scalars.lastIndex(of: 0x2F) ?? -1) + 1
      var mask: UInt64 = 0
      for value in scalars { mask |= characterMask(foldCase(value)) }

      offsets.append(ascii ? narrow.original.count : wide.original.count)
      lengths.append(Int32(scalars.count))
      isWide.append(!ascii)
      fileNameStarts.append(Int32(fileNameStart))
      masks.append(mask)
      if ascii {
        narrow.append(scalars, fileNameStart: fileNameStart)
      } else {
        wide.append(scalars, fileNameStart: fileNameStart)
      }
    }

    self.offsets = offsets
    self.lengths = lengths
    self.isWide = isWide
    self.fileNameStarts = fileNameStarts
    self.masks = masks
    self.narrow = narrow
    self.wide = wide
  }

  /// The number of paths.
  public var count: Int { paths.count }

  /// The path at `index`, as given.
  public subscript(index: Int) -> String { paths[index] }

  /// Whether the path at `a` sorts before the one at `b` by Unicode scalar values.
  func scalarsPrecede(_ a: Int, _ b: Int) -> Bool {
    let lengthA = Int(lengths[a])
    let lengthB = Int(lengths[b])
    for offset in 0..<min(lengthA, lengthB) {
      let x = scalar(a, offset)
      let y = scalar(b, offset)
      if x != y { return x < y }
    }
    return lengthA < lengthB
  }

  private func scalar(_ index: Int, _ offset: Int) -> UInt32 {
    let at = offsets[index] + offset
    return isWide[index] ? wide.original[at] : UInt32(narrow.original[at])
  }
}

/// Paths laid end to end in flat arrays, one element per Unicode scalar.
struct Storage<Unit: FixedWidthInteger & UnsignedInteger & Sendable>: Sendable {
  /// The scalars as given.
  var original = [Unit]()
  /// The scalars folded to lowercase by `foldCase`.
  var folded = [Unit]()
  /// What a match earns at each scalar besides `Scoring.match`: the low four bits hold the
  /// boundary bonus from `Scoring.boundary`, and the top bit is set when the scalar is in the file
  /// name.
  var bonus = [UInt8]()

  mutating func append(_ scalars: [UInt32], fileNameStart: Int) {
    var previous: UInt32 = 0x2F
    for (offset, value) in scalars.enumerated() {
      original.append(Unit(truncatingIfNeeded: value))
      folded.append(Unit(truncatingIfNeeded: foldCase(value)))
      let fileName: UInt8 = offset >= fileNameStart ? 0x80 : 0
      bonus.append(UInt8(Scoring.boundary(previous: previous, current: value)) | fileName)
      previous = value
    }
  }
}

/// The bit `characterMask` gives one folded scalar: one per ASCII letter and digit, and the rest
/// shared by everything else. A path can only match a term whose mask is a subset of its own.
@inline(__always)
func characterMask(_ folded: UInt32) -> UInt64 {
  switch folded {
  case 0x61...0x7A: return 1 << UInt64(folded - 0x61)
  case 0x30...0x39: return 1 << UInt64(folded - 0x30 + 26)
  default: return 1 << UInt64(36 + folded % 28)
  }
}
