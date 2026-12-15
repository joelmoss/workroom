import Foundation

/// A stand-in for a pre-File daemon: greets with `version`, answers the VCS `capabilities` probe so
/// `connect()` succeeds, and records the service byte of every envelope it receives.
///
/// `forward: true` answers `Service::Forward` (`0x05`) — **scripted, not socket-backed**: it replies
/// to OPEN, echoes DATA straight back and mirrors EOF, and it records the stream id and opcode of
/// every Forward envelope it receives. The real socket semantics are covered end to end against the
/// shipped binary in `DaemonPortForwardingTests`; this exists for what that structurally cannot show —
/// which opcodes, and which stream ids, the client actually sent. `forwardRefusal` makes every OPEN
/// fail with that `connect` detail instead.
///
/// **Every socket it accepts is `SO_NOSIGPIPE`, and it is closed only once nothing can write to
/// it.** A serve thread answers whatever it has already read, so it can still be writing when the
/// test that owns it stops it. The old `stop()` closed each descriptor under that thread, which then
/// wrote the previous test's EOF and CLOSE replies onto the next test's socket that had taken the
/// number (measured, from `testTheConnectionCapIsSharedAcrossForwards`'s 64 pumps), and with no
/// `SO_NOSIGPIPE` a write to a peer that had gone killed the whole test process with SIGPIPE.
public final class FakeDaemon: @unchecked Sendable {
  public let socketPath: String
  private let listener: Int32
  private let directory: URL
  private let lock = NSLock()
  private var services: [UInt8] = []
  private var clients: [Int32] = []
  private var forwardTraffic: [(stream: UInt32, opcode: UInt8)] = []
  private var stopped = false
  /// A read source, as `EchoServer` does it, not a blocking `accept` on a thread of its own, which
  /// could reach `accept` after `stop()` closed the listener and accept on whatever reused the
  /// number. The cancel handler runs after any accept in flight.
  private let source: DispatchSourceRead
  private let listenerClosed = DispatchSemaphore(value: 0)
  /// One entry per serve thread; `stop()` closes the clients only once every one has left.
  private let serving = DispatchGroup()
  private let version: UInt16

  public var receivedServices: [UInt8] { lock.withLock { services } }

  /// Every Forward envelope received, in arrival order.
  public var receivedForwards: [(stream: UInt32, opcode: UInt8)] {
    lock.withLock { forwardTraffic }
  }

  public func forwards(opcode: UInt8) -> [UInt32] {
    receivedForwards.filter { $0.opcode == opcode }.map(\.stream)
  }

  /// Pushes one envelope nobody asked for, to every client.
  public func push(service: UInt8, stream: UInt32, payload: Data) {
    var envelope = Data([service])
    for value in [stream, UInt32(payload.count)] {
      var value = value.bigEndian
      withUnsafeBytes(of: &value) { envelope.append(contentsOf: $0) }
    }
    envelope.append(payload)
    lock.withLock {
      for client in clients {
        _ = envelope.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
      }
    }
  }

  /// The VCS `capabilities` reply body.
  private let capabilities: Data
  /// The `result` of the reply to every exec request, e.g. a successful git; nil leaves them
  /// unanswered.
  private let execResult: String?
  private var execs: [String] = []
  /// The `result` of the reply to every `Service::ProgramStatus` request; nil leaves them unanswered.
  private let programStatusResult: String?
  /// The whole reply to each program-status request, chosen from the request itself (an
  /// `{"version":1,"error":"stale"}`), in place of `programStatusResult`; nil for one falls back
  /// to it.
  private let programStatusReplying: (@Sendable (String) -> String?)?
  private var programStatusRequests: [String] = []
  /// Every program-status request received, as the JSON the client sent, in arrival order.
  public var receivedProgramStatusRequests: [String] { lock.withLock { programStatusRequests } }
  /// The replies, each a whole JSON reply, sent in answer to every `Service::TerminalApi` request
  /// but `events.unsubscribe` on its stream; nil leaves them unanswered. `push` sends more on
  /// `terminalAPIStreams`.
  private let terminalAPIReplies: [String]?
  /// The replies to each terminal API request, chosen from the request itself, in place of
  /// `terminalAPIReplies`: a daemon that answers each method its own way.
  private let terminalAPIReplying: (@Sendable (String) -> [String])?
  private var terminalAPIRequests: [(stream: UInt32, request: String)] = []
  private var unsubscribes: [String] = []
  /// Every terminal API request received but `events.unsubscribe`, as the JSON the client sent,
  /// in arrival order.
  public var receivedTerminalAPIRequests: [String] {
    lock.withLock { terminalAPIRequests.map(\.request) }
  }
  /// The stream of each of those, in arrival order.
  public var terminalAPIStreams: [UInt32] { lock.withLock { terminalAPIRequests.map(\.stream) } }
  /// Every `events.unsubscribe` received, as the JSON the client sent, each answered `ended`.
  public var receivedUnsubscribes: [String] { lock.withLock { unsubscribes } }
  /// Every exec request received, as the JSON the client sent, in arrival order.
  public var receivedExecs: [String] { lock.withLock { execs } }
  /// Stop reading the client's socket (without closing it) once `capabilities` is answered.
  private let stallAfterCapabilities: Bool
  private let forward: Bool
  private let forwardRefusal: String?
  private let forwardEpilogue: Int
  /// How many REPLY envelopes answer one OPEN: 0 is a daemon that never answers, 2 is a peer that
  /// is not the daemon this client was written against.
  private let forwardReplies: Int
  /// A REPLY body to send instead of the well-formed one.
  private let forwardReplyBody: Data?
  /// How many OPENs `forwardRefusal` applies to; the rest open. A dev server that came up late.
  private var forwardRefusals: Int
  /// Send the epilogue in answer to the first DATA rather than to EOF: the shape of a server that
  /// answers a request and closes, while the client's write half is still open. That distinction
  /// is load-bearing on macOS — see `testStoppingAForwardDrainsTheResponseAlreadyReceived`.
  private let forwardEpilogueOnData: Bool
  /// Answer the File-service `capabilities` probe `connect()` sends to a protocol-3+ peer. Off, the
  /// probe waits out its whole handshake timeout (2s), which only the tests of that case want.
  private let files: Bool
  /// A scripted File peer, including its replies to version negotiation.
  private let fileReplying: (@Sendable (String) -> String)?
  private var fileRequests: [String] = []
  public var receivedFileRequests: [String] { lock.withLock { fileRequests } }

  public init(
    version: UInt16, forward: Bool = false, forwardRefusal: String? = nil,
    forwardEpilogue: Int = 0, forwardReplies: Int = 1, forwardReplyBody: Data? = nil,
    forwardRefusals: Int = .max, forwardEpilogueOnData: Bool = false,
    capabilities: String = #"{"version":1,"result":{"version":1,"reads":9,"exec":2}}"#,
    stallAfterCapabilities: Bool = false, execResult: String? = nil,
    programStatusResult: String? = nil,
    programStatusReplying: (@Sendable (String) -> String?)? = nil,
    terminalAPIReplies: [String]? = nil,
    terminalAPIReplying: (@Sendable (String) -> [String])? = nil, files: Bool = true,
    fileReplying: (@Sendable (String) -> String)? = nil
  ) throws {
    self.programStatusResult = programStatusResult
    self.programStatusReplying = programStatusReplying
    self.terminalAPIReplies = terminalAPIReplies
    self.terminalAPIReplying = terminalAPIReplying
    self.files = files
    self.fileReplying = fileReplying
    self.capabilities = Data(capabilities.utf8)
    self.execResult = execResult.map { #"{"version":1,"result":\#($0)}"# }
    self.stallAfterCapabilities = stallAfterCapabilities
    self.forward = forward
    self.forwardRefusal = forwardRefusal
    self.forwardEpilogue = forwardEpilogue
    self.forwardReplies = forwardReplies
    self.forwardReplyBody = forwardReplyBody
    self.forwardRefusals = forwardRefusals
    self.forwardEpilogueOnData = forwardEpilogueOnData
    directory = URL(fileURLWithPath: "/tmp/wra-fake-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    socketPath = directory.appendingPathComponent("a.sock").path
    let listenerFD = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listenerFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bound == 0, listen(listenerFD, 4) == 0,
      fcntl(listenerFD, F_SETFL, fcntl(listenerFD, F_GETFL) | O_NONBLOCK) == 0
    else {
      let error = NSError(domain: "FakeDaemon", code: Int(errno))
      close(listenerFD)
      throw error
    }
    listener = listenerFD
    self.version = version
    source = DispatchSource.makeReadSource(
      fileDescriptor: listenerFD, queue: DispatchQueue(label: "FakeDaemon.accept"))
    source.setEventHandler { [weak self] in self?.acceptPending() }
    let listenerClosed = self.listenerClosed
    source.setCancelHandler {
      close(listenerFD)
      listenerClosed.signal()
    }
    source.activate()
  }

  /// Everything the backlog holds, on the accept queue.
  private func acceptPending() {
    while true {
      let client = accept(listener, nil, nil)
      guard client >= 0 else { return }
      // An accepted socket inherits the listener's `O_NONBLOCK`; `serve` blocks.
      _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
      // Checked, as `PortForward.prepare` does it: it fails once the peer has gone, and a socket
      // without it raises SIGPIPE on the first write. Such a peer has nothing to be served.
      var enabled: Int32 = 1
      let admitted =
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        == 0
        && lock.withLock { () -> Bool in
          guard !stopped else { return false }
          clients.append(client)
          serving.enter()
          return true
        }
      guard admitted else {
        close(client)
        continue
      }
      DispatchQueue.global().async { [self] in
        defer { serving.leave() }
        serve(client, version: version)
      }
    }
  }

  /// Idempotent. Waits for the listener and every serve thread to let go before closing anything,
  /// so no number this fake used can be written to by it once this returns.
  public func stop() {
    let first = lock.withLock { () -> Bool in
      defer { stopped = true }
      return !stopped
    }
    guard first else { return }
    source.cancel()
    _ = listenerClosed.wait(timeout: .now() + 5)
    // Shut down, not closed: a serve thread blocked in `recv` reads EOF and returns, one in `send`
    // fails with EPIPE (not a signal), and the numbers stay theirs. Nothing is added to `clients`
    // once `stopped` is set.
    let accepted = lock.withLock { clients }
    for client in accepted { shutdown(client, SHUT_RDWR) }
    // Bounded. A serve thread that has not returned keeps its descriptor: leaked, never closed
    // under it.
    if serving.wait(timeout: .now() + 5) == .success {
      lock.withLock {
        for client in clients { close(client) }
        clients = []
      }
    }
    try? FileManager.default.removeItem(at: directory)
  }

  private func serve(_ client: Int32, version: UInt16) {
    let magic = Array("WRA1".utf8)
    let hello = magic + [UInt8(version >> 8), UInt8(version & 0xFF), 0]
    guard send(client, hello, hello.count, 0) == hello.count else { return }
    var buffer = Data()
    var greeted = false
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = recv(client, &chunk, chunk.count, 0)
      guard count > 0 else { return }
      buffer.append(contentsOf: chunk.prefix(count))
      if !greeted {
        guard buffer.count >= 7 else { continue }
        let end = 7 + Int(buffer[6])
        guard buffer.count >= end else { continue }
        buffer = Data(buffer.dropFirst(end))
        greeted = true
      }
      while buffer.count >= 9 {
        let bytes = Array(buffer.prefix(9))
        let stream = bytes[1..<5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let length = bytes[5..<9].reduce(0) { ($0 << 8) | Int($1) }
        guard buffer.count >= 9 + length else { break }
        let payload = Data(buffer.dropFirst(9).prefix(length))
        buffer = Data(buffer.dropFirst(9 + length))
        lock.withLock { services.append(bytes[0]) }
        if bytes[0] == 5 && forward {
          handleForward(client, stream: stream, payload: payload)
          continue
        }
        let request = String(decoding: payload, as: UTF8.self)
        if bytes[0] == 8, request.contains(#""events.unsubscribe""#) {
          lock.withLock { unsubscribes.append(request) }
          let reply = #"{"revision":1,"more":false,"result":{"stream":0,"ended":true}}"#
          push(service: 8, stream: stream, payload: Data([1]) + Data(reply.utf8))
          continue
        }
        if bytes[0] == 8 {
          lock.withLock { terminalAPIRequests.append((stream, request)) }
          for reply in terminalAPIReplying?(request) ?? terminalAPIReplies ?? [] {
            push(service: 8, stream: stream, payload: Data([1]) + Data(reply.utf8))
          }
          continue
        }
        if bytes[0] == 7 {
          lock.withLock { programStatusRequests.append(request) }
          if let reply = programStatusReplying?(request) {
            push(service: 7, stream: stream, payload: Data([1]) + Data(reply.utf8))
            continue
          }
          guard let programStatusResult else { continue }
          push(
            service: 7, stream: stream,
            payload: Data([1]) + Data(#"{"version":1,"result":\#(programStatusResult)}"#.utf8))
          continue
        }
        guard bytes[0] == 2 || (bytes[0] == 3 && files) else { continue }
        let isCapabilities = request.contains("capabilities")
        let body: Data
        if bytes[0] == 3 {
          lock.withLock { fileRequests.append(request) }
          if let fileReplying {
            body = Data(fileReplying(request).utf8)
          } else if isCapabilities {
            body = Data(
              #"{"version":1,"result":{"version":1,"max_read_bytes":1048576,"max_subscriptions":64}}"#
                .utf8)
          } else {
            continue
          }
        } else if isCapabilities {
          body = capabilities
        } else {
          lock.withLock { execs.append(request) }
          guard let execResult else { continue }
          body = Data(execResult.utf8)
        }
        var reply = Data([bytes[0]])
        for value in [stream, UInt32(body.count + 1)] {
          var value = value.bigEndian
          withUnsafeBytes(of: &value) { reply.append(contentsOf: $0) }
        }
        reply.append(1)
        reply.append(body)
        _ = reply.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
        if stallAfterCapabilities && bytes[0] == 2 { return }
      }
    }
  }

  /// The daemon half of `Service::Forward`. A Forward payload is an OPCODE byte then a body, never a
  /// chunk flag then JSON, so it is answered here rather than through the reply builder above.
  private func handleForward(_ client: Int32, stream: UInt32, payload: Data) {
    guard let opcode = payload.first else { return }
    lock.withLock { forwardTraffic.append((stream, opcode)) }
    let body = Data(payload.dropFirst())
    switch opcode {
    case 0x01:  // OPEN
      let refuse = lock.withLock { () -> Bool in
        guard forwardRefusals > 0 else { return false }
        forwardRefusals -= 1
        return true
      }
      if let refusal = forwardRefusal, refuse {
        let error = #"{"version":1,"error":{"connect":"\#(refusal)"}}"#
        sendForward(client, stream: stream, opcode: 0x02, body: Data(error.utf8))
        // A refusal is followed immediately by CLOSE, exactly as `forward.rs` does it.
        sendForward(client, stream: stream, opcode: 0x05, body: Data())
      } else {
        let body = forwardReplyBody ?? Data(#"{"version":1,"result":{"opened":true}}"#.utf8)
        for _ in 0..<forwardReplies {
          sendForward(client, stream: stream, opcode: 0x02, body: body)
        }
      }
    case 0x03 where forwardEpilogueOnData:  // DATA — answered like a server that then closes
      sendEpilogue(client, stream: stream)
    case 0x03:  // DATA — echoed, so a round trip needs no socket on this side
      sendForward(client, stream: stream, opcode: 0x03, body: body)
    case 0x04 where forwardEpilogueOnData:
      // The response already went out; with the client's EOF the daemon has both halves, and CLOSE
      // is its last word.
      sendForward(client, stream: stream, opcode: 0x05, body: Data())
    case 0x04:  // EOF
      // With an epilogue, this is the shape a request/response server has: the request body ends,
      // the whole response goes out, and the peer half-closes immediately behind it. DATA and EOF
      // land back to back on the client's reader thread, and CLOSE behind them: both halves are
      // done on the daemon's side, so it sends its last word.
      sendEpilogue(client, stream: stream)
      sendForward(client, stream: stream, opcode: 0x05, body: Data())
    default:
      break  // CLOSE is recorded and needs no answer.
    }
  }

  /// Chunked at 64 KiB, the real daemon's read size (`forward.rs` `READ_BUFFER`): one envelope per
  /// chunk means one queued socket write per chunk on the client, and a teardown that lands between
  /// two of them is the truncation. A single envelope would hide it.
  private func sendEpilogue(_ client: Int32, stream: UInt32) {
    var sent = 0
    while sent < forwardEpilogue {
      let count = min(64 * 1024, forwardEpilogue - sent)
      // A client that has gone, or a `stop()`, ends the epilogue rather than failing every chunk.
      guard
        sendForward(
          client, stream: stream, opcode: 0x03, body: Data(repeating: 0xAB, count: count))
      else { return }
      sent += count
    }
    sendForward(client, stream: stream, opcode: 0x04, body: Data())
  }

  /// An unsolicited Forward envelope to every connected client — what a future daemon's stream-0
  /// notification, or a misbehaving peer's stray frame, looks like on the wire.
  ///
  /// Under the lock, as `push` is: `stop()` closes the clients under it, so a descriptor is never
  /// written here after it has been closed.
  public func pushForward(stream: UInt32, opcode: UInt8, body: Data = Data()) {
    lock.withLock {
      for client in clients { sendForward(client, stream: stream, opcode: opcode, body: body) }
    }
  }

  /// Deliberately takes no lock: it is called from the per-client serve thread with that client's
  /// descriptor in hand, and `handleForward` is already holding nothing. False when it did not all go.
  @discardableResult
  private func sendForward(_ client: Int32, stream: UInt32, opcode: UInt8, body: Data) -> Bool {
    var envelope = Data([5])
    for value in [stream, UInt32(body.count + 1)] {
      var value = value.bigEndian
      withUnsafeBytes(of: &value) { envelope.append(contentsOf: $0) }
    }
    envelope.append(opcode)
    envelope.append(body)
    return envelope.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) } == envelope.count
  }
}
