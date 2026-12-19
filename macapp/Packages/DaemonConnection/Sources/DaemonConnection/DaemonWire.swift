import Foundation
import WorkroomVCS

// The daemon's wire types that the connection itself encodes or decodes. The services' own request
// and reply types stay with their adapters in the app.

public struct DaemonFileRequest: Encodable, Sendable {
  public var version = 1
  public let method: String
  // ponytail: `backend` (always "git") and `shared_root` are jj-era wire fields (#266), still sent
  // for daemons built before it. Prune once no supported daemon predates #266.
  public var backend: String?
  public var root: String?
  public var sharedRoot: String?
  public var path: String?
  public var symlinks: String?
  public var maxBytes: Int?
  public var subscription: UInt64?
  /// A `write`'s bytes, base64, before binary payloads (#896).
  public var content: String?
  /// Version 7: what a `read` accepts, or what follows a `write`'s JSON and NUL separator.
  public var payload: DaemonFilePayload?
  /// A binary `write` describes the original bytes, even when it sends them compressed.
  public var payloadSize: Int?
  public var payloadSha256: String?
  /// A `write`'s guard: the hash of the bytes the buffer was loaded from, or last saved.
  public var expectedSha256: String?
  /// A `write`'s other guard, from version 3: there must be no file (#897).
  public var expectAbsent: Bool?
  /// With `expectAbsent`: the permission bits the created file gets (#897).
  public var mode: UInt32?
  /// A `rename`'s destination, repository-relative, from version 5 (#902).
  public var to: String?
  /// Version 6: omit a `read`'s content when its bytes still hash to this.
  public var knownSha256: String?
  /// Version 6: repository-relative `.editorconfig` paths for `read_configs`.
  public var paths: [String]?
  /// Version 9, `search` only (#904): the text, its options and the file globs.
  public var query: String?
  public var caseSensitive: Bool?
  public var wholeWord: Bool?
  public var regex: Bool?
  public var includeIgnored: Bool?
  public var globs: [String]?

  public init(
    method: String, backend: String? = nil, root: String? = nil, sharedRoot: String? = nil,
    path: String? = nil, symlinks: String? = nil, maxBytes: Int? = nil, subscription: UInt64? = nil,
    content: String? = nil, expectedSha256: String? = nil, expectAbsent: Bool? = nil
  ) {
    self.expectAbsent = expectAbsent
    self.method = method
    self.backend = backend
    self.root = root
    self.sharedRoot = sharedRoot
    self.path = path
    self.symlinks = symlinks
    self.maxBytes = maxBytes
    self.subscription = subscription
    self.content = content
    self.expectedSha256 = expectedSha256
  }
}

public enum DaemonFilePayload: String, Codable, Sendable {
  case raw, lz4, delta

  /// `MAX_READ_BYTES` in `file.rs` caps both reads and writes before compression.
  public static let maxBytes = 8 * 1024 * 1024
}

/// The File service versions this client speaks (`FILE_SERVICE_VERSION` in `file.rs`).
public enum DaemonFileVersion {
  /// What this client asks for first: 2 adds `write`, the read reply's `sha256`, `mode` and
  /// `writable`, and chunked requests (#896); 3 adds `write`'s `expect_absent` (#897); 4 adds
  /// `stat` (#906); 5 adds `create_file`, `create_directory`, `rename`, `duplicate` and `delete`,
  /// and the `Exists` failure (#902); 6 adds conditional `read` and `read_configs`; 7 adds
  /// optional raw or LZ4 block payloads to `read` and `write`; 8 adds delta writes; 9 adds
  /// `search` and `cancel_search` (#904).
  public static let current = 9
  /// The first version with `write`.
  public static let write = 2
  /// The first version whose `write` can create a file that must not exist.
  public static let create = 3
  /// The first version with `stat`.
  public static let stat = 4
  /// The first version with the Files tree's operations (#902).
  public static let operations = 5
  /// The first version with conditional reads and batched editor configuration reads.
  public static let editorReads = 6
  public static let binaryPayloads = 7
  public static let deltaWrites = 8
  /// The first version with Find in Workroom's `search` (#904).
  public static let search = 9
  /// Each version asked in turn until a daemon answers: newest first, down to 1.
  public static let asked = Array((1...current).reversed())
  /// What a daemon that predates version 2 refuses a newer request with (`parse` in `file.rs`).
  public static let unsupportedVersion = "unsupported file service version"
}

public struct DaemonFileCapabilities: Decodable {
  public let version: Int
  public let maxReadBytes: Int
  public let maxSubscriptions: Int

  public init(version: Int, maxReadBytes: Int, maxSubscriptions: Int) {
    self.version = version
    self.maxReadBytes = maxReadBytes
    self.maxSubscriptions = maxSubscriptions
  }
}

public struct DaemonFileSubscription: Decodable {
  public let subscription: UInt64

  public init(subscription: UInt64) {
    self.subscription = subscription
  }
}

/// An unsolicited frame from the daemon: File service, stream 0.
public struct DaemonFileEvent: Decodable {
  public let event: String
  public let subscription: UInt64
  public var paths: [String]?
  public var overflow: Bool?
  public var reason: String?
  /// A `search_results` batch (#904).
  public var files: [DaemonSearchFile]?
  /// A `search_ended`'s detail.
  public var message: String?

  /// Unknown event kinds are dropped rather than treated as errors, so a newer daemon can add one
  /// without failing the connection of an older client.
  public var model: FileWatchEvent? {
    switch event {
    case "changed": return .changed(paths: paths ?? [], overflow: overflow ?? false)
    case "ended": return .ended(reason: reason ?? "")
    default: return nil
    }
  }

  /// A search's event, or nil for any other kind.
  public var searchModel: FileSearchEvent? {
    switch event {
    case "search_results": return .results((files ?? []).map(\.model))
    case "search_ended": return .ended(FileSearchEnd(wire: reason ?? "", message: message))
    default: return nil
    }
  }

  public init(
    event: String, subscription: UInt64, paths: [String]? = nil, overflow: Bool? = nil,
    reason: String? = nil, files: [DaemonSearchFile]? = nil, message: String? = nil
  ) {
    self.event = event
    self.subscription = subscription
    self.paths = paths
    self.overflow = overflow
    self.reason = reason
    self.files = files
    self.message = message
  }
}

/// One file of a `search_results` batch (`SearchFile` in `search.rs`).
public struct DaemonSearchFile: Decodable, Sendable {
  public let path: String
  public let matches: [DaemonSearchMatch]

  public var model: FileSearchFile { FileSearchFile(path: path, matches: matches.map(\.model)) }

  public init(path: String, matches: [DaemonSearchMatch] = []) {
    self.path = path
    self.matches = matches
  }
}

/// One matching line (`SearchMatch` in `search.rs`). Offsets are UTF-16.
public struct DaemonSearchMatch: Decodable, Sendable {
  public let line: Int
  public let column: Int?
  public let length: Int?
  public let text: String
  /// `[start, end)` pairs in `text`.
  public let ranges: [[Int]]
  public let cutStart: Bool
  public let cutEnd: Bool

  /// A range that isn't two ordered offsets is dropped.
  public var model: FileSearchMatch {
    FileSearchMatch(
      line: line, column: column, length: length, text: text,
      ranges: ranges.compactMap { pair in
        guard pair.count == 2, pair[0] >= 0, pair[0] <= pair[1] else { return nil }
        return pair[0]..<pair[1]
      },
      cutStart: cutStart, cutEnd: cutEnd)
  }

  public init(
    line: Int, column: Int? = nil, length: Int? = nil, text: String, ranges: [[Int]] = [],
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

/// The reply envelope, decoded like `DaemonVCSReply` but with `FileError`'s own tags. Every failure is
/// `{"Tag": "message"}`.
public struct DaemonFileReply<T: Decodable>: Decodable {
  public let result: T
  private let version: Int
  public enum CodingKeys: CodingKey { case version, result, error }
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    // The daemon answers in the version it was asked in (#896).
    version = try values.decode(Int.self, forKey: .version)
    guard (1...DaemonFileVersion.current).contains(version) else {
      throw HostConnectionError.serviceUnavailable("Unsupported file response version.")
    }
    if values.contains(.error) {
      let failure = try values.decode([String: String].self, forKey: .error)
      guard failure.count == 1, let (kind, message) = failure.first else {
        throw HostConnectionError.serviceUnavailable("Malformed daemon failure.")
      }
      switch kind {
      case "Refused": throw FileServiceError.refused(message)
      case "TooLarge": throw FileServiceError.tooLarge
      case "NotFound": throw FileServiceError.notFound(message)
      case "ListingTruncated": throw FileServiceError.listingTruncated
      case "Conflict": throw FileServiceError.conflict(diskSHA256: message)
      case "Exists": throw FileServiceError.exists(message)
      case "LockContention": throw VCSError.lockContention
      case "Busy": throw FileServiceError.busy(message)
      case "WriteSlotBusy" where version >= 7: throw FileServiceError.writeSlotBusy(message)
      case "InvalidPattern": throw FileServiceError.invalidPattern(message)
      case "Unsupported", "Io": throw FileServiceError.failed(message)
      default: throw HostConnectionError.serviceUnavailable("Unknown daemon failure: \(kind)")
      }
    }
    result = try values.decode(T.self, forKey: .result)
  }

  public static func decode(_ data: Data, expectedVersion: Int? = nil) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    // Only a genuinely undecodable reply is wrapped. The typed failures `init(from:)` throws
    // (`FileServiceError`, `VCSError`, `RepositoryRoutingError`, `HostConnectionError`) propagate
    // unchanged, so a new one needs no edit here.
    do {
      let reply = try decoder.decode(Self.self, from: data)
      if let expectedVersion, reply.version != expectedVersion {
        throw HostConnectionError.serviceUnavailable("Unexpected file response version.")
      }
      return reply.result
    } catch let error as DecodingError {
      throw HostConnectionError.serviceUnavailable("Invalid file response: \(error)")
    }
  }
}

/// Deliberately separate from UI Codable: the versioned wire representation is its own contract.
public struct DaemonVCSReply<T: Decodable>: Decodable {
  public let result: T
  public enum CodingKeys: CodingKey { case version, result, error }
  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    guard try values.decode(Int.self, forKey: .version) == 1 else {
      throw HostConnectionError.serviceUnavailable("Unsupported VCS response version.")
    }
    if values.contains(.error) {
      if let name = try? values.decode(String.self, forKey: .error) {
        switch name {
        case "LockContention": throw VCSError.lockContention
        case "StaleSnapshot": throw VCSError.staleSnapshot
        default: throw HostConnectionError.serviceUnavailable("Unknown daemon failure: \(name)")
        }
      }
      let failure = try values.decode([String: String].self, forKey: .error)
      guard failure.count == 1, let (kind, message) = failure.first else {
        throw HostConnectionError.serviceUnavailable("Malformed daemon failure.")
      }
      switch kind {
      case "UnsupportedRepo": throw VCSError.unsupportedRepo(message)
      case "NotFound": throw VCSError.notFound(message)
      case "PartialData": throw VCSError.partialData(message)
      case "BackendVersion": throw VCSError.backendVersion(message)
      case "Io": throw VCSError.io(message)
      default: throw HostConnectionError.serviceUnavailable("Unknown daemon failure: \(kind)")
      }
    }
    result = try values.decode(T.self, forKey: .result)
  }
  public static func decode(_ data: Data) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    do { return try decoder.decode(Self.self, from: data).result } catch let error as VCSError {
      throw error
    } catch { throw HostConnectionError.serviceUnavailable("Invalid VCS response: \(error)") }
  }
}

/// The opcodes of `Service::Forward` (`0x05`), the wire contract of
/// `vcs/crates/workroomd/src/host/forward.rs` (issue #208). The service itself is `DaemonForwardService`,
/// in the app.
public enum ForwardOpcode {
  public static let open: UInt8 = 0x01
  public static let reply: UInt8 = 0x02
  public static let data: UInt8 = 0x03
  public static let eof: UInt8 = 0x04
  public static let close: UInt8 = 0x05
  /// On a listener's stream only (`ReverseForward`): one connection is waiting to be claimed.
  public static let accepted: UInt8 = 0x06
}
