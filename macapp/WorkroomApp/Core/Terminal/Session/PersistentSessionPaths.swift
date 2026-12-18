import Darwin
import Foundation

/// Secure locations for the local daemon's unix socket and the bundled daemon itself.
///
/// Primary: Application Support (per bundle id, so Dev/Nightly/Release never share sessions — nor
/// do two workrooms' Dev builds, which `make` gives distinct ids, `Scripts/dev-identity.sh`).
/// Fallback: `/tmp/workroom-<uid>` when the preferred path exceeds `sun_path` or can't be made.
enum PersistentSessionPaths {
  /// The daemon's socket name. No longer than `agent.sock`, so no path that fit before the rename
  /// (#525) is pushed past `sun_path` into /tmp, where macOS's cleaner deletes files nobody touches
  /// for three days (the daemon keeps its own lock and log fresh there since #528, but an older one
  /// may not). Its lock and log are `workroomd.lock` and `workroomd.log`. A host's socket is
  /// `workroomd.sock`.
  static let socketFileName = "workroomd"
  /// The daemon's socket name before #525 (`wr-agent` on `agent.sock`), which a daemon an older
  /// build started keeps until it exits (`daemonSocket`). Kept by #526.
  static let formerDaemonSocket = "agent.sock"
  static let sunPathLimit = 104

  enum PathError: Error, Equatable {
    case directoryUnavailable
    case insecureFallbackDirectory
  }

  /// The daemon, the one `workroom` binary, the CLI too (ADR 0078); it was `workroomd` in
  /// `Contents/MacOS` until #681. Only `Contents/Resources/workroom`: `Contents/MacOS/workroom`
  /// would be the app's own executable, `Workroom`, on a case-insensitive disk.
  static func binaryURL() -> URL? {
    guard let url = Bundle.main.resourceURL?.appendingPathComponent("workroom"),
      FileManager.default.isExecutableFile(atPath: url.path)
    else { return nil }
    return url
  }

  /// The Linux daemon the app bundles for `architecture` (`uname -m` on the host: `aarch64` or
  /// `x86_64`), for pushing to a remote host (`DaemonBootstrap`, #231). Put in
  /// `Contents/Resources` by `build-daemon.sh`, sealed as a resource rather than codesigned. Nil
  /// only for a bundle missing that file. On the host it is installed as `workroomd` still
  /// (`DaemonInstall.binary`, ADR 0057), with a `workroom` link beside it.
  static func linuxDaemonURL(architecture: String) -> URL? {
    guard
      let url = Bundle.main.resourceURL?.appendingPathComponent(
        "workroom-linux-\(architecture)"),
      FileManager.default.isReadableFile(atPath: url.path)
    else { return nil }
    return url
  }

  /// Where the daemon's socket is, for every caller that connects to it or starts one there:
  /// wherever one already answers, under either name (`daemonSocket`).
  static func resolveSocketPath(fileManager: FileManager = .default) throws -> String {
    #if DEBUG
      if let directory = UITestFixture.liveDaemonDirectory {
        try prepareDirectory(URL(fileURLWithPath: directory), fileManager: fileManager)
        return directory + "/" + socketFileName
      }
    #endif
    return try daemonSocket(fileManager: fileManager).path
  }

  /// The daemon's socket: `live` is one that answers, if any does, and `path` is where to connect
  /// or start one.
  struct DaemonSocket: Equatable {
    var live: String?
    var path: String
  }

  /// The daemon socket on this Mac, from its two directories (`daemonSocket(preferredDirectory:…)`).
  static func daemonSocket(fileManager: FileManager = .default) throws -> DaemonSocket {
    #if DEBUG
      if let directory = UITestFixture.liveDaemonDirectory {
        let path = directory + "/" + socketFileName
        return DaemonSocket(live: isLive(path) ? path : nil, path: path)
      }
    #endif
    // Either directory may be unusable, as `resolveSocketPath` has always allowed: Application
    // Support that can't be made falls back to /tmp, where a daemon may already be, and a /tmp
    // folder another user owns matters only when Application Support's path is too long.
    let preferred = try? (preferredSocketPath(fileManager: fileManager) as NSString)
      .deletingLastPathComponent
    let fallback: String?
    do {
      fallback = try (fallbackSocketPath(fileManager: fileManager) as NSString)
        .deletingLastPathComponent
    } catch {
      guard let preferred,
        (preferred + "/" + socketFileName).utf8.count < sunPathLimit
      else { throw error }
      fallback = nil
    }
    return daemonSocket(
      preferredDirectory: preferred, fallbackDirectory: fallback, answers: isLive)
  }

  /// The daemon was `wr-agent` on `agent.sock` until #525, and a stable user's running daemon keeps
  /// that name until it exits: a hand-off keeps its argv, lock and log, so nothing renames it in
  /// place (eng review D4). So the daemon is looked for under both names, in both directories (a
  /// longer name can push the Application Support path past `sun_path`, which moves a NEW daemon to
  /// the fallback while the running one stays put), and found by whether it answers, not whether
  /// its file exists: a crash or reboot leaves the file behind, and starting on a dead old name
  /// would keep that name forever. With nothing answering, a new daemon starts on the new name, in
  /// the directory `resolveSocketPath` has always picked. At least one directory is given (the
  /// caller throws otherwise). The old name stays (#526, ADR 0057): a v2.1.0 daemon, or an older
  /// Nightly's handed off ever since, keeps its terminals on it until the Mac restarts or every
  /// terminal closes, and nothing says when the last one has.
  static func daemonSocket(
    preferredDirectory: String?, fallbackDirectory: String?, answers: (String) -> Bool
  ) -> DaemonSocket {
    func fits(_ path: String) -> Bool { path.utf8.count < sunPathLimit }
    let name = socketFileName
    let newPreferred = preferredDirectory.map { $0 + "/" + name }
    let newFallback = fallbackDirectory.map { $0 + "/" + name }
    let standard =
      newPreferred.flatMap { fits($0) ? $0 : nil } ?? newFallback ?? newPreferred ?? name
    let candidates =
      [standard] + [newFallback].compactMap { $0 }
      + [preferredDirectory, fallbackDirectory].compactMap { $0 }
      .map { $0 + "/" + formerDaemonSocket }
    let live = candidates.filter(fits).first(where: answers)
    return DaemonSocket(live: live, path: live ?? standard)
  }

  /// Whether a daemon is on `path`: it answers, or, under the old name, it holds its single-instance
  /// lock (`serve.rs`). The lock covers a v2.1.0 daemon too busy to accept: a full backlog refuses a
  /// connect, and taking that for "gone" would start a second daemon under the new name beside one
  /// holding terminals. Only the old name, which this build starts a daemon on only when one already
  /// holds it (and that start exits on the held lock), so the probe's moment on the lock can't make
  /// a real start give up. Under the new name the daemon's own lock keeps a second one out of the
  /// same folder only: a busy daemon in the other folder still reads as gone.
  static func isLive(_ path: String) -> Bool {
    answers(path)
      || ((path as NSString).lastPathComponent == formerDaemonSocket
        && holdsLock(path))
  }

  /// Whether a daemon holds the lock beside `path` (`<name>.lock`, the daemon's
  /// `socket.with_extension("lock")`), which it keeps for as long as it runs. A shared lock tried
  /// and given straight back: it never blocks, and refused means an exclusive holder.
  static func holdsLock(_ path: String) -> Bool {
    let lock = (path as NSString).deletingPathExtension + ".lock"
    let descriptor = open(lock, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
    flock(descriptor, LOCK_UN)
    return false
  }

  /// Whether a daemon is listening on `path`: a unix `connect` succeeds. A socket file nothing
  /// listens on is refused, and a missing one is not found; neither answers.
  static func answers(_ path: String) -> Bool {
    guard var address = Self.address(for: path) else { return false }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    return withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
      }
    }
  }

  /// The `sockaddr_un` for `socketPath`, or nil when it doesn't fit in `sun_path`.
  static func address(for socketPath: String) -> sockaddr_un? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socketPath.utf8CString)
    guard path.count - 1 < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
      pointer.withMemoryRebound(to: CChar.self, capacity: path.count) { dest in
        for (index, byte) in path.enumerated() { dest[index] = byte }
      }
    }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    return address
  }

  static func preferredSocketPath(
    fileManager: FileManager = .default,
    home: String? = AppEnvironment.launchHome
  ) throws -> String {
    // Under a fixture's own `HOME` when it was given one (`AppEnvironment.launchHome`).
    let support: URL
    if let home {
      support = fileManager.applicationSupport(home: home)
      try fileManager.createDirectory(at: support, withIntermediateDirectories: true)
    } else {
      support = try fileManager.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    }
    let bundle = Bundle.main.bundleIdentifier ?? "com.developwithstyle.workroom"
    let directory = support.appendingPathComponent(bundle, isDirectory: true)
      .appendingPathComponent("sessions", isDirectory: true)
    try prepareDirectory(directory, fileManager: fileManager)
    return directory.appendingPathComponent(socketFileName).path
  }

  /// Scoped by bundle id, same as the preferred path — the fallback only triggers when the
  /// Application Support path is too long (an unusually long username/home directory), and that
  /// length comes entirely from the username, not the bundle id, so adding it here costs nothing
  /// against `sunPathLimit`. Without it, Workroom/Workroom Dev/Workroom Nightly would share one
  /// `/tmp` socket and fight over the same daemon whenever any of them falls back to this path.
  static func fallbackSocketPath(
    userID: uid_t = getuid(),
    fileManager: FileManager = .default
  ) throws -> String {
    let bundle = Bundle.main.bundleIdentifier ?? "com.developwithstyle.workroom"
    let directory = URL(fileURLWithPath: "/tmp/workroom-\(userID)-\(bundle)", isDirectory: true)
    try prepareFallbackDirectory(directory, fileManager: fileManager)
    return directory.appendingPathComponent(socketFileName).path
  }

  private static func prepareDirectory(_ url: URL, fileManager: FileManager) throws {
    var isDirectory: ObjCBool = false
    if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
      if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
        throw PathError.directoryUnavailable
      }
      guard isDirectory.boolValue else { throw PathError.directoryUnavailable }
    } else {
      try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }
    try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
  }

  private static func prepareFallbackDirectory(_ url: URL, fileManager: FileManager) throws {
    if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
      throw PathError.insecureFallbackDirectory
    }
    try prepareDirectory(url, fileManager: fileManager)
  }
}
