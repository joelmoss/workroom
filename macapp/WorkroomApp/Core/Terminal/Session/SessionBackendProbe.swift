import Foundation

/// Runs `workroom protocol` to check that the bundled binary starts and reports a version.
/// The daemon need not be running yet. The attach client negotiates with it when it connects.
enum SessionBackendProbe {
  /// Short enough that a hung helper cannot stall app launch or the Settings pane.
  static let timeout: TimeInterval = 2

  /// `locate` is injected rather than defaulted-to-nil because `nil` cannot mean both "use the
  /// normal lookup" and "there is no binary". It did, and once `workroomd` was actually bundled the
  /// two readings diverged: a test asking for the not-bundled case silently got the real binary
  /// and executed it.
  static func probe(
    locate: () -> URL? = { PersistentSessionPaths.binaryURL() },
    run: (URL) throws -> (status: Int32, output: String) = SessionBackendProbe.runProtocolCommand
  ) -> SessionBackendAvailability {
    guard let resolved = locate() else { return .notBundled }

    do {
      let (status, output) = try run(resolved)
      guard status == 0 else {
        return .unhealthy(reason: "exited \(status)")
      }
      guard let version = parseProtocolVersion(output) else {
        return .unhealthy(reason: "unrecognised reply")
      }
      return .ready(version: "protocol \(version)")
    } catch {
      return .unhealthy(reason: error.localizedDescription)
    }
  }

  /// Reads the version out of `workroom protocol`'s first line ("protocol 1 (minimum supported 1)").
  /// Tolerant of trailing detail by design — the contract is the leading token, so the binary can
  /// add to that line without the app needing a matching release.
  static func parseProtocolVersion(_ output: String) -> Int? {
    for line in output.split(separator: "\n") {
      let parts = line.split(separator: " ")
      guard parts.count >= 2, parts[0] == "protocol", let version = Int(parts[1]) else { continue }
      return version
    }
    return nil
  }

  private static func runProtocolCommand(_ url: URL) throws -> (status: Int32, output: String) {
    try run(url, arguments: ["protocol"], timeout: timeout)
  }

  /// Runs `url` with `arguments` and returns its status and output (stdout and stderr, in one pipe),
  /// or throws `timedOut` once `timeout` has passed and it has been killed.
  static func run(_ url: URL, arguments: [String], timeout: TimeInterval) throws -> (
    status: Int32, output: String
  ) {
    let process = Process()
    process.executableURL = url
    process.arguments = arguments
    // One pipe for both, read to EOF below. A second pipe read only after exit would block a
    // process that filled it (a panic's backtrace) the same way the note below describes.
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    // Waited on below instead of `waitUntilExit`, which runs the current run loop until the exit.
    // On the main thread that lets SwiftUI mount a pane in the middle of the session restore this
    // probe runs inside: a selected workroom's pane then opened a fresh shell, and the restore
    // skipped that workroom's saved session.
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()

    // The deadline has to be armed BEFORE the read, not after it. `readDataToEndOfFile` returns
    // only at EOF — when every writer has closed stdout — so a helper that starts and then hangs
    // with the pipe open blocks here forever and the timeout below is never reached. This runs
    // synchronously, including callers outside the background startup preparation, so the timeout
    // must bound the read itself rather than only the subsequent exit wait.
    //
    // A watchdog rather than a read with a timeout: killing the process closes its end of the
    // pipe, which is what makes the blocking read return. Same shape as `ShellEnvironment`'s probe
    // deadline, for the same reason — the work item lives outside the blocking call it bounds.
    let timedOut = Atomic(false)
    let watchdog = DispatchWorkItem {
      guard process.isRunning else { return }
      timedOut.value = true
      process.terminate()
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + timeout, execute: watchdog)

    // Read before waiting: a helper that fills the pipe buffer would otherwise block forever on
    // write while we block on exit. The output here is two short lines, but the ordering is the
    // kind of thing that only bites once the output grows.
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    exited.wait()
    watchdog.cancel()

    if timedOut.value { throw ProbeError.timedOut(timeout) }
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
  }

  enum ProbeError: LocalizedError, Equatable {
    case timedOut(TimeInterval)
    var errorDescription: String? {
      switch self {
      case .timedOut(let timeout): return "no reply within \(Int(timeout))s"
      }
    }
  }
}

/// One value, guarded by a lock. The watchdog sets it from a background queue and the probe reads
/// it back on the calling thread, which is a data race without one.
private final class Atomic<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value
  init(_ value: Value) { stored = value }
  var value: Value {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}
