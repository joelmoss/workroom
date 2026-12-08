extension RandomAccessCollection {
  /// The index of the first element for which `isInSecondPart` is true, in a collection where every
  /// such element comes after every other: a binary search, O(log n). `endIndex` if there is none.
  func partitioningIndex(where isInSecondPart: (Element) -> Bool) -> Index {
    var low = startIndex
    var count = self.count
    while count > 0 {
      let half = count / 2
      let middle = index(low, offsetBy: half)
      if isInSecondPart(self[middle]) {
        count = half
      } else {
        low = index(after: middle)
        count -= half + 1
      }
    }
    return low
  }
}
