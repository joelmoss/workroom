import Foundation

/// What Find in Workroom asks the host to search for (#904). The daemon runs it as `git grep`.
public struct FileSearchQuery: Hashable, Sendable {
  public var text: String
  public var caseSensitive: Bool
  public var wholeWord: Bool
  /// POSIX extended, as git's `-E`.
  public var regex: Bool
  /// Search files git ignores too.
  public var includeIgnored: Bool
  /// Globs naming the files to search. A leading `!` excludes, and one with no `/` matches at any
  /// depth.
  public var globs: [String]

  public init(
    text: String, caseSensitive: Bool = false, wholeWord: Bool = false, regex: Bool = false,
    includeIgnored: Bool = false, globs: [String] = []
  ) {
    self.text = text
    self.caseSensitive = caseSensitive
    self.wholeWord = wholeWord
    self.regex = regex
    self.includeIgnored = includeIgnored
    self.globs = globs
  }
}

/// One matching line, as the daemon previews it.
public struct FileSearchMatch: Hashable, Sendable {
  /// 1-based.
  public var line: Int
  /// The first match's 1-based UTF-16 column in the whole line, `FileReveal.column`'s unit; nil
  /// when it lies past what the host kept of a very long line.
  public var column: Int?
  /// The first match's UTF-16 length, or nil when it isn't known.
  public var length: Int?
  /// At most 240 bytes of the line around the match.
  public var text: String
  /// UTF-16 offsets in `text` of each match.
  public var ranges: [Range<Int>]
  /// `text` starts after the line's start or ends before its end.
  public var cutStart: Bool
  public var cutEnd: Bool

  public init(
    line: Int, column: Int? = nil, length: Int? = nil, text: String, ranges: [Range<Int>] = [],
    cutStart: Bool = false, cutEnd: Bool = false
  ) {
    self.line = line
    self.column = column
    self.length = length
    self.text = text
    self.ranges = ranges
    self.cutStart = cutStart
    self.cutEnd = cutEnd
  }
}

/// A file's matches in one batch. A file's matches may continue in the next batch.
public struct FileSearchFile: Hashable, Sendable {
  /// Repository-relative.
  public var path: String
  public var matches: [FileSearchMatch]

  public init(path: String, matches: [FileSearchMatch] = []) {
    self.path = path
    self.matches = matches
  }
}

/// How a search ended.
public enum FileSearchEnd: Equatable, Sendable {
  case done
  /// It stopped at the 5,000-match cap.
  case truncated
  /// It stopped at the one-minute deadline.
  case timedOut
  case failed(String)

  /// The daemon's `search_ended` `reason` and `message`.
  public init(wire reason: String, message: String?) {
    switch reason {
    case "done": self = .done
    case "truncated": self = .truncated
    case "timed_out": self = .timedOut
    case "failed": self = .failed(message ?? "The search failed.")
    default: self = .failed(message ?? reason)
    }
  }
}

/// What a search reports. `.lost` is synthesized locally when the connection carrying it dies; a
/// cancelled search reports nothing more.
public enum FileSearchEvent: Equatable, Sendable {
  case results([FileSearchFile])
  case ended(FileSearchEnd)
  case lost
}

public struct FileSearchHandle: Sendable {
  /// Ends the search and its `git`. Idempotent, and safe after the search or connection ended.
  public let cancel: @Sendable () async -> Void

  public init(cancel: @escaping @Sendable () async -> Void) {
    self.cancel = cancel
  }
}

/// Searches the text of a repository's files on the host that holds them (#904).
public protocol FileSearching: Sendable {
  var context: FileContext { get }
  /// Starts a search. `onEvent` hears its batches in order, then one `.ended` or `.lost`, on a
  /// background thread.
  func search(
    _ query: FileSearchQuery, onEvent: @escaping @Sendable (FileSearchEvent) -> Void
  ) async throws -> FileSearchHandle
}
