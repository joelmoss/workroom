import DaemonConnection
import DaemonConnectionTestSupport
import Darwin
import Synchronization
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import XCTest

@testable import Workroom

/// The File service's negotiation, listing and reading end to end, on
/// `DaemonFileIntegrationTestCase`'s scaffold; `DaemonFileWatchTests` and
/// `DaemonHostWatcherTests` have the watching.
final class DaemonFileIntegrationTests: DaemonFileIntegrationTestCase {
  // MARK: Negotiation

  /// AC2: a protocol-2 daemon silently DROPS File envelopes, so the version is checked against the raw
  /// greeting before any is sent. Proven against a stand-in that records every service byte it gets.
  func testAProtocol2AgentIsNeverSentAFileEnvelopeAndReportsBackendVersion() async throws {
    let fake = try FakeDaemon(version: 2)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(
      host: .local, socketPath: fake.socketPath)
    connections.append(connection)
    let root = try gitRepo()
    let fileContext = try await context(root)
    XCTAssertThrowsError(try connection.files(context: fileContext)) { error in
      guard case VCSError.backendVersion = error else {
        return XCTFail("expected backendVersion, got \(error)")
      }
    }
    // Negotiation happened (VCS answered) and File was never spoken.
    XCTAssertEqual(Set(fake.receivedServices), [2], "only VCS envelopes may reach a v2 daemon")
    await connection.close()
  }

  /// A daemon from before saving (#896) speaks file service version 1 only: the app reads its
  /// files at 1, and a save fails as "too old" without a `write` reaching it.
  func testADaemonThatSpeaksFileVersionOneReadsButCannotSave() async throws {
    let fake = try FakeDaemon(version: DaemonHandshake.minFileVersion)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(host: .local, socketPath: fake.socketPath)
    connections.append(connection)
    XCTAssertEqual(connection.fileVersion, 1)
    let root = try gitRepo()
    let files = try connection.files(context: try await context(root))
    let writer = try XCTUnwrap(files as? FileWriting)
    do {
      _ = try await writer.write(path: "a.txt", content: Data("x".utf8), expecting: .sha256(""))
      XCTFail("a version 1 daemon can't save")
    } catch FileServiceError.writeUnsupported {
      XCTAssertEqual(FileSaveFailure(FileServiceError.writeUnsupported), .hostTooOld)
    }
    XCTAssertFalse(fake.receivedFileRequests.contains { $0.contains("write") }, "no write was sent")
  }

  /// Refuse newer versions as an older daemon does. A peer that just answers "1" to the first
  /// probe doesn't exercise the intervening versions. The fake transports strings, so inspect
  /// only a binary write's JSON header and use UTF-8 fixtures for binary replies.
  private func scriptedFiles(
    version: Int, host: HostID = .local, isolation: isolated (any Actor)? = #isolation,
    reply: @escaping @Sendable ([String: Any]) -> String
  ) async throws -> (FakeDaemon, DaemonClient) {
    let fake = try FakeDaemon(
      version: DaemonHandshake.minFileVersion,
      fileReplying: { json in
        let header = Data(json.utf8.prefix { $0 != 0 })
        guard let object = try? JSONSerialization.jsonObject(with: header),
          let request = object as? [String: Any],
          let asked = request["version"] as? Int
        else { return "{}" }
        if asked > version {
          return #"{"version":1,"error":{"Unsupported":"unsupported file service version"}}"#
        }
        if request["method"] as? String == "capabilities" {
          return #"{"version":\#(asked),"result":{"version":\#(asked),"#
            + #""max_read_bytes":8388608,"max_subscriptions":64}}"#
        }
        let body = reply(request)
        let end = body.firstIndex(of: "\0") ?? body.endIndex
        return #"{"version":\#(asked),\#(body[..<end])}\#(body[end...])"#
      })
    fakes.append(fake)
    let connection = try await DaemonClient.connect(host: host, socketPath: fake.socketPath)
    connections.append(connection)
    XCTAssertEqual(connection.fileVersion, version)
    XCTAssertEqual(fake.receivedFileRequests.count, DaemonFileVersion.current - version + 1)
    return (fake, connection)
  }

  private func operationCount(_ fake: FakeDaemon) -> Int {
    fake.receivedFileRequests.filter { !$0.contains(#""capabilities""#) }.count
  }

  func testOlderFileVersionsUseOrdinaryReadsWithTheirOwnLinkAndAccessRules() async throws {
    let context = try await context(root())
    let hash = FileContents.sha256(of: Data("x".utf8))
    for version in 1...5 {
      let (_, connection) = try await scriptedFiles(version: version) { request in
        XCTAssertEqual(request["version"] as? Int, version)
        XCTAssertEqual(request["method"] as? String, "read")
        XCTAssertNil(request["known_sha256"])
        XCTAssertNil(request["payload"])
        XCTAssertEqual(
          request["symlinks"] as? String, version == 1 ? "follow_within_root" : "follow")
        if request["path"] as? String == "gone/.editorconfig" {
          return #""error":{"NotFound":"gone"}"#
        }
        XCTAssertEqual(request["max_bytes"] as? Int, request["path"] as? String == "x" ? 1 : 65536)
        if version == 1 { return #""result":{"size":1,"content":"eA=="}"# }
        return #""result":{"size":1,"content":"eA==","mode":420,"#
          + #""writable":true,"sha256":"\#(hash)"}"#
      }
      let files = try connection.files(context: context)
      let check = try await files.checkContents(path: "x", maxBytes: 1, knownSHA256: hash)
      XCTAssertEqual(
        check,
        .unchanged(
          mode: version == 1 ? nil : 0o644,
          access: version == 1 ? .readOnly(.hostTooOld) : .writable))
      let configs = try await files.readConfigs(paths: ["gone/.editorconfig", ".editorconfig"])
      XCTAssertEqual(configs, [nil, Data("x".utf8)])
    }
  }

  func testVersionSixStillTransfersBase64WithoutBinaryHeadersOrSeparators() async throws {
    let bytes = Data([0, 255, 0, 13])
    let hash = FileContents.sha256(of: bytes)
    let (fake, connection) = try await scriptedFiles(version: 6) { request in
      XCTAssertNil(request["payload"])
      XCTAssertNil(request["payload_size"])
      XCTAssertNil(request["payload_sha256"])
      if request["method"] as? String == "write" {
        XCTAssertEqual(request["content"] as? String, bytes.base64EncodedString())
        XCTAssertEqual(request["expected_sha256"] as? String, hash)
        return #""result":{"size":4,"sha256":"\#(hash)","mode":420}"#
      }
      return #""result":{"size":4,"sha256":"\#(hash)","mode":420,"writable":true,"#
        + #""content":"\#(bytes.base64EncodedString())"}"#
    }
    let files = try await daemonFiles(root(), connection: connection)
    let file = try await files.readContents(path: "a", maxBytes: bytes.count)
    XCTAssertEqual(file.data, bytes)
    let writer = try XCTUnwrap(files as? FileWriting)
    _ = try await writer.write(path: "a", content: file.data, expecting: .sha256(file.sha256))
    XCTAssertFalse(fake.receivedFileRequests.contains { $0.utf8.contains(0) })
  }

  func testLeasedFileReadsSendOneHashAndOneOrderedBatchOfSixteen() async throws {
    let hash = FileContents.sha256(of: Data("x".utf8))
    let context = try await context(root())
    let (fake, connection) = try await scriptedFiles(version: 6) { request in
      XCTAssertEqual(request["root"] as? String, context.location.path)
      if request["method"] as? String == "read" {
        XCTAssertEqual(request["known_sha256"] as? String, hash)
        XCTAssertEqual(request["symlinks"] as? String, "follow")
        return #""result":{"size":1,"unchanged":true,"sha256":"\#(hash)","#
          + #""mode":384,"writable":false,"unwritable":"outside"}"#
      }
      XCTAssertEqual(request["method"] as? String, "read_configs")
      guard let paths = request["paths"] as? [String] else { return "{}" }
      XCTAssertTrue((1...16).contains(paths.count))
      let contents = paths.map { #""\#(Data($0.utf8).base64EncodedString())""# }
      return #""result":{"contents":[\#(contents.joined(separator: ","))]}"#
    }
    let manager = HostConnectionManager()
    let lease = try await manager.connect(host: .local) { connection }
    let service = try await manager.files(context: context)
    let files = LocalFallbackFileProvider(
      primary: service, fallback: NativeFileProvider(context: context))
    let check = try await files.checkContents(path: "x", maxBytes: 1, knownSHA256: hash)
    XCTAssertEqual(check, .unchanged(mode: 0o600, access: .readOnly(.outsideWorkroom)))
    let empty = try await files.readConfigs(paths: [])
    XCTAssertEqual(empty, [])
    let paths = (0..<16).map { "\($0)/.editorconfig" }
    let configs = try await files.readConfigs(paths: paths)
    XCTAssertEqual(configs, paths.map { Data($0.utf8) })
    XCTAssertEqual(operationCount(fake), 2, "one check, one batch")
    await manager.disconnect(lease)
    do {
      _ = try await service.readConfigs(paths: paths)
      XCTFail("a stale lease cannot read rules")
    } catch { XCTAssertEqual(error as? HostConnectionError, .staleGeneration) }
    do {
      _ = try await service.checkContents(path: "x", maxBytes: 1, knownSHA256: hash)
      XCTFail("a stale lease cannot check a file")
    } catch { XCTAssertEqual(error as? HostConnectionError, .staleGeneration) }
  }

  func testNoMatchWithoutTheRequestedHashAndCompleteMetadata() async throws {
    let hash = FileContents.sha256(of: Data("x".utf8))
    let (_, connection) = try await scriptedFiles(version: 6) { request in
      let path = request["path"] as? String
      let digest = path == "wrong" ? FileContents.sha256(of: Data()) : hash
      let fields: String =
        switch path {
        case "missing": #""writable":true"#
        case "conflict": #""mode":420,"writable":true,"unwritable":"file""#
        case "noAccess": #""mode":420"#
        case "content": #""mode":420,"writable":true,"content":"eA==""#
        default: #""mode":420,"writable":true"#
        }
      return #""result":{"size":1,"unchanged":true,"sha256":"\#(digest)",\#(fields)}"#
    }
    let files = try await daemonFiles(root(), connection: connection)
    for path in ["wrong", "missing", "conflict", "noAccess", "content", "oversize"] {
      do {
        _ = try await files.checkContents(
          path: path, maxBytes: path == "oversize" ? 0 : 1, knownSHA256: hash)
        XCTFail("accepted an invalid match: \(path)")
      } catch {
        XCTAssertEqual(error as? FileServiceError, .failed("Malformed unchanged file reply."))
      }
    }
  }

  func testBusyIsNotAMissingConfigOnEitherReadPath() async throws {
    let context = try await context(root())
    for version in [5, 6] {
      let (_, connection) = try await scriptedFiles(version: version) { _ in
        #""error":{"Busy":"too many reads in flight"}"#
      }
      let files = try connection.files(context: context)
      do {
        _ = try await files.readConfigs(paths: [".editorconfig"])
        XCTFail("a busy host is not evidence that no rules apply")
      } catch { XCTAssertEqual(error as? FileServiceError, .busy("too many reads in flight")) }
    }
  }

  func testADeepConfigWalkReachesTheRootAcrossBatches() async throws {
    let folder = try gitRepo()
    let (fake, connection) = try await scriptedFiles(version: 6) { request in
      let paths = request["paths"] as? [String] ?? []
      let root = Data("[*]\ninsert_final_newline=true\n".utf8).base64EncodedString()
      let contents = paths.map { $0 == ".editorconfig" ? #""\#(root)""# : "null" }
      return #""result":{"contents":[\#(contents.joined(separator: ","))]}"#
    }
    let router = RepositoryRouter(localFiles: { try connection.files(context: $0) })
    let path = String(repeating: "sub/", count: 17) + "a.txt"
    let rules = await EditorConfigReader.properties(
      for: .init(directory: folder.path, path: path, location: nil), router: router)
    XCTAssertEqual(rules?.insertFinalNewline, true)
    XCTAssertEqual(operationCount(fake), 2, "two batches")
  }

  func testARootInTheFirstBatchPreventsAStalledAncestorFromDiscardingItsSaveRules() async throws {
    let folder = try gitRepo()
    let (fake, connection) = try await scriptedFiles(version: 6) { request in
      let paths = request["paths"] as? [String] ?? []
      if paths.contains(".editorconfig") {
        return #""error":{"Io":"reading config files timed out after 10s"}"#
      }
      let root = Data("root=true\n[*]\ntrim_trailing_whitespace=true\n".utf8)
      let contents = paths.enumerated().map { index, _ in
        index == 1 ? #""\#(root.base64EncodedString())""# : "null"
      }
      return #""result":{"contents":[\#(contents.joined(separator: ","))]}"#
    }
    let router = RepositoryRouter(localFiles: { try connection.files(context: $0) })
    let path = String(repeating: "sub/", count: 17) + "a.txt"
    let rules = await EditorConfigReader.properties(
      for: .init(directory: folder.path, path: path, location: nil), router: router)
    XCTAssertEqual(rules?.trimTrailingWhitespace, true)
    XCTAssertEqual(operationCount(fake), 1, "one batch through the root")
  }

  func testAConfigTimeoutKeepsTheCompletedPrefixAndEndsTheWalk() async throws {
    let folder = try gitRepo()
    let (fake, connection) = try await scriptedFiles(version: 6) { _ in
      let config = Data("[*]\nindent_size=5\n".utf8).base64EncodedString()
      return #""result":{"contents":["\#(config)"],"completed":1}"#
    }
    let router = RepositoryRouter(localFiles: { try connection.files(context: $0) })
    let path = String(repeating: "sub/", count: 17) + "a.txt"
    let rules = await EditorConfigReader.properties(
      for: .init(directory: folder.path, path: path, location: nil), router: router,
      previous: .init(trimTrailingWhitespace: false))
    XCTAssertEqual(rules?.indentSize, .columns(5))
    XCTAssertEqual(rules?.trimTrailingWhitespace, false)
    XCTAssertEqual(operationCount(fake), 1, "no second deadline on the same mount")
  }

  func testANewRootOrCompletedWalkClearsOldAncestorRules() async throws {
    let folder = try gitRepo()
    let (_, connection) = try await scriptedFiles(version: 6) { request in
      let paths = request["paths"] as? [String] ?? []
      if paths.first == "rooted/.editorconfig" {
        let root = Data("root=true\n".utf8).base64EncodedString()
        return #""result":{"contents":["\#(root)"],"completed":1}"#
      }
      return #""result":{"contents":[null,null]}"#
    }
    let router = RepositoryRouter(localFiles: { try connection.files(context: $0) })
    for path in ["rooted/a.txt", "deleted/a.txt"] {
      let rules = await EditorConfigReader.properties(
        for: .init(directory: folder.path, path: path, location: nil), router: router,
        previous: .init(trimTrailingWhitespace: true))
      XCTAssertNil(try XCTUnwrap(rules).trimTrailingWhitespace, path)
    }
  }

  func testTemporaryContentionDoesNotDropTheRootConfig() async throws {
    let folder = try gitRepo()
    let attempts = Mutex(0)
    let (_, connection) = try await scriptedFiles(version: 6) { _ in
      let first = attempts.withLock {
        $0 += 1
        return $0 == 1
      }
      if first { return #""error":{"Busy":"full"}"# }
      let config = Data("[*]\nindent_size=6\n".utf8).base64EncodedString()
      return #""result":{"contents":["\#(config)"]}"#
    }
    let router = RepositoryRouter(localFiles: { try connection.files(context: $0) })
    let rules = await EditorConfigReader.properties(
      for: .init(directory: folder.path, path: "a.txt", location: nil), router: router)
    XCTAssertEqual(rules?.indentSize, .columns(6))
    XCTAssertEqual(attempts.withLock { $0 }, 2)
  }

  func testConditionalReadAndConfigParityWithNativeFiles() async throws {
    let (connection, _) = try await connect()
    let root = try root()
    let outside = try self.root().appendingPathComponent("rules")
    let limit = Data(repeating: 65, count: 65536)
    try limit.write(to: outside)
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent(".editorconfig"), withDestinationURL: outside)
    let folder = root.appendingPathComponent("sub")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try (limit + Data([66])).write(to: folder.appendingPathComponent(".editorconfig"))
    let context = try await context(root)
    let daemon = try connection.files(context: context)
    let native: FileProviding = NativeFileProvider(context: context)
    let paths = ["sub/.editorconfig", ".editorconfig", "gone/.editorconfig"]
    for files in [daemon, native] {
      let configs = try await files.readConfigs(paths: paths)
      XCTAssertEqual(configs, [nil, limit, nil])
      let file = try await files.readContents(path: ".editorconfig", maxBytes: limit.count)
      let same = try await files.checkContents(
        path: ".editorconfig", maxBytes: limit.count, knownSHA256: file.sha256)
      XCTAssertEqual(same, .unchanged(mode: file.mode, access: .readOnly(.outsideWorkroom)))
      let changed = try await files.checkContents(
        path: ".editorconfig", maxBytes: limit.count, knownSHA256: FileContents.sha256(of: Data()))
      XCTAssertEqual(changed, .changed(file))
    }
  }

  /// A daemon that greets fine but answers `capabilities` with reads this client doesn't speak — a
  /// newer daemon left running across an app rollback — is a version fact, not an outage. It must be
  /// `backendVersion`, the one error the router serves natively on, not `serviceUnavailable`, which
  /// left every local repository unreadable until the daemon restarted.
  func testIncompatibleVCSCapabilitiesReportBackendVersion() async throws {
    let fake = try FakeDaemon(
      version: 3, capabilities: #"{"version":1,"result":{"version":2,"reads":12,"exec":2}}"#)
    fakes.append(fake)
    do {
      let connection = try await DaemonClient.connect(
        host: .local, socketPath: fake.socketPath)
      connections.append(connection)
      XCTFail("an incompatible daemon must not connect")
    } catch VCSError.backendVersion {
    } catch {
      XCTFail("expected backendVersion, got \(error)")
    }
  }

  /// A peer that stays connected but stops reading leaves `send` blocked on the serial write queue
  /// (the send timeout is off after the handshake). Timing out only the stuck request left the
  /// connection in use, so every later request queued behind that send and timed out in turn. The
  /// stuck request's deadline must retire the connection, so the next request fails at once and the
  /// next acquisition reconnects.
  /// A request that already completed must not retire the connection when its deadline fires: the
  /// send in progress then belongs to another request, which keeps its own deadline. `connect()`'s
  /// own `capabilities` request (1 s here, 2 s in the app) is answered, then a request that
  /// cannot be read stalls. Its send is then in flight for more than half that deadline when it
  /// fires, which is what an unguarded deadline would read as a wedged transport.
  func testACompletedRequestsDeadlineDoesNotRetireTheConnection() async throws {
    let fake = try FakeDaemon(version: 2, stallAfterCapabilities: true)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(
      host: .local, socketPath: fake.socketPath, handshakeTimeout: 1)
    connections.append(connection)
    let stuck = DaemonVCSRequest(method: "status", path: String(repeating: "x", count: 900_000))
    let finished = Locked(false)
    let outcome = Task {
      _ = try? await connection.request(stuck, timeout: 20)
      finished.set(true)
    }
    try await Task.sleep(for: .seconds(1.5))
    XCTAssertFalse(
      finished.get(), "the handshake's expired deadline retired the connection under a live send")
    await connection.close()
    await outcome.value
  }

  /// A request cancelled while its OWN send is stuck: cancellation takes it out of `pending`, but
  /// its bytes are still blocking the write queue, and nothing else would ever notice. Its send's
  /// own watchdog must still retire the connection, so the next request fails at once rather than
  /// queueing forever.
  func testACancelledRequestsStuckSendStillRetiresTheConnection() async throws {
    let fake = try FakeDaemon(version: 2, stallAfterCapabilities: true)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(
      host: .local, socketPath: fake.socketPath)
    connections.append(connection)
    let stuck = DaemonVCSRequest(method: "status", path: String(repeating: "x", count: 900_000))
    let request = Task { _ = try? await connection.request(stuck, timeout: 1) }
    try await Task.sleep(for: .milliseconds(200))
    request.cancel()
    await request.value
    try await Task.sleep(for: .seconds(1.5))
    let started = ContinuousClock.now
    do {
      _ = try await connection.request(DaemonVCSRequest(method: "capabilities"), timeout: 5)
      XCTFail("the wedged connection must be retired")
    } catch {
      XCTAssertEqual(error as? HostConnectionError, .notDispatched)
    }
    XCTAssertLessThan(
      ContinuousClock.now - started, .seconds(1), "must fail at once, not queue behind the send")
  }

  func testARequestStuckBehindAPeerThatStoppedReadingRetiresTheConnection() async throws {
    let fake = try FakeDaemon(version: 2, stallAfterCapabilities: true)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(
      host: .local, socketPath: fake.socketPath)
    connections.append(connection)
    // Far larger than a Unix socket's send buffer, and under the one-envelope ceiling.
    let stuck = DaemonVCSRequest(method: "status", path: String(repeating: "x", count: 900_000))
    do {
      _ = try await connection.request(stuck, timeout: 0.5)
      XCTFail("a peer that never reads cannot answer")
    } catch {}
    let started = Date()
    do {
      _ = try await connection.request(DaemonVCSRequest(method: "capabilities"), timeout: 5)
      XCTFail("the wedged connection must be retired")
    } catch {
      // Refused, nothing sent: the connection is already closed.
      XCTAssertEqual(error as? HostConnectionError, .notDispatched)
    }
    XCTAssertLessThan(
      Date().timeIntervalSince(started), 1, "must fail at once, not queue behind the stuck send")
  }

  /// A protocol-3 peer HAS the service, so a probe that goes unanswered is a transient failure, not
  /// proof of an old daemon. Reporting `backendVersion` here silently selected native access for the
  /// connection's whole life; it must be an explicit failure (and retire the connection so the next
  /// acquisition probes again).
  func testAV3AgentThatNeverAnswersTheFileProbeIsAFailureNotAnOldDaemon() async throws {
    let fake = try FakeDaemon(version: 3, files: false)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(
      host: .local, socketPath: fake.socketPath)
    connections.append(connection)
    XCTAssertTrue(fake.receivedServices.contains(3), "a protocol-3 peer is probed")
    let root = try gitRepo()
    let fileContext = try await context(root)
    XCTAssertThrowsError(try connection.files(context: fileContext)) { error in
      XCTAssertEqual(
        error as? HostConnectionError,
        .serviceUnavailable("File service negotiation failed; reconnecting."))
    }
  }

  /// The viewer's "too large" state and the daemon's read ceiling are two literals in two languages.
  /// If the viewer's cap rose alone, every open between them would fail as "File unavailable" instead
  /// of showing the too-large state. Read from the daemon's own capabilities reply.
  func testTheViewersReadCapIsTheDaemonsReadCeiling() async throws {
    let (connection, _) = try await connect()
    let reply = try await connection.fileRequest(DaemonFileRequest(method: "capabilities"))
    let capabilities = try DaemonFileReply<DaemonFileCapabilities>.decode(reply)
    XCTAssertEqual(capabilities.maxReadBytes, FileContentLoader.maxBytes)
    XCTAssertEqual(capabilities.maxReadBytes, DaemonFilePayload.maxBytes)
    XCTAssertEqual(capabilities.version, DaemonFileVersion.current, "the version asked in")
    XCTAssertEqual(connection.fileVersion, DaemonFileVersion.current, "this daemon saves files")
  }

  /// A local host never loses its files to its daemon: whatever stops the daemon being obtained, the
  /// router hands back a provider that lists and reads natively, and `watch` THROWS (so the watcher
  /// keeps trying the daemon) instead of returning nil (which would read as "never").
  func testALocalHostNeverLosesItsFilesToItsDaemon() async throws {
    let root = try gitRepo()
    try "x\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    let location = try await RepositoryLocation.local(root.path)

    let failures: [Error] = [
      VCSError.backendVersion("old daemon"), HostConnectionError.connectionLost,
      HostConnectionError.requestTimedOut, RepositoryRoutingError.unavailable(.local),
    ]
    for failure in failures {
      let router = RepositoryRouter(localFiles: { _ in throw failure })
      let files = try await router.files(for: location)
      let listing = try await files.list()
      XCTAssertEqual(FileListing.parse(listing.stdout), ["a.txt"], "\(failure)")
      let data = try await files.read(path: "a.txt", symlinks: .refuse, maxBytes: 100)
      XCTAssertEqual(data, Data("x\n".utf8), "\(failure)")
      do {
        _ = try await files.watch(root: root.path) { _ in }
        XCTFail("watch must throw while the daemon is unavailable, got nil or a handle")
      } catch { XCTAssertTrue(error is HostConnectionError, "\(error)") }
    }

    // No daemon configured at all (every test router): plain native, and `watch` is nil.
    let native = try await RepositoryRouter().files(for: location)
    XCTAssertTrue(native is NativeFileProvider)
    let handle = try await native.watch(root: root.path) { _ in }
    XCTAssertNil(handle)

    // Cancellation is the one thing that propagates: retrying work its caller abandoned helps nobody.
    let cancelled = RepositoryRouter(localFiles: { _ in throw CancellationError() })
    do {
      _ = try await cancelled.files(for: location)
      XCTFail("a cancelled acquisition must propagate")
    } catch { XCTAssertTrue(error is CancellationError) }

    // A REMOTE host has no native path: unavailability stays an explicit failure.
    let remote = try RepositoryLocation.remote(host: UUID(), path: "/private/tmp")
    do {
      _ = try await RepositoryRouter(localFiles: { _ in throw VCSError.backendVersion("old") })
        .files(for: remote)
      XCTFail("a remote host must never get a native provider")
    } catch { XCTAssertEqual(error as? RepositoryRoutingError, .unavailable(remote.host)) }
  }

  /// The daemon dying MID-SESSION: a provider that was working starts failing at the transport level,
  /// and the same idempotent request is re-run natively instead of failing the panel.
  func testADaemonThatDiesMidSessionFallsBackToNativeForListingAndReading() async throws {
    let (connection, daemon) = try await connect()
    let root = try gitRepo()
    try "x\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    let location = try await RepositoryLocation.local(root.path)
    let router = RepositoryRouter(localFiles: { try connection.files(context: $0) })
    let files = try await router.files(for: location)

    let before = try await files.list()
    XCTAssertEqual(FileListing.parse(before.stdout), ["a.txt"], "served by the daemon")

    daemon.stop()
    let after = try await files.list()
    XCTAssertEqual(FileListing.parse(after.stdout), ["a.txt"], "served natively")
    let data = try await files.read(path: "a.txt", symlinks: .refuse, maxBytes: 100)
    XCTAssertEqual(data, Data("x\n".utf8))
  }

  func testAFileServiceIsBoundToItsHostAndRefusedOnAClosedConnection() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    let foreign = FileContext(
      location: try RepositoryLocation.remote(host: UUID(), path: "/private/tmp"),
      sharedLocation: nil)
    XCTAssertThrowsError(try connection.files(context: foreign)) {
      XCTAssertEqual($0 as? HostConnectionError, .mismatchedContext)
    }
    let files = try await daemonFiles(root, connection: connection)
    await connection.close()
    let fileContext = try await context(root)
    XCTAssertThrowsError(try connection.files(context: fileContext)) {
      XCTAssertEqual($0 as? HostConnectionError, .connectionLost)
    }
    // A provider that outlived its connection fails explicitly rather than returning empty data,
    // and says nothing was sent: for a write that is the difference between "may have completed"
    // and a safe retry.
    do {
      _ = try await files.list()
      XCTFail("a closed connection must fail")
    } catch { XCTAssertEqual(error as? HostConnectionError, .notDispatched) }
  }

  // MARK: Listing

  func testDaemonListingMatchesTheNativeListingForGitIncludingAwkwardNames() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try ".build/\n".write(
      to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent(".build"), withIntermediateDirectories: true)
    for name in ["tracked.txt", "untracked.txt", "with space.txt", "with\nnewline.txt", "café.txt"]
    {
      try "x".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    try "x".write(
      to: root.appendingPathComponent(".build/ignored.o"), atomically: true, encoding: .utf8)
    // A tracked file deleted from the working tree (#902): `--cached` still names it, and both
    // paths leave it out.
    try "x".write(
      to: root.appendingPathComponent("gone café.txt"), atomically: true, encoding: .utf8)
    try run("git", ["add", ".gitignore", "tracked.txt", "gone café.txt"], at: root)
    try FileManager.default.removeItem(at: root.appendingPathComponent("gone café.txt"))

    let context = try await context(root)
    let daemon = try connection.files(context: context)
    let native = NativeFileProvider(context: context)
    let viaDaemon = try await daemon.list()
    let viaNative = try await native.list()
    XCTAssertEqual(viaDaemon.exitCode, 0)
    XCTAssertEqual(
      FileListing.parse(viaDaemon.stdout), FileListing.parse(viaNative.stdout))
    XCTAssertFalse(viaDaemon.stdout.contains("gone"), "a deleted tracked file isn't listed")
    XCTAssertTrue(viaDaemon.stdout.contains("tracked.txt"))
    XCTAssertFalse(viaDaemon.stdout.contains("ignored.o"))
    XCTAssertTrue(viaDaemon.stdout.contains("with\nnewline.txt"))
  }

  /// #901: the ignored listing and an ignored folder's read answer the same on both paths, so a
  /// local tree and a remote one show the same ignored files. The folder holds a hidden file and a
  /// link, which is never a folder.
  func testDaemonIgnoredListingAndFolderReadMatchTheNativeOnes() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try "node_modules/\n.env\n".write(
      to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    let modules = root.appendingPathComponent("node_modules")
    try FileManager.default.createDirectory(
      at: modules.appendingPathComponent("left-pad/lib"), withIntermediateDirectories: true)
    for name in [".env", "tracked.txt", "node_modules/.yarn-integrity", "node_modules/x.js"] {
      try "x".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    // pnpm's layout: packages are links. Some lead inside, one out, one to nothing.
    for (name, destination) in [
      ("alias", "left-pad"), ("main.js", "x.js"), ("out", "/usr"), ("gone", "missing"),
    ] {
      try FileManager.default.createSymbolicLink(
        atPath: modules.appendingPathComponent(name).path, withDestinationPath: destination)
    }
    try run("git", ["add", ".gitignore", "tracked.txt"], at: root)

    let context = try await context(root)
    let daemon = try connection.files(context: context)
    let native = NativeFileProvider(context: context)
    let viaDaemon = try await daemon.listIgnored()
    let viaNative = try await native.listIgnored()
    XCTAssertEqual(viaDaemon.exitCode, 0)
    XCTAssertEqual(
      FileListing.parseIgnored(viaDaemon.stdout).sorted { $0.path < $1.path },
      [
        IgnoredEntry(path: ".env", isDirectory: false),
        IgnoredEntry(path: "node_modules", isDirectory: true),
      ])
    XCTAssertEqual(
      FileListing.parseIgnored(viaDaemon.stdout), FileListing.parseIgnored(viaNative.stdout))

    let folderViaDaemon = try await daemon.listDirectory(path: "node_modules")
    let folderViaNative = try await native.listDirectory(path: "node_modules")
    XCTAssertEqual(
      folderViaDaemon,
      [
        FileDirectoryEntry(name: ".yarn-integrity", directory: false),
        FileDirectoryEntry(
          name: "alias", directory: true,
          link: FileLink(kind: .inside, target: "node_modules/left-pad")),
        FileDirectoryEntry(
          name: "gone", directory: false, link: FileLink(kind: .broken, target: "missing")),
        FileDirectoryEntry(name: "left-pad", directory: true),
        FileDirectoryEntry(
          name: "main.js", directory: false,
          link: FileLink(kind: .inside, target: "node_modules/x.js")),
        FileDirectoryEntry(
          name: "out", directory: false, link: FileLink(kind: .outside, target: "/usr")),
        FileDirectoryEntry(name: "x.js", directory: false),
      ])
    XCTAssertEqual(folderViaDaemon, folderViaNative)
    // A link leading inside is followed on both.
    let followedViaDaemon = try await daemon.listDirectory(path: "node_modules/alias")
    XCTAssertEqual(followedViaDaemon, [FileDirectoryEntry(name: "lib", directory: true)])
    let followedViaNative = try await native.listDirectory(path: "node_modules/alias")
    XCTAssertEqual(followedViaDaemon, followedViaNative)
    for path in ["node_modules/out", "node_modules/gone", "../outside"] {
      var daemonRefused = false
      var nativeRefused = false
      do { _ = try await daemon.listDirectory(path: path) } catch { daemonRefused = true }
      do { _ = try await native.listDirectory(path: path) } catch { nativeRefused = true }
      XCTAssertTrue(daemonRefused && nativeRefused, path)
    }
  }

  func testListingOutsideARepositoryIsTheToolsOwnFailureOnBothPaths() async throws {
    let (connection, _) = try await connect()
    let root = try root()
    let context = try await context(root)
    let viaDaemon = try await connection.files(context: context).list()
    let viaNative = try await NativeFileProvider(context: context).list()
    XCTAssertNotEqual(viaDaemon.exitCode, 0)
    XCTAssertEqual(viaDaemon.exitCode, viaNative.exitCode)
  }

  /// D12: over the capture cap is a typed failure, never a short list. The native cap is injectable;
  /// the daemon's 4 MiB cap is proven in `file_service.rs` against a 22,000-file repository.
  func testANativeListingOverTheCaptureCapIsATypedFailure() async throws {
    let root = try gitRepo()
    for index in 0..<50 {
      try "x".write(
        to: root.appendingPathComponent("file-number-\(index).txt"), atomically: true,
        encoding: .utf8)
    }
    let context = try await context(root)
    let capped = NativeFileProvider(context: context, runner: StatusCommandRunner(maxBytes: 100))
    do {
      _ = try await capped.list()
      XCTFail("a truncated listing must throw")
    } catch { XCTAssertEqual(error as? FileServiceError, .listingTruncated) }

    let whole = try await NativeFileProvider(context: context).list()
    XCTAssertFalse(whole.stdoutTruncated)
    let result = await FileTreeModel.list(
      location: context.location, runner: StatusCommandRunner(maxBytes: 100),
      router: RepositoryRouter())
    XCTAssertEqual(result, .tooLarge)
  }

  // MARK: Reading

  /// Use the shipped daemon over its socket with a remote identity: both directions use the
  /// same compression policy as over SSH, without needing an external host.
  func testRemoteBinarySavesAndReadsRoundTripAcrossEnvelopes() async throws {
    let daemon = try DaemonHarness.start(environment: environment)
    daemons.append(daemon)
    let id = UUID()
    let connection = try await DaemonClient.connect(
      host: .remote(id), socketPath: daemon.socketPath)
    connections.append(connection)
    XCTAssertEqual(connection.fileVersion, DaemonFileVersion.current)
    let folder = try gitRepo().resolvingSymlinksInPath()
    let location = try RepositoryLocation.remote(host: id, path: folder.path)
    let files = try connection.files(context: FileContext(location: location, sharedLocation: nil))
    let writer = try XCTUnwrap(files as? FileWriting)
    let source = Data(String(repeating: "let message = \"hello, café\"\n", count: 80_000).utf8)
    var noise = Data(count: 2_500_000)
    try noise.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
      arc4random_buf(try XCTUnwrap(buffer.baseAddress), buffer.count)
    }
    let samples = [
      ("empty", Data()), ("small.bin", Data([0, 0, 255, 42, 0])),
      ("source.swift", source), ("noise.bin", noise),
    ]
    for (path, bytes) in samples {
      let saved = try await writer.write(
        path: path, content: bytes, expecting: .absent(mode: 0o600))
      XCTAssertEqual(saved.size, bytes.count)
      XCTAssertEqual(saved.sha256, FileContents.sha256(of: bytes))
      XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(path)), bytes)

      let before = connection.bytesReceived
      let file = try await files.readContents(path: path, maxBytes: bytes.count)
      let transferred = connection.bytesReceived - before
      if path == "source.swift" {
        XCTAssertLessThan(transferred, UInt64(source.count / 2), "compressed on the wire")
      } else if path == "noise.bin" {
        XCTAssertGreaterThan(transferred, UInt64(noise.count))
        XCTAssertLessThan(transferred, UInt64(noise.count + 1024), "raw, without base64 expansion")
      }
      XCTAssertEqual(file.data, bytes)
      XCTAssertEqual(file.sha256, saved.sha256)
      let same = try await files.checkContents(
        path: path, maxBytes: bytes.count, knownSHA256: saved.sha256)
      XCTAssertEqual(same, .unchanged(mode: saved.mode, access: .writable))
      let changed = try await files.checkContents(
        path: path, maxBytes: bytes.count, knownSHA256: String(repeating: "0", count: 64))
      XCTAssertEqual(changed, .changed(file))
    }
  }

  @MainActor
  func testQueuedRemoteDeltaUsesTheConfirmedBaseAndFormatsOnlyTheRequestedRevision() async throws {
    let id = UUID()
    let location = try RepositoryLocation.remote(host: id, path: root().path)
    let text = String(repeating: "café\r\n", count: 32_000)
    let original = Data(("\u{feff}" + text).utf8)
    let a = original + Data("A\r\n".utf8)
    let b = a + Data("B\r\n".utf8)
    let config = Data("root=true\n[*]\ntrim_trailing_whitespace=true\n".utf8).base64EncodedString()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let writes = Mutex(0)
    let (_, connection) = try await scriptedFiles(version: 8, host: location.host) { request in
      switch request["method"] as? String {
      case "read_configs": return #""result":{"contents":["\#(config)"]}"#
      case "write":
        let first = writes.withLock { count in
          count += 1
          return count == 1
        }
        let base = first ? original : a
        let target = first ? a : b
        XCTAssertEqual(request["payload"] as? String, "delta")
        XCTAssertEqual(request["expected_sha256"] as? String, FileContents.sha256(of: base))
        let hash = FileContents.sha256(of: target)
        XCTAssertEqual(request["payload_sha256"] as? String, hash)
        if first {
          XCTAssertEqual(
            gate.wait(timeout: .now() + 10), .success,
            "Timed out waiting for the queued save and later typing to release the first reply")
        }
        return #""result":{"size":\#(target.count),"sha256":"\#(hash)","mode":420}"#
      default: return #""error":{"Unsupported":"no watch"}"#
      }
    }
    let manager = HostConnectionManager()
    _ = try await manager.connect(host: location.host) { connection }
    let documents = FileDocuments(router: RepositoryRouter(connections: manager))
    let key = FileDocuments.Key(directory: location.path, path: "test.txt", location: location)
    let document = documents.document(for: key)
    defer { documents.discard(key) }
    document.apply(FileContents(data: original, access: .writable))
    func append(_ string: String) {
      document.edit(in: NSRange(location: document.length, length: 0), with: string)
    }
    append("A\r\n")
    let saving = try XCTUnwrap(document.save())
    let deadline = ContinuousClock.now + .seconds(5)
    while writes.withLock({ $0 == 0 }), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(writes.withLock { $0 }, 1, "Timed out waiting for the first remote delta write")
    append("B  \r\n")
    document.save()
    append("C")
    gate.signal()
    await saving.value
    XCTAssertEqual(writes.withLock { $0 }, 2)
    XCTAssertEqual(document.savedSHA256, FileContents.sha256(of: b))
    XCTAssertEqual(document.snapshot, text + "A\r\nB  \r\nC")
    XCTAssertTrue(document.isDirty)
  }

  @MainActor
  func testOverlappingSaveRetriesOnlyAnExplicitSlotRefusal() async throws {
    for (version, refusal, detail, retry) in [
      (7, "WriteSlotBusy", "all slots occupied", true),
      (7, "Busy", "too many reads in flight", false),
      (7, "Io", "too many reads in flight", false),
      (6, "Busy", "too many reads in flight", true),
      (6, "Busy", "too many earlier filesystem operations are still pending", false),
    ] {
      let id = UUID()
      let location = try RepositoryLocation.remote(host: id, path: root().path)
      let before = FileContents.sha256(of: Data("before\n".utf8))
      let after = FileContents.sha256(of: Data("after\n".utf8))
      let writes = Mutex(0)
      let (_, connection) = try await scriptedFiles(version: version, host: location.host) {
        request in
        switch request["method"] as? String {
        case "read_configs": return #""result":{"contents":[null]}"#
        case "write":
          XCTAssertEqual(request["expected_sha256"] as? String, before)
          if version >= 7 {
            XCTAssertEqual(request["payload_sha256"] as? String, after)
          } else {
            XCTAssertEqual(
              request["content"] as? String, Data("after\n".utf8).base64EncodedString())
          }
          if writes.withLock({
            $0 += 1
            return $0
          }) == 1 {
            return #""error":{"\#(refusal)":"\#(detail)"}"#
          }
          return #""result":{"size":6,"sha256":"\#(after)","mode":420}"#
        default: return #""error":{"Unsupported":"no watch"}"#
        }
      }
      let manager = HostConnectionManager()
      _ = try await manager.connect(host: location.host) { connection }
      let documents = FileDocuments(router: RepositoryRouter(connections: manager))
      let key = FileDocuments.Key(directory: location.path, path: "test.txt", location: location)
      let document = documents.document(for: key)
      defer { documents.discard(key) }
      document.apply(FileContents(data: Data("before\n".utf8), access: .writable))
      document.edit(in: NSRange(location: 0, length: 6), with: "after")
      await document.save()?.value
      XCTAssertEqual(writes.withLock { $0 }, retry ? 2 : 1)
      XCTAssertEqual(document.isDirty, !retry)
      XCTAssertEqual(document.savedSHA256, retry ? after : before)
    }
  }

  func testOnlyRemoteReadsRequestCompressionAndJSONRefusalsPropagate() async throws {
    let folder = try root()
    let id = UUID()
    let remote = try RepositoryLocation.remote(host: id, path: folder.path)
    let local = try await RepositoryLocation.local(folder.path)
    for location in [local, remote] {
      let (_, connection) = try await scriptedFiles(version: 7, host: location.host) { request in
        XCTAssertEqual(request["payload"] as? String, location == local ? "raw" : "lz4")
        return #""error":{"NotFound":"gone"}"#
      }
      let files = try connection.files(
        context: FileContext(location: location, sharedLocation: nil))
      do {
        _ = try await files.read(path: "gone", symlinks: .refuse, maxBytes: 1)
        XCTFail("a JSON-only refusal must propagate")
      } catch { XCTAssertEqual(error as? FileServiceError, .notFound("gone")) }
    }
  }

  func testBinaryReadsRejectCorruptionAndMixedRepresentations() async throws {
    let id = UUID()
    let location = try RepositoryLocation.remote(host: id, path: root().path)
    let hash = FileContents.sha256(of: Data("x".utf8))
    let (_, connection) = try await scriptedFiles(version: 7, host: location.host) { request in
      let metadata = #""sha256":"\#(hash)","mode":420,"writable":true"#
      let raw = #""result":{"size":1,\#(metadata),"payload":"raw"}"#
      let match = #""result":{"size":1,\#(metadata),"unchanged":true}"#
      switch request["path"] as? String {
      case "match": return match
      case "matchWithBytes": return match + "\0x"
      case "matchWithPayload":
        return #""result":{"size":1,\#(metadata),"unchanged":true,"payload":"raw"}"#
      case "base64": return #""result":{"size":1,\#(metadata),"content":"eA=="}"#
      case "mixed":
        return #""result":{"size":1,\#(metadata),"content":"eA==","payload":"raw"}"# + "\0x"
      case "missingPayload": return #""result":{"size":1,\#(metadata)}"# + "\0x"
      case "unknownPayload": return #""result":{"size":1,\#(metadata),"payload":"zip"}"# + "\0x"
      case "missingHash": return #""result":{"size":1,"payload":"raw"}"# + "\0x"
      case "missingSeparator": return raw
      case "short": return raw + "\0"
      case "long": return raw + "\0x\0"
      case "hash": return raw + "\0y"
      case "negative": return #""result":{"size":-1,\#(metadata),"payload":"lz4"}"# + "\0x"
      case "oversize": return #""result":{"size":8388609,\#(metadata),"payload":"lz4"}"# + "\0x"
      case "badBlock": return #""result":{"size":1,\#(metadata),"payload":"lz4"}"# + "\0\u{10}"
      case "badBlockHash": return #""result":{"size":1,\#(metadata),"payload":"lz4"}"# + "\0\u{10}y"
      case "excess":
        // LZ4 literal block "xy": truncating to one byte would match both size and hash.
        return #""result":{"size":1,\#(metadata),"payload":"lz4"}"# + "\0\u{20}xy"
      default: return #""error":{"NotFound":"gone"}"# + "\0"
      }
    }
    let files = try connection.files(context: FileContext(location: location, sharedLocation: nil))
    let same = try await files.checkContents(path: "match", maxBytes: 1, knownSHA256: hash)
    XCTAssertEqual(same, .unchanged(mode: 0o644, access: .writable))
    for path in [
      "matchWithBytes", "matchWithPayload", "base64", "mixed", "missingPayload", "missingHash",
      "missingSeparator", "short", "long", "hash", "negative", "oversize", "badBlock", "excess",
      "unknownPayload", "badBlockHash", "errorWithBody",
    ] {
      do {
        _ = try await files.checkContents(path: path, maxBytes: 1, knownSHA256: hash)
        XCTFail("accepted malformed reply: \(path)")
      } catch FileServiceError.failed {}
    }
  }

  func testAReadRoundTripsBytesIncludingAMultiEnvelopeReply() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    let bytes = Data((0..<2_500_000).map { UInt8($0 % 251) })
    try bytes.write(to: root.appendingPathComponent("big.bin"))
    try Data().write(to: root.appendingPathComponent("empty"))
    let files = try await daemonFiles(root, connection: connection)
    let big = try await files.read(path: "big.bin", symlinks: .refuse, maxBytes: 8 * 1024 * 1024)
    XCTAssertEqual(big, bytes)
    let empty = try await files.read(path: "empty", symlinks: .refuse, maxBytes: 10)
    XCTAssertTrue(empty.isEmpty)
  }

  // Value: protects=the app's `resolve` request and the daemon's reply agree on the wire, and each
  // refusal lands as the error the remote cmd-click acts on (#327): a link is followed on the
  // host; a path out of the root is `.refused`; a missing one is `.notFound`; a path the daemon will
  // not look up is `.failed`, which isn't the unknown-method reply, so the app skips it;
  // fails_when=the method name, the `path` key, or the daemon's error tags drift from what
  // `DaemonFileProvider` decodes; why_new=the real-daemon round trip in RemoteHostIntegrationTests
  // skips without the ssh fixture, and no other test sends `resolve` to the shipped daemon;
  // seam=none
  func testAResolveFollowsALinkOnTheDaemonAndItsRefusalsKeepTheirKind() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    let fm = FileManager.default
    try fm.createDirectory(
      at: root.appendingPathComponent("nested/dir"), withIntermediateDirectories: true)
    try "x\n".write(
      to: root.appendingPathComponent("nested/file.rb"), atomically: true, encoding: .utf8)
    try "decoy\n".write(
      to: root.appendingPathComponent("file.rb"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(
      atPath: root.appendingPathComponent("link").path, withDestinationPath: "nested/dir")
    let outside = root.deletingLastPathComponent().appendingPathComponent(
      "outside-\(UUID().uuidString)")
    try fm.createDirectory(
      at: outside.appendingPathComponent("dir"), withIntermediateDirectories: true)
    roots.append(outside)
    try "secret".write(
      to: outside.appendingPathComponent("secret"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(
      atPath: root.appendingPathComponent("out").path,
      withDestinationPath: outside.appendingPathComponent("dir").path)
    let files = try await daemonFiles(root, connection: connection)

    let resolved = try await files.resolve(path: "link/../file.rb")
    XCTAssertEqual(resolved, "nested/file.rb", "the file beside the link's target, not the decoy")

    func failure(_ path: String) async -> FileServiceError? {
      do {
        _ = try await files.resolve(path: path)
        return nil
      } catch { return error as? FileServiceError }
    }
    guard case .refused = await failure("out/../secret") else {
      return XCTFail("a link out of the root must be refused")
    }
    guard case .notFound = await failure("nope/../file.rb") else {
      return XCTFail("a missing directory before the `..` must be not found")
    }
    guard case .failed = await failure("../file.rb") else {
      return XCTFail("a path climbing the root as written must not be looked up")
    }
  }

  // Value: protects=the Files tree's operations (#902) and the daemon agree on the wire: each
  // method's name, its `to`, the `{"path"}` reply and the `Exists` refusal the name row shows;
  // fails_when=a method name, key or error tag drifts from what `DaemonFileProvider` sends and
  // decodes; why_new=the operation tests script `FileOperating`, and only the shipped daemon can
  // pin the wire; seam=none
  func testTheFilesTreeOperationsRoundTripThroughTheDaemon() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try "a\n".write(to: root.appendingPathComponent("a.rb"), atomically: true, encoding: .utf8)
    let provider = try await daemonFiles(root, connection: connection)
    let files = try XCTUnwrap(provider as? FileOperating)
    XCTAssertTrue(files.canOperate)
    let fm = FileManager.default
    func exists(_ path: String) -> Bool {
      fm.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    let made = try await files.createFile(path: "lib/tasks/new.rb")
    XCTAssertEqual(made, "lib/tasks/new.rb")
    XCTAssertTrue(exists("lib/tasks/new.rb"), "with the folders on its way")
    _ = try await files.createDirectory(path: "empty")
    XCTAssertTrue(exists("empty"))
    do {
      _ = try await files.createFile(path: "a.rb")
      XCTFail("a taken name was replaced")
    } catch FileServiceError.exists(let path) {
      XCTAssertEqual(path, "a.rb")
    }
    XCTAssertEqual(
      try String(contentsOf: root.appendingPathComponent("a.rb"), encoding: .utf8), "a\n")

    let renamed = try await files.rename(path: "a.rb", to: "b.py")
    XCTAssertEqual(renamed, "b.py")
    XCTAssertFalse(exists("a.rb"))
    let copy = try await files.duplicate(path: "b.py")
    XCTAssertEqual(copy, "b copy.py")
    let second = try await files.duplicate(path: "b.py")
    XCTAssertEqual(second, "b copy 2.py")
    _ = try await files.delete(path: "lib")
    XCTAssertFalse(exists("lib"), "a folder goes with everything in it")
    do {
      _ = try await files.delete(path: ".git/HEAD")
      XCTFail("a path in .git was deleted")
    } catch FileServiceError.refused {}
    XCTAssertTrue(exists(".git/HEAD"))
  }

  // Value: protects=the app tells a daemon that predates `resolve` from one that failed, by the
  // daemon's own reply to a method it doesn't know; fails_when=the daemon's wording drifts from
  // `DaemonFileProvider.unknownMethod`, so an old daemon's clicks stop falling back; why_new=the
  // unit tests throw the constant itself, so only the real daemon can pin it; seam=none
  func testTheDaemonAnswersAnUnknownFileMethodWithTheTextTheAppMatches() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    let request = DaemonFileRequest(method: "no-such-method", root: root.path)
    do {
      _ = try DaemonFileReply<DaemonFileSubscription>.decode(
        await connection.fileRequest(request))
      XCTFail("an unknown method was answered")
    } catch FileServiceError.failed(let message) {
      XCTAssertEqual(message, DaemonFileProvider.unknownMethod)
    }
  }

  /// One matrix, run against BOTH providers: a check that exists on one path and not the other is the
  /// bug (the native path used to check a path and then open it, and never guarded against a FIFO).
  func testTheContainmentMatrixHoldsOnTheDaemonPath() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try await assertContainmentMatrix(
      try await daemonFiles(root, connection: connection), root: root)
  }

  func testTheContainmentMatrixHoldsOnTheNativePath() async throws {
    let root = try gitRepo()
    try await assertContainmentMatrix(
      NativeFileProvider(context: try await context(root)), root: root)
  }

  private func assertContainmentMatrix(
    _ files: FileProviding, root: URL, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let fm = FileManager.default
    let outside = try root.deletingLastPathComponent().appendingPathComponent(
      "outside-\(UUID().uuidString)")
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    roots.append(outside)
    let evil = root.deletingLastPathComponent().appendingPathComponent(
      root.lastPathComponent + "-evil")
    try fm.createDirectory(at: evil, withIntermediateDirectories: true)
    roots.append(evil)
    try "secret".write(
      to: outside.appendingPathComponent("secret"), atomically: true, encoding: .utf8)
    try "evil".write(to: evil.appendingPathComponent("x"), atomically: true, encoding: .utf8)
    try fm.createDirectory(
      at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
    try fm.createDirectory(
      at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try "hello".write(
      to: root.appendingPathComponent("src/a.txt"), atomically: true, encoding: .utf8)
    try "0123456789A".write(  // 11 bytes
      to: root.appendingPathComponent("big"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(
      atPath: root.appendingPathComponent("alias").path, withDestinationPath: "src/a.txt")
    try fm.createSymbolicLink(
      atPath: root.appendingPathComponent("escape").path,
      withDestinationPath: outside.appendingPathComponent("secret").path)
    try fm.createSymbolicLink(
      atPath: root.appendingPathComponent("linked").path, withDestinationPath: outside.path)
    try fm.createSymbolicLink(
      atPath: root.appendingPathComponent("prefix").path,
      withDestinationPath: evil.appendingPathComponent("x").path)
    XCTAssertEqual(mkfifo(root.appendingPathComponent("pipe").path, 0o600), 0)

    func read(_ path: String, _ policy: FileSymlinkPolicy, max: Int = 100) async -> Result<
      Data, Error
    > {
      do {
        return .success(try await files.read(path: path, symlinks: policy, maxBytes: max))
      } catch {
        return .failure(error)
      }
    }
    func refused(_ path: String, _ policy: FileSymlinkPolicy, _ label: String) async {
      let result = await read(path, policy)
      guard case .failure(let error) = result, case FileServiceError.refused = error else {
        return XCTFail(
          "\(label) [\(policy)] should be refused, got \(result)", file: file, line: line)
      }
    }

    for policy in [FileSymlinkPolicy.followWithinRoot, .refuse] {
      let plain = await read("src/a.txt", policy)
      XCTAssertEqual(try plain.get(), Data("hello".utf8), file: file, line: line)
      await refused("escape", policy, "a link out of the root")
      await refused("linked/secret", policy, "a directory link out of the root")
      await refused("pipe", policy, "a FIFO")
      await refused("sub", policy, "a directory")
    }
    // The two policies differ on exactly one thing: a link that stays inside the root.
    let followed = await read("alias", .followWithinRoot)
    XCTAssertEqual(try followed.get(), Data("hello".utf8), file: file, line: line)
    await refused("alias", .refuse, "a leaf link")
    await refused("prefix", .followWithinRoot, "a sibling sharing the root's name prefix")

    let missing = await read("nope", .refuse)
    guard case .failure(let missingError) = missing, case FileServiceError.notFound = missingError
    else { return XCTFail("a missing file is notFound, got \(missing)", file: file, line: line) }
    let traversal = await read("../x", .refuse)
    guard case .failure(let traversalError) = traversal,
      case FileServiceError.failed = traversalError
    else { return XCTFail("a climbing path is rejected, got \(traversal)", file: file, line: line) }

    let over = await read("big", .refuse, max: 10)
    guard case .failure(let overError) = over, case FileServiceError.tooLarge = overError
    else { return XCTFail("over max_bytes is tooLarge, got \(over)", file: file, line: line) }
    let atLimit = await read("big", .refuse, max: 11)
    XCTAssertEqual(try atLimit.get().count, 11, file: file, line: line)
  }
}

// MARK: Find in Workroom (#904)

/// A search's events, collected from the client's receive thread.
private final class SearchEvents: Sendable {
  private let items = Mutex<[FileSearchEvent]>([])
  private let firstResults = Mutex<ContinuousClock.Instant?>(nil)
  func add(_ event: FileSearchEvent) {
    if case .results = event {
      let now = ContinuousClock.now
      firstResults.withLock { if $0 == nil { $0 = now } }
    }
    items.withLock { $0.append(event) }
  }
  var all: [FileSearchEvent] { items.withLock { $0 } }
  var firstResultsAt: ContinuousClock.Instant? { firstResults.withLock { $0 } }
  var ended: Bool {
    all.contains {
      switch $0 {
      case .ended, .lost: return true
      case .results: return false
      }
    }
  }
  /// The matched paths, in order, with each file once.
  var paths: [String] {
    var seen: [String] = []
    for case .results(let files) in all {
      for file in files where seen.last != file.path { seen.append(file.path) }
    }
    return seen
  }
  var matchCount: Int {
    var count = 0
    for case .results(let files) in all { count += files.reduce(0) { $0 + $1.matches.count } }
    return count
  }
  func wait(_ timeout: TimeInterval = 15, until condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
  }
}

extension DaemonFileIntegrationTests {
  private func write(_ text: String, to path: String, in root: URL) throws {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  /// Runs one search on the real daemon to its end.
  private func searchToEnd(
    _ connection: DaemonClient, _ root: URL, _ query: FileSearchQuery
  ) async throws -> SearchEvents {
    let events = SearchEvents()
    let path = try await context(root).location.path
    _ = try await connection.search(root: path, query: query) { events.add($0) }
    let ended = await events.wait { events.ended }
    XCTAssertTrue(ended, "the search never ended: \(events.all)")
    return events
  }

  // Value: protects=the Rust and Swift halves of `search` agree on the request, the batch shape,
  // UTF-16 offsets and the end; fails_when=a field is renamed, a unit drifts or `search_ended` is
  // not delivered; why_new=only the shipped daemon proves the wire; seam=none
  func testASearchStreamsItsMatchThenEnds() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try write("x\nneedle\n", to: "a.txt", in: root)
    let events = try await searchToEnd(connection, root, FileSearchQuery(text: "needle"))
    XCTAssertEqual(
      events.all,
      [
        .results([
          FileSearchFile(
            path: "a.txt",
            matches: [
              FileSearchMatch(line: 2, column: 1, length: 6, text: "needle", ranges: [0..<6])
            ])
        ]),
        .ended(.done),
      ])
  }

  // Value: protects=ignored files stay out of a search unless the user asks for them;
  // fails_when=`include_ignored` is dropped on the wire or ignored by the daemon; why_new=the
  // option crosses both halves; seam=none
  func testASearchIncludesIgnoredFilesOnlyWhenAsked() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try write(".env\n", to: ".gitignore", in: root)
    try write("needle\n", to: ".env", in: root)
    try write("needle\n", to: "a.txt", in: root)
    let plain = try await searchToEnd(connection, root, FileSearchQuery(text: "needle"))
    XCTAssertEqual(plain.paths, ["a.txt"])
    let ignored = try await searchToEnd(
      connection, root, FileSearchQuery(text: "needle", includeIgnored: true))
    XCTAssertEqual(ignored.paths, [".env", "a.txt"])
  }

  // Value: protects=the Files field narrows a search, including a `!` exclude and a name glob at
  // any depth; fails_when=globs are dropped on the wire or mistranslated to pathspecs;
  // why_new=the translation lives in the daemon, the field in the app; seam=none
  func testASearchKeepsToItsGlobs() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    try write("needle\n", to: "app/models/x.rb", in: root)
    try write("needle\n", to: "lib/y.py", in: root)
    let rb = try await searchToEnd(
      connection, root, FileSearchQuery(text: "needle", globs: ["*.rb"]))
    XCTAssertEqual(rb.paths, ["app/models/x.rb"])
    let notApp = try await searchToEnd(
      connection, root, FileSearchQuery(text: "needle", globs: ["!app"]))
    XCTAssertEqual(notApp.paths, ["lib/y.py"])
  }

  // Value: protects=a cancelled search goes quiet, so a stale query never paints over a new one;
  // fails_when=the handle leaves the handler registered or the client delivers after cancel;
  // why_new=the race is between the daemon's batches and the client's teardown; seam=none
  func testACancelledSearchDeliversNothingMore() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    let line = String(repeating: "needle ", count: 28) + "\n"
    for index in 0..<3_000 {
      try write(line, to: String(format: "f%05d.txt", index), in: root)
    }
    let events = SearchEvents()
    let handle = try await connection.search(
      root: try await context(root).location.path, query: FileSearchQuery(text: "needle")
    ) { events.add($0) }
    await handle.cancel()
    let count = events.all.count
    try await Task.sleep(for: .seconds(1))
    XCTAssertEqual(events.all.count, count, "an event arrived after cancel")
    XCTAssertFalse(events.ended, "a cancelled search reports no end")
  }

  // Value: protects=a host from before #904 fails as too old, not with a confusing daemon error;
  // fails_when=the version gate is skipped and `search` reaches a daemon that can't parse it;
  // why_new=the gate is the provider's; seam=FakeDaemon
  func testADaemonBeforeVersionNineCannotSearchAndIsNeverAsked() async throws {
    let fake = try FakeDaemon(version: DaemonHandshake.minFileVersion)
    fakes.append(fake)
    let connection = try await DaemonClient.connect(host: .local, socketPath: fake.socketPath)
    connections.append(connection)
    XCTAssertEqual(connection.fileVersion, 1)
    let root = try gitRepo()
    let files = try connection.files(context: try await context(root))
    let searcher = try XCTUnwrap(files as? FileSearching)
    do {
      _ = try await searcher.search(FileSearchQuery(text: "needle")) { _ in }
      XCTFail("a version 1 daemon can't search")
    } catch FileServiceError.searchUnsupported {}
    XCTAssertFalse(
      fake.receivedFileRequests.contains { $0.contains(#""search""#) }, "no search was sent")
  }

  // Value: protects=Find in Workroom's first results show at typing speed on a large repository;
  // fails_when=batching or the reader waits for more output, or for git to finish, before the
  // first send; why_new=speed is the feature's first requirement and only the real daemon has the
  // timing; seam=none
  func testFirstResultsArriveQuickly() async throws {
    let (connection, _) = try await connect()
    let root = try gitRepo()
    let filler = (1...50).map { "line \($0) of some ordinary filler text\n" }.joined()
    try write("needle\n" + filler, to: "a00000.txt", in: root)
    for index in 1..<20_000 {
      try write(filler, to: String(format: "a%05d.txt", index), in: root)
    }
    let path = try await context(root).location.path
    var times: [Duration] = []
    for _ in 0..<3 {
      let events = SearchEvents()
      let handle = try await connection.search(
        root: path, query: FileSearchQuery(text: "needle"), onEvent: { events.add($0) })
      let returned = ContinuousClock.now
      let arrived = await events.wait { events.firstResultsAt != nil }
      await handle.cancel()
      let first = try XCTUnwrap(events.firstResultsAt, "no results arrived")
      XCTAssertTrue(arrived)
      times.append(max(.zero, first - returned))
    }
    let median = times.sorted()[1]
    print("Find in Workroom first results: \(times), median \(median)")
    XCTAssertLessThan(median, .milliseconds(250), "first results took \(times)")
  }
}
