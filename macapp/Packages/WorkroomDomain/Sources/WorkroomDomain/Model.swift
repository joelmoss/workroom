import Foundation

// The `workroom --json` public API's model (schema_version 1), which the app decodes and the
// packages share. Decoders are lenient: unknown fields are ignored so a newer bundled or
// standalone CLI won't break the app. What only the app can say about these types (a host's kind
// and machine name, a workroom's terminal target and remote note) is in the app's extensions.

public struct Warning: Codable, Hashable, Sendable {
  public let kind: String
  public let message: String
  public let path: String?
  public let vcs: String?

  public init(kind: String, message: String, path: String?, vcs: String?) {
    self.kind = kind
    self.message = message
    self.path = path
    self.vcs = vcs
  }

}

/// What a host this driver made needs to be reached and destroyed again by a driver in a later
/// launch (#253): the `container` part of its host descriptor. The client key and the daemon's
/// socket are the driver's own (`Provisioning`), and the container's name follows from the
/// host's ID.
public struct ContainerHostRecord: Codable, Hashable, Sendable {
  /// Where a container made before #308 was reached over ssh: its loopback address, port and pinned
  /// key. A record with a host key is one of those, which this build refuses (made again rather
  /// than migrated); a container reached through its runtime has none.
  public let address: String?
  public let port: Int?
  /// The user its workroom runs as: the remote user (#308), or a pre-#308 container's ssh user.
  public let user: String
  public let hostKey: String?
  /// The image a workroom an older build derived from a base was run from, which only it uses;
  /// nil for any other host.
  public let image: String?
  /// The Docker context it runs in (`Provisioning.context`). nil, as every record made before
  /// #309 has it, follows the environment and the CLI's current context, as those always did.
  public var context: String? = nil
  /// What it was made from (#308, eng review D7): the devcontainer.json's bytes, hashed
  /// (`sha256:…`), or `image:<reference>` for a container made without one. The Details pane says
  /// when the repository's has moved on, since a change applies to new workrooms only.
  public var configDigest: String? = nil
  /// Where that devcontainer.json was in the repository, when there was one.
  public var configFile: String? = nil
  /// The named volumes made for this container alone, which its delete removes after it: those
  /// whose name carries its `${devcontainerId}`, as docker-in-docker's `/var/lib/docker` (#308).
  public var volumes: [String]? = nil

  /// A container reached through its runtime (#308).
  public init(user: String, image: String?, context: String? = nil, volumes: [String]? = nil) {
    self.init(address: nil, port: nil, user: user, hostKey: nil, image: image, context: context)
    self.volumes = volumes
  }

  public init(
    address: String?, port: Int?, user: String, hostKey: String?, image: String?,
    context: String? = nil
  ) {
    self.address = address
    self.port = port
    self.user = user
    self.hostKey = hostKey
    self.image = image
    self.context = context
  }

  enum CodingKeys: String, CodingKey {
    case address, port, user, image, context, volumes
    case hostKey = "host_key"
    case configDigest = "config_digest"
    case configFile = "config_file"
  }
}

/// A host descriptor from `list --json` (#249), which the app writes with `workroom host set`.
/// On a workroom, present means the workroom lives on another host, and its `path` is a path
/// there. On a project, it records the project's base machine (#252), and the project itself is
/// still on this Mac. The app owns the schema (the `HostDriver` is Swift, OQ21); the CLI reads
/// only presence and `state`. Decoded as leniently as the CLI reads it: any non-null value counts
/// as present, and each field that does not decode is nil, so a malformed descriptor still keeps a
/// remote workroom away from every local action instead of failing the whole listing.
///
/// `driver` and `state` stay strings, as config.json and the CLI carry them (ADR 0014); code reads
/// them through `kind` and `lifecycle` (ADR 0066), never by comparing the strings.
public struct HostDescriptor: Codable, Hashable, Sendable {
  /// Where the host is in its life (`lifecycle`): nil while serving.
  public var state: String? = nil
  /// Which `HostDriver` made the host (`kind`): `container` or `apple-container`
  /// (`ContainerHostDriver`), `boxd` (`BoxdHostDriver`, #356), `exedev` (`ExeDevHostDriver`, #259)
  /// or `ssh` (`SSHHostDriver`, #378). nil on a record from before the field, which is Docker's.
  public var driver: String? = nil
  /// The bundle ID of the build that made the host, whose key and labels it carries: a Dev and a
  /// Nightly app share config but not keys, so each adopts only its own hosts.
  public var provisioner: String? = nil
  /// The host's `HostID.remote` ID.
  public var id: UUID? = nil
  /// A workroom's own ID, chosen before its host exists, so not the host's.
  public var workroomID: UUID? = nil
  /// A workroom's GitHub repository, `owner/name`, and its clone URL, for its PR and CI status
  /// (`RemoteWorkrooms.registrations`). An older build's base recorded the same fields, with the
  /// clone's `path`.
  public var repository: String? = nil
  public var cloneURL: String? = nil
  public var path: String? = nil
  /// How `ContainerHostDriver` finds the host again, including the Docker context it runs in.
  public var container: ContainerHostRecord? = nil
  /// A project's bases when an older build made more than one (#309): one per container runtime
  /// and Docker context, each a whole base descriptor. nil for a project with one base, whose
  /// descriptor is the base itself. Read only to retire them (`BaseRetirement`); it goes once no
  /// build that made bases is in use.
  public var bases: [HostDescriptor]? = nil
  /// `relay` for a local container base or workroom whose git credentials come from the Mac's
  /// relay (#309); nil for a remote provider's host, whose credentials are the provider's.
  public var credentials: String? = nil
  /// A boxd host's org, as `boxd auth` named the active one when it was made; nil is the account's
  /// own (#356).
  public var org: String? = nil
  /// A boxd host's account, `boxd auth`'s `user_id` when it was made (#356). Every personal
  /// account's org is nil, so the org alone can't tell two accounts apart.
  public var account: String? = nil
  /// The user's ssh destination, kept exactly as typed, and the checked remote home.
  public var sshDestination: String? = nil
  public var sshHome: String? = nil
  /// The host options a boxd or exe.dev host was created with (#575), for the Details pane; nil
  /// on a host made before them.
  public var madeWith: ResolvedHostOptions? = nil
  /// How `RailwayHostDriver` reaches a Railway host again (ADR 0071, #629): its sandbox, the
  /// environment and project it is in, and the relay host key pinned when it was made.
  public var railway: RailwayHostRecord? = nil
  /// A remote create paused at its setup script, unapproved, and the app quit or the pane went
  /// before it was answered (#363): the workroom is made, but its setup script has neither run nor
  /// been skipped. nil (an older record) is not pending.
  public var setupPending: Bool? = nil

  /// Whether the setup script is still to be approved and run, or skipped (`setupPending`).
  public var isSetupPending: Bool { setupPending == true }

  /// Whether git's credentials on this host come through the Mac's relay (#309).
  public var isRelayed: Bool { credentials == "relay" }

  public var isDestroyed: Bool { lifecycle == .destroyed }

  /// The kind of host `driver` names, or nil for a driver this build doesn't know and for a record
  /// naming none (which `HostDriverRegistry.deletionKey` alone takes for Docker's).
  public var kind: HostKind? { driver.flatMap(HostKind.init(driver:)) }

  /// `state`, typed. Setting it writes the string, so an unknown state read here is written back
  /// as it was.
  public var lifecycle: HostLifecycle {
    get { HostLifecycle(state: state) }
    set { state = newValue.state }
  }

  enum CodingKeys: String, CodingKey {
    case state, driver, provisioner, id, repository, path, container, bases, credentials, org
    case account
    case workroomID = "workroom_id"
    case cloneURL = "clone_url"
    case sshDestination = "ssh_destination"
    case sshHome = "ssh_home"
    case madeWith = "made_with"
    case railway
    case setupPending = "setup_pending"
  }

  public init(
    state: String? = nil, driver: String? = nil, provisioner: String? = nil, id: UUID? = nil,
    workroomID: UUID? = nil, repository: String? = nil,
    cloneURL: String? = nil, path: String? = nil, container: ContainerHostRecord? = nil,
    bases: [HostDescriptor]? = nil, credentials: String? = nil, org: String? = nil,
    account: String? = nil, sshDestination: String? = nil, sshHome: String? = nil,
    madeWith: ResolvedHostOptions? = nil, railway: RailwayHostRecord? = nil,
    setupPending: Bool? = nil
  ) {
    self.state = state
    self.driver = driver
    self.provisioner = provisioner
    self.id = id
    self.workroomID = workroomID
    self.repository = repository
    self.cloneURL = cloneURL
    self.path = path
    self.container = container
    self.bases = bases
    self.credentials = credentials
    self.org = org
    self.account = account
    self.sshDestination = sshDestination
    self.sshHome = sshHome
    self.madeWith = madeWith
    self.railway = railway
    self.setupPending = setupPending
  }

  public init(from decoder: Decoder) throws {
    let fields = try? decoder.container(keyedBy: CodingKeys.self)
    state = try? fields?.decodeIfPresent(String.self, forKey: .state)
    driver = try? fields?.decodeIfPresent(String.self, forKey: .driver)
    provisioner = try? fields?.decodeIfPresent(String.self, forKey: .provisioner)
    id = try? fields?.decodeIfPresent(UUID.self, forKey: .id)
    workroomID = try? fields?.decodeIfPresent(UUID.self, forKey: .workroomID)
    repository = try? fields?.decodeIfPresent(String.self, forKey: .repository)
    cloneURL = try? fields?.decodeIfPresent(String.self, forKey: .cloneURL)
    path = try? fields?.decodeIfPresent(String.self, forKey: .path)
    container = try? fields?.decodeIfPresent(ContainerHostRecord.self, forKey: .container)
    bases = try? fields?.decodeIfPresent([HostDescriptor].self, forKey: .bases)
    credentials = try? fields?.decodeIfPresent(String.self, forKey: .credentials)
    org = try? fields?.decodeIfPresent(String.self, forKey: .org)
    account = try? fields?.decodeIfPresent(String.self, forKey: .account)
    sshDestination = try? fields?.decodeIfPresent(String.self, forKey: .sshDestination)
    sshHome = try? fields?.decodeIfPresent(String.self, forKey: .sshHome)
    madeWith = try? fields?.decodeIfPresent(ResolvedHostOptions.self, forKey: .madeWith)
    railway = try? fields?.decodeIfPresent(RailwayHostRecord.self, forKey: .railway)
    setupPending = try? fields?.decodeIfPresent(Bool.self, forKey: .setupPending)
  }
}

/// What a Railway host's descriptor records (ADR 0071): the sandbox Railway made, in this Mac's
/// environment of the `Workroom` project, and the workspace that is in. A sandbox has
/// no name or label, so nothing but this record ties it to its workroom.
public struct RailwayHostRecord: Codable, Hashable, Sendable {
  public var projectID: String?
  public var environmentID: String
  public var sandboxID: String
  /// The relay's host key as an older build pinned it on first use, `<type> <base64>`. Kept so
  /// those builds still read the record; ignored now that the relay's key ships in the app
  /// (`RailwayHostDriver.relayHostKey`), the only one any login trusts.
  public var hostKey: String
  /// The workspace the environment is in, which a "no such sandbox" read is confirmed against: a
  /// sign-in that can't see it reads every sandbox in it as missing. Nil in a record an older
  /// build wrote, which the driver resolves from the environment's project once.
  public var workspaceID: String?

  public init(
    projectID: String?, environmentID: String, sandboxID: String, hostKey: String,
    workspaceID: String? = nil
  ) {
    self.projectID = projectID
    self.environmentID = environmentID
    self.sandboxID = sandboxID
    self.hostKey = hostKey
    self.workspaceID = workspaceID
  }

  enum CodingKeys: String, CodingKey {
    case projectID = "project_id"
    case environmentID = "environment_id"
    case sandboxID = "sandbox_id"
    case hostKey = "host_key"
    case workspaceID = "workspace_id"
  }
}

public struct Workroom: Codable, Identifiable, Hashable, Sendable {
  public let name: String
  public let path: String
  public let vcsName: String
  public let warnings: [Warning]
  /// nil for a workroom on this Mac.
  public var host: HostDescriptor? = nil
  /// GUI-only display alias (issue #41). NOT part of the `--json` contract — the CLI never sends
  /// it; it's injected post-decode in `AppStore.apply` from `Defaults[.workroomLabels]`. Absent
  /// from `CodingKeys` (with a default) so the synthesised decoder skips it. Intentionally a
  /// stored property, so synthesised `Equatable`/`Hashable` include it: a label change must make
  /// the value compare unequal for SwiftUI to re-render. Identity stays `id == name` (the
  /// immutable workspace name), so routing/selection/terminal-keying are unaffected, and nothing
  /// keys a dict/set on a whole `Workroom`, so the hash change is harmless.
  public var label: String? = nil

  public var id: String { name }
  public var hasBlockingWarning: Bool { warnings.contains { $0.kind == "DirectoryMissing" } }
  public var isRemote: Bool { host != nil }

  /// The name to show in the UI: the label when one is set, else the real workspace name. The
  /// single place the label-vs-name choice is made; every display site routes through this.
  public var displayName: String { Workroom.normalizedLabel(label) ?? name }

  /// Canonical label normaliser (issue #41): trim surrounding whitespace; treat empty/whitespace-only
  /// as "no label" (nil). The one definition reused by `displayName`, `AppStore.setWorkroomLabel`'s
  /// write boundary, and `WorkroomLabelSheetModel`'s validation — so the "is this blank?" rule can't
  /// drift between them.
  public static func normalizedLabel(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  public init(
    name: String, path: String, vcsName: String, warnings: [Warning], host: HostDescriptor? = nil,
    label: String? = nil
  ) {
    self.name = name
    self.path = path
    self.vcsName = vcsName
    self.warnings = warnings
    self.host = host
    self.label = label
  }

  enum CodingKeys: String, CodingKey {
    case name, path, warnings, host
    case vcsName = "vcs_name"
    // `label` is deliberately omitted — it's a GUI-only field, not part of the CLI JSON contract.
  }
}

public struct Project: Codable, Identifiable, Hashable, Sendable {
  public let path: String
  public let vcs: String
  public let workrooms: [Workroom]
  /// The project's base machine (#252), or nil when it has none. The project is still on this Mac.
  public var host: HostDescriptor? = nil
  /// The branch new workrooms start from, origin's copy first; nil means origin's default branch.
  public var baseBranch: String? = nil
  /// Whether the root has a `.worktreeinclude`, as the CLI's `HasIncludeFile` sees it. Nil from a
  /// `list --warnings=none`, which reads nothing but the config.
  public var hasInclude: Bool? = nil

  public init(
    path: String, vcs: String, workrooms: [Workroom], host: HostDescriptor? = nil,
    baseBranch: String? = nil, hasInclude: Bool? = nil
  ) {
    self.path = path
    self.vcs = vcs
    self.workrooms = workrooms
    self.host = host
    self.baseBranch = baseBranch
    self.hasInclude = hasInclude
  }

  enum CodingKeys: String, CodingKey {
    case path, vcs, workrooms, host
    case baseBranch = "base_branch"
    case hasInclude = "has_include"
  }

  public var id: String { path }
  public var displayName: String { (path as NSString).lastPathComponent }
}

// MARK: - Envelopes

/// Common envelope header present on every response; used to detect error responses
/// before decoding a command-specific payload.
public struct Envelope: Codable, Sendable {
  public let ok: Bool
  public let schemaVersion: Int?
  public let error: CLIErrorBody?
  /// The script a `ScriptNotTrusted` error refused (#363).
  public let script: ScriptTrust?
  /// The work a `LocalWorkLeftOut` error says a create would leave out.
  public let localWork: LocalWork?
  /// The start point a create question (`ScriptNotTrusted`, `LocalWorkLeftOut`) was asked at, for
  /// the answer to pass back as `--start-commit` (ADR 0059).
  public let startCommit: String?

  public init(
    ok: Bool, schemaVersion: Int?, error: CLIErrorBody?, script: ScriptTrust? = nil,
    localWork: LocalWork? = nil, startCommit: String? = nil
  ) {
    self.ok = ok
    self.schemaVersion = schemaVersion
    self.error = error
    self.script = script
    self.localWork = localWork
    self.startCommit = startCommit
  }

  enum CodingKeys: String, CodingKey {
    case ok, error, script
    case schemaVersion = "schema_version"
    case localWork = "local_work"
    case startCommit = "start_commit"
  }
}

/// What a create starting from a remote's copy of the base branch leaves out of the main checkout:
/// commits the local branch has that the remote's copy lacks, and uncommitted changes when the main
/// checkout has that branch out.
public struct LocalWork: Codable, Sendable, Equatable {
  /// The base branch's local name, such as master.
  public let branch: String
  /// The remote whose copy the create starts from, such as origin.
  public let remote: String
  /// How many commits the local branch has that the remote's copy lacks.
  public let ahead: Int
  public let uncommitted: Bool
  /// How many commits the remote's copy has that the local branch lacks: what including the work
  /// leaves out instead.
  public let behind: Int
  /// For a person: "You have 2 commits on master that you haven't pushed yet".
  public let summary: String
  /// Said beside the summary when the local branch is behind: "Your master is also 3 commits behind
  /// origin, so including your work starts from your older copy."; "" when it isn't.
  public let behindNote: String

  public init(
    branch: String, remote: String, ahead: Int, uncommitted: Bool, behind: Int = 0,
    summary: String, behindNote: String = ""
  ) {
    self.branch = branch
    self.remote = remote
    self.ahead = ahead
    self.uncommitted = uncommitted
    self.behind = behind
    self.summary = summary
    self.behindNote = behindNote
  }

  enum CodingKeys: String, CodingKey {
    case branch, remote, ahead, uncommitted, behind, summary
    case behindNote = "behind_note"
  }
}

/// A setup or teardown script as the CLI judged it against this Mac's approvals (#363): its bytes
/// as `text`, where they came from, and whether Workroom may run them.
public struct ScriptTrust: Codable, Sendable, Equatable {
  /// `workroom_setup`, `workroom_teardown`, or `devcontainer` (`devContainerName`).
  public let name: String
  /// The repository path judged (`scripts/workroom_setup`, `.devcontainer/devcontainer.json`); nil
  /// from a CLI before it said.
  public let file: String?
  /// `base` (the base commit), `root`, `workroom` or `stdin`.
  public let origin: String
  public let sha256: String
  /// What to show. JSON can't carry bytes that aren't UTF-8, so for those it differs from `bytes`.
  public let text: String
  /// The exact bytes, which an approval records (base64 in the contract).
  public let bytes: Data?
  /// Approved, or `exempt`.
  public let trusted: Bool
  /// The root's copy, which git ignores, so it needs no approval.
  public let exempt: Bool

  public init(
    name: String, file: String? = nil, origin: String, sha256: String, text: String,
    bytes: Data? = nil, trusted: Bool, exempt: Bool
  ) {
    self.name = name
    self.file = file
    self.origin = origin
    self.sha256 = sha256
    self.text = text
    self.bytes = bytes
    self.trusted = trusted
    self.exempt = exempt
  }

  /// The bytes to approve: exactly those judged, or the text when the CLI sent none.
  public var approvalBytes: Data { bytes ?? Data(text.utf8) }

  /// The name a container workroom's devcontainer.json is approved under (#308, eng review D4).
  public static let devContainerName = "devcontainer"

  /// Whether this is a devcontainer.json rather than a script.
  public var isDevContainer: Bool { name == Self.devContainerName }

  /// The repository path to show.
  public var displayFile: String { file ?? "scripts/\(name)" }
}

/// `trust status`: whether every script a project would run next is approved, and each one.
public struct TrustStatus: Codable, Sendable {
  public let trusted: Bool
  public let scripts: [ScriptTrust]
  /// What a create from the base judged leaves out of the main checkout, when anything.
  public let localWork: LocalWork?
  /// The commit the judged start names (a status with a base): a remote create checks it out, so
  /// what runs there is what was judged (#308).
  public let start: String?

  public init(
    trusted: Bool, scripts: [ScriptTrust], localWork: LocalWork? = nil, start: String? = nil
  ) {
    self.trusted = trusted
    self.scripts = scripts
    self.localWork = localWork
    self.start = start
  }

  enum CodingKeys: String, CodingKey {
    case trusted, scripts, start
    case localWork = "local_work"
  }
}

public struct CLIErrorBody: Codable, Sendable {
  public let kind: String
  public let message: String
  /// What a `SessionsWouldEnd` error says of why (`daemon restart`): nil for every other kind,
  /// and for a `details` this build can't read, which never costs the rest of the envelope.
  public let details: SessionsWouldEnd?

  public init(kind: String, message: String, details: SessionsWouldEnd? = nil) {
    self.kind = kind
    self.message = message
    self.details = details
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    kind = try container.decode(String.self, forKey: .kind)
    message = try container.decode(String.self, forKey: .message)
    details = try? container.decodeIfPresent(SessionsWouldEnd.self, forKey: .details)
  }

  enum CodingKeys: String, CodingKey {
    case kind, message, details
  }
}

/// Why `workroom daemon restart` would end the daemon's terminals rather than keep them, and so
/// asks for `--end-sessions` first: its `SessionsWouldEnd` error's `details`.
public struct SessionsWouldEnd: Codable, Sendable, Equatable {
  /// Why, as the CLI names it. A name this build doesn't know is kept as `other`, never a decode
  /// failure: the refusal still stands.
  public enum Reason: RawRepresentable, Codable, Sendable, Equatable {
    /// `repository_busy`: a repository command is still running, or the daemon is stuck.
    case repositoryBusy
    /// `filesystem_stuck`: a file lookup is stuck on a mount.
    case filesystemStuck
    /// `sessions_busy`: a terminal is being ended or repainted.
    case sessionsBusy
    /// `hand_off_in_progress`: another restart is already under way.
    case handOffInProgress
    /// `predates_hand_off`: the running daemon is too old to hand its terminals over.
    case predatesHandOff
    /// `unresponsive`: the daemon isn't answering.
    case unresponsive
    /// `failed`: the hand-off failed for another reason.
    case failed
    /// A reason this build doesn't know.
    case other(String)

    public init(rawValue: String) {
      self =
        switch rawValue {
        case "repository_busy": .repositoryBusy
        case "filesystem_stuck": .filesystemStuck
        case "sessions_busy": .sessionsBusy
        case "hand_off_in_progress": .handOffInProgress
        case "predates_hand_off": .predatesHandOff
        case "unresponsive": .unresponsive
        case "failed": .failed
        default: .other(rawValue)
        }
    }

    public var rawValue: String {
      switch self {
      case .repositoryBusy: "repository_busy"
      case .filesystemStuck: "filesystem_stuck"
      case .sessionsBusy: "sessions_busy"
      case .handOffInProgress: "hand_off_in_progress"
      case .predatesHandOff: "predates_hand_off"
      case .unresponsive: "unresponsive"
      case .failed: "failed"
      case .other(let name): name
      }
    }

    public init(from decoder: any Decoder) throws {
      self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(rawValue)
    }
  }

  public let reason: Reason
  /// What the daemon said, for the log and a tooltip.
  public let detail: String
  /// The running daemon's process id.
  public let pid: Int?

  public init(reason: Reason, detail: String, pid: Int?) {
    self.reason = reason
    self.detail = detail
    self.pid = pid
  }
}

/// `workroom daemon restart --json`'s answer: what became of the terminals, and the new daemon.
public struct DaemonRestartReport: Decodable, Sendable, Equatable {
  public enum Outcome: String, Decodable, Sendable {
    /// No daemon was answering, so a new one started; no terminal was kept.
    case started
    /// The daemon handed its terminals to a new program: every terminal kept.
    case keptSessions = "kept_sessions"
    /// The daemon was stopped and a new one started: every terminal ended.
    case endedSessions = "ended_sessions"
  }

  public let outcome: Outcome
  public let pid: Int
  public let previousPID: Int?

  public init(outcome: Outcome, pid: Int, previousPID: Int?) {
    self.outcome = outcome
    self.pid = pid
    self.previousPID = previousPID
  }

  enum CodingKeys: String, CodingKey {
    case outcome, pid, data
    case previousPID = "previous_pid"
  }

  /// The CLI flattens a command's payload into its envelope; one under `data` is read too.
  public init(from decoder: any Decoder) throws {
    let top = try decoder.container(keyedBy: CodingKeys.self)
    let container =
      top.contains(.outcome)
      ? top : try top.nestedContainer(keyedBy: CodingKeys.self, forKey: .data)
    outcome = try container.decode(Outcome.self, forKey: .outcome)
    pid = try container.decode(Int.self, forKey: .pid)
    previousPID = try container.decodeIfPresent(Int.self, forKey: .previousPID)
  }
}

/// Errors surfaced from running the bundled `workroom` binary.
public enum WorkroomCLIError: LocalizedError {
  case binaryMissing
  case timedOut
  case decodeFailed(raw: String)
  /// A structured error from the CLI's --json contract.
  case cli(kind: String, message: String)
  /// Non-zero exit without a decodable JSON error envelope.
  case nonzero(code: Int32, stderr: String)
  /// `ScriptNotTrusted`: the CLI refused to run `script`, which this Mac has not approved (#363). A
  /// create's refusal names the start point it was asked at (ADR 0059).
  case scriptNotTrusted(ScriptTrust, message: String, startCommit: String? = nil)
  /// `LocalWorkLeftOut`: `create --start ask` stopped, before making anything, on work the main
  /// checkout has that the create would leave out, at the start point `startCommit`.
  case localWorkLeftOut(LocalWork, message: String, startCommit: String? = nil)
  /// `SessionsWouldEnd` (exit 3): `daemon restart` can't keep the daemon's terminals, for the
  /// reason its details give, and restarts only when asked again with `--end-sessions`.
  case sessionsWouldEnd(SessionsWouldEnd, message: String)

  public var errorDescription: String? {
    switch self {
    case .binaryMissing:
      return "The bundled 'workroom' helper was not found in the app bundle."
    case .timedOut:
      return "The workroom command timed out."
    case .decodeFailed(let raw):
      return "Could not parse the workroom response: \(raw.prefix(200))"
    case .cli(_, let message), .scriptNotTrusted(_, let message, _),
      .localWorkLeftOut(_, let message, _), .sessionsWouldEnd(_, let message):
      return message
    case .nonzero(let code, let stderr):
      return stderr.isEmpty ? "workroom exited with code \(code)." : stderr
    }
  }

  /// The stable machine `error.kind` when available (for UI branching).
  public var kind: String? {
    switch self {
    case .cli(let kind, _): kind
    case .scriptNotTrusted: "ScriptNotTrusted"
    case .localWorkLeftOut: "LocalWorkLeftOut"
    case .sessionsWouldEnd: "SessionsWouldEnd"
    default: nil
    }
  }

  /// The error an error envelope carries, or nil for a success.
  public init?(envelope: Envelope) {
    guard let body = envelope.error else { return nil }
    if body.kind == "SessionsWouldEnd" {
      // Asked again with `--end-sessions` whatever the details say: a reason this build can't
      // read is still a refusal to end terminals unasked.
      self = .sessionsWouldEnd(
        body.details ?? SessionsWouldEnd(reason: .failed, detail: body.message, pid: nil),
        message: body.message)
    } else if body.kind == "ScriptNotTrusted", let script = envelope.script {
      self = .scriptNotTrusted(script, message: body.message, startCommit: envelope.startCommit)
    } else if body.kind == "LocalWorkLeftOut", let work = envelope.localWork {
      self = .localWorkLeftOut(work, message: body.message, startCommit: envelope.startCommit)
    } else {
      self = .cli(kind: body.kind, message: body.message)
    }
  }

  /// The refused script, for a `ScriptNotTrusted` error.
  public static func untrustedScript(_ error: any Error) -> ScriptTrust? {
    if case WorkroomCLIError.scriptNotTrusted(let script, _, _) = error { return script }
    return nil
  }

  /// The work a `LocalWorkLeftOut` error says a create would leave out.
  public static func leftOutWork(_ error: any Error) -> LocalWork? {
    if case WorkroomCLIError.localWorkLeftOut(let work, _, _) = error { return work }
    return nil
  }

  /// The start point a create question was asked at, for its answer to continue from (ADR 0059).
  public static func startCommit(_ error: any Error) -> String? {
    switch error {
    case WorkroomCLIError.scriptNotTrusted(_, _, let commit),
      WorkroomCLIError.localWorkLeftOut(_, _, let commit):
      commit
    default: nil
    }
  }

  /// `StartCommitUnusable`: the start point an answer pinned is no longer where the create starts
  /// (the base branch changed in between), so it starts over as a Try Again.
  public static func isUnusableStartCommit(_ error: any Error) -> Bool {
    (error as? WorkroomCLIError)?.kind == "StartCommitUnusable"
  }
}

/// Where the CLI keeps its config when nothing names another (`WORKROOM_CONFIG`): the one Release
/// and Nightly share. Go's `config.New` owns the layout; `CLIContractTests` holds this copy to it
/// through `list.json`'s `config_path`, which the CLI wrote under the home `/Users/dev`.
public enum CLIConfig {
  public static func defaultPath(home: String) -> String {
    home + "/.config/workroom/config.json"
  }
}

public struct ListResponse: Codable, Sendable {
  public let projects: [Project]
  public let workroomsDir: String?
  public let configPath: String?
  /// The app-wide base branch for projects that name none (`workroom base set --global`).
  public var baseBranch: String? = nil

  public init(
    projects: [Project], workroomsDir: String?, configPath: String?, baseBranch: String? = nil
  ) {
    self.projects = projects
    self.workroomsDir = workroomsDir
    self.configPath = configPath
    self.baseBranch = baseBranch
  }

  enum CodingKeys: String, CodingKey {
    case projects
    case workroomsDir = "workrooms_dir"
    case configPath = "config_path"
    case baseBranch = "base_branch"
  }
}

public struct CreateResponse: Codable, Sendable {
  public let name: String
  public let path: String
  public let vcs: String
  public let project: String
  /// For the user, when the workroom started from a ref that may be out of date because the fetch
  /// before it failed.
  public var warning: String? = nil

  public init(name: String, path: String, vcs: String, project: String, warning: String? = nil) {
    self.name = name
    self.path = path
    self.vcs = vcs
    self.project = project
    self.warning = warning
  }

}

/// `add-project` success payload. `path` is the canonical (symlink-resolved,
/// ~-expanded) project path the CLI registered — the app selects the project by
/// it after a reload. `vcs` is "git".
public struct AddProjectResponse: Codable, Sendable {
  public let path: String
  public let vcs: String

  public init(path: String, vcs: String) {
    self.path = path
    self.vcs = vcs
  }

}

/// `delete-project --from-disk` success payload. The CLI runs teardowns + drops the project
/// from config, then returns the directories (project root first, then workrooms) for the app
/// to move to the Bin — the CLI never deletes them itself (issue #108).
public struct DeleteProjectResponse: Codable, Sendable {
  public let trashPaths: [String]?

  public init(trashPaths: [String]?) {
    self.trashPaths = trashPaths
  }

  enum CodingKeys: String, CodingKey {
    case trashPaths = "trash_paths"
  }
}

/// What the CLI's `include-archive` wrote (#367): the archived paths, their total size, each file it
/// couldn't read, as "path: reason", and the symlinks it matched but never copies.
public struct IncludeArchive: Decodable, Equatable, Sendable {
  public var paths: [String]
  public var bytes: Int64
  public var warnings: [String]
  public var skipped: [String]?

  public init(paths: [String], bytes: Int64, warnings: [String], skipped: [String]? = nil) {
    self.paths = paths
    self.bytes = bytes
    self.warnings = warnings
    self.skipped = skipped
  }
}

/// A streamed event from the CLI's stderr in --json mode (one NDJSON object per line)
/// while the result envelope stays on stdout. `type` discriminates:
///  - "log": a line of setup/teardown output (`text`, `phase`).
///  - "created": the new workroom exists (`name`, `path`) but setup is still running;
///    `setup` reports whether a setup script will run, so the GUI can block on its log.
///  - "step": a create step (`id`) changed `state` (running, done, warning, skipped or failed),
///    with `detail` for the last three (#483).
public struct StreamEvent: Decodable, Sendable {
  public let type: String
  public let phase: String?
  public let text: String?
  public let name: String?
  public let path: String?
  public let setup: Bool?
  /// On "created": the create's fetch warning, which arrives before setup runs.
  public var warning: String? = nil
  /// On "log": the create step the line belongs to, when it belongs to one.
  public var step: String? = nil
  /// On "step": which step, its new state, and why (a warning's text, a skip's reason).
  public var id: String? = nil
  public var state: String? = nil
  public var detail: String? = nil

  public init(
    type: String, phase: String?, text: String?, name: String?, path: String?, setup: Bool?,
    warning: String? = nil, step: String? = nil, id: String? = nil, state: String? = nil,
    detail: String? = nil
  ) {
    self.type = type
    self.phase = phase
    self.text = text
    self.name = name
    self.path = path
    self.setup = setup
    self.warning = warning
    self.step = step
    self.id = id
    self.state = state
    self.detail = detail
  }

}
