import Foundation
import WorkroomDomain
import WorkroomGit
import WorkroomSystem
@_spi(RepositoryRouting) import WorkroomVCS

/// Local input → async canonicalization ─┐
/// Remote input → pure validation ────────┴→ location → captured registry entry → bound services
///   Unregistered local: probe for immutable reads; writes require registration.
///   A repository an inspector follows is registered while some window follows it (#808).
///   Unregistered remote: unavailable, with no local filesystem or provider access.
final class RepositoryRouter: @unchecked Sendable {
  struct Entry: Hashable, Sendable {
    let sharedLocation: RepositoryLocation
    /// The GitHub repository this registration is a checkout of, when the registrant knows it. A
    /// local host leaves it nil (its identity comes from its own git remote); a remote host has no
    /// checkout on this Mac, so the identity is registered with it (issue #207).
    let github: GitHubRepository?
  }

  struct Registration: Sendable {
    let location: RepositoryLocation
    let entry: Entry
    let localSourcePath: String?

    init(
      location: RepositoryLocation, sharedLocation: RepositoryLocation,
      localSourcePath: String? = nil,
      github: GitHubRepository? = nil
    ) throws {
      guard location.host == sharedLocation.host else { throw RepositoryRoutingError.mixedHosts }
      self.location = location
      self.localSourcePath = localSourcePath
      self.entry = Entry(sharedLocation: sharedLocation, github: github)
    }
  }

  static let shared: RepositoryRouter = {
    #if DEBUG
      if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
        return RepositoryRouter()
      }
    #endif
    return RepositoryRouter(
      localReader: { try await LocalDaemonVCS.shared.reader(context: $0) },
      localWriter: { try await LocalDaemonVCS.shared.writer(context: $0) },
      localFiles: { try await LocalDaemonVCS.shared.files(context: $0) },
      localFileWriter: { try await LocalDaemonVCS.shared.fileWriter(context: $0) },
      localFileSearcher: { try await LocalDaemonVCS.shared.fileSearcher(context: $0) },
      connectRemote: { try await RemoteHosts.shared.reachability.ensureConnected($0) })
  }()
  private let lock = NSLock()
  private var entries: [RepositoryLocation: Entry] = [:]
  private var localLocations: [String: RepositoryLocation] = [:]
  /// The repositories the windows' inspectors follow for their terminals (#808, ADR 0081), and how
  /// many holds each has. Apart from `entries`, so a project reload (`replaceLocal`) never drops one
  /// and a release never removes a project's own registration, which is read first.
  private var followed: [RepositoryLocation: (entry: Entry, holders: Int, source: String?)] =
    [:]

  /// Injected remote factories never fall back to local services.
  let remoteReader: @Sendable (RepositoryContext) throws -> VCSProviding
  let remoteWriter: @Sendable (RepositoryContext, VCSProviding) throws -> VCSWriting
  private let connections: HostConnectionManager?
  private let localReader: (@Sendable (RepositoryContext) async throws -> VCSProviding)?
  /// nil in every test router that doesn't opt in (the vast majority, read-focused) — `writer(for:)`
  /// then goes straight to the native `CLIVCSWriter` fallback it always has, unchanged.
  private let localWriter: (@Sendable (RepositoryContext) async throws -> VCSWriting)?
  /// nil in every test router that doesn't opt in: `files(for:)` then serves natively, as it did
  /// before the File service existed.
  private let localFiles: (@Sendable (FileContext) async throws -> FileProviding)?
  /// This Mac's daemon's File service, for saving (#896). nil in a test router that doesn't opt
  /// in: a local save is then refused, since there is no native writer (ADR 0088).
  private let localFileWriter: (@Sendable (FileContext) async throws -> FileWriting)?
  /// This Mac's daemon's File service, for Find in Workroom (#904). nil in a test router that
  /// doesn't opt in: a local search is then refused, since there is no native search.
  private let localFileSearcher: (@Sendable (FileContext) async throws -> FileSearching)?
  /// Brings a remote host's service connection up before a read, write or listing on it: nothing
  /// else connects it for the inspector (#253). nil in tests, whose connections are injected.
  private let connectRemote: (@Sendable (HostID) async throws -> Void)?

  /// Production routers share app-wide host connections. Tests can retain native local providers
  /// or inject an isolated daemon without starting a service against the user's session socket.
  init(
    connections: HostConnectionManager = .shared,
    localReader: (@Sendable (RepositoryContext) async throws -> VCSProviding)? = nil,
    localWriter: (@Sendable (RepositoryContext) async throws -> VCSWriting)? = nil,
    localFiles: (@Sendable (FileContext) async throws -> FileProviding)? = nil,
    localFileWriter: (@Sendable (FileContext) async throws -> FileWriting)? = nil,
    localFileSearcher: (@Sendable (FileContext) async throws -> FileSearching)? = nil,
    connectRemote: (@Sendable (HostID) async throws -> Void)? = nil
  ) {
    self.connections = connections
    self.localReader = localReader
    self.localWriter = localWriter
    self.localFiles = localFiles
    self.localFileWriter = localFileWriter
    self.localFileSearcher = localFileSearcher
    self.connectRemote = connectRemote
    self.remoteReader = { throw RepositoryRoutingError.unavailable($0.location.host) }
    self.remoteWriter = { context, _ in
      throw RepositoryRoutingError.unavailable(context.location.host)
    }
  }

  init(
    remoteReader: @escaping @Sendable (RepositoryContext) throws -> VCSProviding,
    remoteWriter: @escaping @Sendable (RepositoryContext, VCSProviding) throws -> VCSWriting = {
      context, _ in throw RepositoryRoutingError.unavailable(context.location.host)
    }
  ) {
    self.connections = nil
    self.localReader = nil
    self.localWriter = nil
    self.localFiles = nil
    self.localFileWriter = nil
    self.localFileSearcher = nil
    self.connectRemote = nil
    self.remoteReader = remoteReader
    self.remoteWriter = remoteWriter
  }

  static func prepare(_ projects: [Project]) async throws -> [Registration] {
    var registrations: [Registration] = []
    for project in projects {
      // Anything but git — including a stale "jj" from an old config — registers nothing.
      guard project.vcs == "git" else { continue }
      let shared = try await RepositoryLocation.local(project.path)
      // Same reason as a workroom below: git at a root with no usable `.git` discovers an ANCESTOR
      // repository. Its workrooms go too — they would share this root as their project.
      let sharedRoot = URL(fileURLWithPath: shared.path, isDirectory: true)
      guard try await runBlocking({ isGitRepo(at: sharedRoot) }) else { continue }
      registrations.append(
        try Registration(location: shared, sharedLocation: shared, localSourcePath: project.path)
      )
      // A remote workroom's path is a path on its host: registering it here would route it as a
      // local repository. It is registered on its host instead (`RemoteWorkrooms.registrations`).
      for workroom in project.workrooms where !workroom.isRemote {
        let location = try await RepositoryLocation.local(workroom.path)
        // A workroom left from jj has a `.jj` and no `.git`, and git run there would discover an
        // ANCESTOR repository and commit into it. Left unregistered, it routes through
        // `context(for:)`, which refuses it as unsupported; a write needs a registration.
        let root = URL(fileURLWithPath: location.path, isDirectory: true)
        guard try await runBlocking({ isGitRepo(at: root) }) else { continue }
        registrations.append(
          try Registration(
            location: location, sharedLocation: shared, localSourcePath: workroom.path))
      }
    }
    return registrations
  }

  func replaceLocal(_ registrations: [Registration]) {
    let local = registrations.filter { $0.location.host == .local }
    lock.withLock {
      entries = entries.filter { $0.key.host != .local }
      localLocations = [:]
      for registration in local {
        entries[registration.location] = registration.entry
        localLocations[registration.location.path] = registration.location
        if let source = registration.localSourcePath {
          localLocations[source] = registration.location
        }
      }
    }
  }

  /// Replaces every remote registration with `registrations`, the reachable remote workrooms of an
  /// accepted listing (`RemoteWorkrooms.registrations`). `replaceLocal` leaves them be, so neither
  /// replacement clobbers the other's half.
  func replaceRemote(_ registrations: [Registration]) {
    lock.withLock {
      entries = entries.filter { $0.key.host == .local }
      for registration in registrations where registration.location.host != .local {
        entries[registration.location] = registration.entry
      }
    }
  }

  func register(_ registration: Registration) {
    lock.withLock {
      entries[registration.location] = registration.entry
      if registration.location.host == .local {
        localLocations[registration.location.path] = registration.location
        if let source = registration.localSourcePath {
          localLocations[source] = registration.location
        }
      }
    }
  }

  /// Hold a registration for a repository an inspector follows, so its writes route as a
  /// workroom's do (#808). Counted: every hold is balanced by one `releaseFollowed(_:)`, and the
  /// registration lasts until the last. Local only; a project's or workroom's own registration of
  /// the same location stays the one that routes it.
  func holdFollowed(_ registration: Registration) {
    guard registration.location.host == .local else { return }
    lock.withLock {
      followed[
        registration.location, default: (registration.entry, 0, registration.localSourcePath)
      ].holders += 1
    }
  }

  /// Let go of one hold on a followed repository's registration. The last one out removes it; a
  /// location nothing holds is left alone, as is whatever a project registered there.
  func releaseFollowed(_ location: RepositoryLocation) {
    lock.withLock {
      guard let held = followed[location] else { return }
      followed[location] = held.holders > 1 ? (held.entry, held.holders - 1, held.source) : nil
    }
  }

  /// Whether some inspector's followed-repository registration is held at `location`.
  func isHeldFollowed(_ location: RepositoryLocation) -> Bool {
    lock.withLock { followed[location] != nil }
  }

  /// Listing aliases were normalized during preparation. This lookup does no filesystem work.
  func localLocation(for path: String) -> RepositoryLocation? {
    lock.withLock {
      // A followed repository answers to its location's path and to the root it was followed by
      // (git's spelling, which keeps a `/private` the location's drops).
      localLocations[path] ?? followed.first { $0.key.path == path || $0.value.source == path }?.key
    }
  }

  func entry(for location: RepositoryLocation) -> Entry? {
    lock.withLock { entries[location] ?? followed[location]?.entry }
  }

  func context(for location: RepositoryLocation) async throws -> RepositoryContext {
    if let entry = entry(for: location) {
      return try RepositoryContext(location: location, sharedLocation: entry.sharedLocation)
    }
    let root = try location.requireLocalURL()
    guard try await runBlocking({ isGitRepo(at: root) }) else {
      throw VCSError.unsupportedRepo("no .git at \(root.path)")
    }
    return try RepositoryContext(location: location, sharedLocation: nil)
  }

  func reader(for location: RepositoryLocation) async throws -> VCSProviding {
    let context = try await context(for: location)
    if location.host != .local, let connections {
      try await connectRemote?(location.host)
      return try await connections.reader(context: context)
    }
    if location.host == .local, let localReader {
      do {
        return try await localReader(context)
      } catch VCSError.backendVersion(_) {
        // A still-running pre-upgrade daemon (kept alive because it may own terminals) has no VCS
        // service at all — never replaced, so this is not transient. Serve the read natively
        // rather than leaving every local repository unavailable until the user restarts it.
        return try reader(context: context)
      }
    }
    return try reader(context: context)
  }

  private func reader(context: RepositoryContext) throws -> VCSProviding {
    guard context.location.host == .local else { return try remoteReader(context) }
    return BoundLocalReader(context: context, provider: GitProvider())
  }

  /// Listing, raw reads and change notification for `location`'s files.
  ///
  /// Registered or not: an unregistered repository lists and reads exactly as a registered one.
  ///
  /// **A local host never loses its files to its daemon.** A local file is readable without one, so when
  /// the daemon cannot be obtained — missing from the bundle, failed to start, too old for the File
  /// service (`VCSError.backendVersion`; it is kept alive because it may own terminals, so that is not
  /// transient) — the answer is a provider that lists and reads natively (`UnavailableFileProvider`
  /// inside a `LocalFallbackFileProvider`), and when a working daemon fails mid-request at the transport
  /// level, the same idempotent request is re-run natively. See `LocalFallbackFileProvider` for exactly
  /// which failures fall back. Only cancellation propagates.
  ///
  /// A REMOTE host has no native path: its unavailability is an explicit failure, never empty data.
  /// One that isn't connected is connected first; with `connecting` false it fails at once, as
  /// `.hostOffline`, as a save's does (`fileWriter(for:)`).
  func files(
    for location: RepositoryLocation, connecting: Bool = true,
    runner: StatusCommandRunning = StatusCommandRunner()
  ) async throws -> FileProviding {
    let context = FileContext(
      location: location, sharedLocation: entry(for: location)?.sharedLocation)
    guard location.host == .local else {
      guard let connections else { throw RepositoryRoutingError.unavailable(location.host) }
      if connecting {
        try await connectRemote?(location.host)
      } else if await connections.snapshot(for: location.host).status != .connected {
        throw FileSaveFailure.hostOffline
      }
      return try await connections.files(context: context)
    }
    let native = NativeFileProvider(context: context, runner: runner)
    guard let localFiles else { return native }
    let daemon: FileProviding
    do {
      daemon = try await localFiles(context)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      daemon = UnavailableFileProvider(context: context, reason: "\(error)")
    }
    return LocalFallbackFileProvider(primary: daemon, fallback: native)
  }

  /// Saving `location`'s files (#896, ADR 0088): always through the daemon of the host that holds
  /// them, never natively and never through `LocalFallbackFileProvider`, so a save is never sent a
  /// second way after a failure that may already have written.
  ///
  /// A remote host that isn't connected fails at once, as `.hostOffline`, without trying to
  /// connect: the user is told, and nothing saves when it comes back. A daemon from before the
  /// File service's `write` is `FileServiceError.writeUnsupported`.
  func fileWriter(for location: RepositoryLocation) async throws -> FileWriting {
    let context = FileContext(
      location: location, sharedLocation: entry(for: location)?.sharedLocation)
    if location.host == .local {
      guard let localFileWriter else { throw RepositoryRoutingError.unavailable(.local) }
      do {
        return try await localFileWriter(context)
      } catch VCSError.backendVersion(_) {
        throw FileServiceError.writeUnsupported
      }
    }
    guard let connections else { throw RepositoryRoutingError.unavailable(location.host) }
    guard await connections.snapshot(for: location.host).status == .connected else {
      throw FileSaveFailure.hostOffline
    }
    return try await connections.fileWriter(context: context)
  }

  /// The Files tree's operations on `location`'s files (#902): through the same daemon, and with
  /// the same failures, as a save (`fileWriter(for:)`). A daemon from before them is
  /// `FileServiceError.operationsUnsupported`.
  ///
  /// Unlike a save, an operation brings a remote host's connection up first, as the inspector's
  /// other writes do: the user asked for it, and nothing has been sent yet, so a reconnect under
  /// way after a wake or a network change is joined rather than failed (docs/remote-host-states.md).
  func fileOperator(for location: RepositoryLocation) async throws -> FileOperating {
    if location.host != .local { try await connectRemote?(location.host) }
    let writer: FileWriting
    do {
      writer = try await fileWriter(for: location)
    } catch FileServiceError.writeUnsupported {
      throw FileServiceError.operationsUnsupported
    }
    guard let operating = writer as? FileOperating else {
      throw FileServiceError.operationsUnsupported
    }
    return operating
  }

  /// Find in Workroom's search of `location`'s files (#904): through the daemon of the host that
  /// holds them, never natively, as a save is. A remote host's connection is brought up first, as
  /// a Files tree operation's is: the user asked, and nothing has been sent. A daemon from before
  /// `search` is `FileServiceError.searchUnsupported`.
  func fileSearcher(for location: RepositoryLocation) async throws -> FileSearching {
    let context = FileContext(
      location: location, sharedLocation: entry(for: location)?.sharedLocation)
    if location.host == .local {
      guard let localFileSearcher else { throw RepositoryRoutingError.unavailable(.local) }
      do {
        return try await localFileSearcher(context)
      } catch VCSError.backendVersion(_) {
        throw FileServiceError.searchUnsupported
      }
    }
    try await connectRemote?(location.host)
    guard let connections else { throw RepositoryRoutingError.unavailable(location.host) }
    return try await connections.fileSearcher(context: context)
  }

  private func registeredEntry(for location: RepositoryLocation) throws -> Entry {
    guard let entry = entry(for: location) else {
      if location.host == .local { throw RepositoryRoutingError.registrationRequired }
      throw RepositoryRoutingError.unavailable(location.host)
    }
    return entry
  }

  func registeredContext(for location: RepositoryLocation) throws -> RepositoryContext {
    let entry = try registeredEntry(for: location)
    return try RepositoryContext(location: location, sharedLocation: entry.sharedLocation)
  }

  /// GitHub status for a REGISTERED location, bound to the identity it was registered with. The one
  /// way to build a service from a registration: context and identity come from the same captured
  /// entry, so a caller (a PR write, a sweep) cannot end up with one and not the other.
  func registeredGitHub(
    for location: RepositoryLocation,
    resolver: WorkroomStatusResolver = WorkroomStatusResolver()
  ) throws -> RepositoryGitHub {
    try makeGitHub(for: location, entry: registeredEntry(for: location), resolver: resolver)
  }

  private func makeGitHub(
    for location: RepositoryLocation, entry: Entry, resolver: WorkroomStatusResolver
  ) throws -> RepositoryGitHub {
    try RepositoryGitHub(
      context: RepositoryContext(location: location, sharedLocation: entry.sharedLocation),
      resolver: resolver, repository: entry.github)
  }

  /// A registered location goes through `registeredGitHub`; an unregistered LOCAL one is probed, so
  /// it can still be read (status only — a write needs a registration).
  func gitHub(
    for location: RepositoryLocation,
    resolver: WorkroomStatusResolver = WorkroomStatusResolver()
  ) async throws -> RepositoryGitHub {
    // ONE registry read: a registration cleared between two reads must fall through to the probe.
    if let entry = entry(for: location) {
      return try makeGitHub(for: location, entry: entry, resolver: resolver)
    }
    return try RepositoryGitHub(context: await context(for: location), resolver: resolver)
  }

  func writer(for location: RepositoryLocation) async throws -> VCSWriting {
    let context = try registeredContext(for: location)
    _ = try context.requireOwnership()
    if location.host != .local, let connections {
      try await connectRemote?(location.host)
      return try await connections.writer(context: context)
    }
    let reader: VCSProviding
    if location.host == .local, let localReader {
      do {
        reader = try await localReader(context)
      } catch VCSError.backendVersion(_) {
        // See the matching fallback in `reader(for:)`: a pre-upgrade daemon with no VCS service.
        reader = try self.reader(context: context)
      }
    } else {
      reader = try self.reader(context: context)
    }
    guard location.host == .local else { return try remoteWriter(context, reader) }
    // Local writes route through the same daemon connection reads already use — mirroring
    // `reader(for:)` above — and fall back to a native `CLIVCSWriter` only when the daemon predates
    // the write service (`VCSError.backendVersion`, from `DaemonClient.writer`'s capability
    // check). The fallback only ever fires before any write is attempted, never mid-operation:
    // obtaining a writer here does not execute anything.
    if let localWriter {
      do {
        return try await localWriter(context)
      } catch VCSError.backendVersion(_) {}
    }
    let writer = CLIVCSWriter(
      runner: StatusCommandRunner(), makeProvider: { _ in GitProvider() }, gate: .shared)
    return try BoundLocalWriter(context: context, reader: reader, writer: writer)
  }
}
