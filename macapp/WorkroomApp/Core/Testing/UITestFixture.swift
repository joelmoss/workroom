import AppKit
import DaemonConnection
import Defaults
import DesignSystem
import Foundation
import HostDrivers
import SyntaxHighlighting
import WorkroomDomain
import WorkroomGit
import WorkroomSystem
import WorkroomVCS
import os

// **Debug only, by construction (ADR 0022).** A Release build compiles none of this file, so it
// reads no fixture flag and ships no fixture collaborator: the code outside that reaches in here is
// behind `#if DEBUG` too, or asks `AppServices`, whose `.fixture` is below.
//
// The flags are read from `UserDefaults.standard`, which is the app's *persisted* domain and not just
// the launch-argument domain the tests use. So if a shipped build could read them, a single
// `defaults write <bundle id> WorkroomUITestFixture -bool YES` would latch it into fixture mode
// permanently: fake projects instead of the user's real `~/.config/workroom`, `applyFixtureDefaults`
// overwriting their inspector and diff-mode preferences on every launch, and `.terminateNow` on quit
// skipping the graceful run-command teardown, with no in-app way back out. Several flags
// (`codingAgentStub`, `forceWhatsNew`, `updateAvailableVersion`) are read WITHOUT consulting
// `fixtureFlag`, so gating `fixtureFlag` alone would not be enough; the gate is on every read.
//
// Nothing in the test suite loses anything: both `WorkroomAppTests` and `WorkroomAppUITests` build
// against the Debug configuration (`project.yml`), which is the only one that defines `DEBUG`.
#if DEBUG

  /// UI-testing fixture seam (issue #3 UI tests). When the app is launched with
  /// `-WorkroomUITestFixture 1`, `AppStore` loads this deterministic set of fake projects and
  /// workrooms instead of reading the developer's real `~/.config/workroom`. The XCUITests
  /// (`WorkroomAppUITests`) pass that flag so they're hermetic — they never touch real projects,
  /// never depend on what happens to be configured on the machine, and run the same everywhere.
  ///
  /// The fixture targets point at freshly-created temp directories so their terminals still spawn a
  /// login shell (libghostty needs a valid working directory) — a hermetic one, with Ghostty's
  /// integration and none of the developer's rc files (see `applyHermeticShell`). The surface mounts
  /// and appears in the accessibility tree exactly as it would for a real workroom, which is what the
  /// split-pane tests assert on. The app remains a normal app: a regular user never passes the flag,
  /// so this code is inert in production.
  enum UITestFixture {
    /// The launch-argument / `UserDefaults` key the tests set (highest-priority argument domain).
    static let defaultsKey = "WorkroomUITestFixture"

    /// A fixture-namespaced boolean. `bool(forKey:)` rather than `Defaults` on purpose — it coerces the
    /// STRING an argument-domain value arrives as (`-WorkroomUITestFixture 1` stores `"1"`), which a
    /// typed `Defaults` read would reject. See `applyFixtureDefaults` for the trap that implies. Only
    /// in Debug (see the top of the file).
    private static func flag(_ key: String) -> Bool {
      UserDefaults.standard.bool(forKey: key)
    }

    private static func number(_ key: String) -> Int {
      UserDefaults.standard.integer(forKey: key)
    }

    private static func text(_ key: String) -> String? {
      UserDefaults.standard.string(forKey: key)
    }

    /// `-WorkroomUITestLiveDaemon <dir>`: fixture panes attach through a REAL `workroomd` whose socket
    /// is in `<dir>`, and program status (#358) follows it, so a UI test drives the whole path —
    /// daemon, service, monitor, indicators, alerts — with no daemon, session or config of the
    /// developer's touched. Nil, as normal, keeps fixture panes plain shells and the monitor off.
    static var liveDaemonDirectory: String? {
      guard let directory = text("WorkroomUITestLiveDaemon"), !directory.isEmpty else { return nil }
      return directory
    }

    /// Once the app is gone, end its scratch daemon (`liveDaemonDirectory`), every process still
    /// naming that directory (a run session's supervisor), and the directory. Nothing else can:
    /// `XCUIApplication.terminate()` skips the app's quit path, the runner cannot spawn a process,
    /// and a parked run session keeps the daemon from idling out (#533). Only a `/tmp/wr-` path, the
    /// shape `useScratchDaemon()` passes, so a flag naming some other directory is left alone.
    static func endLiveDaemonWhenTheAppExits() {
      guard let directory = liveDaemonDirectory, directory.hasPrefix("/tmp/wr-") else { return }
      let watcher = Process()
      watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
      // The directory comes in by environment, so `pkill -f` never matches this script's own argv.
      watcher.arguments = [
        "-c",
        "while kill -0 $PPID 2>/dev/null; do sleep 0.5; done; pkill -f \"$DIR\"; sleep 1; "
          + "pkill -9 -f \"$DIR\"; rm -rf \"$DIR\"",
      ]
      watcher.environment = ["DIR": directory]
      watcher.standardInput = FileHandle.nullDevice
      watcher.standardOutput = FileHandle.nullDevice
      watcher.standardError = FileHandle.nullDevice
      try? watcher.run()
    }

    /// The raw fixture launch flag (`-WorkroomUITestFixture 1`), one of the three signals
    /// `AppEnvironment.current` reads; everything else asks `AppEnvironment.current.isFixture`. Always
    /// `false` in a release build.
    static var fixtureFlag: Bool {
      flag(defaultsKey)
    }

    /// `-WorkroomUITestChangeOnDisk 1` (#897): the first edit to the seeded `Gemfile`'s buffer
    /// makes "another program" change the file on disk, as an agent would, so the changed-on-disk
    /// banner shows. The test runner can't write the fixture's files itself.
    static var changesFileOnDisk: Bool { fixtureFlag && flag("WorkroomUITestChangeOnDisk") }

    /// `-WorkroomUITestDeleteOnDisk 1` (#897): the same, but the first edit deletes the file, so
    /// the deleted-on-disk banner shows.
    static var deletesFileOnDisk: Bool { fixtureFlag && flag("WorkroomUITestDeleteOnDisk") }

    /// The text the fixture's other program writes to the seeded file.
    static let changedOnDiskContent = "# UITEST_CHANGED_ON_DISK\n" + seededFileContent

    /// Under the fixture, the Files tree's Move to Bin (#902) moves the item into
    /// `fixtureBinURL`, never the Mac's Trash: a UI test never fills the real one, and can look
    /// for what it moved there.
    @MainActor static func configureFileTreeOperations(
      _ environment: inout FileTreeOperations.Environment
    ) {
      guard fixtureFlag else { return }
      environment.trasher = FixtureTrasher()
    }

    /// Where the fixture's Move to Bin puts things (`configureFileTreeOperations`).
    static var fixtureBinURL: URL {
      hermeticRoot.appendingPathComponent("workroom-tests-bin", isDirectory: true)
    }

    private struct FixtureTrasher: Trashing {
      func trash(_ url: URL) throws {
        let bin = UITestFixture.fixtureBinURL.appendingPathComponent(
          UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
          at: url, to: bin.appendingPathComponent(url.lastPathComponent))
      }
    }

    /// Called as a buffer gets unsaved changes: under `changesFileOnDisk` or `deletesFileOnDisk`,
    /// changes or deletes the seeded file on disk once, a moment later.
    @MainActor static func bufferDirtied(_ key: FileDocuments.Key) {
      let change = changesFileOnDisk
      guard change || deletesFileOnDisk, key.path == seededFileName, !changedOnDisk else { return }
      changedOnDisk = true
      let url = URL(fileURLWithPath: key.directory).appendingPathComponent(key.path)
      Task.detached {
        try? await Task.sleep(for: .milliseconds(300))
        if change {
          try? changedOnDiskContent.write(to: url, atomically: true, encoding: .utf8)
        } else {
          try? FileManager.default.removeItem(at: url)
        }
      }
    }
    @MainActor private static var changedOnDisk = false

    /// `-WorkroomUITestRailway signedOut|signedIn|gone` (#627, #629): Railway's account is
    /// `RailwayStub`, with the refresh token in memory (kept from before for `signedIn` and
    /// `gone`), so the setup sheet signs in, lists workspaces and signs out with no Railway,
    /// browser or Keychain. Its workspaces: Personal (Hobby), Acme (Pro), Side projects (Free)
    /// and New team (on a Trial). Personal holds one project, `my-app`, and no `Workroom` one; the
    /// setup's Use This Project makes them in the stub. `gone` is signed in, with the fixture's
    /// Railway workroom's host gone (`railwayWorkroom`). Nil otherwise.
    static var railwayAccount: RailwayAccount? {
      guard fixtureFlag, let scenario = text("WorkroomUITestRailway") else { return nil }
      let stub = RailwayStub(workspaces: [
        RailwayWorkspace(id: "ws-personal", name: "Personal", plan: .hobby),
        RailwayWorkspace(id: "ws-acme", name: "Acme", plan: .pro),
        RailwayWorkspace(id: "ws-side", name: "Side projects", plan: .free),
        RailwayWorkspace(id: "ws-new", name: "New team", plan: .hobby),
      ])
      stub.trialing = ["ws-new": true]
      stub.projects = ["ws-personal": [RailwayProject(id: "prj-app", name: "my-app")]]
      let kept = scenario == "signedIn" || scenario == "gone" ? RailwayStub.refreshToken : nil
      if railwayLostCreate { seedRailwayLostCreate(in: stub) }
      return stub.account(store: RailwayStub.MemoryStore(kept))
    }

    /// `-WorkroomUITestRailwayLostCreate 1` (review 5 of #623): this test process's Railway
    /// ledger holds a create from two hours ago in `env-uitest` (Personal) whose reply was lost,
    /// and Railway lists two sandboxes there: `railwayLostCandidate`, made just after it, which no
    /// record names, and the fixture workroom's own `sbx-uitest`, which its record does.
    static var railwayLostCreate: Bool {
      fixtureFlag && flag("WorkroomUITestRailwayLostCreate")
    }

    static let railwayLostCandidate = "sbx-lost-uitest"

    private static func seedRailwayLostCreate(in stub: RailwayStub) {
      let started = Date().addingTimeInterval(-2 * 3600)
      let iso = ISO8601DateFormatter()
      stub.sandboxes = [
        [
          "id": railwayLostCandidate, "status": "RUNNING", "environmentId": "env-uitest",
          "createdAt": iso.string(from: started.addingTimeInterval(5)),
        ],
        [
          "id": "sbx-uitest", "status": "RUNNING", "environmentId": "env-uitest",
          "createdAt": iso.string(from: started.addingTimeInterval(3)),
        ],
      ]
      let entry = RailwayCreateLedger.Entry(
        started: started, environmentID: "env-uitest", workspaceID: "ws-personal",
        projectID: "prj-app")
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      let ledger = RailwayCreateLedger(directory: RailwayAccount.directory)
      try? FileManager.default.createDirectory(
        at: ledger.directory, withIntermediateDirectories: true)
      try? encoder.encode([entry]).write(
        to: ledger.directory.appendingPathComponent("create-ledger.json"))
    }

    /// `-WorkroomUITestRailwayWorkroom 1` (#629): the project also lists `railwayWorkroomName`, a
    /// workroom on a Railway sandbox. Its relay is a name that never resolves (`railwayRelay`), and
    /// Railway is `RailwayStub`, so nothing reaches Railway.
    static var railwayWorkroom: Bool {
      fixtureFlag && flag("WorkroomUITestRailwayWorkroom")
    }

    static let railwayWorkroomName = "uitest-railway"
    /// Its host's id.
    static let railwayWorkroomHostID = UUID(uuidString: "6A1D0E3C-5B2F-4C7E-9D10-29A7F0C4B6E1")!
    /// The relay a fixture launch's Railway driver logs in through: `.invalid` never resolves.
    static let railwayRelay = "relay.railway.invalid"
    /// The gh token a test process's Railway driver carries to its hosts: a fake, so no test reads
    /// this Mac's own (ADR 0072).
    static let railwayGitHubToken = "gho_FAKE_uitest_fixture"

    /// `-WorkroomUITestRailwayNeededWorkspace <id>`: the workspace of the `Workroom` project the
    /// fixture's Railway setup checks the sign-in reaches (#627).
    static var railwayNeededWorkspace: String? {
      guard fixtureFlag else { return nil }
      return text("WorkroomUITestRailwayNeededWorkspace")
    }

    /// Where a session-restore UI test wants its `session.json` (`-WorkroomUITestSessionFile <path>`).
    ///
    /// **In fixture mode the session store is a no-op unless this is set** (see
    /// `SavedLayoutStore.forCurrentEnvironment`). That default-off posture is not optional: the app's
    /// session file is scoped by bundle id, so without it the 30-odd existing UI tests would each write
    /// over the DEVELOPER's own `Workroom Dev` session — and the fixture's temp-directory workrooms
    /// would then be restored into a real launch.
    static var sessionFilePath: String? {
      guard fixtureFlag else { return nil }
      return text("WorkroomUITestSessionFile")
    }

    /// Where a fixture launch keeps its backups of dirty buffers (#899): a folder of this process's
    /// own under the temporary folder, never the app's Application Support, which is scoped by
    /// bundle id and so shared with the developer's own `Workroom Dev`.
    static var backupsFolder: URL? {
      guard fixtureFlag else { return nil }
      return FileManager.default.temporaryDirectory.appendingPathComponent(
        "workroom-backups-ui-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    /// `-WorkroomUITestSeedBackup 1` (#899): the launch finds a backup of the seeded file, as a
    /// relaunch after a crash would, holding `backedUpContent`.
    static var seedsBackup: Bool { fixtureFlag && flag("WorkroomUITestSeedBackup") }

    /// Under `seedsBackup`, writes the seeded file's backup, as an earlier run would have left it:
    /// at launch, before the buffers look for backups. The file it is of is the fixture
    /// workroom's `Gemfile`, at the path `projects()` gives it.
    static func seedBackupIfAsked() {
      guard seedsBackup, let folder = backupsFolder else { return }
      let workroom = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("workroom-uitest/workrooms", isDirectory: true)
        .appendingPathComponent(workroomName, isDirectory: true)
      let store = FileBackupStore(folder: folder)
      store.write(
        FileBackup(
          key: .init(directory: workroom.path, path: seededFileName, location: nil),
          text: backedUpContent,
          baseSHA256: FileContents.sha256(of: Data(seededFileContent.utf8)),
          byteOrderMark: false, mode: 0o644, deleted: false))
      _ = store.flush()
    }

    /// The text of the seeded file's seeded backup.
    static let backedUpContent = "# UITEST_BACKED_UP\n" + seededFileContent

    /// Where a theme UI test wants the generated libghostty config written
    /// (`-WorkroomUITestGhosttyConfigFile <path>`), so the runner reads the file this launch wrote.
    ///
    /// The runner cannot work the path out for itself: it is sandboxed, so its own Application
    /// Support is a container the app never writes to, and a fixture launch without this argument
    /// keeps its config in a per-process temp file (see
    /// `GhosttyApp.themeConfigURLForCurrentEnvironment`).
    static var ghosttyConfigFilePath: String? {
      guard fixtureFlag else { return nil }
      return text("WorkroomUITestGhosttyConfigFile")
    }

    /// The home folder a fixture launch installs the Workroom skill into (#697), never the user's:
    /// `-WorkroomUITestWorkroomSkillHome <dir>` when it names a folder under `/tmp` or the temporary
    /// folder, which a UI test passes so it can look inside; else one of this process's own there.
    /// It gets a `.claude` and a `.codex` of its own, as a machine with both agents has, since the
    /// skill is installed only where an agent's folder is.
    static var workroomSkillHome: URL {
      let fileManager = FileManager.default
      let temporary = fileManager.temporaryDirectory.standardizedFileURL.path
      let home =
        text("WorkroomUITestWorkroomSkillHome")
        .map { URL(fileURLWithPath: $0).standardizedFileURL }
        .flatMap { given -> URL? in
          let path = given.path
          let throwaway =
            path != NSHomeDirectory()
            && ["/tmp/", "/private/tmp/", temporary + "/"].contains { path.hasPrefix($0) }
          return throwaway ? given : nil
        }
        ?? fileManager.temporaryDirectory.appendingPathComponent(
          "workroom-skill-ui-\(ProcessInfo.processInfo.processIdentifier)",
          isDirectory: true)
      for agent in [".claude", ".codex"] {
        try? fileManager.createDirectory(
          at: home.appendingPathComponent(agent, isDirectory: true),
          withIntermediateDirectories: true)
      }
      return home
    }

    /// `-WorkroomUITestSearchNeedle <text>`: the needle a find bar adopts when it opens empty, so the
    /// engine-bump smoke test (`EngineBumpSmokeUITests`) can drive a real search. XCUITest cannot
    /// type into the bar's field (TODOS.md, "Finish the action-dispatch UI coverage"), and this
    /// still sends the needle to the engine through the same `onChange` the field uses.
    static var searchNeedle: String? {
      guard fixtureFlag, let needle = text("WorkroomUITestSearchNeedle"), !needle.isEmpty else {
        return nil
      }
      return needle
    }

    /// An explicit fixture window frame, in `NSStringFromRect` format, for geometry-sensitive tests:
    /// `-WorkroomUITestWindowFrame "{{80, 80}, {1650, 780}}"`.
    /// Fixture sizing bypasses saved sessions and `window.mainFrame`; absent or invalid input keeps
    /// the usual deterministic size. Only active Debug fixtures may override it.
    static var windowFrame: NSRect? {
      guard fixtureFlag else { return nil }
      // UserDefaults tries to parse a leading `{` as a property-list dictionary and drops
      // NSStringFromRect strings. Read this argument verbatim before the defaults fallback.
      let arguments = ProcessInfo.processInfo.arguments
      let index = arguments.firstIndex(of: "-WorkroomUITestWindowFrame")
      let argument = index.flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
      guard let value = argument ?? text("WorkroomUITestWindowFrame") else { return nil }
      let frame = NSRectFromString(value)
      guard frame.origin.x.isFinite, frame.origin.y.isFinite,
        frame.width.isFinite, frame.height.isFinite,
        frame.width > 200, frame.height > 200
      else { return nil }
      return frame
    }

    /// Relative heights of the inspector's stacked sections, in `InspectorSectionKind` order (changes,
    /// files, pull request, history): `-WorkroomUITestInspectorWeights "6,1,1,1"`. Unset (or not four
    /// positive numbers) keeps the equal-height default.
    ///
    /// Equal thirds is the right default for most tests and the wrong one for any test that needs to
    /// click a row past the fifth: the Changes list is an `NSScrollView` inside its section, its rows'
    /// accessibility frames are NOT clipped to it, and XCUITest clicks the frame's centre — so a row
    /// scrolled out of view is "found", "hittable-looking", and clicked on whatever section is drawn
    /// over that point instead. That is why `DiffViewerUITests` clicked `config/routes.rb` (the sixth
    /// row) and silently hit the History pane.
    static var inspectorWeights: [Double]? {
      guard let value = text("WorkroomUITestInspectorWeights") else { return nil }
      let weights = value.split(separator: ",").compactMap {
        Double($0.trimmingCharacters(in: .whitespaces))
      }
      guard weights.count == InspectorSectionKind.allCases.count, weights.allSatisfy({ $0 > 0 })
      else { return nil }
      return weights
    }

    /// When set (`-WorkroomUITestNoProjects 1`), the fixture loads an EMPTY project list — the
    /// fresh-install / nothing-configured state. Used by `NewWorkroomDialogUITests` to assert File ▸
    /// New Workroom is disabled when there's nothing to pick (issue #81 D3).
    static var noProjects: Bool {
      flag("WorkroomUITestNoProjects")
    }

    /// The VCS toolbar's remote state (`-WorkroomUITestSyncState <name>`), one of:
    /// `clean`, `ahead`, `behind`, `diverged`, `noCounterpart`, `noRemote`, `neverFetched`.
    ///
    /// Absent ⇒ the toolbar shows "No repository", because the fixture's paths aren't real repos and a
    /// live read would resolve to `.absent`. Seeding it is what lets the states be asserted at all.
    static var syncState: String? {
      text("WorkroomUITestSyncState")
    }

    /// When set (`-WorkroomUITestSyncFailure 1`), the seeded remote state reports a failed push, so the
    /// error tier can be asserted.
    static var syncFailure: Bool {
      flag("WorkroomUITestSyncFailure")
    }

    /// When set (`-WorkroomUITestSlowVCS 1`), `FixtureVCSWriter` holds every git action for 2.5s so a
    /// test can observe its in-flight state ("Pushing…"). Off by default, so every other test's git
    /// actions answer at once instead of each paying the hold.
    static var slowVCSActions: Bool {
      flag("WorkroomUITestSlowVCS")
    }

    /// The `gh` availability state to seed (`-WorkroomUITestGHStatus notInstalled|notAuthenticated|tooOld`).
    ///
    /// Needed because `refreshGitHubCLI` returns immediately in fixture mode — it must, since the
    /// fixture's paths aren't real repos and a live `gh auth status` would answer about the developer's
    /// own machine. So nothing could drive the Pull Request panel's warning states, and none of that
    /// copy had any UI coverage at all. Absent ⇒ leave the optimistic `.available` default, i.e. no
    /// warning, which is what every existing fixture test expects.
    static var ghStatus: GitHubCLIStatus? {
      switch text("WorkroomUITestGHStatus") {
      case "notInstalled": return .notInstalled
      case "notAuthenticated": return .notAuthenticated
      case "tooOld": return .tooOld
      case "available": return .available
      default: return nil
      }
    }

    /// When set (`-WorkroomUITestSyncReadFailure 1`), the remote READ fails rather than an action — the
    /// distinct case that used to render "No repository" for a perfectly good repo. Separate from
    /// `syncFailure` because the two tiers are different: that one retries the action, this one re-reads.
    static var syncReadFailure: Bool {
      flag("WorkroomUITestSyncReadFailure")
    }

    /// A seeded `VCSRemoteState` for `syncState`, or nil.
    ///
    /// `lastFetch` is pinned to exactly nine minutes before now so the subtitle reads "Fetched 9
    /// minutes ago" deterministically — the string from the reference design, and one a UI test can match
    /// without a clock seam.
    static var remoteState: VCSRemoteState? {
      guard let name = syncState else { return nil }
      let nineMinutesAgo = Date().addingTimeInterval(-540)
      let branch = VCSRef(name: "feature/login", kind: .branch)
      func tracking(_ ahead: Int?, _ behind: Int?, gone: Bool = false) -> VCSTracking {
        VCSTracking(comparedTo: "origin/feature/login", ahead: ahead, behind: behind, gone: gone)
      }
      switch name {
      case "noRemote":
        return VCSRemoteState(
          current: branch, tracking: nil, remotes: [], primaryRemote: nil,
          lastFetch: .never, resolvedAt: Date())
      case "neverFetched":
        return VCSRemoteState(
          current: branch, tracking: tracking(0, 0), remotes: ["origin"], primaryRemote: "origin",
          lastFetch: .never, resolvedAt: Date())
      case "noCounterpart":
        return VCSRemoteState(
          current: branch, tracking: tracking(nil, nil, gone: true), remotes: ["origin"],
          primaryRemote: "origin", lastFetch: .at(nineMinutesAgo), resolvedAt: Date())
      case "ahead":
        return VCSRemoteState(
          current: branch, tracking: tracking(5, 0), remotes: ["origin"], primaryRemote: "origin",
          lastFetch: .at(nineMinutesAgo), resolvedAt: Date())
      case "behind":
        return VCSRemoteState(
          current: branch, tracking: tracking(0, 3), remotes: ["origin"], primaryRemote: "origin",
          lastFetch: .at(nineMinutesAgo), resolvedAt: Date())
      case "diverged":
        return VCSRemoteState(
          current: branch, tracking: tracking(2, 4), remotes: ["origin"], primaryRemote: "origin",
          lastFetch: .at(nineMinutesAgo), resolvedAt: Date())
      default:  // "clean"
        return VCSRemoteState(
          current: branch, tracking: tracking(0, 0), remotes: ["origin"], primaryRemote: "origin",
          lastFetch: .at(nineMinutesAgo), resolvedAt: Date())
      }
    }

    /// When set (`-WorkroomUITestManyChanges 1`), the fixture workroom reports a long changed-file
    /// list so the Changes section overflows and fills the inspector — the scenario in which the
    /// inspector's section-disclosure animation misbehaves (the header title swims relative to its
    /// bar). Used by `InspectorAnimationUITests`.
    static var manyChanges: Bool {
      flag("WorkroomUITestManyChanges")
    }

    /// When set (`-WorkroomUITestHugeChangeSet 1`), the fixture reports MORE changed files than the
    /// commit dialog draws (`CommitSheet.renderCap`), so a test can prove the cap limits what is drawn
    /// and never what is committed — the failure mode a render cap invites is a list that quietly
    /// disagrees with the commit it is about to make. Deliberately separate from `manyChanges`, whose
    /// 27 rows several other tests depend on exactly.
    static var hugeChangeSet: Bool {
      flag("WorkroomUITestHugeChangeSet")
    }

    /// When set (`-WorkroomUITestManyCommits <n>`), the fixture's History page reports `n` synthetic
    /// commits instead of the default five, so a test can prove the pane realizes only the rows on screen
    /// and stays responsive at scale — the shape of the WORKROOM-2B App Hang. Clamped: 0 disables it
    /// (the default five-commit page every other History test depends on), and the ceiling keeps a typo'd
    /// launch argument from generating a million rows.
    static var manyCommits: Int {
      min(max(number("WorkroomUITestManyCommits"), 0), 2000)
    }

    /// The commit the dialog names as what "Amend last commit" would rewrite.
    ///
    /// Seeded rather than read, because the fixture's paths are not real repos — a live `git log` there
    /// fails, and the dialog would then show nothing at all, which is exactly the state the test exists
    /// to rule out. Shaped like the real read (`%h %s`).
    static let amendTargetLabel = "a1b2c3d Add the session controller"

    /// When set (`-WorkroomUITestRunCommand "<cmd>"`), the fixture seeds this as the workroom's run
    /// command instead of the default probe — so the run-status XCUITests (issue #79) can drive a
    /// deterministic failure (`exit 7`), success (`exit 0`), or long-running (`sleep 30`) command and
    /// assert the run icon / Ctrl-C behaviour end-to-end against a real libghostty surface.
    static var runCommand: String? {
      let cmd = text("WorkroomUITestRunCommand")
      return (cmd?.isEmpty == false) ? cmd : nil
    }

    /// When set (`-WorkroomUITestNoRunCommand 1`), the fixture skips seeding ANY run command — the
    /// default probe command is otherwise always seeded (`AppStore.loadFixture`), so tests exercising
    /// the "no run command configured" state (issue #127) need this to opt out (found by review: the
    /// no-command XCUITest would otherwise always see a command configured and never see the state it
    /// means to test).
    static var noRunCommand: Bool {
      flag("WorkroomUITestNoRunCommand")
    }

    /// When set (`-WorkroomUITestTwoTabs 1`), the fixture seeds a SECOND workroom and the app opens a
    /// terminal for both on launch, so the workroom tab bar (issue #23) shows two chips — the scenario
    /// the drag-to-reorder / window-drag XCUITest (`WindowDragUITests`) needs. Default (unset) keeps the
    /// single-workroom fixture the other tests rely on.
    static var twoTabs: Bool {
      flag("WorkroomUITestTwoTabs")
    }

    /// When set (`-WorkroomUITestStandaloneTerminals <n>`), the fixture seeds `n` standalone
    /// terminals (#655), each with its row and its terminal, under `standaloneTerminalIDs`, so a UI
    /// test can find their rows and title-bar tabs by id. Clamped to 0...4.
    static var standaloneTerminals: Int {
      max(0, min(number("WorkroomUITestStandaloneTerminals"), 4))
    }

    /// The fixed ids of the seeded standalone terminals, in their rows' order.
    static let standaloneTerminalIDs = (1...4).map {
      UUID(uuidString: "00000000-0000-0000-0000-00000000065\($0)")!
    }

    /// When set (`-WorkroomUITestTerminalGroup`), the fixture seeds one named terminal group, "Ops"
    /// (#658), under `terminalGroupID`, with two terminals, so a UI test can find its row, its
    /// terminals' rows and its title-bar tab by id.
    static var terminalGroup: Bool {
      flag("WorkroomUITestTerminalGroup")
    }

    /// The fixed id of the seeded terminal group.
    static let terminalGroupID = UUID(uuidString: "00000000-0000-0000-0000-000000000658")!

    /// When set (`-WorkroomUITestSecondTerminalGroup`), the fixture also seeds a second named
    /// terminal group, "Dev" (#652), under `secondTerminalGroupID`, with one terminal, below
    /// "Ops" when that is seeded too, so a UI test can drag a terminal from one group to another.
    static var secondTerminalGroup: Bool {
      flag("WorkroomUITestSecondTerminalGroup")
    }

    /// The fixed id of the second seeded terminal group.
    static let secondTerminalGroupID = UUID(uuidString: "00000000-0000-0000-0000-000000006520")!

    /// When set (`-WorkroomUITestTerminalTabs <n>`), the fixture opens `n` terminal tabs in the
    /// auto-selected workroom instead of one, so the **terminal** tab strip overflows on launch — the
    /// scenario the pinned-"+" XCUITests need (issue #129) without a dozen flaky ⌘T round-trips. Clamped
    /// to 1...16 so a typo can't spawn an unbounded number of shells. Unset keeps the single-tab fixture.
    ///
    /// `integer(forKey:)` coerces the argument domain's string, the same coercion the `bool(forKey:)`
    /// flags above rely on (see `applyFixtureDefaults` for why arguments arrive as strings).
    static var terminalTabs: Int {
      let n = number("WorkroomUITestTerminalTabs")
      return n <= 0 ? 1 : min(n, 16)
    }

    /// When set (`-WorkroomUITestProgramStatus 1`), the fixture workroom opens four terminals with
    /// program status seeded (#358) and the first one focused: Terminal 1 working, Terminal 2 waiting
    /// for permission ("Apply?"), Terminal 3 waiting for an answer on a host whose link is down, and
    /// Terminal 4 stopped on an error. No daemon is involved: the records go straight into the monitor.
    static var programStatus: Bool {
      flag("WorkroomUITestProgramStatus")
    }

    /// The stale pane's host: a remote id no real host has.
    static let staleProgramStatusHost = HostID.remote(
      UUID(uuidString: "00000000-0000-0000-0000-000000000358")!)

    @MainActor
    static func seedProgramStatus(in terminals: TerminalPanes, target: TerminalTarget) {
      while terminals.tabs(for: target).count < 4 { _ = terminals.addTab(for: target) }
      let tabs = terminals.tabs(for: target)
      func seed(
        _ index: Int, host: HostID = .local, stale: Bool = false, _ record: ProgramStatusRecord
      ) {
        terminals.seedProgramStatusForFixture(
          tab: tabs[index].id, target: target.id, host: host, records: [record], stale: stale)
      }
      seed(0, ProgramStatusRecord(id: "", state: .working))
      seed(
        1,
        ProgramStatusRecord(
          id: "", state: .blocked, kind: .permission, message: "Apply?", episode: 1))
      seed(
        2, host: staleProgramStatusHost, stale: true,
        ProgramStatusRecord(
          id: "", state: .blocked, kind: .question, message: "Red or blue?", episode: 1))
      seed(3, ProgramStatusRecord(id: "", state: .error, message: "Build failed"))
      terminals.select(tabs[0].id, for: target)
    }

    /// `-WorkroomUITestResume started|failed|declined` (#825): the fixture workroom's first
    /// terminal resumes Claude Code as a restored pane whose session was gone does, and its daemon
    /// says the program started (the pane says "Resumed Claude Code"), or, for `failed`, then that
    /// it exited with an error at once ("Couldn't resume Claude Code"), or, for `declined`, that it
    /// declined the resume (the pane says it got a new terminal). No daemon is involved: the
    /// status goes straight into the monitor.
    static var resume: ProgramStatusBinding.FixtureResume? {
      switch text("WorkroomUITestResume") {
      case "started": .started
      case "failed": .failed
      case "declined": .declined
      default: nil
      }
    }

    @MainActor
    static func seedResume(in terminals: TerminalPanes, target: TerminalTarget) {
      guard let resume, let tab = terminals.tabs(for: target).first else { return }
      terminals.seedResumeForFixture(
        tab: tab.id, target: target.id, program: "Claude Code", outcome: resume)
    }

    /// When set (`-WorkroomUITestTypingMarker 1`, #696), the fixture workroom opens two terminals with
    /// Claude in the second, which types into the first once a second for the whole launch, the
    /// first focused: its typing marker shows "Claude · tab 2" with no daemon, for as long as a
    /// screenshot needs (`seedTypingMarker`). The live path, a real send through a scratch daemon
    /// that the marker outlasts by 3 s, is `PaneTypingMarkerUITests`' first test.
    static var typingMarker: Bool {
      flag("WorkroomUITestTypingMarker")
    }

    /// With `typingMarker` and `-WorkroomUITestTwoTabs 1`: Claude types from the first workroom's
    /// terminal into the second's, which is shown, so the marker names the sender's workroom
    /// ("Claude · tab 1 in …"); with `-WorkroomUITestLongWorkroomName 1` too, a name long enough
    /// that the marker must truncate it.
    static var typingMarkerElsewhere: Bool {
      flag("WorkroomUITestTypingMarkerElsewhere")
    }

    /// Claude in `sender`'s last terminal types into `receiver`'s first once a second, for the
    /// whole launch; the two are one target's first two terminals when they are the same.
    @MainActor
    static func seedTypingMarker(
      in terminals: TerminalPanes, receiver: TerminalTarget, sender: TerminalTarget
    ) {
      let least = receiver.id == sender.id ? 2 : 1
      while terminals.tabs(for: receiver).count < least { _ = terminals.addTab(for: receiver) }
      if terminals.tabs(for: sender).isEmpty { _ = terminals.addTab(for: sender) }
      let receiving = terminals.tabs(for: receiver)[0]
      let sending = terminals.tabs(for: sender).last ?? receiving
      // Sessions first, as a real pane has its session before Claude starts in it: a new session
      // clears the tab's foreground (`TerminalState.sessionID`), agent included.
      let receiverSession = terminals.assignFixtureSession(tab: receiving.id, target: receiver.id)
      let senderSession = terminals.assignFixtureSession(tab: sending.id, target: sender.id)
      // The title Claude Code's shell integration sets, which latches the agent on its tab as a
      // real one does (`PaneLiveState`), so the marker names it as it would a real one.
      terminals.surface(sending)?.handleTitleChange("claude")
      terminals.select(receiving.id, for: receiver)
      typeForever(into: receiverSession, by: senderSession)
    }

    @MainActor
    private static func typeForever(into receiver: UUID, by sender: UUID) {
      Task { @MainActor in
        while !Task.isCancelled {
          PaneTypingMonitor.shared.typed(into: receiver, by: sender)
          try? await Task.sleep(for: .seconds(1))
        }
      }
    }

    /// `-WorkroomUITestGlassOpacity <0.7…1>` (#696's screenshots): the Glass setting for this
    /// launch, mirrored into `Defaults` by `applyFixtureDefaults` (a launch argument can't set a
    /// `Double` key). Unset leaves the setting as it is, which `GlassSettingsUITests`' relaunch reads.
    static var glassOpacity: Double? {
      text("WorkroomUITestGlassOpacity").flatMap(Double.init)
    }

    /// When set (`-WorkroomUITestWorkroomCount <n>`), the fixture seeds `n` workrooms and makes each an
    /// *active target*, so the title-bar **workroom** tab bar shows `n` chips and overflows on launch —
    /// the `WorkroomTabBar` half of issue #129. Clamped to 1...16. Unset keeps the single workroom.
    ///
    /// This is cheap despite the chip count: a workroom chip only needs its target to be active
    /// (`AppStore.orderedWorkroomTargets` reads `terminals.activeTargetIDs`), and `TerminalPanes.addTab`
    /// merely registers a tab — the real shell is created by the *view*
    /// (`GhosttySurfaceView.createSurface`, off `viewDidMoveToWindow`), and only the selected workroom
    /// mounts a pane. So `n` chips cost `n` tab models and ONE terminal, not `n` terminals.
    static var workroomCount: Int {
      let n = number("WorkroomUITestWorkroomCount")
      return n <= 0 ? 1 : min(n, 16)
    }

    /// Names of the extra workrooms seeded by `workroomCount` (beyond `workroomName`), stable so a test
    /// can address a chip by id. Empty unless the flag is set.
    static var extraWorkroomNames: [String] {
      guard workroomCount > 1 else { return [] }
      return (2...workroomCount).map { "uitest-room-\($0)" }
    }

    /// When set (`-WorkroomUITestLongWorkroomName 1`), the fixture's FIRST seeded workroom is named
    /// `longWorkroomNameValue` instead of `workroomName` — a real oversized name for `WorkroomTabChip`'s
    /// title-cap XCUITest (mirrors `TerminalTabChip`'s, issue #129 follow-up) to clip. Any extra
    /// workrooms `workroomCount` seeds keep their normal short names. Unset keeps the short
    /// `workroomName`.
    static var longWorkroomName: Bool {
      flag("WorkroomUITestLongWorkroomName")
    }

    /// The oversized name seeded under `longWorkroomName` — comfortably past the chips' shared title
    /// cap (`TabStripMetrics.maxChipTitle`, 180pt) at `.subheadline`, so tail-truncation is exercised
    /// deterministically instead of depending on a real long name existing somewhere on disk.
    static let longWorkroomNameValue = String(repeating: "abcdefghij", count: 13)  // 130 chars

    /// When set (`-WorkroomUITestLongTabTitle 1`), the fixture's first terminal tab is given a title
    /// far past the chips' 180pt cap, so the pane title bar's untruncated rendering (issue #150) can be
    /// asserted deterministically instead of depending on whatever a real shell happens to set.
    ///
    /// Separate from `longWorkroomName`, which seeds the WORKROOM's name for the chip/header title-cap
    /// test — this one is the TAB's title, which is what `PaneTitleBar` renders.
    static var longTabTitle: Bool {
      flag("WorkroomUITestLongTabTitle")
    }

    /// The oversized tab title seeded under `longTabTitle`. Deliberately a run of distinct words rather
    /// than a repeated string: the title bar tail-truncates a terminal title, so a test asserting the
    /// rendered width needs a value whose head is recognizable and whose length is unambiguous.
    static let longTabTitleValue =
      "workroom detail panel title bar rendering fixture for the very long terminal title case"

    /// When set (`-WorkroomUITestWorkroomSplit 1`), the fixture starts already in a workroom-into-
    /// workroom split of the project ROOT + the first workroom, so the split group title bar (issue
    /// #112) renders on launch WITHOUT an XCUITest drag (which is flaky). One split covers both menu
    /// branches: the workroom member gets the full menu, the root member gets none. Default (unset)
    /// keeps the single-pane fixture the other tests rely on.
    static var workroomSplit: Bool {
      flag("WorkroomUITestWorkroomSplit")
    }

    /// When set (`-WorkroomUITestSecondWorkroomSplit 1`, alongside `-WorkroomUITestWorkroomSplit 1` and
    /// `-WorkroomUITestWorkroomCount 3`), the fixture seeds a SECOND split group from the 2nd + 3rd
    /// workrooms — a window holds several groups at once, and only the one containing the selection is
    /// shown. Lets the XCUITest hop between groups and prove neither dissolves, without a flaky drag.
    static var secondWorkroomSplit: Bool {
      flag("WorkroomUITestSecondWorkroomSplit")
    }

    /// When set (`-WorkroomUITestCreatingSplitMember 1`, alongside `-WorkroomUITestWorkroomSplit 1`),
    /// the split's selected workroom member is seeded **mid-setup-script**: a running `CreationRun` on
    /// its `script` step (#483) plus the `creatingWorkrooms` guard, which is the real state during a
    /// script and the one issue #171's second half is about.
    ///
    /// Covers #171's visible half: the FOCUSED create renders inside its own pane, so the pane it was
    /// created beside stays on screen, and that pane's title bar drops its Run control for the
    /// duration. A real create can't be driven from a UI test — the fixture never shells out to the
    /// CLI (see `NewWorkroomDialogUITests`) — so the state is seeded rather than produced.
    static var creatingSplitMember: Bool {
      flag("WorkroomUITestCreatingSplitMember")
    }

    /// `-WorkroomUITestCreatingSplitMemberNoSetup 1` — the same seed, but with the run still on its
    /// `worktree` step rather than a setup script.
    static var creatingSplitMemberNoSetup: Bool {
      flag("WorkroomUITestCreatingSplitMemberNoSetup")
    }

    /// `-WorkroomUITestScriptedCreate 1`: a local create runs against `ScriptedCreateCLI` (#483), a
    /// stand-in for the CLI that plays a create's steps, log and "created" event over a few seconds,
    /// so a UI test sees the creation pane run and give way to the terminal. The fixture's paths are
    /// not repositories, so the real CLI would fail at its worktree.
    static var scriptedCreate: Bool {
      flag("WorkroomUITestScriptedCreate")
    }

    /// The workroom a scripted create makes.
    static let scriptedWorkroomName = "uitest-created"

    /// Where a scripted create's workroom lives; `projects()` lists it once it exists.
    static var scriptedWorkroomDirectory: URL {
      URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent(
          "workroom-uitest/workrooms/\(scriptedWorkroomName)", isDirectory: true)
    }

    /// When set (`-WorkroomUITestConflict 1`), the fixture workroom is **conflicted**: its changed-file
    /// list gains a `.conflicted` entry (`conflictedFilePath`) and the status carries the top-level
    /// `conflicted` flag. Covers the per-file conflict status end-to-end in the UI — the Changes row
    /// for a conflicted file must read as conflicted (its own badge, not deletion's or modification's)
    /// and the project status badge must report the conflict.
    static var conflicted: Bool {
      flag("WorkroomUITestConflict")
    }

    /// The path seeded as conflicted under `-WorkroomUITestConflict 1`. Distinct from every other
    /// fixture path so a test can address its row by id without matching a neighbour.
    static let conflictedFilePath = "app/models/merge_me.rb"

    /// When set (`-WorkroomUITestCodingAgentStub 1`), the inline terminal agent (issue #49) is enabled with
    /// a STUB backend that returns a canned diagnosis — so the XCUITest exercises the REAL capture +
    /// banner end-to-end (failure → `readCommandRegion`/`readFullSurface` → classify → manager →
    /// parse → banner render) with no network and no cost. Pairs with auto-diagnose so no click is
    /// needed to surface the banner.
    static var codingAgentStub: Bool {
      flag("WorkroomUITestCodingAgentStub")
    }

    /// A provider title to seed into the fixture's first terminal, for quota-footer XCUITests. This is
    /// a model-only fixture: no real agent is launched and no developer usage files are read.
    static var usageCodingAgentTitle: String? {
      switch text("WorkroomUITestUsageCodingAgent") {
      case "claude": return "Claude Code"
      case "codex": return "Codex"
      default: return nil
      }
    }

    static var usageSnapshot: CodingAgentQuotaSnapshot? {
      guard !flag("WorkroomUITestUsageUnavailable") else { return nil }
      guard let title = usageCodingAgentTitle,
        let backend = CodingAgentTitleRecognition.backend(for: title)
      else {
        return nil
      }
      let now = Date()
      // `-WorkroomUITestUsageZero 1` seeds zero usage, the only way to see the green `.onPace`
      // bar (a manual visual check). The spoken label for it is pinned by
      // `CodingAgentUsageSegmentLabelTests`; the bar's colour has no automated check.
      let used = flag("WorkroomUITestUsageZero") ? 0.0 : 42.0
      let weeklyUsed = flag("WorkroomUITestUsageZero") ? 0.0 : 61.0
      return CodingAgentQuotaSnapshot(
        backend: backend,
        windows: [
          // 3.5h left of 5h ⇒ 30% elapsed against 42% used ⇒ pace +12, i.e. `.warning` and a
          // 12-point gap between the fill's edge and the pace pin. At the old 3h the window was 40%
          // elapsed against the same 42% used: pace +2, a gap of about a point on a 44pt bar, so the
          // pin was indistinguishable from the fill and `.warning` was reachable by no fixture at all
          // (weekly lands at +18 ⇒ `.critical`, and `WorkroomUITestUsageZero` gives `.onPace`). No
          // test asserts `resetsAt` — they assert only that the label contains "resets in".
          CodingAgentQuotaWindow(
            kind: .fiveHour, usedPercentage: used, duration: 5 * 60 * 60,
            resetsAt: now.addingTimeInterval(3.5 * 60 * 60)),
          CodingAgentQuotaWindow(
            kind: .weekly, usedPercentage: weeklyUsed, duration: 7 * 24 * 60 * 60,
            resetsAt: now.addingTimeInterval(4 * 24 * 60 * 60)),
        ], capturedAt: now)
    }

    /// The canned claude `--output-format json` envelope the stub agent returns. Its inner JSON is the
    /// compact diagnosis the XCUITest asserts on (a recognisable `UITEST` summary + a safe fix). The fix
    /// prints `WRFIX42` only if it runs, so a test can tell inserted text from an executed command.
    /// `-WorkroomUITestCodingAgentMultilineFix 1` gives it a line break (#550).
    static let codingAgentStubEnvelope: String = {
      let fix =
        flag("WorkroomUITestCodingAgentMultilineFix")
        ? #"echo WRFIX$((40+2))\\necho two"# : #"echo WRFIX$((40+2))"#
      let inner = #"{\"summary\":\"UITEST diagnosis: port already in use\",\"fix\":\"\#(fix)\"}"#
      return #"{"type":"result","is_error":false,"result":"\#(inner)"}"#
    }()

    /// The summary text the stub produces — queried by the XCUITest as the banner's headline.
    static let codingAgentStubSummary = "UITEST diagnosis: port already in use"

    /// When set (`-WorkroomUITestUpdateAvailable 1`), `Updater` seeds a fake available-update version so
    /// the toolbar "Update" pill renders for visual QA without a live Sparkle update.
    static var updateAvailableVersion: String? {
      flag("WorkroomUITestUpdateAvailable") ? "9.9.9" : nil
    }

    /// When set (`-WorkroomUITestUpdateDownloading 1`), `Updater` seeds the downloading state so the
    /// pill renders its disabled "Downloading…" look for visual QA without a live Sparkle download.
    static var updateDownloading: Bool {
      flag("WorkroomUITestUpdateDownloading")
    }

    /// When set (`-WorkroomUITestUpdateChecking 1`), `Updater` holds a check in flight so the pill
    /// renders its dimmed look for visual QA without a live Sparkle check.
    static var updateChecking: Bool {
      flag("WorkroomUITestUpdateChecking")
    }

    /// When set (`-WorkroomUITestWhatsNew 1`), `WhatsNewService.checkOnLaunch` returns `whatsNewNotes`
    /// so the What's-New dialog renders for visual QA without hitting GitHub.
    static var forceWhatsNew: Bool {
      flag("WorkroomUITestWhatsNew")
    }

    /// Override for whether the onboarding wizard (issue #151) should open
    /// (`-WorkroomUITestOnboarding show|hide`), for deterministic UI tests. Read independent of
    /// `fixtureFlag` — like `forceWhatsNew` — because `WorkroomWorkflowUITests.testAppLaunchesWithChrome`
    /// runs with `fixture: false` against the real `~/.config/workroom` and the real Dev `Defaults`
    /// domain: on a machine with no config and `hasCompletedOnboarding` never set, the real gate would
    /// otherwise fire during that unrelated chrome smoke test. A plain string read via `text(_:)`, not a
    /// `Defaults`-typed bool from a bare launch arg, so it doesn't hit the argument-domain-shadowing
    /// gotcha that would apply to a bool `Defaults` key instead. `nil` = no override, defer to the real
    /// gate (`OnboardingGate.shouldShow`).
    static var onboardingOverride: Bool? {
      switch text("WorkroomUITestOnboarding") {
      case "show": return true
      case "hide": return false
      default: return nil
      }
    }

    /// When set (`-WorkroomUITestOnboardingRealGate 1`), `applyFixtureDefaults` does NOT pin
    /// `hasCompletedOnboarding` to `true` — for tests that need fixture mode's deterministic
    /// zero-project state (`-WorkroomUITestNoProjects 1`) alongside the REAL, unpinned onboarding flag,
    /// to test the actual persistence gate rather than the `onboardingOverride` short-circuit. A
    /// genuinely isolated `HOME` (non-fixture mode) was tried first and empirically doesn't work for
    /// this: a GUI-launched app's bundled CLI subprocess doesn't reliably see
    /// `XCUIApplication.launchEnvironment`'s `HOME` override the way a plain CLI process would, so it
    /// kept reading the real `~/.config/workroom/config.json` instead of an isolated one. Fixture
    /// mode's synthetic project data sidesteps that entirely.
    static var onboardingRealGate: Bool {
      flag("WorkroomUITestOnboardingRealGate")
    }

    /// Keep "Resume programs after a restart" as an earlier launch left it
    /// (`-WorkroomUITestKeepResumePrograms 1`), for the second launch of a relaunch pair; every
    /// other fixture launch pins it to its default, on (`applyFixtureDefaults`).
    static var keepsResumePrograms: Bool {
      flag("WorkroomUITestKeepResumePrograms")
    }

    /// Settings ▸ Labs ▸ Agents for this launch (`-WorkroomUITestAgentsLab 1`), mirrored into
    /// `Defaults` by `applyFixtureDefaults` (a launch argument would arrive as a string and pin the
    /// typed key off). Unset, every fixture launch pins it off, so a test that turns it on and fails
    /// leaves the next launch as a user starts.
    static var agentsLab: Bool {
      flag("WorkroomUITestAgentsLab")
    }

    /// `-WorkroomUITestDaemonRestart kept|ended|failed`: what Workroom ▸ Restart Daemon… and
    /// Settings ▸ About's Restart… meet, with no daemon (`DaemonRestart`), once its first question
    /// is answered. `kept` hands the terminals over; `ended` is refused first (`SessionsWouldEnd`, a
    /// repository command still running), then restarts once confirmed; `failed` finds no daemon. Each answer comes after two
    /// seconds, so the progress shows. The terminals it counts are fixed: Claude Code resuming, two
    /// shells and a run, none of them attached again. Unset, it fails as `failed` does.
    static var daemonRestartScenario: String? { text("WorkroomUITestDaemonRestart") }

    static let daemonRestartFailure = "Nothing is listening on the daemon's socket."

    @MainActor
    static func daemonRestart() -> DaemonRestart {
      let scenario = daemonRestartScenario
      let pid = OSAllocatedUnfairLock(initialState: Int32(4242))
      let panes = [
        DaemonRestartPane(kind: .agent("Claude Code"), reattach: { _ in }),
        DaemonRestartPane(kind: .shell, reattach: { _ in }),
        DaemonRestartPane(kind: .shell, reattach: { _ in }),
        DaemonRestartPane(kind: .run, reattach: { _ in }),
      ]
      return DaemonRestart(
        runner: { endSessions in
          try await Task.sleep(for: .seconds(2))
          let next = {
            pid.withLock { pid -> Int32 in
              pid += 1
              return pid
            }
          }
          switch scenario {
          case "kept":
            let now = next()
            return DaemonRestartReport(
              outcome: .keptSessions, pid: Int(now), previousPID: Int(now - 1))
          case "ended" where endSessions:
            let now = next()
            return DaemonRestartReport(
              outcome: .endedSessions, pid: Int(now), previousPID: Int(now - 1))
          case "ended":
            throw WorkroomCLIError.sessionsWouldEnd(
              SessionsWouldEnd(
                reason: .repositoryBusy, detail: "a repository command is running",
                pid: Int(pid.withLock { $0 })),
              message: "The daemon can't keep its terminals.")
          default:
            throw WorkroomCLIError.cli(kind: "DaemonUnavailable", message: daemonRestartFailure)
          }
        },
        panes: { panes }, refreshConnection: { scenario == "kept" || scenario == "ended" },
        confirm: DaemonRestart.presentConfirmation, report: DaemonRestartSheet.shared.showResult,
        progress: DaemonRestartSheet.shared.progress,
        status: { scenario == "failed" || scenario == nil ? nil : pid.withLock { $0 } })
    }

    /// Explicit starting value for `hasCompletedOnboarding`, written FROM INSIDE the app itself
    /// (`-WorkroomUITestOnboardingSeed true|false`) — the same pattern every other fixture pin already
    /// uses (`lightTheme`, `sidebarWidth`, etc: the app writes what it's about to read, no external
    /// process in between). An external `defaults write` from the TEST process, confirmed via its own
    /// readback, was tried first for seeding the persistence tests' starting state and empirically
    /// does NOT reliably reach a freshly xcodebuild-test-launched app's own `UserDefaults` read moments
    /// later — some cross-process cfprefsd domain quirk specific to that launch path, not a production
    /// bug. Only the FIRST launch of a relaunch pair passes this; the second launch omits it (alongside
    /// `onboardingRealGate` alone) so it reads whatever the running app itself persisted in between —
    /// ordinary same-app cross-launch persistence, which needs no special seam.
    static var onboardingSeed: Bool? {
      switch text("WorkroomUITestOnboardingSeed") {
      case "true": return true
      case "false": return false
      default: return nil
      }
    }

    /// Reveal the quick-switcher rail with no delay (issue #132). The real gesture holds a modifier for
    /// 250 ms, which neither XCUITest nor AppleScript can drive reliably — synthetic modifier holds do
    /// not consistently reach `NSEvent.modifierFlags`, the *global hardware* snapshot the session polls.
    /// With this set, one ⌥Tab reveals the rail immediately so its rendering, hover and click can be
    /// asserted; the 250 ms delay itself stays manual, as does real-mouse hover.
    static var switcherRevealsImmediately: Bool {
      flag("WorkroomUITestSwitcherReveal")
    }

    /// Canned release notes for the What's-New dialog under `forceWhatsNew` — a couple of versions with
    /// headings + bullets so the markdown renderer and the multi-release layout both get coverage.
    static var whatsNewNotes: [ReleaseNote] {
      [
        ReleaseNote(
          version: "9.9.9", title: "Workroom 9.9.9",
          bodyMarkdown: """
            ## Highlights
            - Bell opens the **oldest** notification first
            - Quick Terminal gained a `⌥§` shortcut

            A short framing paragraph about this release.
            """,
          date: Date(timeIntervalSince1970: 1_700_000_000),
          url: URL(string: "https://github.com/joelmoss/workroom/releases/tag/v9.9.9")),
        ReleaseNote(
          version: "9.9.8", title: "Workroom 9.9.8",
          bodyMarkdown: "### Fixes\n- Stop the *exited with code 15* dialog on wake from sleep",
          date: Date(timeIntervalSince1970: 1_699_000_000),
          url: URL(string: "https://github.com/joelmoss/workroom/releases/tag/v9.9.8")),
      ]
    }

    /// Stable display name of the fixture project (also its sidebar accessibility id suffix:
    /// `sidebar.project.<name>`). Deliberately obvious so it never reads as a real project in logs.
    static let projectName = "UITestProject"
    /// Stable name of the fixture workroom (`sidebar.workroom.<name>`).
    static let workroomName = "uitest-room"
    /// Stable name of the SECOND fixture workroom, seeded only under `twoTabs` (drag/reorder test).
    static let workroomName2 = "uitest-room-2"

    /// A real working-tree file seeded into the fixture workroom (matches the `Gemfile` entry in
    /// `changedFiles`), so the in-app file viewer has genuine content to render (issue #117 XCUITest).
    static let seededFileName = "Gemfile"
    /// The seeded file's contents. The markers are single contiguous tokens so a UITest can assert
    /// them in the viewer's text regardless of syntax-token splitting. It runs past the 5,000 lines
    /// file tabs used to cut at, to a tail marker (#895), and has one line far wider than a window,
    /// which wraps, or with wrap off, scrolls sideways.
    static let seededFileContent =
      """
      # UITEST_FILE_MARKER
      source "https://rubygems.org"
      gem "rails"
      # \(String(repeating: "wide ", count: 120))
      """ + (1...5_100).map { "\n# line \($0)" }.joined() + "\n# \(seededFileTailMarker)\n"
    /// The distinctive token the XCUITest looks for in the rendered file viewer.
    static let seededFileMarker = "UITEST_FILE_MARKER"
    /// The seeded file's last line, after 5,100 more.
    static let seededFileTailMarker = "UITEST_FILE_TAIL"

    /// A seeded **Markdown** file, so `MarkdownPreviewUITests` can drive the rendered preview
    /// (`MarkdownWebView`) rather than the `NSTextView` source path the `Gemfile` covers.
    static let seededMarkdownFileName = "NOTES.md"
    /// Deliberately mentions a raw `<title>` in prose *before* the tail marker. That is the exact shape
    /// that used to make the preview render only the head of the file: the HTML parser adopted the rest
    /// of the document as the tag's text and DOMPurify deleted it. So asserting the tail marker in the
    /// rendered web view proves both that the preview rendered at all and that it rendered *completely*.
    static let seededMarkdownContent = """
      # UITEST_MARKDOWN_HEAD

      A pane label ("Terminal <title>, pane N of M") mentioned in prose.

      ## Later section

      UITEST_MARKDOWN_TAIL
      """
    /// Tokens the XCUITest looks for: the first heading, and the tail that only survives the raw-HTML
    /// escaping. Single contiguous tokens so no syntax/word splitting can break the match.
    static let seededMarkdownHeadMarker = "UITEST_MARKDOWN_HEAD"
    static let seededMarkdownTailMarker = "UITEST_MARKDOWN_TAIL"

    /// When set (`-WorkroomUITestHoldPreviewLoader 1`), `PlainFileViewer` ignores the Markdown preview's
    /// first-render signal, so the loading state stays on screen. The real cover lives for well under a
    /// second and its spinner only appears after 250 ms, which is far too racy for an XCUITest to
    /// catch — this pins it so the loading state can be asserted deterministically instead of being
    /// left to manual QA.
    static var holdPreviewLoader: Bool {
      flag("WorkroomUITestHoldPreviewLoader")
    }

    /// Which inspector section the fixture parks on
    /// (`-WorkroomUITestInspectorSection changes|files`). Unset (or unrecognised) = `.changes`.
    static var inspectorSection: ActivitySection {
      let raw = text("WorkroomUITestInspectorSection") ?? ""
      return ActivitySection(rawValue: raw) ?? .changes
    }

    /// The diff layout every fixture launch starts in
    /// (`-WorkroomUITestDiffViewMode unified|sideBySide`). Unset (or unrecognised) = `.unified`, the
    /// shipped default — so a test that doesn't care gets the shipped behaviour rather than the
    /// developer's last Settings choice (see `applyFixtureDefaults`).
    static var diffViewMode: DiffViewMode {
      let raw = text("WorkroomUITestDiffViewMode") ?? ""
      return DiffViewMode(rawValue: raw) ?? .unified
    }

    /// Whether unfocused panes dim on a fixture launch (`-WorkroomUITestDimUnfocusedPanes 0` to turn it
    /// off). Defaults to the shipped `true`, so a fixture run renders a deterministic dim state instead
    /// of inheriting whatever the developer last chose in Settings — the pane scrim and the strip /
    /// header fades all key off this, so a drifted value silently rebaselines every visual QA pass
    /// (issue #162 review). Fixture-namespaced because a bare `-dimUnfocusedPanes 0` cannot work: see
    /// `applyFixtureDefaults`'s note on argument-domain strings.
    static var dimUnfocusedPanes: Bool {
      // The arg arrives as a STRING, so parse it as one; unset ⇒ the shipped default.
      text("WorkroomUITestDimUnfocusedPanes").map { ($0 as NSString).boolValue } ?? true
    }

    /// A container workroom create downloading its image, this far along (`-WorkroomUITestImagePull
    /// 0.42`, #309), seeded on the fixture project so the row's progress can be seen without a real
    /// pull. nil unless given.
    static var imagePull: Double? { text("WorkroomUITestImagePull").flatMap(Double.init) }

    /// What a fixture launch's host option reads find (#575), so no fixture run asks a real
    /// provider (exe.dev's read is an ssh login to the developer's account). `-WorkroomUITestHostOptions
    /// fail` fails every read with `hostOptionsFailure`; anything else, or nothing, reads one boxd
    /// snapshot and a small exe.dev plan. `-WorkroomUITestHostOptionsDelay <seconds>` holds each read
    /// that long, so the loading state can be seen.
    static var hostOptionsFail: Bool { text("WorkroomUITestHostOptions") == "fail" }
    static var hostOptionsDelay: Double {
      text("WorkroomUITestHostOptionsDelay").flatMap(Double.init) ?? 0
    }
    static let hostOptionsFailure = "The fixture's provider couldn't be reached."

    /// The catalog read a fixture launch uses in place of the providers'.
    static func hostOptionsFetch() -> (HostKind) async -> HostOptionsCatalog.Reading {
      let fail = hostOptionsFail
      let delay = hostOptionsDelay
      return { provider in
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        if fail { return .failed(hostOptionsFailure) }
        switch provider {
        case .boxd:
          return .boxd(snapshots: ["uitest-snapshot"], size: nil)
        case .exeDev:
          return .exeDev(.init(maxCPUs: 4, maxMemoryGB: 8, defaultDiskGB: 20, maxDiskGB: 100))
        case .railway:
          return .railway(
            RailwayHostOptions(
              checkpoints: ["uitest-checkpoint"],
              size: RailwayHostOptions.Size(plan: .hobby)))
        case .container, .ssh:
          // As the real read says: these take no host options, so no step asks for them.
          return .failed("\(provider.displayName) hosts take no host options.")
        }
      }
    }

    /// How long each lookup of a followed folder's repository is held
    /// (`-WorkroomUITestFollowedLookupDelay <seconds>`), so the inspector's delayed loader can be
    /// seen before the answer lands. Zero unless given.
    static var followedLookupDelay: Duration {
      text("WorkroomUITestFollowedLookupDelay").flatMap(Double.init).map { .seconds(max(0, $0)) }
        ?? .zero
    }

    /// Whether splits auto-even on add/remove in a fixture launch
    /// (`-WorkroomUITestAutoResizeSplitsEvenly 0` to turn it off). Defaults to the shipped `true`, and
    /// pinned for the same reason as `dimUnfocusedPanes`: it persists in the real Dev domain and it
    /// decides every divider position a split test or screenshot sees (issue #126).
    static var autoResizeSplitsEvenly: Bool {
      text("WorkroomUITestAutoResizeSplitsEvenly").map { ($0 as NSString).boolValue } ?? true
    }

    /// Whether this launch must keep its preferences out of the real domain
    /// (`-WorkroomUITestIsolatePreferences 1`), INDEPENDENT of whether fake projects are seeded.
    ///
    /// `fixtureFlag` is the wrong signal on its own: a UI test may deliberately launch with
    /// `fixture: false` to exercise the real bootstrap path (`WorkroomWorkflowUITests`
    /// `testAppLaunchesWithChrome` does exactly that), and such a launch still has no
    /// `XCTestConfigurationFilePath` — so `UserDefaults.app` fell through to `.standard` and the test
    /// wrote the developer's own window state, selection and release-channel migration. Isolation and
    /// fake data are separate decisions; this flag is the one that governs preferences.
    ///
    /// Routed through `flag` like every other fixture read, so it is inert in Release. Reading
    /// `UserDefaults.standard` directly would reintroduce the latching trap this file documents: a
    /// stray `defaults write com.developwithstyle.workroom WorkroomUITestIsolatePreferences -bool YES`
    /// would silently move a REAL user's preferences into a throwaway suite, i.e. factory-reset the
    /// app and lose every setting they changed afterwards.
    static var isolatesPreferences: Bool { flag("WorkroomUITestIsolatePreferences") }

    // MARK: Hermetic shell

    /// The shell a UI-test launch gives its terminals. zsh, not `/bin/sh`: Ghostty ships shell
    /// integration for bash, elvish, fish, nushell and zsh only, and several UI tests need it (OSC
    /// 0/2, foreground-process resolution, cwd — `ToolFaviconUITests`, `StatusBarCwdUITests`).
    static let hermeticShell = "/bin/zsh"

    /// The whole content of the hermetic `ZDOTDIR`. `/etc/zshrc` sets `HISTFILE` under `ZDOTDIR`, so
    /// without this zsh writes `.zsh_history` into the folder — and the folder is shared by every
    /// launch of one bundle id and never pruned, so it must stay write-free.
    static let hermeticShellRC = "unset HISTFILE\n"

    /// `<root>/workroom-tests-zdotdir-<bundle id>`: one folder per build identity, so parallel
    /// workrooms (each has its own bundle id) never share one. Not per process on purpose — a shell
    /// held by a persistent session can outlive the app that started it, and a per-pid folder would
    /// be pruned from under it.
    ///
    /// The id becomes one path component: anything outside `[A-Za-z0-9._-]` (a `/`, a space) is
    /// replaced, so it can neither nest nor leave `root`.
    static func hermeticZDOTDIR(bundleID: String, in root: URL) -> URL {
      root.appendingPathComponent(
        "workroom-tests-zdotdir-\(pathComponent(bundleID))", isDirectory: true)
    }

    /// Where the hermetic folders live: the temporary directory, unless a unit test passes its own.
    static var hermeticRoot: URL { FileManager.default.temporaryDirectory }

    /// `<root>/workroom-tests-bash-<bundle id>/bash`: the wrapper `-WorkroomUITestShell bash`
    /// launches, the one place its path is built. Per bundle id for the reason `hermeticZDOTDIR` is.
    /// Named `bash` so Ghostty recognises the shell and injects its bash integration.
    static func hermeticBashWrapperURL(bundleID: String, in root: URL) -> URL {
      root.appendingPathComponent(
        "workroom-tests-bash-\(pathComponent(bundleID))", isDirectory: true
      ).appendingPathComponent("bash")
    }

    /// The bundle id as one path component: anything outside `[A-Za-z0-9._-]` becomes `_`.
    private static func pathComponent(_ bundleID: String) -> String {
      String(
        bundleID.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "_" }
      )
    }

    /// `-WorkroomUITestShell bash`: the terminals run Homebrew's bash (4.4+, which Ghostty's bash
    /// integration needs; macOS's `/bin/bash` is 3.2) instead of the hermetic zsh, for the §N check
    /// that bash's exit status reaches the app (#465). Any other value keeps zsh.
    static var hermeticBashRequested: Bool { text("WorkroomUITestShell") == "bash" }

    /// The shell a UI-test launch's terminals start, else nil: the bash wrapper when the launch
    /// asked for bash, `hermeticShell` otherwise. `GhosttyApp` makes it the config's `command`.
    ///
    /// Set for zsh too: libghostty ignores `SHELL` and starts the login shell from the user record,
    /// so leaving zsh to `applyHermeticShell`'s `SHELL` ran whatever shell the account has
    /// (`/bin/bash` 3.2 on a hosted CI runner, which gets no Ghostty integration). `ZDOTDIR` and
    /// the wrapper's file are still `applyHermeticShell`'s, at launch.
    static var hermeticShellCommand: String? {
      hermeticShellCommand(
        active: AppEnvironment.isUILaunch, bundleID: Bundle.main.bundleIdentifier,
        root: hermeticRoot, bash: hermeticBashRequested)
    }

    /// `hermeticShellCommand` with its inputs passed in, the ones `applyHermeticShell` takes.
    static func hermeticShellCommand(active: Bool, bundleID: String?, root: URL, bash: Bool)
      -> String?
    {
      guard active, let bundleID else { return nil }
      return bash ? hermeticBashWrapperURL(bundleID: bundleID, in: root).path : hermeticShell
    }

    /// Where `-WorkroomUITestShell bash` expects Homebrew's bash.
    /// `EngineBumpSmokeUITests.testBashExitStatusReachesTheApp` checks the same path exists before
    /// it launches, and skips without it; the UI-test target cannot import this, so it repeats it.
    static let homebrewBash = "/opt/homebrew/bin/bash"

    /// The wrapper a bash launch's terminals start, named `bash` so Ghostty still injects its bash
    /// integration. It points `HOME` at the hermetic ZDOTDIR, which holds only a `.zshrc`, so bash
    /// finds none of the developer's `.bash_profile`, `.bashrc` or `.profile`, and sends history to
    /// `/dev/null`. Ghostty starts it with `exec -l`, but the `-` of a login `argv[0]` does not
    /// survive the `#!` line, so `sh` reads no profile either.
    static func hermeticBashWrapper(home: URL) -> String {
      """
      #!/bin/sh
      # Generated by Workroom for a UI test (-WorkroomUITestShell bash). Do not edit.
      HOME='\(home.path)'
      HISTFILE=/dev/null
      export HOME HISTFILE
      exec \(homebrewBash) "$@"

      """
    }

    /// Write the bash wrapper at `wrapper` (its folder made ours and 0700 by `ensureOwnedFolder`),
    /// executable, through `atomicWrite`, so a concurrent launch never runs half of it.
    static func prepareHermeticBash(at wrapper: URL, home: URL) throws {
      try ensureOwnedFolder(wrapper.deletingLastPathComponent())
      try atomicWrite(
        Data(hermeticBashWrapper(home: home).utf8), to: wrapper, mode: hermeticFolderMode)
    }

    /// Make `directory` a folder of this user's with mode 0700, or throw. A symlink is refused, as
    /// is anything that is not a directory owned by this user, before and after creating it: the
    /// path is predictable, and a caller may go on to delete what it lists. A directory of ours with
    /// another mode (an earlier version created the ZDOTDIR 0755; 0500 would fail its sweep on every
    /// launch) is reset.
    private static func ensureOwnedFolder(_ directory: URL) throws {
      var info = stat()
      if lstat(directory.path, &info) == 0 {
        switch info.st_mode & S_IFMT {
        case S_IFLNK: throw HermeticShellError.folderIsSymlink(directory)
        case S_IFDIR: break
        default: throw HermeticShellError.folderNotOurs(directory)  // a file, a FIFO...
        }
      }
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: hermeticFolderMode])
      guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
        info.st_uid == geteuid()
      else { throw HermeticShellError.folderNotOurs(directory) }
      if Int(info.st_mode & 0o777) != hermeticFolderMode {
        try FileManager.default.setAttributes(
          [.posixPermissions: hermeticFolderMode], ofItemAtPath: directory.path)
      }
    }

    /// Write `data` to `destination` through a `<name>.tmp-<uuid>` sibling and `rename`, so a
    /// reader never sees half of it. Our own temporary name, because the ZDOTDIR sweep keeps every
    /// `.zshrc*` name and `Data.write(options: .atomic)` does not promise what its sibling is called.
    /// `mode`, when given, is set before the rename.
    private static func atomicWrite(_ data: Data, to destination: URL, mode: Int? = nil) throws {
      let temporary = destination.deletingLastPathComponent()
        .appendingPathComponent("\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
      try data.write(to: temporary)
      if let mode {
        try FileManager.default.setAttributes(
          [.posixPermissions: mode], ofItemAtPath: temporary.path)
      }
      if rename(temporary.path, destination.path) != 0 {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        try? FileManager.default.removeItem(at: temporary)
        throw POSIXError(code)
      }
    }

    enum HermeticShellError: Error {
      /// The folder's path is a symlink. `prepareHermeticZDOTDIR` deletes what it lists, so following
      /// one would empty whatever directory it points at.
      case folderIsSymlink(URL)
      /// The path exists but is not a directory owned by this user, so it is not ours to empty.
      case folderNotOurs(URL)
      /// No bundle id, so there is no per-identity folder to use.
      case missingBundleID
    }

    /// The mode of the hermetic folder: only this user, so nothing else can plant a startup file.
    private static let hermeticFolderMode = 0o700

    /// Make `directory` hold the generated `.zshrc` and nothing else zsh would source. Everything
    /// except `.zshrc*` is removed first: Ghostty sources the redirected `.zshenv` (and zsh
    /// `.zprofile`/`.zlogin`), so a stray one left by an earlier run would execute on every later
    /// launch while every assertion still passed. `.zshrc.zwc` is removed too, though it starts with
    /// `.zshrc`: zsh sources a newer compiled file INSTEAD of `.zshrc`.
    ///
    /// The folder is shared by every launch of one bundle id, and a second launch can start while the
    /// first is still setting up. So the sweep keeps any other `.zshrc*` name (the write goes through a
    /// `.zshrc.tmp-<uuid>` sibling, which the other launch's sweep would otherwise delete and fail its
    /// rename), tolerates an entry that vanishes mid-sweep, and leaves a `.zshrc` that is already
    /// correct alone.
    static func prepareHermeticZDOTDIR(at directory: URL) throws {
      let files = FileManager.default
      // Checked again after creating it, since the sweep below deletes what it lists.
      try ensureOwnedFolder(directory)
      for entry in try files.contentsOfDirectory(atPath: directory.path)
      where !entry.hasPrefix(".zshrc") || entry == ".zshrc.zwc" {
        try removeTolerantOfVanishing(directory.appendingPathComponent(entry))
      }
      // `.zshrc` is exempt from the sweep, so one that is not a regular file (a directory, a symlink
      // to somewhere else) would stay: a directory fails the write on every launch, and a symlink is
      // sourced as whatever it points at.
      let rc = directory.appendingPathComponent(".zshrc")
      var rcInfo = stat()
      if lstat(rc.path, &rcInfo) == 0, (rcInfo.st_mode & S_IFMT) != S_IFREG {
        try removeTolerantOfVanishing(rc)
      }
      let content = Data(hermeticShellRC.utf8)
      // Through a `.zshrc.tmp-<uuid>` sibling, which the sweep above keeps.
      if (try? Data(contentsOf: rc)) != content { try atomicWrite(content, to: rc) }
    }

    /// `removeItem`, except that an entry another launch removed first is not an error.
    private static func removeTolerantOfVanishing(_ url: URL) throws {
      do {
        try FileManager.default.removeItem(at: url)
      } catch let error as CocoaError where error.code == .fileNoSuchFile {
        return
      }
    }

    /// Point the process at a shell that has Ghostty's integration and none of the developer's rc
    /// files, for a UI-test launch only. Returns whether it applied anything.
    ///
    /// Ghostty's bundled zsh `.zshenv` restores a user `ZDOTDIR` from `GHOSTTY_ZSH_ZDOTDIR`, sources
    /// `$ZDOTDIR/.zshenv`, then loads the integration — so this keeps the integration and drops
    /// `~/.zshenv`, `~/.zprofile`, `~/.zshrc` and `~/.zlogin`. The terminals inherit the process
    /// environment, the same way they inherit `GHOSTTY_RESOURCES_DIR`.
    ///
    /// **New shells only.** This sets the environment the app spawns shells with. A pane that
    /// reattaches to a persistent session started by an earlier, non-hermetic launch keeps that
    /// shell's environment, so a `fixture: false` launch can still show one (fixture launches skip
    /// persistent sessions).
    ///
    /// **Startup files only.** `PATH` stays developer-influenced (`ShellEnvironment.floorPath`
    /// includes Homebrew, `~/.local/bin` and the inherited `PATH`).
    ///
    /// Throws rather than logging: a failure that left the environment alone would let the terminals
    /// run the developer's real rc files, which is exactly what this exists to stop, and nothing
    /// would say so. `WorkroomApp.init` turns the throw into a crash — DEBUG UI-test launches only.
    ///
    /// `setenv` is safe only from `WorkroomApp.init`, before the probe and the status sweep start
    /// reading the environment from other threads (see the comment there).
    @discardableResult
    static func applyHermeticShell(
      active: Bool = AppEnvironment.isUILaunch,
      bundleID: String? = Bundle.main.bundleIdentifier,
      root: URL = hermeticRoot,
      bash: Bool = hermeticBashRequested,
      set: (String, String) -> Void = { setenv($0, $1, 1) }
    ) throws -> Bool {
      guard active else { return false }
      guard let bundleID else { throw HermeticShellError.missingBundleID }
      let directory = hermeticZDOTDIR(bundleID: bundleID, in: root)
      try prepareHermeticZDOTDIR(at: directory)
      if bash {
        let wrapper = hermeticBashWrapperURL(bundleID: bundleID, in: root)
        try prepareHermeticBash(at: wrapper, home: directory)
        set("SHELL", wrapper.path)
      } else {
        set("SHELL", hermeticShell)
      }
      set("ZDOTDIR", directory.path)
      return true
    }

    /// The light theme and the dark theme every fixture launch starts on
    /// (`-WorkroomUITestLightTheme "<theme name>"`, `-WorkroomUITestDarkTheme "<theme name>"`, #733).
    /// Each side on its own: unset, or not a bundled theme on that side, is Workroom's theme for it.
    ///
    /// This exists so `ThemePickerUITests` never has to touch the theme preference from the *runner*
    /// process. `Defaults` is not isolated by a throwaway `$HOME` — cfprefsd resolves the real one — so
    /// a runner-side save/restore would be writing the developer's actual pref and racing the app for
    /// it. And a bare `-lightTheme` launch argument is worse than useless: argument-domain values
    /// outrank the app domain, so it would pin the theme and shadow every later write, exactly as
    /// documented for `showInspector` above. A fixture-namespaced argument mirrored into `Defaults` by
    /// `applyFixtureDefaults` avoids both traps.
    static var lightTheme: String { theme(argument: "WorkroomUITestLightTheme", side: .light) }

    /// See `lightTheme`.
    static var darkTheme: String { theme(argument: "WorkroomUITestDarkTheme", side: .dark) }

    /// The favourite themes and families a fixture launch starts with
    /// (`-WorkroomUITestFavouriteThemes "A,B"`, `-WorkroomUITestFavouriteFamilies "C"`), none when
    /// unset, and the favourites filter off. Mirrored into `Defaults` for the same reason as
    /// `lightTheme`: they persist, and the runner mustn't write the developer's own.
    static var favouriteThemes: Set<String> { names("WorkroomUITestFavouriteThemes") }

    /// See `favouriteThemes`.
    static var favouriteFamilies: Set<String> { names("WorkroomUITestFavouriteFamilies") }

    private static func names(_ key: String) -> Set<String> {
      Set(
        (text(key) ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
          .filter { !$0.isEmpty })
    }

    /// The appearance a fixture launch is pinned to (`-WorkroomUITestAppearance system|light|dark`,
    /// #735), or nil to leave it alone. `ThemePickerUITests` pins it so which side is showing, and so
    /// which tab ⌘⇧K opens, depends on neither the machine's appearance nor the Dev app's last choice.
    /// Mirrored into `Defaults` for the same reason as `lightTheme`.
    static var appearance: AppearanceMode? {
      text("WorkroomUITestAppearance").flatMap(AppearanceMode.init(rawValue:))
    }

    /// The user's own theme files a fixture launch lists (`-WorkroomUITestUserThemes 1`, #737): the
    /// app writes them into a per-process scratch folder, since the sandboxed runner can't create
    /// files under `/tmp`. `ThemePickerUITests` asserts on exactly these: a dark `My Night`, a dark
    /// `Ayu Light` (a replacement on the wrong side) and an unparseable `Broken Mine`.
    static let sampleUserThemes: [String: String] = [
      "My Night": "background = #101418\nforeground = #e0e0e0\n",
      "Ayu Light": "background = #101418\nforeground = #e0e0e0\n",
      "Broken Mine": "not a theme\n",
    ]

    /// Point the theme catalog at a scratch folder of this launch's own for the whole process: empty,
    /// or holding `sampleUserThemes` in a fixture launch with `-WorkroomUITestUserThemes 1`. No test
    /// process — a fixture launch, a launch that isolates preferences, or a hosted unit run — reads the
    /// owner's real `~/.config/ghostty/themes`, so every unit test that reaches the catalog through
    /// `ThemeService` or the picker sees an empty folder unless it scopes one of its own
    /// (`ThemeCatalog.withUserThemeDirectory`). The chrome and the picker read this; libghostty still
    /// resolves `theme =` through its own search path, so a sample theme doesn't colour the terminal.
    ///
    /// The folder is made fresh by `mkdtemp`, so it is this process's own and there is nothing to
    /// clear first. Should it fail, the catalog points at a path that `mkdtemp` was refused, which
    /// reads as an empty folder: never the real one.
    ///
    /// Before anything resolves a theme (`ThemeService.shared`), from `WorkroomApp.init`. Inert outside
    /// a test process. Kept out of `applyFixtureDefaults`, whose unit tests run it in-process with
    /// `active: true`, where a process-wide override would leak into every later test.
    static func applyUserThemeDirectory() {
      guard AppEnvironment.current.isTestProcess else { return }
      var template = Array(
        (NSTemporaryDirectory() + "workroom-test-user-themes-XXXXXX").utf8CString)
      let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) } != nil
      let dir = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
      guard made else {
        ThemeCatalog.setUserThemeDirectoryForUITesting(dir)
        return
      }
      if fixtureFlag, flag("WorkroomUITestUserThemes") {
        for (name, contents) in sampleUserThemes {
          try? contents.write(
            to: URL(fileURLWithPath: dir).appendingPathComponent(name), atomically: true,
            encoding: .utf8)
        }
      }
      ThemeCatalog.setUserThemeDirectoryForUITesting(dir)
    }

    private static func theme(argument: String, side: ThemeSide) -> String {
      let raw = text(argument) ?? ""
      let bundled = ThemeCatalog.bundledThemes.contains { $0.name == raw && $0.side == side }
      return bundled ? raw : ThemeCatalog.defaultFamily.theme(for: side)
    }

    /// Force a deterministic **UI** state in fixture mode: the inspector open, parked on
    /// `inspectorSection` with every section expanded, and the diff viewer in `diffViewMode`. Must be
    /// called before any `AppStore` is built (`WorkroomApp.init`), because `activeInspectorSection` and
    /// the layout both seed themselves from `Defaults` at construction.
    ///
    /// These are all `Defaults` keys in the app's real (Dev) UserDefaults domain, so without this a
    /// test inherits whatever the developer last left behind. That is not hypothetical: a collapsed
    /// section renders only its header, a closed inspector has nothing at all, and a `Dev`
    /// domain holding `diffViewMode = sideBySide` turned three `DiffViewerUITests` + two
    /// `DiffHighlightUITests` red for weeks — they assert on `diff.line`, which only the *unified*
    /// renderer emits, and read "the global default" from a pref the developer can change in Settings.
    ///
    /// The cost of pinning is that a fixture launch **overwrites** these keys in the Dev domain (it
    /// can't be a plain read: the views take them from `Defaults`). Dev is its own domain, so this
    /// never touches the release app's preferences — but a UI-test run does reset the Dev app's
    /// inspector and diff-mode choices, which is the deliberate trade for hermetic tests.
    ///
    /// A launch argument can't do this job. Argument-domain values arrive as **strings**
    /// (`-showNotificationsInspector 1` stores `"1"`, not `true`), and `Defaults` reads a natively
    /// supported type with `as? Bool`, which fails on a string and hands back the key's default
    /// (`false`) — so the argument doesn't just fail to force the pane open, it *pins it shut*: the
    /// argument domain outranks the app domain, so it also shadows the persisted value AND every
    /// later write (`AppStore.apply(.iconClick)`), leaving the pane unopenable for the whole run.
    /// `UITestFixture`'s own flags survive that only because `UserDefaults.bool(forKey:)` coerces
    /// strings. Hence a fixture-namespaced argument mirrored into `Defaults` here instead.
    ///
    /// `active` is a parameter, defaulting to the real flag, purely so its unit tests never have to
    /// WRITE `WorkroomUITestFixture`. Production sites still read that key at runtime (behind
    /// `AppEnvironment.current.isFixture`, such as `TabCloseFlow.closeNeedsConfirm`), and
    /// `-parallel-testing` workers are separate processes sharing one on-disk defaults domain — so a
    /// class holding the key true for the length of a test body silently changes another class's
    /// behaviour, in a worker whose diff has nothing to do with any of this. That is the same cross-worker hazard
    /// `AppStore.confirmOnCloseOverrideForTesting` exists for; passing the state in avoids it at the
    /// source instead of racing and cleaning up.
    static func applyFixtureDefaults(active: Bool = fixtureFlag) {
      guard active else { return }
      Defaults[.showInspector] = true
      // The preferences preview exercises the real defaults and keeps edits across launches.
      if flag("WorkroomUITestResetWindowAccounts") {
        Defaults[.dashboardWindowPreferences] = DashboardWindowPreferences()
        Defaults[.usageInWindowFooter] = true
      } else if ProcessInfo.processInfo.environment["WR_DASHBOARD_FIXTURE"] != "preferences" {
        Defaults[.usageInPaneFooter] = flag("WorkroomUITestPaneUsage")
        Defaults[.usageInWindowFooter] = !flag("WorkroomUITestHideWindowUsage")
      }
      Defaults[.activeInspectorSection] = inspectorSection
      Defaults[.diffViewMode] = diffViewMode
      // Pinned to their `DefaultsKeys` defaults, for the same reason as the booleans above: a dragged
      // resize PERSISTS (real Dev domain, not fixture-isolated), and a fixture launch otherwise inherits
      // whatever an earlier drag-resize test left. Found chasing `DiffViewerUITests.
      // testSideBySideRendersTwoColumns`: the real domain had drifted to inspector.width=406/
      // sidebar.width=281 (vs. the 300/270 defaults), narrowing the detail column below
      // `DiffViewer.sideBySideMinWidth` (700) even at the fixture's otherwise-deterministic window width.
      Defaults[.sidebarWidth] = 270
      Defaults[.inspectorWidth] = 300
      // The Open Tabs view's grouping, which persists too: a test that picks another would leave
      // every later one's rows grouped by it.
      Defaults[.openTabsGrouping] = .workroom
      // Every section expanded, equal heights. Not optional book-keeping: collapse state decides whether
      // a section's BODY renders at all (a collapsed section keeps only its header), and it's global +
      // persisted, so without this a test inherits whichever sections the developer — or the last UI test
      // to press ⌥⌘C/⌥⌘Y — left shut, and reads as "the panel is broken".
      Defaults[.inspectorLayout] = InspectorPaneState(
        collapsed: InspectorPaneState.default.collapsed,
        weights: inspectorWeights ?? InspectorPaneState.default.weights)
      // Workroom's own last-fetch stamps, for the same reason as the collapse state: they PERSIST, and a
      // fetch performed by an earlier test writes one. `RemoteStateModel` takes the later of the backend's
      // evidence and this stamp, so a leftover value silently overrode a seeded `.never` and the
      // never-fetched state reported "just now" instead.
      Defaults[.vcsLastFetch] = [:]
      // Every shortcut at its default (#148), for the same reason: changes PERSIST, and a test that
      // rebinds one and then fails, or a test that runs before another, would leave ⌘T unbound for
      // every later launch.
      // Called from the App's init, on the main thread.
      UserDefaults.app.removeObject(forKey: Shortcuts.overridesKey)
      MainActor.assumeIsolated { Shortcuts.shared.refreshSystemSettings() }
      // The light and dark themes, for the same reason as the collapse state and the fetch stamps:
      // they PERSIST. Without this a theme test inherits whatever the developer last picked, and a
      // test that applies a theme leaves it applied for the next run.
      Defaults[.lightTheme] = lightTheme
      Defaults[.darkTheme] = darkTheme
      if let appearance { Defaults[.appearance] = appearance }
      Defaults[.favouriteThemes] = favouriteThemes
      Defaults[.favouriteFamilies] = favouriteFamilies
      Defaults[.themeFavouritesOnly] = false
      // Unfocused-pane dimming, for the same reason as the themes: it PERSISTS in the real Dev
      // domain, and it decides whether the pane scrim, the terminal tab strip and the pane header render
      // at full contrast or 0.45 — so a developer who turns it off once silently rebaselines every later
      // fixture launch and every screenshot taken from one (issue #162 review).
      Defaults[.dimUnfocusedPanes] = dimUnfocusedPanes
      // Auto-even splits: same persistence trap, and it decides where every divider in a split lands
      // (issue #126) — an unpinned value rebaselines any test or screenshot that measures panes.
      Defaults[.autoResizeSplitsEvenly] = autoResizeSplitsEvenly
      // Title-bar tabs, for the same reason: hidden once (from the title bar's right-click menu), they'd stay hidden
      // for every later launch, and every test that reads or drags a tab would fail.
      Defaults[.showTitleBarTabs] = true
      // Program resume (#827), for the same reason: a test that turns it off and fails would leave
      // every later launch's restored panes as new shells.
      if !keepsResumePrograms { Defaults[.resumePrograms] = true }
      if let glassOpacity { Defaults[.glassOpacity] = glassOpacity }
      // The Agents lab (#754), for the same reason: off unless the launch asks for it on.
      Defaults[.agentsLab] = agentsLab
      // Agents' hooks (#768), for the same reason: never offered, installed nowhere. The fixture's
      // installer runs no CLI (`FixtureAgentHooks`), so nothing is installed for real either.
      Defaults[.agentHooks] = .notOffered
      Defaults[.agentHooksOnMac] = false
      Defaults[.agentHooksHosts] = []
      Defaults[.agentHooksRemoveEverywhere] = []
      // Pinned "already onboarded" for the same reason as `lightTheme`/`diffViewMode` above: the flag
      // PERSISTS in the real Dev `Defaults` domain, so a fresh machine with zero registered projects
      // would otherwise pop the onboarding wizard (issue #151) over e.g. `NewWorkroomDialogUITests`'
      // `-WorkroomUITestNoProjects 1` scenario. A test that wants onboarding itself passes
      // `-WorkroomUITestOnboarding show`, which `OnboardingGate` checks first. `onboardingSeed` (an
      // explicit true/false) wins when given — the persistence tests use it to seed a known starting
      // value; otherwise `onboardingRealGate` alone just skips this generic pin, leaving whatever's
      // already persisted (used on the SECOND launch of a relaunch pair, to read what the first one left).
      if let seed = onboardingSeed {
        Defaults[.hasCompletedOnboarding] = seed
      } else if !onboardingRealGate {
        Defaults[.hasCompletedOnboarding] = true
      }
    }

    /// The fake project list. Idempotent within a launch: the backing temp directories are created if
    /// missing so each target's terminal can start a shell. The project is reported as `git` so the
    /// sidebar's root row renders normally; no real VCS call is ever made (loading is short-circuited in `AppStore`, which
    /// also skips branch resolution for these paths).
    static func projects() -> [Project] {
      // Empty list for the no-projects scenario (issue #81 D3) — nothing to create or select.
      if noProjects { return [] }
      // The sidebar gallery's projects in place of the fixture's own.
      if SidebarGallery.isOn { return SidebarGallery.projects() }
      let vcs = "git"
      let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("workroom-uitest", isDirectory: true)
      let projectDir = base.appendingPathComponent(projectName, isDirectory: true)
      let workroomsBase = base.appendingPathComponent("workrooms", isDirectory: true)
      let workroomDir = workroomsBase.appendingPathComponent(workroomName, isDirectory: true)
      // A second workroom only for the drag/reorder scenario, so the tab bar has two chips to swap.
      let workroomDir2 = workroomsBase.appendingPathComponent(workroomName2, isDirectory: true)
      var dirs = [projectDir, workroomDir]
      // The on-disk dir keeps the short `workroomName` regardless (it's just a temp path); only the
      // MODEL's name — what the chip actually renders — swaps to the oversized value.
      var workrooms = [
        Workroom(
          name: longWorkroomName ? longWorkroomNameValue : workroomName, path: workroomDir.path,
          vcsName: vcs, warnings: [])
      ]
      if twoTabs {
        dirs.append(workroomDir2)
        workrooms.append(
          Workroom(name: workroomName2, path: workroomDir2.path, vcsName: vcs, warnings: []))
      }
      // Extra workrooms for the tab-bar overflow scenario (issue #129). `twoTabs` already contributes
      // `workroomName2`, so skip any name it seeded rather than listing a duplicate.
      for name in extraWorkroomNames where !workrooms.contains(where: { $0.name == name }) {
        let dir = workroomsBase.appendingPathComponent(name, isDirectory: true)
        dirs.append(dir)
        workrooms.append(Workroom(name: name, path: dir.path, vcsName: vcs, warnings: []))
      }
      // A scripted create's workroom, once it has made it (#483).
      if scriptedCreate, FileManager.default.fileExists(atPath: scriptedWorkroomDirectory.path) {
        workrooms.append(
          Workroom(
            name: scriptedWorkroomName, path: scriptedWorkroomDirectory.path, vcsName: vcs,
            warnings: []))
      }
      if railwayWorkroom {
        // A fixture launch reads no host's presence (its services are stand-ins), so `gone` says
        // what a read would have: the sandbox was destroyed outside Workroom (#629).
        if text("WorkroomUITestRailway") == "gone" {
          GoneHosts.record(.remote(railwayWorkroomHostID), gone: true)
        }
        workrooms.append(
          Workroom(
            name: railwayWorkroomName, path: "/root/\(projectName)", vcsName: vcs, warnings: [],
            host: HostDescriptor(
              driver: HostKind.railway.driver, provisioner: RemoteWorkrooms.provisioner,
              id: railwayWorkroomHostID,
              railway: RailwayHostRecord(
                projectID: "prj-uitest", environmentID: "env-uitest", sandboxID: "sbx-uitest",
                hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUITestUITestUITestUITestUITestUITe"))
          ))
      }
      // A real git repository for Find in Workroom (#904), as a workroom of its own: a `.git` in
      // `uitest-room` would switch its reads to real git and change what other tests see.
      let findDir = workroomsBase.appendingPathComponent(findWorkroomName, isDirectory: true)
      if findInWorkroom {
        dirs.append(findDir)
        workrooms.append(
          Workroom(name: findWorkroomName, path: findDir.path, vcsName: vcs, warnings: []))
      }
      for dir in dirs {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      }
      if findInWorkroom { seedFindInWorkroomRepository(findDir) }
      // Seed one real working-tree file matching a `changedFiles` entry (`Gemfile`), so the in-app
      // "Open File" (issue #117) renders actual content instead of `PlainFileViewer`'s "File
      // unavailable" placeholder — `ChangesPanelUITests` asserts the marker below is on screen.
      // Rewritten every launch, as the Markdown file below is: a copy an older build left, without
      // the tail `FileTabUITests` looks for, must not outlive a change to it.
      let seededGemfile = workroomDir.appendingPathComponent(seededFileName)
      try? seededFileContent.write(to: seededGemfile, atomically: true, encoding: .utf8)
      // Rewritten every launch, not written-if-absent: this content is an assertion fixture, so a stale
      // copy left in the temp dir by an older build must not silently outlive a change to it.
      let seededMarkdown = workroomDir.appendingPathComponent(seededMarkdownFileName)
      try? seededMarkdownContent.write(to: seededMarkdown, atomically: true, encoding: .utf8)
      if goToFile { seedGoToFileListing(workroomDir.path) }
      if binaryFile {
        try? Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x01, 0x02]).write(
          to: workroomDir.appendingPathComponent(binaryFileName))
      }
      return [Project(path: projectDir.path, vcs: vcs, workrooms: workrooms)]
    }

    // MARK: - Go to File (#903)

    /// When set (`-WorkroomUITestGoToFile 1`), the fixture workroom, which is no git repository,
    /// gets a listing of its own for Go to File to search: the two files seeded in it and a few
    /// that are only listed.
    static var goToFile: Bool { fixtureFlag && flag("WorkroomUITestGoToFile") }

    /// When set (`-WorkroomUITestBinaryFile 1`), the fixture workroom holds a binary file,
    /// `binaryFileName`, listed in Changes, so a file tab's placeholder and its actions (#906) are
    /// reachable. Opt-in, as it adds a Changes row other tests count.
    static var binaryFile: Bool { fixtureFlag && flag("WorkroomUITestBinaryFile") }

    // MARK: - Find in Workroom (#904)

    /// When set (`-WorkroomUITestFindInWorkroom 1`), the fixture project gets one more workroom,
    /// `findWorkroomName`, which is a real git repository holding a few files, one of them ignored,
    /// so Find in Workroom runs `git grep` through a real daemon.
    static var findInWorkroom: Bool { fixtureFlag && flag("WorkroomUITestFindInWorkroom") }

    /// The name of the workroom `findInWorkroom` adds.
    static let findWorkroomName = "uitest-find"

    /// The files `seedFindInWorkroomRepository` writes, by path in the repository.
    static let findInWorkroomFiles: [(path: String, content: String)] = [
      ("app/models/needle.rb", "class Needle\n  # marker\n  FIND_IN_WORKROOM_NEEDLE = 1\nend\n"),
      ("lib/other.rb", "FIND_IN_WORKROOM_NEEDLE_TOO = 2\n"),
      (".gitignore", ".env\n"),
      (".env", "FIND_IN_WORKROOM_NEEDLE=ignored\n"),
    ]

    /// Make `dir` a git repository holding `findInWorkroomFiles`. `git init` again is harmless; the
    /// files are rewritten every launch, so a stale copy never outlives a change to them.
    private static func seedFindInWorkroomRepository(_ dir: URL) {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      process.arguments = ["git", "init", "-q"]
      process.currentDirectoryURL = dir
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      if (try? process.run()) != nil { process.waitUntilExit() }
      for file in findInWorkroomFiles {
        let url = dir.appendingPathComponent(file.path)
        try? FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? file.content.write(to: url, atomically: true, encoding: .utf8)
      }
    }

    /// The binary file `binaryFile` seeds: the diff fixture reads it as binary too.
    static let binaryFileName = "binary.bin"

    /// The paths the Go to File fixture lists, beside the seeded files.
    static let goToFileListedPaths = [
      "app/models/user.rb", "app/models/account.rb", "app/controllers/users_controller.rb",
      "config/routes.rb", "lib/tasks/seed.rake",
    ]

    /// Hold the fixture workroom's listing in the shared store, pinned, so it is never listed:
    /// listing the folder would find no repository.
    private static func seedGoToFileListing(_ path: String) {
      let paths = [seededFileName, seededMarkdownFileName] + goToFileListedPaths
      guard case .tree(let tree) = FileTreeModel.build(paths.joined(separator: "\0"), unless: nil)
      else { return }
      Task { @MainActor in
        guard let location = try? await RepositoryLocation.local(path) else { return }
        FileListingStore.shared.seed(tree, for: location, pinned: true)
      }
    }

    // MARK: - Changes-inspector status

    /// Deterministic VCS status for the fixture **workroom** (`uitest-room`): a dirty git working tree
    /// on `feature/login` with a mix of root-level and nested changed files, so the Changes panel
    /// renders its flat file list (rows open `.gitWorktree` diffs) with no real repo — visual QA never
    /// has to touch (or expose) the developer's actual projects.
    static var workroomStatus: WorkroomStatus {
      WorkroomStatus(
        dirty: true,
        conflicted: conflicted,
        changedFiles: changedFiles,
        insertions: 411, deletions: 222,
        ci: .passing,
        branchForCI: "feature/login",
        // The many-changes repro scenario pairs a tall Changes list with an empty Pull Request.
        pr: manyChanges
          ? nil
          : PullRequestInfo(
            number: 42, title: "Add session login", state: .open, isDraft: false,
            url: "https://github.com/acme/app/pull/42", reviewDecision: .changesRequested,
            // A spread of reviewer states so the panel renders the aggregate header + every row kind:
            // a bot still generating (pending → no link), and two submitted reviews (approval +
            // changes-requested) that carry permalinks so the rows render as open-on-GitHub links.
            reviewers: [
              Reviewer(identity: .user(login: "copilot-pull-request-reviewer"), state: .requested),
              Reviewer(
                identity: .user(login: "iainad"), state: .approved,
                url: "https://github.com/acme/app/pull/42#pullrequestreview-1001"),
              Reviewer(
                identity: .user(login: "octocat"), state: .changesRequested,
                url: "https://github.com/acme/app/pull/42#pullrequestreview-1002"),
            ],
            // Mergeable + clean (issue #88) so the split "Merge" button renders in the fixture for
            // visual QA of its default/dropdown states.
            mergeable: true, mergeState: .clean),
        // All three "checked" stamps set so the inspector shows the seeded data, not "Checking…".
        lastChecked: Self.checkedAt, ciCheckedAt: Self.checkedAt, prCheckedAt: Self.checkedAt)
    }

    /// Deterministic status for the fixture **project root**: a clean git branch with passing CI — so
    /// the inspector renders the git header and the clean empty state.
    static var rootStatus: WorkroomStatus {
      WorkroomStatus(
        dirty: false, changedFiles: [], ci: .passing,
        branchForCI: "main",
        // No PR seeded here, so a `prCheckedAt` stamp makes the inspector show the "No pull request"
        // empty state (not "Checking…").
        lastChecked: Self.checkedAt, ciCheckedAt: Self.checkedAt, prCheckedAt: Self.checkedAt)
    }

    // MARK: - Notifications

    /// A deterministic notification history for the notification surfaces (the left-sidebar strip + the
    /// bell/`+N` popovers, issue #118). The fixture otherwise leaves it empty (real entries only arrive
    /// when a terminal emits an OSC notification), so this seeds a representative spread — a coalesced
    /// ×N entry, a wrapping two-line body, a title-only entry, and a body-only (titleless) one — across
    /// a range of ages so every row variant and the "time ago" line all get visual + UI-test coverage.
    ///
    /// Each entry carries a *synthetic* tab id, NOT the workroom's live tab: real notifications are
    /// raised for terminals you're NOT looking at, and the app dismisses the visible tab's history on
    /// focus (`dismissFocusedTerminalNotifications`) — keying these to the live tab would wipe them the
    /// instant the window activates. They keep the real `targetID`, so a row click still routes to the
    /// workroom (and dismisses by `notifID`); it just can't re-focus a tab that was never opened —
    /// exactly the graceful path a since-closed terminal already takes.
    static func notifications(targetID: TerminalTarget.ID) -> [WorkroomNotification] {
      let source = "\(projectName) / \(workroomName)"
      func note(_ ago: TimeInterval, _ title: String, _ body: String? = nil, count: Int = 1)
        -> WorkroomNotification
      {
        WorkroomNotification(
          id: UUID(), targetID: targetID, tabID: UUID(), source: source,
          title: title, body: body, date: Date().addingTimeInterval(-ago), count: count)
      }
      // Oldest first: the store appends chronologically and the panel reverses to newest-first, so the
      // most recent ("Build finished", just now) lands at the top.
      return [
        note(3600, "Tests passed", "All 248 specs green", count: 3),
        note(
          900, "Deploy blocked",
          "Branch protection: 1 required review still missing before this can merge to main."),
        note(120, "", "Background indexing finished"),
        note(45, "Lint clean"),
        note(2, "Build finished", "Workroom Dev compiled in 12.4s"),
      ]
    }

    /// The fixture's changed-file list: a small representative set, or a long one (`manyChanges`) so
    /// the Changes section overflows the inspector for the disclosure-animation repro. Under
    /// `conflicted` it also carries one `.conflicted` entry so the conflict badge has something to
    /// render (the other kinds stay, so a test can contrast conflicted against modified/added).
    private static var changedFiles: [ChangedFile] {
      var base = [
        ChangedFile(path: "Gemfile", change: .modified),
        ChangedFile(path: seededMarkdownFileName, change: .modified),  // drives the preview UI test
        ChangedFile(path: ".env.example", change: .added),
        ChangedFile(path: "app/models/user.rb", change: .modified),
        ChangedFile(path: "app/controllers/sessions_controller.rb", change: .added),
        ChangedFile(path: "config/routes.rb", change: .modified),
        ChangedFile(path: "test/models/user_test.rb", change: .added),
        // A DELETED source, so the pane title bar's "Open File" disabled state (there is no working
        // copy left to open — review D4) is assertable. Nothing else in this list is deleted.
        ChangedFile(path: "app/models/legacy_user.rb", change: .deleted),
      ]
      if conflicted {
        base.append(ChangedFile(path: conflictedFilePath, change: .conflicted))
      }
      if binaryFile {
        // First, so its row is in view: the list's last rows sit under History, where a click
        // opens a commit.
        base.insert(ChangedFile(path: binaryFileName, change: .added), at: 0)
      }
      if hugeChangeSet {
        // Comfortably past `CommitSheet.renderCap` (200).
        return base
          + (0..<250).map {
            ChangedFile(path: "vendor/bundle/gems/pkg-\($0)/lib/pkg.rb", change: .untracked)
          }
      }
      guard manyChanges else { return base }
      let extra = (0..<20).map {
        ChangedFile(path: "app/views/layouts/v\($0).html.erb", change: .modified)
      }
      return base + extra
    }

    /// A fixed timestamp for the seeded statuses' "last checked" stamps (deterministic; the value
    /// isn't displayed, only its non-nil-ness gates the loading state).
    private static let checkedAt = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Diff content (issue #66)

    /// A deterministic canned diff for the diff viewer in fixture mode — so the UI tests render a real
    /// `DiffViewer` without shelling out to git against the fake temp directory. The content encodes
    /// the file path and the `DiffSource` (git worktree / commit) so a test can assert it
    /// opened the *right* file's diff from the *right* revision. Two paths get special states for
    /// coverage: `binary.bin` → binary, `clean.txt` → empty.
    ///
    /// Ruby files get a diff whose new-side lines are exactly `rubyFileContent(for:)` (a small Ruby
    /// snippet), so the real highlight pipeline (detect → parse → map) runs against canned content and
    /// the syntax-highlight UI test can assert colour was applied. The tag line is a Ruby comment, so
    /// the existing revision-tag assertions still hold. Non-Ruby paths keep a generic diff with no
    /// matching content, so they exercise the plain (highlight-skipped) fallback.
    static func diff(for descriptor: DiffDescriptor) -> DiffResult {
      let name = (descriptor.path as NSString).lastPathComponent
      if name == "binary.bin" { return .binary }
      if name == "clean.txt" { return .empty }
      if name == "huge.css" { return hugeDiff() }
      let tag = sourceTag(descriptor.source)
      if SyntaxLanguage.grammar(forPath: descriptor.path) == .ruby {
        return .diff(UnifiedDiff.parse(rubyDiffText(tag: tag, path: descriptor.path)))
      }
      let raw = """
        diff --git a/\(descriptor.path) b/\(descriptor.path)
        @@ -1,4 +1,5 @@
         context line one
        -removed old line
        +added line for \(tag)
        +marker \(descriptor.path)
         context line two
         context line three
        """
      return .diff(UnifiedDiff.parse(raw))
    }

    /// A large synthetic diff for the WORKROOM-2T hang-regression test (`DiffViewerLazyRenderingTests`):
    /// many separate hunks (not one giant hunk, to exercise the `ForEach`-in-`ForEach`-in-`List` nesting
    /// the real diff has) of long, no-whitespace-to-wrap-on lines — the minified-CSS shape that actually
    /// reproduced the App Hang. Defaults to exactly `UnifiedDiff.parse`'s 2000-line cap. Reached only via
    /// the `huge.css` magic path, so no other fixture path is affected.
    static func hugeDiff(hunkCount: Int = 20, linesPerHunk: Int = 100) -> DiffResult {
      var text = ""
      var newStart = 1
      for h in 0..<hunkCount {
        text += "@@ -0,0 +\(newStart),\(linesPerHunk) @@\n"
        for l in 0..<linesPerHunk {
          let n = h * linesPerHunk + l
          let hex = String(format: "%06x", n % 0xFF_FFFF)
          text +=
            "+.class-\(n){color:#\(hex);font-family:\"Barlow Condensed\",sans-serif;"
            + "src:url(/fonts/barlow-condensed-700.woff2) format(\"woff2\");"
            + "padding:0;margin:0;display:block;position:relative;z-index:1}\n"
        }
        newStart += linesPerHunk
      }
      return .diff(UnifiedDiff.parse(text))
    }

    /// Canned new-side file content for highlighting in fixture mode (mirrors `DiffResolver
    /// .fileContent`). Ruby files return a snippet whose lines match the Ruby diff above; everything
    /// else returns `nil` so it renders plain.
    static func fileContent(for descriptor: DiffDescriptor) -> String? {
      guard SyntaxLanguage.grammar(forPath: descriptor.path) == .ruby else { return nil }
      return rubyFileContent(tag: sourceTag(descriptor.source), path: descriptor.path)
    }

    private static func sourceTag(_ source: DiffSource) -> String {
      switch source {
      case .gitWorktree: return "git-worktree"
      case .commit(let id): return "commit-\(id)"
      case .unsaved: return "unsaved"
      }
    }

    /// The Ruby snippet that is the new-side file (no trailing newline; matches the diff's new lines).
    private static func rubyFileContent(tag: String, path: String) -> String {
      """
      class SessionsManager
        # added line for \(tag)
        # marker \(path)
        def call
          authenticate
        end
      end
      """
    }

    /// A unified diff whose new side is exactly `rubyFileContent` — line 1 + 4–7 context, lines 2–3
    /// additions (carrying the revision tag + path), plus one deletion (old side only → renders plain,
    /// proving deletions are never highlighted).
    private static func rubyDiffText(tag: String, path: String) -> String {
      """
      diff --git a/\(path) b/\(path)
      @@ -1,6 +1,7 @@
       class SessionsManager
      -  # removed \(tag)
      +  # added line for \(tag)
      +  # marker \(path)
         def call
           authenticate
         end
       end
      """
    }

    /// The canned VCS backend for History + changeset detail in fixture mode (issue #59). The fake
    /// workroom dirs aren't real repos, so `HistoryModel` / `ChangesetDetailView` read from this instead
    /// of the repository router — the History → changeset click-through then runs hermetically.
    static let vcsProvider: LocalVCSProviding = FixtureVCSProvider()

    /// The fixture's reader for `root`: a real repository's own history (a terminal's followed
    /// repository, which the test's shell makes), else the canned `vcsProvider` for the fixture's
    /// paths, which are plain temp folders.
    @Sendable static func vcsReader(for root: URL) -> LocalVCSProviding {
      let git = root.appendingPathComponent(".git").path
      return FileManager.default.fileExists(atPath: git) ? GitProvider() : vcsProvider
    }
  }

  /// Deterministic `LocalVCSProviding` for UI-test fixture mode (see `UITestFixture.vcsProvider`). Per-file
  /// diffs are NOT sourced here: `DiffViewer` serves `UITestFixture.diff(for:)` directly in fixture
  /// mode, so `fileDiff` is only a protocol stub.
  struct FixtureVCSProvider: LocalVCSProviding {
    /// The same canned status the fixture's own status path serves, so a fixture run reading through
    /// the provider sees what one reading `UITestFixture.workroomStatus` sees. Implemented rather
    /// than defaulted on the protocol: a default would let a REAL backend that forgot this method
    /// silently report every workroom clean.
    func workingStatus(root: URL) throws -> WorkroomStatus {
      UITestFixture.workroomStatus
    }

    /// Four newest-first commits; the first carries the `main` ref, so the History rows exercise the
    /// ref chip.
    static let commits: [VCSCommit] = {
      let author = VCSAuthor(name: "Ada Fixture", email: "ada@example.com")
      return (1...4).map { (n: Int) -> VCSCommit in
        let base: TimeInterval = 1_700_000_000
        let ts = Date(timeIntervalSince1970: base - TimeInterval(n * 3600))
        let refs: [String] = n == 1 ? ["main"] : []
        let parents: [String] = n < 4 ? ["fixturecommit\(n + 1)"] : []
        // Push state covers all three cases, so the History pane shows EXACTLY ONE badge: commit 2 is
        // the only `.unpushed` row, commit 3 is pushed, commits 1 and 4 are unknown.
        let push: VCSPushState = n == 2 ? .unpushed : (n == 3 ? .pushed : .unknown)
        return VCSCommit(
          commitID: "fixturecommit\(n)", shortID: "fixc000\(n)",
          summary: "Fixture commit \(n)",
          body: n == 1 ? "Extended fixture description.\nA second line of detail." : "",
          authors: [author], timestamp: ts, refs: refs, parentIDs: parents, pushState: push)
      }
    }()

    /// One origin branch, so the badge tooltips name it rather than counting.
    static let pushScope = VCSPushScope(refName: "origin/main", count: 1)

    /// A large synthetic page for `-WorkroomUITestManyCommits <n>` — newest-first, spread
    /// over seven author emails so several distinct avatars (and their MD5/Gravatar work) are in play.
    ///
    /// Deliberately built only when the flag is set, and deliberately NOT mixed with `commits`: the
    /// default four-row page is depended on EXACTLY by `HistoryPushStateUITests` (one badge), so it
    /// must stay byte-identical when the flag is absent.
    static func manyCommits(_ count: Int) -> [VCSCommit] {
      let base: TimeInterval = 1_700_000_000
      return (0..<count).map { (n: Int) -> VCSCommit in
        let author = VCSAuthor(name: "Author \(n % 7)", email: "author\(n % 7)@example.com")
        return VCSCommit(
          commitID: String(format: "stress%034x", n), shortID: String(format: "s%07x", n),
          summary: "Stress commit \(n)", body: "", authors: [author],
          timestamp: Date(timeIntervalSince1970: base - TimeInterval(n * 60)), refs: [],
          parentIDs: n + 1 < count ? [String(format: "stress%034x", n + 1)] : [],
          pushState: .unknown)
      }
    }

    /// The page `log` serves, so `changeset` resolves the same commits it lists.
    private static var history: [VCSCommit] {
      UITestFixture.manyCommits > 0 ? manyCommits(UITestFixture.manyCommits) : commits
    }

    func log(root: URL, limit: Int) throws -> VCSHistoryPage {
      let all = Self.history
      let slice = Array(all.prefix(limit))
      return VCSHistoryPage(
        commits: slice, reachedEnd: slice.count >= all.count, pushScope: Self.pushScope)
    }

    func changeset(root: URL, commitID: String) async throws -> VCSChangeset {
      // From the page `log` served. Searching only `commits` made every stress row open
      // `fixturecommit1`'s detail, so no test could see which commit a click had opened.
      let commit = Self.history.first { $0.commitID == commitID } ?? Self.commits[0]
      let files = [
        VCSChangedFile(path: "src/session.rb", oldPath: nil, kind: .modified),
        VCSChangedFile(path: "docs/notes.txt", oldPath: nil, kind: .added),
        // A moved file, so the `old → new` path line has something to render.
        VCSChangedFile(path: "lib/moved.rb", oldPath: "src/moved.rb", kind: .renamed),
      ]
      return VCSChangeset(
        commit: commit, fullMessage: commit.summary + "\n\nFixture commit body.", files: files,
        isMerge: false, insertions: 24, deletions: 8, pushScope: Self.pushScope)
    }

    func fileDiff(root: URL, commitID: String, path: String) async throws -> String {
      "diff --git a/\(path) b/\(path)\n@@ -1 +1 @@\n-old\n+new\n"
    }

    func workingFileDiff(root: URL, path: String) async throws -> String {
      "diff --git a/\(path) b/\(path)\n@@ -1 +1 @@\n-old\n+new\n"
    }

    // Highlighting content is served by `UITestFixture.fileContent` in fixture mode, not the provider.
    func fileContent(root: URL, rev: String, path: String) async throws -> String? { nil }
    func commitParentFileContent(root: URL, commitID: String, path: String) async throws -> String?
    {
      nil
    }
    func workingBaseFileContent(root: URL, path: String) async throws
      -> String?
    { nil }

    func currentRef(root: URL) async throws -> VCSRef {
      VCSRef(name: "main", kind: .branch)
    }
  }

  /// The inline agent backend used under `-WorkroomUITestCodingAgentStub`: returns a canned envelope with no
  /// network, so the XCUITest exercises the real capture + banner without hitting `claude`/`codex`.
  struct StubCodingAgentRunner: CodingAgentRunning {
    let envelope: String

    func diagnoseInline(
      systemPrompt: String?, model: String?, prompt: String, cwd: String, timeout: TimeInterval
    ) async -> CodingAgentRunOutcome {
      .success(stdout: envelope)
    }
  }

  /// The `LocalVCSWriting` used under `-WorkroomUITestFixture`: serves the seeded `UITestFixture.remoteState`
  /// and answers every action without running git.
  ///
  /// What no other tier can see is the button→engine seam: whether clicking "Push origin" actually asks
  /// for a push, whether the confirmation dialog swallows the click, and whether a second click while one
  /// is in flight is dropped. The engine's own correctness is covered by `VCSRemoteIntegrationTests`
  /// against real repos.
  ///
  /// A test process can't reach into this actor, so assertions read the seam out of the RENDERED state
  /// instead: `delay` makes the in-flight label ("Pushing…") observable, and `-WorkroomUITestSyncFailure`
  /// makes the failed action's own label the one shown — both of which name the action that was
  /// requested, in the accessibility tree, without a side channel.
  actor FixtureVCSWriter: LocalVCSWriting {
    /// Set for `-WorkroomUITestSyncFailure`, so the error tier renders.
    private let failing: Bool
    /// Delays each action so the in-flight state is observable rather than instantaneous. Zero unless a
    /// test opts in with `-WorkroomUITestSlowVCS 1` (`UITestFixture.slowVCSActions`).
    private let delay: TimeInterval

    /// 2.5s when slowed, not a token delay: XCUITest's predicate expectations poll roughly once a
    /// second, so a sub-second action completes between samples and the in-flight state is never
    /// observed — the test then fails claiming the state never rendered when it rendered and passed.
    init(
      failing: Bool = UITestFixture.syncFailure,
      delay: TimeInterval = UITestFixture.slowVCSActions ? 2.5 : 0
    ) {
      self.failing = failing
      self.delay = delay
    }

    func remoteState(path: String, projectRoot: String) async -> VCSRemoteResolution {
      if UITestFixture.syncReadFailure { return .failed(.locked(nil)) }
      // A real repository (a terminal's followed one, which the test's shell makes) reads its own
      // branch and sync state, as `vcsReader(for:)` reads its history; the fixture's own paths
      // are plain temp folders, which serve the seeded state. Actions stay canned either way.
      if FileManager.default.fileExists(atPath: path + "/.git") {
        return await CLIVCSWriter(
          runner: StatusCommandRunner(), makeProvider: { _ in GitProvider() }, gate: .shared
        ).remoteState(path: path, projectRoot: projectRoot)
      }
      return UITestFixture.remoteState.map { .state($0) } ?? .absent
    }

    func fetch(path: String, projectRoot: String, remote: String) async -> VCSRemoteActionResult {
      await record(.fetch)
    }

    func push(
      path: String, projectRoot: String, current: VCSRef, remote: String, setUpstream: Bool
    ) async -> VCSRemoteActionResult {
      await record(.push)
    }

    func pullRebase(
      path: String, projectRoot: String, current: VCSRef, remote: String, tracking: VCSTracking?
    ) async -> VCSRemoteActionResult {
      await record(.pull)
    }

    func abortRebase(path: String, projectRoot: String) async -> VCSRemoteActionResult {
      await record(.abortRebase)
    }

    /// Answers the commit without running git, so the sheet's own seam — selection → button
    /// count → request, and the in-flight and failure states — is exercisable hermetically. The write's
    /// real semantics are covered against throwaway repos in `VCSCommitIntegrationTests`, which is the
    /// only tier that can see them.
    func commit(path: String, projectRoot: String, request: VCSCommitRequest) async
      -> VCSCommitResult
    {
      if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
      return failing
        ? .failed(.hookRejected("fixture: pre-commit hook declined\nlint: 2 problems"))
        : .ok(summary: CLIVCSWriter.commitSummary(request.mode), revision: "fixture01")
    }

    private func record(_ action: VCSRemoteAction) async -> VCSRemoteActionResult {
      if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
      return failing
        ? .failed(.authRequired("fixture: authentication refused"))
        : .ok(summary: "fixture \(action.rawValue)")
    }
  }

  /// The CLI under `-WorkroomUITestScriptedCreate 1` (#483): the real one for everything but a local
  /// create, which it plays out over a few seconds, as `workroom create --json` would report it: the
  /// fetch skipped, the worktree, "created", then a six-second setup script. The workroom it makes
  /// is a directory `UITestFixture.projects()` lists once it exists.
  final class ScriptedCreateCLI: WorkroomCLIProtocol {
    static let shared = ScriptedCreateCLI()
    private let base = WorkroomCLI.shared

    private init() {
      // A workroom a previous launch made would otherwise be listed before this one creates it.
      try? FileManager.default.removeItem(at: UITestFixture.scriptedWorkroomDirectory)
    }

    func list(warnings: String, project: String?) async throws -> ListResponse {
      try await base.list(warnings: warnings, project: project)
    }

    func addProject(_ path: String, create: Bool) async throws -> String {
      try await base.addProject(path, create: create)
    }

    func create(
      project: String, onLog: (@Sendable (String) -> Void)?,
      onReady: (@Sendable (String, String, Bool) -> Void)?
    ) async throws -> CreateResponse {
      throw WorkroomCLIError.cli(kind: "Unsupported", message: "the scripted create reports steps")
    }

    func create(project: String, onEvent: @escaping @Sendable (StreamEvent) -> Void) async throws
      -> CreateResponse
    {
      let name = UITestFixture.scriptedWorkroomName
      let path = UITestFixture.scriptedWorkroomDirectory.path
      func step(_ id: String, _ state: String, _ detail: String? = nil) {
        onEvent(
          StreamEvent(
            type: "step", phase: nil, text: nil, name: nil, path: nil, setup: nil, id: id,
            state: state, detail: detail))
      }
      func log(_ text: String, _ id: String) {
        onEvent(
          StreamEvent(
            type: "log", phase: "setup", text: text, name: nil, path: nil, setup: nil, step: id))
      }
      step("fetch", "skipped", "No remote to fetch from")
      step("worktree", "running")
      log("$ git worktree add -b workroom/\(name) \(path)", "worktree")
      try await Task.sleep(for: .seconds(1.5))
      try FileManager.default.createDirectory(
        at: UITestFixture.scriptedWorkroomDirectory, withIntermediateDirectories: true)
      log("Preparing worktree (new branch 'workroom/\(name)')", "worktree")
      step("worktree", "done")
      onEvent(
        StreamEvent(
          type: "created", phase: nil, text: nil, name: name, path: path, setup: true, warning: ""))
      step("script", "running")
      // Long enough that a slow CI runner still sees it mid-run: the test reads several elements
      // after the script's row shows before it checks Done isn't offered yet.
      for line in ["Installing dependencies…", "Done."] {
        try await Task.sleep(for: .seconds(3))
        log(line, "script")
      }
      step("script", "done")
      return CreateResponse(name: name, path: path, vcs: "git", project: project)
    }

    func delete(name: String, project: String, onLog: (@Sendable (String) -> Void)?) async throws {
      try await base.delete(name: name, project: project, onLog: onLog)
    }

    func deleteProject(
      _ path: String, withWorkrooms: Bool, fromDisk: Bool, onLog: (@Sendable (String) -> Void)?
    ) async throws -> [URL] {
      try await base.deleteProject(
        path, withWorkrooms: withWorkrooms, fromDisk: fromDisk, onLog: onLog)
    }
  }

  extension AppServices {
    /// The UI-test fixture's services (`-WorkroomUITestFixture 1`): the scripted CLI when a test asks
    /// for it, the seeded repositories' reader and writer, canned diffs, and seeded statuses, since the
    /// fixture's paths are temp directories, not repositories, and any delay a test asks for on a
    /// followed folder's lookup. Everything else stays live.
    @MainActor static var fixture: AppServices {
      var services = AppServices.live
      services.cli = UITestFixture.scriptedCreate ? ScriptedCreateCLI.shared : WorkroomCLI.shared
      services.vcsReader = UITestFixture.vcsReader(for:)
      services.vcsWriter = { _ in FixtureVCSWriter() }
      // An automatic fetch would race whatever the test is asserting, so it never runs.
      services.makeRemoteState = {
        RemoteStateModel(
          makeWriter: { _ in FixtureVCSWriter() }, debounce: 0, ttl: 0,
          autoFetchInterval: .greatestFiniteMagnitude)
      }
      services.cannedDiffs = CannedDiffs(
        diff: UITestFixture.diff(for:), fileContent: UITestFixture.fileContent(for:))
      services.seededStatuses = {
        SeededStatuses(
          root: UITestFixture.rootStatus, workroom: UITestFixture.workroomStatus,
          gitHubCLI: UITestFixture.ghStatus)
      }
      services.followedLookupDelay = UITestFixture.followedLookupDelay
      return services
    }
  }

#endif
