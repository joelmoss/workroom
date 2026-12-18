import DaemonConnection
import Darwin
import Foundation
import WorkroomWire

/// A failed lookup is distinct from a daemon that answered without naming this session.
enum SessionOwnership {
  case owned
  case notOwned
  case unreachable
}

/// One control request per connection to this Mac's daemon.
struct DaemonControlClient {
  let socketPath: String

  func list() -> [SessionDescriptor] {
    transact(DaemonControl.list()) { try? DaemonControl.sessionList(in: $0) } ?? []
  }

  /// Served by filtering `list()` rather than by its own frame: the daemon's session count is the
  /// number of open panes, so the extra work is negligible and it is one less wire case to keep
  /// in step between two languages.
  func info(identifier: SessionIdentifier) -> SessionDescriptor? {
    list().first { $0.identifier == identifier }
  }

  /// `list()` collapses "no reply" into an empty array, which is why this cannot be written on top
  /// of it: a daemon that is wedged and a daemon holding nothing would be indistinguishable, and
  /// answering `.notOwned` for the first would throw away a live session. Going through `transact`
  /// directly keeps nil meaning "nothing readable came back".
  func ownership(identifier: SessionIdentifier) -> SessionOwnership {
    let sessions = transact(DaemonControl.list()) { try? DaemonControl.sessionList(in: $0) }
    guard let sessions else { return .unreachable }
    return sessions.contains { $0.identifier == identifier } ? .owned : .notOwned
  }

  func kill(identifier: SessionIdentifier) -> Bool {
    transact(DaemonControl.kill(identifier)) { DaemonControl.killed($0) } ?? false
  }

  /// Asks a run session's supervisor to restart, stop or quit (#522). Nil when the daemon could not
  /// be asked, predates run sessions, or did not answer: the signal may or may not have been sent.
  func signal(session: UUID, _ signal: RunSignal) -> RunSignalReply? {
    transact(
      DaemonControl.signal(signal, session: session),
      minimumVersion: DaemonHandshake.minRunVersion
    ) { RunSignalReply(frame: $0) }
  }

  /// Tags `session` with `workroom` from now on. Nil when the daemon could not be asked, predates
  /// retagging, or did not answer; false when it refused (no such session).
  func retag(session: UUID, workroom: String) -> Bool? {
    transact(
      DaemonControl.retag(session: session, workroom: workroom),
      minimumVersion: DaemonHandshake.minRetagVersion
    ) { SessionRetag.reply(to: $0) }
  }

  // MARK: - Transport

  /// One Control request on its own connection, answered by the first reply frame `parse` reads.
  ///
  /// `minimumVersion`: the daemon's own greeting must be at least this, or nothing is sent, since
  /// an older daemon drops a frame it does not know without answering.
  private func transact<T>(
    _ frame: [UInt8], minimumVersion: UInt16 = 1, parse: (SessionFrame) -> T?
  ) -> T? {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    // Before `connect`, not after: see `DaemonClient.noSignalOnWrite`.
    DaemonClient.noSignalOnWrite(descriptor)

    guard var address = PersistentSessionPaths.address(for: socketPath) else { return nil }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
        Darwin.connect(descriptor, rebound, size)
      }
    }
    guard connected == 0 else { return nil }

    // A short timeout on both directions: this runs on a control path the UI awaits, and a daemon
    // that has wedged must not take the Settings pane or the quit alert down with it.
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    guard send(descriptor, DaemonHandshake.encodeHello(build: "Workroom")) else { return nil }

    var buffer: [UInt8] = []
    guard
      let greeting = readUntil(descriptor, buffer: &buffer, { try DaemonHandshake.decodeHello($0) })
    else { return nil }
    guard greeting.version >= minimumVersion else { return nil }
    buffer.removeFirst(greeting.consumed)

    let envelope = DaemonEnvelope.encode(service: .control, stream: 0, payload: frame)
    guard send(descriptor, envelope) else { return nil }

    // Loop rather than parse once: the daemon may send an unrelated envelope first, and a control
    // client that gave up on the first non-matching frame would be racy rather than wrong.
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
      if let decoded = DaemonEnvelope.decode(buffer) {
        buffer.removeFirst(decoded.consumed)
        var frames = SessionFrameDecoder()
        frames.push(decoded.payload)
        // `try?` on a throwing function that already returns an Optional flattens to ONE level, so
        // this ends on both "no more frames" and "the decoder failed" — which is what we want:
        // a failed frame decoder is sticky and will never produce another frame.
        while let next = try? frames.next() {
          if let value = parse(next) { return value }
        }
        continue
      }
      guard receive(descriptor, into: &buffer) else { return nil }
    }
    return nil
  }

  private func send(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    var sent = 0
    while sent < bytes.count {
      let written = bytes.withUnsafeBytes { raw -> Int in
        Darwin.send(descriptor, raw.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
      }
      if written <= 0 {
        if errno == EINTR { continue }
        return false
      }
      sent += written
    }
    return true
  }

  private func receive(_ descriptor: Int32, into buffer: inout [UInt8]) -> Bool {
    var chunk = [UInt8](repeating: 0, count: 4096)
    let read = chunk.withUnsafeMutableBytes { raw -> Int in
      Darwin.recv(descriptor, raw.baseAddress!, raw.count, 0)
    }
    if read > 0 {
      buffer.append(contentsOf: chunk[0..<read])
      return true
    }
    if read < 0 && errno == EINTR { return true }
    return false
  }

  /// Reads until `parse` yields a value, the deadline passes, or the peer proves it is not a
  /// daemon.
  ///
  /// `do`/`catch` rather than `try?`: the three outcomes are "got it", "need more bytes" and "this
  /// is not a daemon", and `try?` collapses the last two into `nil`. Collapsing them would make a
  /// login banner on the stream wait out the full timeout instead of failing at its second byte.
  private func readUntil<T>(
    _ descriptor: Int32, buffer: inout [UInt8], _ parse: ([UInt8]) throws -> T?
  ) -> T? {
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
      do {
        if let value = try parse(buffer) { return value }
      } catch {
        return nil
      }
      guard receive(descriptor, into: &buffer) else { return nil }
    }
    return nil
  }
}
