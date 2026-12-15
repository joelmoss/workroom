import Darwin
import Foundation
import WorkroomVCS

/// A File v8 write body. Offsets count bytes in the saved file, including its BOM and line
/// endings. Each record is three big-endian UInt32s (start, exclusive end, replacement
/// length) followed by the replacement bytes. The header describes the complete result.
enum FileDelta {
  static func encode(from original: Data, expecting hash: String, to content: Data) -> Data? {
    guard original.count <= DaemonFilePayload.maxBytes, content.count <= DaemonFilePayload.maxBytes,
      FileContents.sha256(of: original) == hash
    else { return nil }
    // Rebase slices. Limit work on rewrites and avoid sending a large patch in place of LZ4.
    let base = Data(original)
    let target = Data(content)
    let budget = min(64 * 1024, target.count / 8)
    var body = Data()
    var old = 0
    var new = 0
    var changes = 0
    while old < base.count || new < target.count {
      let matched = commonPrefix(base, old, target, new)
      old += matched
      new += matched
      if old == base.count && new == target.count { break }
      guard changes < 128 else { return nil }
      changes += 1

      // Locate the next unchanged passage, even after an insertion or deletion. Try
      // successively larger skips for pastes. A missed match just costs more literal bytes.
      var end = base.count
      var resume = target.count
      for skip in [32, 256, 2048, 16384] where new + skip + 64 <= target.count {
        let anchor = target[(new + skip)..<(new + skip + 64)]
        if let match = base.range(of: anchor, in: old..<min(old + skip + 4096, base.count)) {
          end = match.lowerBound
          resume = new + skip
          break
        }
      }
      guard body.count + 12 + (resume - new) <= budget else { return nil }
      for field in [old, end, resume - new] {
        withUnsafeBytes(of: UInt32(field).bigEndian) { body.append(contentsOf: $0) }
      }
      body.append(target[new..<resume])
      old = end
      new = resume
    }
    return body.isEmpty ? nil : body
  }

  private static func commonPrefix(_ base: Data, _ old: Int, _ target: Data, _ new: Int) -> Int {
    base.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
      target.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
        let limit = min(a.count - old, b.count - new)
        guard let left = a.baseAddress, let right = b.baseAddress else { return 0 }
        var matched = 0
        for size in [4096, 64, 1] {
          while matched + size <= limit,
            memcmp(left + old + matched, right + new + matched, size) == 0
          {
            matched += size
          }
        }
        return matched
      }
    }
  }
}
