import Compression
import Darwin
import Foundation
import OSLog
import WorkroomDomain
import WorkroomSystem
import WorkroomVCS
import WorkroomWire

/// A persistent, negotiated service channel — VCS and File share one connection per host. Terminal
/// relays keep their existing connections.
/// Blocking socket work runs on GCD. Closing shuts down the descriptor; only deinit closes it,
/// so an in-flight reader/writer can never act on a recycled descriptor.
public final class DaemonClient: @unchecked Sendable {
  public let host: HostID
  public let disconnection: AsyncStream<Void>
  private let disconnected: AsyncStream<Void>.Continuation
  private let descriptor: Int32
  private let lock = NSLock()
  private let writes = DispatchQueue(label: "workroom.daemon.vcs.write")
  private var closed = false
  /// One counter serves BOTH services, on purpose: the daemon keys its chunked-request reassembly by
  /// stream alone, so a VCS request and a File request that shared a number could merge their buffers.
  private var nextStream: UInt32 = 1
  private struct Pending {
    let continuation: CheckedContinuation<Data, Error>
    /// The service the request went out on. A Control reply completes only a Control request: the
    /// stream counter is shared by every service, so a stream id alone does not say whose reply it is.
    let service: DaemonService
    var bytes = Data()
  }
  private var pending: [UInt32: Pending] = [:]
  /// When the envelope `send` now running on `writes` started, or nil between sends. One envelope is
  /// at most `maxEnvelopePayload`, so a send still running after half a request's timeout means the
  /// peer is connected but not reading: the transport is wedged. See the deadline in `request`.
  private var sendStarted: ContinuousClock.Instant?
  /// Counts sends, so a request send's own stall watchdog knows whether it is still that send.
  private var sendCount: UInt64 = 0
  /// Bytes read from the host so far: anything arriving proves the link is alive.
  private var received: UInt64 = 0
  public var bytesReceived: UInt64 { lock.withLock { received } }
  /// Live watch subscriptions, keyed by the client-chosen id the daemon echoes in every event. Read by
  /// `receive()` for each event and cleared by `fail()`, so both hold `lock`.
  private var watchHandlers: [UInt64: @Sendable (FileWatchEvent) -> Void] = [:]
  /// Live searches (#904), keyed like `watchHandlers` and from the same id counter, so a search and
  /// a watch never share an id. Each is removed at its `.ended`. Held under `lock`.
  private var searchHandlers: [UInt64: @Sendable (FileSearchEvent) -> Void] = [:]
  /// The program-status subscriber; one per connection, since the daemon keeps one subscription per
  /// connection. Held under `lock` like `watchHandlers`.
  private var programStatusHandler: (@Sendable (ProgramStatusEvent) -> Void)?
  /// Set once the first undecodable program-status event or dropped record is logged.
  private var loggedProgramStatusDecode = false
  /// Requests the daemon answers with a stream of replies on their own stream (the terminal API's
  /// `events.subscribe`), keyed by that stream. Each reply is reassembled from its chunks and handed
  /// over whole; the entry stays until its handler says the stream ended. Held under `lock`.
  private var replyStreams: [UInt32: ReplyStream] = [:]
  private struct ReplyStream {
    /// One whole reply; returns whether more follow on the stream.
    let onReply: @Sendable (Data) -> Bool
    /// The stream ended under it: the connection did, or a reply past the ceiling.
    let onLost: @Sendable () -> Void
    /// A subscription, which counts toward the connection's few; an `events.unsubscribe`'s one
    /// answer does not.
    var holdsSlot = true
    var bytes = Data()
  }
  /// Reply streams given up on (their first reply was too late), whose envelopes are dropped
  /// unread: the terminal API has no way to end a subscription but the connection's end, so the
  /// daemon may go on sending on them. Kept apart from `replyStreams` so a late daemon never holds
  /// one of its slots. Held under `lock`.
  private var silencedStreams: Set<UInt32> = []
  private var nextSubscription: UInt64 = 1
  /// The peer's raw greeting version. Kept (not just compared once in `connect()`) because the File
  /// service is gated on it separately from VCS: see `DaemonHandshake.minFileVersion`.
  public let helloVersion: UInt16
  /// How the File service negotiation ended. Never a failed CONNECTION: VCS works regardless, and
  /// the daemon is kept alive because it may own terminals. The three outcomes are different facts
  /// with different answers, and folding them together was a bug:
  /// - `unsupported`: the peer's greeting predates the service (or speaks another File version).
  ///   `files(context:)` reports `VCSError.backendVersion` and the router falls back to native reads.
  ///   Permanent for that daemon.
  /// - `failed`: the peer says it has the service and the probe did not come back (timeout, lost
  ///   budget, garbled reply). Transient, so it must NOT read as an old daemon and silently select
  ///   native access for the connection's whole life; `files(context:)` retires the connection so the
  ///   next acquisition reconnects and probes again.
  /// - `ready`.
  public enum FileNegotiation: Sendable { case unsupported, failed, ready }
  private var _fileNegotiation: FileNegotiation = .unsupported
  /// How the File service negotiation ended; read under the lock (`files(context:)`, in the app).
  public var fileNegotiation: FileNegotiation { lock.withLock { _fileNegotiation } }
  private var _fileVersion = 1
  /// The File service version this connection speaks, once `fileNegotiation` is `.ready`.
  /// Every File request carries it.
  public var fileVersion: Int { lock.withLock { _fileVersion } }
  /// Streams this connection gave up waiting on (request timeout) but whose reply may still
  /// arrive. Tracked so a late reply drains harmlessly instead of `receive()` treating an unknown
  /// stream id as a protocol violation and tearing down every OTHER in-flight request too.
  private var abandoned: [UInt32: DaemonService] = [:]
  /// Negotiated once in `connect()`, before this connection is shared with any other caller.
  /// `exec` is absent on a still-running pre-upgrade daemon that answers `reads` but has no VCS
  /// write service at all — `writer(context:reader:)` treats that as `VCSError.backendVersion`,
  /// the same signal `RepositoryRouter` already falls back to native writes on.
  private var _capabilities: DaemonVCSCapabilities?
  public var capabilities: DaemonVCSCapabilities? { lock.withLock { _capabilities } }
  /// The exec wire version this client speaks. `DaemonExecRequest.version` carries the same number on
  /// the wire and is declared separately, so this is a claim the compiler does not check — asserted
  /// in `DaemonVCSProtocolTests` instead.
  public static let execVersion = 1
  /// The first exec service version that reassembles chunked requests. Separate from `execVersion`
  /// because it gates a FRAMING capability, not the request body: a version-1 daemon speaks the same
  /// `DaemonExecRequest` and is fully usable, it just cannot be sent one in pieces.
  private static let chunkedRequestVersion = 2
  /// The first exec service version a remote host's writes can use: it takes `host_environment`
  /// and answers `stat`.
  public static let remoteWriteVersion = 3
  /// `MAX_ENVELOPE_PAYLOAD` in `wr-protocol/src/envelope.rs`.
  private static let maxEnvelopePayload = 1 << 20
  /// `MAX_REQUEST` in `rpc.rs` — the reassembled ceiling, mirroring the reply side's.
  private static let maxRequest = 16 * 1024 * 1024
  /// Marks a chunked request envelope. A whole request starts with JSON's `{`, so the two are
  /// unambiguous — see `REQUEST_CHUNK_MARKER`.
  private static let requestChunkMarker: UInt8 = 0x02
  /// Live forwarded streams, keyed by the multiplex stream id the daemon echoes on every envelope.
  /// Every access holds `lock`: the insert in `reserveForward`, the remove in `releaseForward`, the
  /// read in `receive()` and the clear in `fail()`.
  private var forwardHandlers: [UInt32: @Sendable (UInt8, Data) -> Void] = [:]
  /// Forwarded connections held on this connection, across every listener: the daemon's
  /// `MAX_FORWARDS` is per multiplex connection, so a per-listener count let several rows together
  /// send OPENs it would certainly refuse.
  private var forwardsHeld = 0
  /// The local process carrying a driver's stream (`ssh host workroomd relay`), or nil for a local
  /// daemon's socket. Ended when the connection fails, so a closed connection leaves no ssh behind.
  private let carrier: HostStream?

  private init(host: HostID, descriptor: Int32, helloVersion: UInt16, carrier: HostStream?) {
    self.host = host
    self.descriptor = descriptor
    self.helloVersion = helloVersion
    self.carrier = carrier
    (disconnection, disconnected) = AsyncStream<Void>.makeStream()
  }

  deinit { Darwin.close(descriptor) }

  /// `handshakeTimeout` bounds the greeting and the `capabilities` round trip that follows it. Only
  /// tests pass anything shorter than the 2 s a local daemon is given.
  public static func connect(
    host: HostID, socketPath: String, handshakeTimeout: TimeInterval = 2
  ) async throws -> DaemonClient {
    let fd = try await runBlocking {
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { throw HostConnectionError.connectionLost }
      noSignalOnWrite(fd)
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let path = Array(socketPath.utf8)
      guard !path.contains(0), path.count < MemoryLayout.size(ofValue: address.sun_path) else {
        Darwin.close(fd)
        throw VCSError.io("Daemon socket path is invalid.")
      }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
      let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard connected == 0 else {
        Darwin.close(fd)
        throw HostConnectionError.connectionLost
      }
      return fd
    }
    return try await negotiate(
      host: host, descriptor: fd, carrier: nil, handshakeTimeout: handshakeTimeout)
  }

  /// Over a driver's stream (`HostDriver.openStream`), which this connection now owns: its
  /// descriptor is closed and its process ended with the connection, including when this throws.
  ///
  /// A handshake the stream never answered is `serviceUnavailable` with what the carrier said, not
  /// `connectionLost`. There is nothing to respawn on a remote host, and "Host key verification
  /// failed." or the relay's "no daemon listening" is the whole diagnosis.
  public static func connect(host: HostID, stream: HostStream) async throws -> DaemonClient {
    do {
      return try await negotiate(
        host: host, descriptor: stream.handOff(), carrier: stream,
        handshakeTimeout: stream.handshakeTimeout)
    } catch HostConnectionError.connectionLost {
      throw HostConnectionError.serviceUnavailable(await stream.failure())
    } catch DaemonHandshake.DaemonProtocolError.notADaemon {
      // Commonly a shell startup file on the host that prints to stdout ahead of the relay. Not
      // `failure()`: the carrier answered, and saying it did not would contradict this.
      throw HostConnectionError.serviceUnavailable(
        "The host sent something other than a daemon's greeting (does a shell startup file print?)."
      )
    }
  }

  /// `SO_NOSIGPIPE`, set as soon as the socket exists: a write to a peer that has hung up then
  /// fails with `EPIPE` rather than killing the app. Not later: once the peer has gone, `setsockopt`
  /// itself fails, and a peer that greets and hangs up before the first write left the flag unset
  /// and the hello's `send` raising SIGPIPE.
  public static func noSignalOnWrite(_ fd: Int32) {
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  }

  private static func negotiate(
    host: HostID, descriptor fd: Int32, carrier: HostStream?, handshakeTimeout: TimeInterval
  ) async throws -> DaemonClient {
    // `SO_NOSIGPIPE` is already set: by `connect(host:socketPath:)` or `HostStream.spawn`, when
    // the socket was made (see `noSignalOnWrite`).
    let connection = try await runBlocking {
      do {
        var timeout = timeval(tv_sec: max(1, Int(handshakeTimeout.rounded(.up))), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        try send(fd, Data(DaemonHandshake.encodeHello(build: "Workroom VCS")))
        var hello: [UInt8] = []
        var helloVersion: UInt16 = 0
        let deadline = Date().addingTimeInterval(handshakeTimeout)
        while true {
          if let greeting = try DaemonHandshake.decodeHello(hello) {
            helloVersion = greeting.version
            // Checked against the peer's raw greeting, not the negotiated Terminal/Control
            // minimum: a still-running pre-upgrade daemon (kept alive because it may own
            // terminals) truthfully reports its own lower version here, and its `dispatch` has no
            // VCS handling at all — it would silently drop the capabilities request that follows,
            // stalling this connect for the full capabilities timeout instead of failing now.
            // Matches `MIN_VCS_VERSION` in the daemon's `wr_protocol::envelope`.
            guard greeting.version >= DaemonHandshake.minVCSVersion else {
              throw VCSError.backendVersion("Daemon predates VCS support.")
            }
            break
          }
          guard Date() < deadline else { throw HostConnectionError.connectionLost }
          var byte: UInt8 = 0
          guard recv(fd, &byte, 1, 0) == 1 else { throw HostConnectionError.connectionLost }
          hello.append(byte)
        }
        timeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // The handshake bound must not linger onto ordinary request sends — a legitimately busy
        // daemon (mid VCS request on another thread) can leave the socket buffer full past it with
        // no fault of its own; a lingering SO_SNDTIMEO would then report that as connection loss.
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return DaemonClient(
          host: host, descriptor: fd, helloVersion: helloVersion, carrier: carrier)
      } catch {
        Darwin.close(fd)
        carrier?.end()
        throw error
      }
    }
    DispatchQueue.global(qos: .userInitiated).async { connection.receive() }
    do {
      let reply = try await connection.request(
        DaemonVCSRequest(method: "capabilities"), timeout: handshakeTimeout)
      let capabilities = try DaemonVCSReply<DaemonVCSCapabilities>.decode(reply)
      // `backendVersion`, not `serviceUnavailable`: a daemon that answers but speaks different reads
      // (a newer one left running across an app rollback — it outlives the app and may own
      // terminals) is not transient, and `backendVersion` is what the router serves natively on.
      guard capabilities.version == 1, capabilities.reads == 9 else {
        throw VCSError.backendVersion("Daemon does not support these VCS reads.")
      }
      // Not yet shared with any other caller, so a plain lock-guarded write is enough — no
      // concurrent reader can observe a half-set value.
      connection.lock.withLock { connection._capabilities = capabilities }
      await connection.negotiateFiles(timeout: handshakeTimeout)
      return connection
    } catch HostConnectionError.connectionLost, HostConnectionError.notDispatched {
      // `notDispatched` too: `request` refuses with it once the connection is closed, and a fresh
      // connection is only closed before its first request if the peer already hung up.
      //
      // Rethrown as `connectionLost`, not wrapped. `LocalDaemonVCS` catches exactly this case to
      // spawn workroomd and retry, and flattening it into `serviceUnavailable` routed a dropped
      // handshake around that recovery entirely — leaving the VCS service dead until the app was
      // restarted, over a stale socket left behind after a crash.
      //
      // Only this case. A handshake that times out against a HUNG daemon (`.requestTimedOut` — which
      // is the reason that case exists; it used to arrive here as `.connectionLost` and take the
      // respawn path) is still `serviceUnavailable`: a respawn cannot fix it, since the second
      // candidate exits without binding while the first holds the single-instance flock. A daemon
      // that answers `capabilities` as incompatible is `backendVersion` (below), served natively.
      await connection.close()
      throw HostConnectionError.connectionLost
    } catch VCSError.backendVersion(let detail) {
      await connection.close()
      throw VCSError.backendVersion(detail)
    } catch {
      await connection.close()
      throw HostConnectionError.serviceUnavailable("VCS negotiation failed: \(error)")
    }
  }

  /// Probe the File service, if the peer's greeting says it exists. Runs once in `connect()`, before
  /// this connection is shared, and NEVER fails it: a daemon that predates the service, or one whose
  /// probe is unanswered or unreadable, leaves VCS fully working and just has no file service —
  /// reported later as `VCSError.backendVersion`, which the router already falls back to native on.
  /// (The alternative — failing `connect()` — would take VCS down with it, and the daemon is kept
  /// alive precisely because it may own terminals, so that is not a state the user can fix.)
  ///
  /// Probed on `Service::File` itself, never through the VCS `capabilities` reply, whose `reads`
  /// count is compared for equality by every existing client.
  ///
  /// Asked at `DaemonFileVersion.current` first. The daemon answers in the version it was asked in,
  /// so an older app still hears the 1 it requires; an older daemon refuses the probe as
  /// `unsupportedVersion`, and is asked again at the next version down (`DaemonFileVersion.asked`):
  /// one from before version 3 saves but can't recreate a deleted file (#897), and one from before
  /// version 2 reads, and its files open read-only (#896).
  private func negotiateFiles(timeout: TimeInterval) async {
    // Against the peer's RAW greeting, before any File envelope: a protocol-2 daemon silently drops
    // them, so the probe would otherwise wait out its whole timeout.
    guard helloVersion >= DaemonHandshake.minFileVersion else { return }
    var outcome = FileNegotiation.failed
    var version = 1
    for asked in DaemonFileVersion.asked {
      do {
        var probe = DaemonFileRequest(method: "capabilities")
        probe.version = asked
        let reply = try await request(probe, timeout: timeout, service: .file)
        let capabilities = try DaemonFileReply<DaemonFileCapabilities>.decode(reply)
        // A daemon answers in the version asked; one that answers in an older one speaks that.
        if (1...asked).contains(capabilities.version) {
          outcome = .ready
          version = capabilities.version
        } else {
          outcome = .unsupported
        }
        break
      } catch FileServiceError.failed(DaemonFileVersion.unsupportedVersion) where asked > 1 {
        continue
      } catch {
        outcome = .failed
        break
      }
    }
    lock.withLock {
      _fileNegotiation = outcome
      _fileVersion = version
    }
  }

  /// The working directory of terminal `session` on this connection's host, or nil when the daemon
  /// holds no such session or could not read it (#239).
  ///
  /// The daemon reads it from the session's foreground process each time it is asked, never from a
  /// cache, and a remote pane has no other source: libghostty drops an OSC 7 report whose host is
  /// not this Mac. It is the session list the daemon has answered since protocol 1, so there is no
  /// version to check.
  ///
  /// The default timeout, not a short one: half a request's timeout is how long ANY send in flight
  /// on the connection may take before `request` declares the transport wedged and fails it, so a
  /// 5s query behind a large commit or file save on a slow link would take VCS, File and every
  /// forward down with it.
  ///
  /// ponytail: the daemon builds this List under its session-store lock, which a client's reattach
  /// repaint also holds, and on this connection's read thread, so a List that lands mid-repaint holds
  /// up the connection's other requests for up to that repaint. A per-session cwd request would not;
  /// add one if footer queries are ever seen to stall VCS.
  public func workingDirectory(of session: UUID) async throws -> String? {
    let identifier = SessionIdentifier(uuidString: session.uuidString)
    let directory = try await sessions().first { $0.identifier == identifier }?.workingDirectory
    return directory?.isEmpty == false ? directory : nil
  }

  /// The host's session list: the same `List` frame the local control client sends.
  public func sessions() async throws -> [SessionDescriptor] {
    let reply = try await request(
      bytes: Data(DaemonControl.list()), timeout: 30, service: .control)
    guard let frame = try DaemonControl.firstFrame(of: reply) else {
      throw HostConnectionError.serviceUnavailable("Incomplete session list.")
    }
    return try DaemonControl.sessionList(in: frame)
  }

  /// The same `Kill` frame the local control client sends, on this connection's Control service.
  public func endSession(_ session: UUID) async throws -> Bool {
    guard let identifier = SessionIdentifier(uuidString: session.uuidString) else { return true }
    let reply = try await request(
      bytes: Data(DaemonControl.kill(identifier)), timeout: 30, service: .control)
    guard let frame = try DaemonControl.firstFrame(of: reply) else {
      throw HostConnectionError.serviceUnavailable("Incomplete kill reply.")
    }
    return DaemonControl.killed(frame)
  }

  /// Tells the daemon this connection pings, so it closes the connection once nothing has come from
  /// it for 60 s (ADR 0075). Only a caller that then pings well inside that may ask:
  /// `HostConnectionManager`, for a remote host. Nothing is sent to a daemon that predates it, which
  /// has no deadline. Throws when the daemon did not acknowledge it.
  public func announcePinging() async throws {
    guard helloVersion >= DaemonHandshake.minPingsVersion else { return }
    let reply = try await request(
      bytes: Data(DaemonControl.pings()), timeout: 10, service: .control)
    guard let frame = try? DaemonControl.firstFrame(of: reply), frame.kind == .acknowledged else {
      throw HostConnectionError.serviceUnavailable("The daemon did not take the ping announcement.")
    }
  }

  /// Asks a run session's supervisor to restart, stop or quit (#522), on this connection's Control
  /// service. Throws when the daemon could not be asked or did not answer: the signal may or may
  /// not have been sent, which a caller must not read as the run being gone.
  public func signalSession(_ session: UUID, _ signal: RunSignal) async throws -> RunSignalReply {
    guard helloVersion >= DaemonHandshake.minRunVersion else {
      throw HostConnectionError.serviceUnavailable("This host's workroomd predates run sessions.")
    }
    let reply = try await request(
      bytes: Data(DaemonControl.signal(signal, session: session)), timeout: 10,
      service: .control)
    // A garbled reply reads as no reply, as an incomplete one does.
    guard let frame = try? DaemonControl.firstFrame(of: reply),
      let answer = RunSignalReply(frame: frame)
    else {
      throw HostConnectionError.serviceUnavailable("No reply to a run signal.")
    }
    return answer
  }

  /// Whether this connection has ended: a forward that outlives it (`PortForward`'s `reconnect`)
  /// makes a new one before it opens a stream.
  public var isClosed: Bool { lock.withLock { closed } }

  /// One of the daemon's `MAX_FORWARDS` slots, or nil when this connection holds them all. Released
  /// when the returned value is dropped.
  public func reserveForwardSlot() -> ForwardSlot? {
    let reserved = lock.withLock { () -> Bool in
      guard forwardsHeld < ForwardSlot.maxPerConnection else { return false }
      forwardsHeld += 1
      return true
    }
    guard reserved else { return nil }
    return ForwardSlot { [weak self] in self?.lock.withLock { self?.forwardsHeld -= 1 } }
  }

  /// Reserve a Forward stream and register its handler. Nothing is sent: the caller sends OPEN with
  /// `sendForward` once the id is somewhere the handler can read it, so a REPLY can never arrive
  /// before the handler knows which stream it belongs to.
  ///
  /// The id comes from the SAME counter every request uses, and is never handed out twice.
  /// `forward.rs` frees a stream id only once its CLOSE has been seen, and its module doc says a
  /// monotonic counter is how a client gets that rule for free — this is that counter.
  public func reserveForward(onOpcode: @escaping @Sendable (UInt8, Data) -> Void) throws -> UInt32 {
    try lock.withLock {
      guard !closed else { throw HostConnectionError.connectionLost }
      guard nextStream < UInt32.max else { throw HostConnectionError.notDispatched }
      let stream = nextStream
      nextStream += 1
      forwardHandlers[stream] = onOpcode
      return stream
    }
  }

  /// One Forward envelope: the opcode byte, then the body. Best effort — a forward whose connection
  /// has gone is told so by `fail()`, which is the only signal it needs. `then` runs once the
  /// envelope has left this process, or once it is certain never to: a forward's flow control and
  /// its open timer both need "on the wire", which the enqueue is not.
  public func sendForward(
    stream: UInt32, opcode: UInt8, body: Data, then: (@Sendable () -> Void)? = nil
  ) {
    let payload = Data([opcode]) + body
    writes.async { [self] in
      defer { then?() }
      guard lock.withLock({ !closed }) else { return }
      do {
        try sendOnWrites(
          DaemonEnvelope.encode(service: .forward, stream: stream, payload: payload))
      } catch {
        fail(error)
      }
    }
  }

  /// Stop listening on a forward stream. Anything that still arrives for it is dropped by
  /// `receive()`, which is the normal end of a stream the client closed itself.
  public func releaseForward(_ stream: UInt32) {
    lock.withLock { _ = forwardHandlers.removeValue(forKey: stream) }
  }

  /// A File request, at the version this connection negotiated (`fileVersion`). From version 2
  /// the daemon reassembles saves larger than one envelope, including binary saves at version 7.
  ///
  /// 45s, not the VCS default of 30: a generous margin over the listing's own 10s
  /// (`FileListing.timeout`), so the client never gives up on a listing the daemon is still running
  /// and leaves its shared request slot busy while the caller starts another.
  public func fileRequest(
    _ request: DaemonFileRequest, writeContent: Data? = nil,
    writeBase: (@Sendable () -> Data)? = nil, timeout: TimeInterval = 45
  ) async throws -> Data {
    var request = request
    request.version = fileVersion
    if let writeContent {
      if request.version >= DaemonFileVersion.binaryPayloads {
        guard writeContent.count <= DaemonFilePayload.maxBytes else {
          throw FileServiceError.tooLarge
        }
        // Decide before dispatch. A failed request may already have written the file.
        let delta: Data?
        request.content = nil
        if host != .local, request.version >= DaemonFileVersion.deltaWrites,
          writeContent.count >= 128 * 1024, let expected = request.expectedSha256, let writeBase
        {
          delta = FileDelta.encode(from: writeBase(), expecting: expected, to: writeContent)
        } else {
          delta = nil
        }
        let body: Data
        if host != .local, let compressed = Self.compressedFile(writeContent, limit: delta?.count) {
          request.payload = .lz4
          body = compressed
        } else if let delta {
          request.payload = .delta
          body = delta
        } else {
          request.payload = .raw
          body = writeContent
        }
        request.payloadSize = writeContent.count
        request.payloadSha256 = FileContents.sha256(of: writeContent)
        var bytes = try Self.encode(request)
        bytes.append(0)
        bytes.append(body)
        return try await self.request(bytes: bytes, timeout: timeout, service: .file)
      }
      request.content = writeContent.base64EncodedString()
    }
    return try await self.request(request, timeout: timeout, service: .file)
  }

  /// A large paste into repetitive text can be bigger than the compressed file. Bound the
  /// output by the delta if present. Skip compression for tiny deltas: even a single LZ4
  /// match needs a length extension byte per 255 bytes, plus the token and offset.
  private static func compressedFile(_ content: Data, limit: Int?) -> Data? {
    guard content.count >= 65_536 else { return nil }
    let capacity = min(limit ?? content.count, content.count * 9 / 10)
    guard capacity > content.count / 256 else { return nil }
    var output = Data(count: capacity)
    let count = output.withUnsafeMutableBytes { destination in
      content.withUnsafeBytes { source in
        guard let dst = destination.bindMemory(to: UInt8.self).baseAddress,
          let src = source.bindMemory(to: UInt8.self).baseAddress
        else { return 0 }
        return compression_encode_buffer(
          dst, destination.count, src, source.count, nil, COMPRESSION_LZ4_RAW)
      }
    }
    guard count > 0 else { return nil }
    output.count = count
    return output
  }

  /// Subscribe to filesystem changes under `root`. The handler is registered BEFORE the request is
  /// sent: events follow the acknowledgement on the same socket, and one that arrived while this
  /// method was still resuming from its `await` would find no handler and be lost.
  public func watch(root: String, onEvent: @escaping @Sendable (FileWatchEvent) -> Void)
    async throws
    -> FileWatchHandle
  {
    let id: UInt64 = try lock.withLock {
      guard !closed else { throw HostConnectionError.connectionLost }
      let id = nextSubscription
      nextSubscription += 1
      watchHandlers[id] = onEvent
      return id
    }
    do {
      let reply = try await fileRequest(
        DaemonFileRequest(method: "watch", root: root, subscription: id))
      _ = try DaemonFileReply<DaemonFileSubscription>.decode(reply)
    } catch {
      lock.withLock { _ = watchHandlers.removeValue(forKey: id) }
      // The request may have left before it failed here (a cancellation or a timeout after the send),
      // in which case the daemon is holding a watcher nobody will ever unsubscribe. `unwatch` is
      // idempotent on the daemon, so asking is harmless when it never registered.
      Task.detached { [weak self] in await self?.sendUnwatch(id) }
      throw error
    }
    // Detached, so a CANCELLED caller still sends the unwatch: `request` starts with
    // `Task.checkCancellation()`, and a `stop()` cancels the very task that then runs this. Without
    // the detach every stop/start cycle would leak a daemon-side watcher until the connection ended,
    // and rapid workroom switching would walk into the per-connection subscription cap.
    return FileWatchHandle { [weak self] in
      await Task.detached { await self?.unwatch(id) }.value
    }
  }

  /// Handler first, then the request: from this line on a late event for `id` is dropped by
  /// `receive()` rather than delivered to a caller that has stopped listening. Best effort after that —
  /// if the connection is gone the daemon has already torn the subscription down with it.
  private func unwatch(_ id: UInt64) async {
    let known = lock.withLock { watchHandlers.removeValue(forKey: id) != nil }
    guard known else { return }
    await sendUnwatch(id)
  }

  private func sendUnwatch(_ id: UInt64) async {
    _ = try? await fileRequest(DaemonFileRequest(method: "unwatch", subscription: id), timeout: 5)
  }

  /// Search the text of the files under `root` (#904). Like `watch`, the handler is registered
  /// BEFORE the request is sent, since results follow the acknowledgement on the same socket. It
  /// hears batches in order, then one `.ended` or `.lost`; after `cancel` it hears nothing more.
  public func search(
    root: String, query: FileSearchQuery,
    onEvent: @escaping @Sendable (FileSearchEvent) -> Void
  ) async throws -> FileSearchHandle {
    let id: UInt64 = try lock.withLock {
      guard !closed else { throw HostConnectionError.connectionLost }
      let id = nextSubscription
      nextSubscription += 1
      searchHandlers[id] = onEvent
      return id
    }
    var request = DaemonFileRequest(method: "search", root: root, subscription: id)
    request.query = query.text
    request.caseSensitive = query.caseSensitive
    request.wholeWord = query.wholeWord
    request.regex = query.regex
    request.includeIgnored = query.includeIgnored
    request.globs = query.globs
    do {
      let reply = try await fileRequest(request)
      _ = try DaemonFileReply<DaemonFileSubscription>.decode(reply)
    } catch {
      lock.withLock { _ = searchHandlers.removeValue(forKey: id) }
      // As `watch`: the request may have started a search before it failed here.
      Task.detached { [weak self] in await self?.sendCancelSearch(id) }
      throw error
    }
    // Detached for the same reason as `watch`'s handle: a cancelled caller still ends the search.
    return FileSearchHandle { [weak self] in
      await Task.detached { await self?.cancelSearch(id) }.value
    }
  }

  /// Handler first, so a batch already in flight is dropped. A search that ended has nothing to
  /// cancel.
  private func cancelSearch(_ id: UInt64) async {
    let known = lock.withLock { searchHandlers.removeValue(forKey: id) != nil }
    guard known else { return }
    await sendCancelSearch(id)
  }

  private func sendCancelSearch(_ id: UInt64) async {
    _ = try? await fileRequest(
      DaemonFileRequest(method: "cancel_search", subscription: id), timeout: 5)
  }

  /// Subscribe to the host's program status (#358). The handler is registered BEFORE the request,
  /// as `watch` does: the snapshot follows the acknowledgement on the same socket. It stays
  /// registered for the connection's life; a new connection subscribes again and gets a new snapshot.
  public func subscribeProgramStatus(
    onEvent: @escaping @Sendable (ProgramStatusEvent) -> Void
  ) async throws -> ProgramStatusAvailability {
    try await subscribeProgramStatus(answers: false, onEvent: onEvent)
  }

  /// As `subscribeProgramStatus(onEvent:)`, saying with `answers` whether this app answers held
  /// requests (#770): sent while Settings ▸ Labs ▸ Agents is on, so the daemon holds a request for
  /// a session no tab shows. A daemon that predates it ignores it.
  public func subscribeProgramStatus(
    answers: Bool, onEvent: @escaping @Sendable (ProgramStatusEvent) -> Void
  ) async throws -> ProgramStatusAvailability {
    // Against the raw greeting: an older daemon drops the envelope unanswered.
    guard helloVersion >= DaemonHandshake.minProgramStatusVersion else { return .unsupported }
    try lock.withLock {
      guard !closed else { throw HostConnectionError.connectionLost }
      programStatusHandler = onEvent
    }
    do {
      let result = try await programStatusRequest(
        DaemonProgramStatusRequest(method: "subscribe", answers: answers ? true : nil))
      if result["available"] as? Bool == false {
        lock.withLock { programStatusHandler = nil }
        return .unavailable(result["reason"] as? String ?? "")
      }
      return .available
    } catch {
      lock.withLock { programStatusHandler = nil }
      throw error
    }
  }

  /// The user has seen `session`'s finished and failed records up to `revision`; `states` narrows
  /// which (nil means both).
  public func programStatusSeen(session: UUID, revision: UInt64, states: [String]? = nil)
    async throws
  {
    _ = try await programStatusRequest(
      DaemonProgramStatusRequest(
        method: "seen", session: session, revision: revision, states: states))
  }

  /// Clear status: removes every record of `session`.
  public func programStatusClear(session: UUID) async throws {
    _ = try await programStatusRequest(
      DaemonProgramStatusRequest(method: "clear", session: session))
  }

  /// Subscribes again on this connection, keeping its handler, to change `answers` (the Labs
  /// switch moved). The daemon swaps its subscriber in one step, so a hold never sees a moment
  /// with no app, and sends a fresh snapshot to the handler, whose sessions are already known.
  public func resubscribeProgramStatus(answers: Bool) async throws {
    guard lock.withLock({ programStatusHandler != nil }) else { return }
    _ = try await programStatusRequest(
      DaemonProgramStatusRequest(method: "subscribe", answers: answers ? true : nil))
  }

  /// Answers `session`'s held request `held` with `decision` (#770). Throws
  /// `ProgramStatusAnswerError`: `stale` when another answer came first or the request went,
  /// `unsupported` from a daemon with no `answer`, `unknownSession` once the session ended.
  public func answer(session: UUID, held: String, decision: ProgramStatusDecision)
    async throws
  {
    try await answerRequest(
      DaemonProgramStatusRequest(
        method: "answer", session: session, held: held, decision: decision))
  }

  /// Only the named request, and only if the focused terminal can show its prompt (#965).
  public func releaseForTerminal(session: UUID, held: String) async throws {
    try await answerRequest(
      DaemonProgramStatusRequest(method: "releaseForTerminal", session: session, held: held))
  }

  /// Ends `session`'s held request with no decision, so its program's own prompt asks (#770).
  public func release(session: UUID) async throws {
    try await answerRequest(DaemonProgramStatusRequest(method: "release", session: session))
  }

  /// Ends every session's held request on this daemon with no decision, and drops every Codex
  /// Always allow rule: Settings ▸ Labs ▸ Agents turned off (ADR 0084).
  public func releaseAll() async throws {
    try await answerRequest(DaemonProgramStatusRequest(method: "release", all: true))
  }

  /// The past Claude Code and Codex conversations on this host whose cwd `scope` covers, at most
  /// `limit` of them, newest first (#772): the ProgramStatus service's `transcripts`. A daemon
  /// that predates it, or program status, is `unsupported`. A first scan of a long history can
  /// take a while, so the wait is longer than other requests'.
  public func transcripts(_ scope: ProgramStatusTranscriptScope, limit: Int) async throws
    -> ProgramStatusTranscriptsReply
  {
    guard helloVersion >= DaemonHandshake.minProgramStatusVersion else { return .unsupported }
    let reply = try await request(
      bytes: JSONEncoder().encode(DaemonProgramStatusRequest.transcripts(scope, limit: limit)),
      timeout: 60, service: .programStatus)
    return try ProgramStatusTranscriptsReply.decode(reply)
  }

  /// One `answer` or `release`: its refusal thrown as `ProgramStatusAnswerError`.
  private func answerRequest(_ request: DaemonProgramStatusRequest) async throws {
    guard helloVersion >= DaemonHandshake.minProgramStatusVersion else {
      throw ProgramStatusAnswerError.unsupported
    }
    let reply = try await self.request(
      bytes: JSONEncoder().encode(request), timeout: 15, service: .programStatus)
    try Self.checkAnswerReply(reply)
  }

  /// Reads an `answer` or `release` reply: returns on `{"result": …}`, throws
  /// `ProgramStatusAnswerError` for its `error`, which the daemon sends as a bare string.
  public static func checkAnswerReply(_ reply: Data) throws {
    let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
    if let error = object?["error"] {
      throw ProgramStatusAnswerError(daemonError: error as? String ?? "\(error)")
    }
    guard object?["result"] != nil else {
      throw HostConnectionError.serviceUnavailable("Program status: unreadable reply.")
    }
  }

  /// Types `text` into terminal `session` on the host, then Return when `enter` (#754's reply in
  /// your own words): the terminal API's `terminal.send`, as `workroom send --enter` does, with no
  /// tab attached and no size claimed. A daemon before the terminal API is never sent it.
  public func sendText(_ session: UUID, text: String, enter: Bool) async throws
    -> TerminalSendOutcome
  {
    guard helloVersion >= DaemonHandshake.minTerminalAPIVersion else { return .unsupported }
    let reply = try await request(
      bytes: TerminalSendOutcome.request(session: session, text: text, enter: enter), timeout: 15,
      service: .terminalAPI)
    return try TerminalSendOutcome.decode(reply: reply)
  }

  /// One Program Status request; its `result` object, or the daemon's `error` thrown.
  private func programStatusRequest(_ request: DaemonProgramStatusRequest) async throws
    -> [String: Any]
  {
    guard helloVersion >= DaemonHandshake.minProgramStatusVersion else {
      throw VCSError.backendVersion("Daemon does not support program status.")
    }
    let encoder = JSONEncoder()
    let reply = try await self.request(
      bytes: encoder.encode(request), timeout: 15, service: .programStatus)
    let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
    if let error = object?["error"] {
      throw HostConnectionError.serviceUnavailable("Program status: \(error)")
    }
    guard let result = object?["result"] as? [String: Any] else {
      throw HostConnectionError.serviceUnavailable("Program status: unreadable reply.")
    }
    return result
  }

  /// Hand one program-status event to the subscriber. An event this build cannot read is dropped,
  /// never fatal to the connection, and the first such drop is logged.
  private func deliver(programStatus payload: Data) {
    let decoded = try? ProgramStatusEvent.decode(payload)
    if decoded == nil || decoded?.droppedRecords ?? 0 > 0 {
      let first = lock.withLock { () -> Bool in
        defer { loggedProgramStatusDecode = true }
        return !loggedProgramStatusDecode
      }
      if first {
        let host = String(describing: host)
        let what = decoded == nil ? "an undecodable event" : "unreadable records"
        Self.logger.error(
          "program status from \(host, privacy: .public): dropped \(what, privacy: .public)")
      }
    }
    guard let event = decoded?.event else { return }
    let handler = lock.withLock { programStatusHandler }
    handler?(event)
  }

  /// Subscribe to who types into which session on the host (#696): the terminal API's
  /// `events.subscribe`, kept to `session.input`. Answers once the daemon's first reply arrives (a
  /// snapshot's first event, which follows at once), then hands `onEvent` each send as it is told,
  /// and `.lost` once if the connection ends. A daemon before the terminal API is never sent the
  /// request: its envelope decoder fails the whole connection on a service byte it doesn't know.
  public func subscribeTerminalInput(
    onEvent: @escaping @Sendable (TerminalInputEvent) -> Void
  ) async throws -> TerminalInputAvailability {
    try await subscribeTerminalInput(hostname: nil, onEvent: onEvent)
  }

  /// `subscribeTerminalInput(onEvent:)`, where `hostname` names this Mac, which makes it one the
  /// daemon asks to open files (`file.opened`, #906); nil leaves that event out.
  public func subscribeTerminalInput(
    hostname: String?, onEvent: @escaping @Sendable (TerminalInputEvent) -> Void
  ) async throws -> TerminalInputAvailability {
    // As long as a program-status request is given: the first reply follows at once.
    try await subscribeTerminalInput(timeout: 15, hostname: hostname, onEvent: onEvent)
  }

  /// `subscribeTerminalInput(onEvent:)`, given up on with `requestTimedOut` when its first reply
  /// takes longer than `timeout`. A seam so a test needn't wait out the 15 s.
  public func subscribeTerminalInput(
    timeout: TimeInterval, hostname: String? = nil,
    onEvent: @escaping @Sendable (TerminalInputEvent) -> Void
  ) async throws -> TerminalInputAvailability {
    guard helloVersion >= DaemonHandshake.minTerminalAPIVersion else { return .unsupported }
    let wanted = TerminalInputEvent.subscribedTypes(hostname: hostname)
    // This app among any others on the same Mac (Release beside Nightly on one host's daemon):
    // the daemon names the one that opens a file (`FileOpenRequest.app`).
    let app = Bundle.main.bundleIdentifier
    let first = try await subscribe(
      TerminalInputEvent.subscribeRequest(types: wanted, hostname: hostname, app: app),
      timeout: timeout, onEvent: onEvent)
    guard first == .unsupported else { return first }
    // A daemon that knows one of the types refuses them all (one from before `session.labelled`,
    // #694, or before `session.input`): asked which it knows, it is subscribed to those, so one
    // type it lacks never costs the rest.
    let described = try await request(
      bytes: TerminalInputEvent.describeEventsRequest, timeout: timeout, service: .terminalAPI)
    let known = TerminalInputEvent.eventTypes(described: described) ?? []
    let types = wanted.filter(known.contains)
    guard types.contains("session.input"), types != wanted else { return .unsupported }
    Self.logger.info(
      "terminal API on \(String(describing: self.host), privacy: .public): subscribed to \(types.joined(separator: ","), privacy: .public), all this daemon has of \(wanted.joined(separator: ","), privacy: .public)"
    )
    return try await subscribe(
      TerminalInputEvent.subscribeRequest(types: types, hostname: hostname, app: app),
      timeout: timeout, onEvent: onEvent)
  }

  /// Tells the daemon how a `workroom open` went (`file.report`, #906): opened, focused, failed,
  /// or its tabs closed. Answered `{}`; a request the daemon no longer holds (`TargetNotFound`) is
  /// no failure the app acts on, so only a transport failure throws.
  public func reportFileOpen(_ id: String, _ report: FileOpenReport) async throws {
    guard helloVersion >= DaemonHandshake.minTerminalAPIVersion else { return }
    _ = try await request(bytes: report.request(id), timeout: 15, service: .terminalAPI)
  }

  /// One `events.subscribe` asking `request`: `.unsupported` when the daemon refuses it as bad
  /// input.
  private func subscribe(
    _ request: Data, timeout: TimeInterval,
    onEvent: @escaping @Sendable (TerminalInputEvent) -> Void
  ) async throws -> TerminalInputAvailability {
    let answer = SubscriptionAnswer()
    let allocated: Result<UInt32, HostConnectionError> = lock.withLock {
      if closed { return .failure(.connectionLost) }
      guard nextStream < UInt32.max, replyStreams.values.filter(\.holdsSlot).count < 4 else {
        return .failure(.notDispatched)
      }
      let stream = nextStream
      nextStream += 1
      return .success(stream)
    }
    let stream = try allocated.get()
    let subscription = TerminalInputSubscription(stream: stream) { [weak self] in
      self?.endReplyStream(stream, unsubscribe: true)
    }
    lock.withLock {
      replyStreams[stream] = ReplyStream(
        onReply: { [weak self] payload in
          let more: Bool
          switch try? TerminalInputEvent.decode(reply: payload) {
          case .refused(let kind, let message):
            // A daemon of protocol 12 from before `session.input` refuses the type as bad
            // input: it has no typing to tell, as one before the terminal API has none.
            answer.resume(.success(kind == "InvalidRequest" ? .unsupported : .refused(message)))
            more = false
          case .event(let event, let continues):
            answer.resume(.success(.available(subscription)))
            if answer.isAvailable, let event { onEvent(event) }
            more = continues
          case nil:
            // Not a reply at all: the stream can't be read on, so it ends here, on the daemon
            // too, which may well go on sending on it.
            answer.resume(
              .failure(HostConnectionError.serviceUnavailable("Terminal API: unreadable reply.")))
            self?.unsubscribe(stream)
            more = false
          }
          // A stream that ends after it was answered ends the subscription, which the subscriber
          // hears as the connection's end, so it subscribes again.
          if !more, answer.isAvailable { onEvent(.lost) }
          return more
        },
        onLost: {
          answer.resume(.failure(HostConnectionError.connectionLost))
          if answer.isAvailable { onEvent(.lost) }
        })
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        answer.set(continuation)
        guard !answer.isAnswered else { return }
        writes.async { [self] in
          do {
            try sendOnWrites(
              DaemonEnvelope.encode(service: .terminalAPI, stream: stream, payload: request),
              // A wedged transport, as for any request; not this subscription's own deadline,
              // which a short one would turn into failing the whole connection.
              stallAfter: 7.5)
          } catch {
            fail(error)
          }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          // Given up on: ended here and on the daemon, so neither holds it, before the caller is
          // told and can subscribe again.
          answer.resume(.failure(HostConnectionError.requestTimedOut)) {
            self?.endReplyStream(stream, unsubscribe: true)
          }
        }
      }
    } onCancel: { [weak self] in
      answer.resume(.failure(CancellationError())) {
        self?.endReplyStream(stream, unsubscribe: true)
      }
    }
  }

  /// Labels terminal `session` on the host `label`, or clears its label with nil (#694): its tab
  /// was renamed. One request and its one reply on the terminal API, as any other service's
  /// request goes. A daemon before the terminal API is never sent it, as for the subscription.
  public func labelSession(_ session: UUID, label: String?) async throws -> TerminalLabelOutcome {
    guard helloVersion >= DaemonHandshake.minTerminalAPIVersion else { return .unsupported }
    let reply = try await request(
      bytes: TerminalInputEvent.labelRequest(session: session, label: label), timeout: 15,
      service: .terminalAPI)
    return try TerminalLabelOutcome.decode(reply: reply)
  }

  /// Terminal `session`'s visible screen as text (`terminal.capture`), for the Agents panel's
  /// preview (#764). One request and its one reply on the terminal API; a daemon before the
  /// terminal API is never sent it.
  public func captureScreen(_ session: UUID) async throws -> TerminalCaptureOutcome {
    guard helloVersion >= DaemonHandshake.minTerminalAPIVersion else { return .unsupported }
    let reply = try await request(
      // The same timeout as `labelSession`'s: a shorter one would shorten the stall bound that
      // fails the whole connection, which program status and VCS share.
      bytes: TerminalCaptureOutcome.request(session: session), timeout: 15, service: .terminalAPI)
    return try TerminalCaptureOutcome.decode(reply: reply)
  }

  /// Ends the reply stream on `stream` here: its handler is dropped, and whatever still arrives on
  /// it is dropped unread rather than read as a protocol violation that would fail the connection
  /// every other service shares. `unsubscribe` also ends it on the daemon (`events.unsubscribe`),
  /// which would otherwise hold it, and its place, until the connection ends.
  func endReplyStream(_ stream: UInt32, unsubscribe: Bool) {
    let held = lock.withLock { () -> Bool in
      silencedStreams.insert(stream)
      return replyStreams.removeValue(forKey: stream) != nil
    }
    if held, unsubscribe { self.unsubscribe(stream) }
  }

  /// Asks the daemon to end its subscription on `stream`. Queued on the connection's writes now,
  /// before the caller can send anything else, so the daemon reads it ahead of whatever the caller
  /// sends next (a subscribe that would otherwise find the place still held). Its answer is read on
  /// a stream of its own that holds no subscription slot. A daemon of protocol 12 from before
  /// `events.unsubscribe` refuses it as bad input and keeps the subscription until the connection
  /// ends, as every daemon did before: nothing more can be done there, so that is logged, as an
  /// error, since such a daemon refuses a link that gives up on 8 subscriptions.
  private func unsubscribe(_ stream: UInt32) {
    let host = String(describing: host)
    let asked: UInt32? = lock.withLock {
      guard !closed, nextStream < UInt32.max else { return nil }
      let asked = nextStream
      nextStream += 1
      replyStreams[asked] = ReplyStream(
        onReply: { reply in
          if case .refused(let kind, let message) = try? TerminalInputEvent.decode(reply: reply) {
            Self.logger.error(
              "terminal API on \(host, privacy: .public): the daemon kept subscription \(stream, privacy: .public), refusing events.unsubscribe (\(kind, privacy: .public): \(message, privacy: .public)); it lasts until the connection ends"
            )
          }
          return false
        },
        onLost: {}, holdsSlot: false)
      return asked
    }
    guard let asked else { return }
    writes.async { [self] in
      do {
        try sendOnWrites(
          DaemonEnvelope.encode(
            service: .terminalAPI, stream: asked,
            payload: TerminalInputEvent.unsubscribeRequest(stream: stream)),
          stallAfter: 7.5)
      } catch {
        fail(error)
      }
    }
  }

  private static let logger = Logger(subsystem: "com.developwithstyle.workroom", category: "daemon")

  /// The payloads to send for one request: exactly one, byte-identical to what shipped before, or a
  /// marker-framed sequence when the body exceeds one envelope.
  ///
  /// Each chunk is `[marker][isFinal][bytes]`, so the daemon knows both that this is a chunked
  /// request and when it has all of it, without a length header it would have to trust.
  private static func payloads(for bytes: Data, chunked: Bool) -> [Data] {
    guard chunked else { return [bytes] }
    let limit = maxEnvelopePayload - 2
    var payloads: [Data] = []
    var index = bytes.startIndex
    while index < bytes.endIndex {
      let end = bytes.index(index, offsetBy: limit, limitedBy: bytes.endIndex) ?? bytes.endIndex
      var payload = Data([requestChunkMarker, end == bytes.endIndex ? 1 : 0])
      payload.append(bytes[index..<end])
      payloads.append(payload)
      index = end
    }
    return payloads
  }

  public func close() async { fail(HostConnectionError.connectionLost) }

  public func request<Request: Encodable>(
    _ request: Request, timeout: TimeInterval = 30, service: DaemonService = .vcs
  ) async throws -> Data {
    try await self.request(bytes: Self.encode(request), timeout: timeout, service: service)
  }

  private static func encode(_ request: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    return try encoder.encode(request)
  }

  /// `request`'s transport, for an already encoded payload (including any binary file bytes).
  private func request(bytes: Data, timeout: TimeInterval, service: DaemonService) async throws
    -> Data
  {
    try Task.checkCancellation()
    // A request larger than the protocol's per-envelope ceiling (`MAX_ENVELOPE_PAYLOAD`) is split
    // across envelopes on one stream — the mirror of how replies have always been chunked. What
    // makes this reachable at all is `CLIVCSWriter`'s NUL-separated pathspec, sent as an
    // `DaemonExecRequest` stdin payload: "select all and commit" in a large repository produced a
    // payload that worked natively (stdin exists precisely to sidestep `E2BIG`) and failed through
    // the daemon, which is a plain regression against the path it replaced.
    //
    // Gated on the daemon's own exec version, because the framing is a wire change: a pre-chunking
    // daemon would read the marker byte as the start of a JSON document and answer with a parse
    // error. Below the ceiling nothing changes — the envelope is byte-identical to what shipped
    // before, so the common path pays nothing for this.
    // Layout requests chunk too: every daemon with the service reassembles them (`layout.rs`).
    // File requests chunk from version 2 (#896); an older daemon would answer the marker byte as a
    // request that isn't JSON.
    let chunkable =
      service == .vcs || service == .layout
      || (service == .file && fileVersion >= DaemonFileVersion.write)
    let chunked = chunkable && bytes.count > Self.maxEnvelopePayload
    if !chunkable && bytes.count > Self.maxEnvelopePayload {
      throw FileServiceError.failed("Daemon request is too large.")
    }
    if chunked {
      if service == .vcs {
        guard let exec = capabilities?.exec, exec >= Self.chunkedRequestVersion else {
          throw VCSError.partialData("VCS request is too large for this daemon.")
        }
      }
      guard bytes.count <= Self.maxRequest else {
        // A file save's request: the file is too large to save, as it would be to read.
        if service == .file { throw FileServiceError.tooLarge }
        throw VCSError.partialData("VCS request is too large.")
      }
    }
    let cancellation = RequestCancellationBox()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        // Both refusals happen before a byte reaches the socket, so both are `.notDispatched`: a
        // WRITE caller must be able to say "this definitely did not run" (`DaemonCommandRunner`),
        // and a closed connection reported as `.connectionLost` read as "may have completed".
        // `connect()` still turns a closed fresh connection back into `.connectionLost`, which
        // `LocalDaemonVCS` catches to spawn the daemon and retry.
        let refusal: (stream: UInt32?, error: HostConnectionError) = lock.withLock {
          if closed { return (nil, .notDispatched) }
          // ponytail: one 32-slot pool shared by every read AND write on this connection, app-wide.
          // A write can now legitimately hold a slot for minutes (`commitTimeout` = 600s), where only
          // reads (seconds at most) used to compete for these slots. Split reads and writes onto
          // separate pools/connections if this is ever observed in practice.
          //
          // `.notDispatched` rather than `.connectionLost`: backpressure is not a lost connection,
          // and a WRITE caller can say "this definitely did not run" — the difference between a safe
          // retry and one that double-applies a commit or a push. See `DaemonCommandRunner.neverRan`.
          guard nextStream < UInt32.max, pending.count < 32 else { return (nil, .notDispatched) }
          let stream = nextStream
          nextStream += 1
          pending[stream] = Pending(continuation: continuation, service: service)
          return (stream, .notDispatched)
        }
        guard let stream = refusal.stream else {
          continuation.resume(throwing: refusal.error)
          return
        }
        // Registered only after `stream` is in `pending`, so an already-cancelled caller (Swift
        // may run `onCancel` before this closure even starts) fails THIS stream the instant it
        // exists instead of occupying one of the 32 slots until its 30s timeout — a cancelled
        // status-sweep read must free its slot immediately, not squat on it.
        cancellation.attach { [weak self] in
          self?.timeoutStream(stream, error: CancellationError())
        }
        writes.async { [self] in
          // Not sent once its caller has been answered: a request cancelled or timed out while it
          // queued behind another send would have the daemon do the work for nobody, ahead of every
          // request queued after it. A caller told "cancelled" already assumes it may have run
          // (`DaemonCommandRunner`), so not running it is never the worse outcome. Its abandoned
          // entry goes too, since no reply can come.
          let send = lock.withLock { () -> Bool in
            guard !closed else { return false }
            if pending[stream] != nil { return true }
            abandoned.removeValue(forKey: stream)
            return false
          }
          guard send else { return }
          do {
            for payload in Self.payloads(for: bytes, chunked: chunked) {
              try sendOnWrites(
                DaemonEnvelope.encode(service: service, stream: stream, payload: payload),
                stallAfter: timeout / 2)
            }
          } catch {
            fail(error)
          }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          guard let self else { return }
          // The send timeout is off after the handshake (see `connect`), so a peer that stops
          // reading leaves `send` blocked for good on the serial `writes` queue, and every later
          // write queues behind it. Failing only this stream would leave that connection in use
          // forever; failing the connection shuts the socket down, which unblocks the send, and the
          // next acquisition reconnects. Judged by the send in progress, not by whether this
          // stream's own bytes went out: a request merely queued behind a send that is still
          // making progress (a large chunked exec) is a slow queue, not a wedged transport.
          // ponytail: half the timeout is a heuristic stall bound; a remote host on a slow link
          // might need a per-host floor.
          //
          // Only for a request still pending: one that already completed says nothing about a send
          // some other request has in flight. A request cancelled mid-send is covered by its send's
          // own watchdog (`sendOnWrites`). Monotonic, so a clock change cannot fake a stall.
          let (pending, stalled) = lock.withLock {
            (
              self.pending[stream] != nil,
              self.sendStarted.map { ContinuousClock.now - $0 >= .seconds(timeout / 2) } ?? false
            )
          }
          guard pending else { return }
          if stalled {
            fail(HostConnectionError.connectionLost)
          } else {
            // A deadline, not a lost connection: `connect()` sends `.connectionLost` down the
            // respawn path, which cannot fix a daemon that is alive but not answering.
            timeoutStream(stream, error: HostConnectionError.requestTimedOut)
          }
        }
      }
    } onCancel: {
      cancellation.fire()
    }
  }

  /// `Self.send` on the connection's descriptor, for the `writes` queue only, recording when it
  /// started so a request deadline can tell a stalled send from a slow queue.
  ///
  /// `stallAfter` arms a watchdog on THIS send: still running then, the transport is wedged and the
  /// connection fails. A request's deadline cannot cover it alone — a request cancelled mid-send,
  /// or one whose send only began late in its window, has no deadline left to notice its bytes
  /// stuck.
  private func sendOnWrites(_ data: Data, stallAfter: Double? = nil) throws {
    let count = lock.withLock {
      sendStarted = ContinuousClock.now
      sendCount += 1
      return sendCount
    }
    defer { lock.withLock { sendStarted = nil } }
    if let stallAfter {
      DispatchQueue.global().asyncAfter(deadline: .now() + stallAfter) { [weak self] in
        guard let self, lock.withLock({ self.sendStarted != nil && self.sendCount == count })
        else { return }
        fail(HostConnectionError.connectionLost)
      }
    }
    try Self.send(descriptor, data)
  }

  private static func send(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw HostConnectionError.connectionLost }
        sent += count
      }
    }
  }

  /// Whether an envelope from the daemon may arrive on `stream`. Stream 0 is the daemon's own: File
  /// watch events, Program Status events and, from a daemon before #382, the Status service's
  /// verdict changes, never a reply. On the VCS service it has always been a violation and still
  /// is, and Layout replies are JSON chunks like VCS's, never on stream 0 (#255).
  ///
  /// `forward.rs` carries nothing there today and documents a stream-0 envelope as DROPPED, so it
  /// is admitted here and dropped by `deliver(forward:)`: a future daemon that adds a stream-0
  /// Forward notification must not fail every shipped client's whole connection. Control on stream
  /// 0 is admitted and dropped by `deliver(control:)` for the reason Forward's is: no reply is ever
  /// sent there, and a newer daemon that sends something must not fail a shipped client's
  /// connection.
  private static func admits(stream: UInt32, on service: DaemonService) -> Bool {
    switch service {
    case .file, .status, .forward, .control, .programStatus: true
    case .vcs, .layout, .terminal, .terminalAPI: stream > 0
    }
  }

  private func receive() {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    do {
      while true {
        while let header = DaemonEnvelope.header(of: buffer) {
          let (stream, length) = (header.stream, header.length)
          // Every service but Terminal's, which never travels on this connection.
          guard let service = DaemonService(rawValue: header.service), service != .terminal,
            Self.admits(stream: stream, on: service), length > 0, length <= 1 << 20
          else {
            throw HostConnectionError.serviceUnavailable("Invalid daemon envelope.")
          }
          let headerSize = DaemonEnvelope.headerSize
          guard buffer.count >= headerSize + length else { break }
          let payload = Data(buffer.dropFirst(headerSize).prefix(length))
          buffer = Data(buffer.dropFirst(headerSize + length))
          // A Forward payload is one OPCODE byte then raw connection bytes, NOT a chunk flag then
          // JSON, so it is routed before the chunk guard every other service's payload satisfies.
          // Three of the five opcodes (DATA, EOF, CLOSE) are neither 0 nor 1, so leaving this below
          // the guard would tear the connection down on the first half-close.
          if service == .forward {
            deliver(forward: payload, stream: stream)
            continue
          }
          // A Control reply is one whole `SessionFrame` with no chunk flag, so it is routed before
          // the chunk guard too.
          if service == .control {
            deliver(control: payload, stream: stream)
            continue
          }
          guard payload.first == 0 || payload.first == 1 else {
            throw HostConnectionError.serviceUnavailable("Invalid daemon chunk.")
          }
          if stream == 0 {
            // An event is always ONE final envelope; the daemon never chunks one, so a continuation
            // here means the two sides disagree about the protocol.
            guard payload.first == 1 else {
              throw HostConnectionError.serviceUnavailable("Invalid daemon event chunk.")
            }
            // Branched on the SERVICE, not decoded twice: the two events share nothing but their
            // stream, and decoding a verdict change as an `DaemonFileEvent` would fail and drop it
            // silently — a bug every existing test stays green through.
            deliver(event: payload.dropFirst(), service: service)
            continue
          }
          var completed: Pending?
          var streamed: (onReply: @Sendable (Data) -> Bool, reply: Data)?
          var oversized: (@Sendable () -> Void)?
          let valid = lock.withLock {
            // A stream of replies (`subscribeTerminalInput`): each reply is whole at its final
            // chunk, and the stream goes on until its handler says it ended. One the client
            // ended is dropped unread.
            if service == .terminalAPI, silencedStreams.contains(stream) { return true }
            if service == .terminalAPI, var entry = replyStreams[stream] {
              // A reply past the ceiling ends its stream, not the connection every other
              // service shares: its subscriber hears it end, as a dropped link, and asks again.
              guard entry.bytes.count + payload.count - 1 <= 16 * 1024 * 1024 else {
                replyStreams.removeValue(forKey: stream)
                silencedStreams.insert(stream)
                // Only a subscription needs ending on the daemon.
                oversized = entry.holdsSlot ? entry.onLost : nil
                return true
              }
              entry.bytes.append(payload.dropFirst())
              if payload.first == 1 {
                streamed = (entry.onReply, entry.bytes)
                entry.bytes = Data()
              }
              replyStreams[stream] = entry
              return true
            }
            if abandoned[stream] != nil {
              // Nobody is waiting on this any more (it timed out) — drain it and never surface it
              // as unexpected, so a slow-but-eventually-answered request never disturbs the
              // connection every OTHER in-flight request is sharing.
              if payload.first == 1 { abandoned.removeValue(forKey: stream) }
              return true
            }
            guard var operation = pending[stream],
              operation.bytes.count + payload.count - 1 <= 16 * 1024 * 1024
            else { return false }
            operation.bytes.append(payload.dropFirst())
            if payload.first == 1 {
              pending.removeValue(forKey: stream)
              completed = operation
            } else {
              pending[stream] = operation
            }
            return true
          }
          guard valid else {
            throw HostConnectionError.serviceUnavailable("Unexpected or oversized VCS reply.")
          }
          if let completed { completed.continuation.resume(returning: completed.bytes) }
          // Outside the lock: the handler is caller code.
          // A stream its handler ended (its last reply, a refusal, an unreadable reply) is
          // silenced, so a frame the daemon sends after it never fails the shared connection.
          if let streamed, !streamed.onReply(streamed.reply) {
            endReplyStream(stream, unsubscribe: false)
          }
          if let oversized {
            oversized()
            unsubscribe(stream)
          }
        }
        let count = chunk.withUnsafeMutableBytes {
          recv(descriptor, $0.baseAddress!, $0.count, 0)
        }
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw HostConnectionError.connectionLost }
        lock.withLock { received += UInt64(count) }
        buffer.append(contentsOf: chunk.prefix(count))
      }
    } catch { fail(error) }
  }

  /// Hand one Control reply to the request waiting on its stream.
  ///
  /// The daemon answers a `list` in ONE envelope, so the first one completes the request. A reply for
  /// a stream no Control request is waiting on (it timed out, a VCS or File request holds that
  /// stream, or a newer daemon sent something unasked) is dropped rather than failing the connection,
  /// and never completes another service's request.
  private func deliver(control payload: Data, stream: UInt32) {
    let completed: Pending? = lock.withLock {
      if abandoned[stream] == .control {
        abandoned.removeValue(forKey: stream)
        return nil
      }
      guard pending[stream]?.service == .control else { return nil }
      return pending.removeValue(forKey: stream)
    }
    completed?.continuation.resume(returning: payload)
  }

  /// Hand one Forward envelope to the stream it names.
  ///
  /// An envelope for a stream this client has already released — a CLOSE that raced the client's
  /// own, or DATA for a forward that has just ended — is DROPPED, exactly as `forward.rs` drops
  /// client traffic for a stream it has forgotten. Treating it as a protocol violation would fail
  /// the whole connection, taking VCS, File and every other forward down over the normal
  /// shape of a race.
  private func deliver(forward payload: Data, stream: UInt32) {
    guard stream > 0, let opcode = payload.first else { return }
    let handler = lock.withLock { forwardHandlers[stream] }
    // Copied out of the slice: the handler hands the body to a socket write on another queue, and a
    // `Data` slice carries its parent's whole buffer with it.
    handler?(opcode, Data(payload.dropFirst()))
  }

  /// Hand one daemon-initiated event to the subscription it names. An unknown id — an unsubscribe
  /// racing an event already in flight — is dropped: it is the normal shape of that race, not a
  /// protocol violation, and treating it as one would fail every other request on the connection. An
  /// undecodable or unrecognized event is dropped too, for forward compatibility.
  private func deliver(event payload: Data, service: DaemonService) {
    // A daemon from before #382 pushes verdicts only to a connection that asked, which this build
    // never does; one that arrives anyway is dropped.
    if service == .status { return }
    if service == .programStatus {
      deliver(programStatus: payload)
      return
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let wire = try? decoder.decode(DaemonFileEvent.self, from: payload) else { return }
    if let event = wire.searchModel {
      let handler = lock.withLock {
        if case .ended = event { return searchHandlers.removeValue(forKey: wire.subscription) }
        return searchHandlers[wire.subscription]
      }
      handler?(event)
      return
    }
    guard let event = wire.model else { return }
    let handler = lock.withLock { watchHandlers[wire.subscription] }
    handler?(event)
  }

  /// Only this request's reply is overdue — every other in-flight request and the connection
  /// itself stay usable. Matches the design's own "never replay any request" rule: this fails the
  /// wait, not the underlying operation, so a reply that does eventually arrive is drained, never
  /// delivered to a second caller.
  private func timeoutStream(_ stream: UInt32, error: Error) {
    let continuation: CheckedContinuation<Data, Error>? = lock.withLock {
      guard let entry = pending.removeValue(forKey: stream) else { return nil }
      abandoned[stream] = entry.service
      return entry.continuation
    }
    continuation?.resume(throwing: error)
  }

  private func fail(_ error: Error) {
    let failed:
      (
        pending: [Pending], watchers: [@Sendable (FileWatchEvent) -> Void],
        searches: [@Sendable (FileSearchEvent) -> Void],
        forwards: [@Sendable (UInt8, Data) -> Void],
        programStatus: (@Sendable (ProgramStatusEvent) -> Void)?,
        replyStreams: [@Sendable () -> Void]
      )? =
        lock.withLock {
          guard !closed else { return nil }
          closed = true
          let values = Array(pending.values)
          let watchers = Array(watchHandlers.values)
          let searches = Array(searchHandlers.values)
          let forwards = Array(forwardHandlers.values)
          pending.removeAll()
          abandoned.removeAll()
          let programStatus = programStatusHandler
          let replyStreams = self.replyStreams.values.map(\.onLost)
          watchHandlers.removeAll()
          searchHandlers.removeAll()
          programStatusHandler = nil
          self.replyStreams.removeAll()
          silencedStreams.removeAll()
          forwardHandlers.removeAll()
          shutdown(descriptor, SHUT_RDWR)
          return (values, watchers, searches, forwards, programStatus, replyStreams)
        }
    guard let failed else { return }
    carrier?.end()
    for operation in failed.pending { operation.continuation.resume(throwing: error) }
    // Outside the lock: a handler is caller code. Every subscription learns its watch is gone, so it
    // can resubscribe on the next generation and refresh whatever it was showing.
    for watcher in failed.watchers { watcher(.lost) }
    for search in failed.searches { search(.lost) }
    failed.programStatus?(.lost)
    for lost in failed.replyStreams { lost() }
    // Every live forward hears exactly what the daemon would have said, because it is true: the daemon
    // closes every socket a departing connection opened. Each one closes the socket it owns.
    for forward in failed.forwards { forward(ForwardOpcode.close, Data()) }
    disconnected.finish()
  }
}

/// The one answer a streamed subscription gives its caller, from whichever comes first: its first
/// reply, the connection's end or its deadline. Each of them may run on another thread.
private final class SubscriptionAnswer: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<TerminalInputAvailability, Error>?
  private var answered: Result<TerminalInputAvailability, Error>?

  /// The caller waiting for the answer: told at once if the answer came first (a task cancelled
  /// before it started waiting, or a reply that beat it).
  func set(_ continuation: CheckedContinuation<TerminalInputAvailability, Error>) {
    let early = lock.withLock { () -> Result<TerminalInputAvailability, Error>? in
      guard let answered else {
        self.continuation = continuation
        return nil
      }
      return answered
    }
    if let early { continuation.resume(with: early) }
  }

  var isAnswered: Bool { lock.withLock { answered != nil } }

  /// Answers with `result` unless an answer was given already; returns whether it did.
  /// `first` runs before the caller is told, only when this answer is the one given: what must
  /// happen before the caller can go on (a give-up's `events.unsubscribe`, queued ahead of
  /// whatever the caller sends next).
  @discardableResult
  func resume(
    _ result: Result<TerminalInputAvailability, Error>, first: () -> Void = {}
  ) -> Bool {
    let answer = lock.withLock {
      () -> (won: Bool, continuation: CheckedContinuation<TerminalInputAvailability, Error>?) in
      guard answered == nil else { return (false, nil) }
      answered = result
      defer { self.continuation = nil }
      return (true, self.continuation)
    }
    if answer.won { first() }
    answer.continuation?.resume(with: result)
    return answer.won
  }

  /// Whether the caller was told the subscription is live.
  var isAvailable: Bool {
    lock.withLock {
      if case .success(.available(_)) = answered { return true }
      return false
    }
  }
}

/// Bridges `withTaskCancellationHandler`'s `onCancel` — which Swift may invoke BEFORE `request`'s
/// continuation closure even starts (a task already cancelled at the call site), concurrently with
/// it, or not at all — to failing that request's stream. Same shape as `Timeout.swift`'s
/// `TimeoutCancelBox`: `onCancel` runs synchronously on whichever thread calls `.cancel()`, so both
/// sides are lock-guarded rather than assuming an ordering.
private final class RequestCancellationBox: @unchecked Sendable {
  private let lock = NSLock()
  private var action: (() -> Void)?
  private var firedEarly = false

  func attach(_ action: @escaping () -> Void) {
    lock.lock()
    let already = firedEarly
    if !already { self.action = action }
    lock.unlock()
    if already { action() }
  }

  func fire() {
    lock.lock()
    firedEarly = true
    let action = self.action
    self.action = nil
    lock.unlock()
    action?()
  }
}
