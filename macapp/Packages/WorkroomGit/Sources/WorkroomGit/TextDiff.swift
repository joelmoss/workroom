import Foundation
import libgit2

/// The diff between two texts that are in no repository, such as a file on disk and the unsaved
/// buffer showing it (#897), as git-format unified-diff text for `UnifiedDiff.parse`.
public enum TextDiff {
  /// The unified diff from `old` to `new`, both labelled `path`; empty when they are the same. Nil
  /// when libgit2 is unavailable or fails.
  public static func unified(from old: String, to new: String, path: String) -> String? {
    guard LibGit2.isReady else { return nil }
    let oldBytes = Array(old.utf8)
    let newBytes = Array(new.utf8)
    return oldBytes.withUnsafeBufferPointer { oldBuffer in
      newBytes.withUnsafeBufferPointer { newBuffer in
        var patch: OpaquePointer?
        let code = git_patch_from_buffers(
          &patch, oldBuffer.baseAddress, oldBuffer.count, path,
          newBuffer.baseAddress, newBuffer.count, path, nil)
        guard code == 0 else {
          LibGit2.reportFailure("git_patch_from_buffers(\(path))", code: code)
          return nil
        }
        defer { git_patch_free(patch) }
        var buf = git_buf()
        let bufCode = git_patch_to_buf(&buf, patch)
        guard bufCode == 0 else {
          LibGit2.reportFailure("git_patch_to_buf(\(path))", code: bufCode)
          return nil
        }
        defer { git_buf_dispose(&buf) }
        guard let text = buf.ptr else { return "" }
        return String(cString: text)
      }
    }
  }
}
