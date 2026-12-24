import AppKit
import DaemonConnection
import Defaults
import Observation
import WorkroomDomain
import WorkroomSystem
import WorkroomWire
import XCTest

@testable import Workroom

/// Store-level tests for the per-project "Run command" feature (issue #7). They drive a real,
/// non-singleton `AppStore` with the terminal factory seam overridden (so no live PTY) and capture
/// the command string handed to `makeView` to assert the shell wrap. Run-state lives on the store
/// (OV-A), so it's all inspectable here; the libghostty `command`/child-exit behaviour itself is
/// verified live (T1), and the toolbar/menu/sidebar wiring via XCUITest (T13).
@MainActor
final class RunCommandTests: XCTestCase {
  private var captured: [String?] = []
  private var signals: [(TerminalTarget.ID, RunSignal)] = []
  /// Windows registered on `WindowRegistry.shared` by the owner-focus test below — unlike every
  /// other test here, that one exercises the real singleton (not an injectable instance), so
  /// registrations must be unwound in `tearDown` (not just at the end of the test body) or a failed
  /// assertion could leak a stale registration into a later test (issue #127).
  private var registeredWindows: [NSWindow] = []

  override func setUp() async throws {
    try await super.setUp()
    captured = []
    signals = []
    Defaults[.runCommands] = [:]
  }

  override func tearDown() async throws {
    Defaults[.runCommands] = [:]
    for window in registeredWindows { WindowRegistry.shared.unregister(window: window) }
    registeredWindows = []
    try await super.tearDown()
  }

  /// `runCommands`: the app's run commands, for tests of two windows that must share them.
  private func makeStore(_ projects: [Project], runCommands: RunCommands? = nil) -> AppStore {
    let store = AppStore(runCommands: runCommands)
    // No close-confirm modal in a unit test. Per store, NOT via `Defaults[.confirmOnCloseTerminal]`:
    // parallel workers share one UserDefaults domain, so writing that key reached into the other
    // close-behaviour classes mid-body (see `AppStore.confirmOnCloseOverrideForTesting`).
    store.confirmOnCloseOverrideForTesting = false
    store.terminals.makeView = { [weak self] _, cwd, command in
      self?.captured.append(command)
      return GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.runCommand.signalSupervisorForTesting = { [weak self] sig, id in
      self?.signals.append((id, sig))
      return .delivered
    }
    store.projectStore.projects = projects
    return store
  }

  /// A `makeStore` variant whose supervisor seam always answers that the daemon holds no such
  /// session (dead supervisor), forcing `restartRunCommand` to take the respawn path rather than
  /// the signal path.
  private func makeStoreDeadSupervisor(_ projects: [Project]) -> AppStore {
    let store = AppStore()
    store.confirmOnCloseOverrideForTesting = false  // as in `makeStore`: never a modal
    store.terminals.makeView = { [weak self] _, cwd, command in
      self?.captured.append(command)
      return GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
    }
    store.runCommand.signalSupervisorForTesting = { [weak self] sig, id in
      self?.signals.append((id, sig))
      return .gone
    }
    store.projectStore.projects = projects
    return store
  }

  private func project(_ path: String, workrooms: [String]) -> Project {
    Project(
      path: path, vcs: "git",
      workrooms: workrooms.map {
        Workroom(name: $0, path: "\(path)/\($0)", vcsName: "workroom/\($0)", warnings: [])
      })
  }

  private func target(_ store: AppStore, _ project: String, _ name: String) -> TerminalTarget {
    store.target(for: .workroom(project: project, name: name))!
  }

  /// The run terminal's surface view (so a test can simulate supervisor exit via `handleChildExited`).
  private func runView(_ store: AppStore, _ target: TerminalTarget) -> GhosttySurfaceView? {
    store.runCommand.runTabID(for: target.id).flatMap {
      store.terminals.surface(store.terminals.tab($0, for: target))
    }
  }

  /// Give the run tab a session where its window's helper gave it none, as a daemon would have.
  private func giveRunSession(_ store: AppStore, _ target: TerminalTarget) {
    guard let tab = store.runCommand.runTabID(for: target.id),
      store.terminals.sessionID(forTab: tab, inTarget: target.id) == nil
    else { return }
    store.terminals.giveSession(UUID(), toTab: tab, in: target)
  }

  // MARK: Storage

  func testRunConfigRoundTripAndRemoval() {
    let store = makeStore([])
    let config = RunConfig(command: "npm run dev", autoRun: true)
    store.runCommands.setRunConfig(config, forProject: "/a")
    XCTAssertEqual(store.runCommands.runConfig(forProject: "/a"), config)
    XCTAssertTrue(store.runCommands.hasRunCommand(forProject: "/a"))

    // A blank command with auto-run off removes the entry (no dead keys).
    store.runCommands.setRunConfig(.empty, forProject: "/a")
    XCTAssertEqual(store.runCommands.runConfig(forProject: "/a"), .empty)
    XCTAssertNil(Defaults[.runCommands]["/a"])
    XCTAssertFalse(store.runCommands.hasRunCommand(forProject: "/a"))
  }

  func testSetRunConfigTrimsCommand() {
    let store = makeStore([])
    store.runCommands.setRunConfig(
      RunConfig(command: "  bin/dev  ", autoRun: false), forProject: "/a")
    XCTAssertEqual(store.runCommands.runConfig(forProject: "/a").command, "bin/dev")
  }

  // MARK: Start

  /// A run is a run session (#522): its tab carries the project's command for the daemon, which
  /// runs it under the run supervisor in the login shell (`workroomd run-supervisor`, whose shell
  /// choice and wrap the daemon's own tests pin), never in the tab's own process.
  func testStartRunCommandOpensARunSession() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")

    store.startRunCommand(for: t)

    XCTAssertNotNil(store.runCommand.runTabID(for: t.id))
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(captured.last, "echo hi")
    XCTAssertEqual(runView(store, t)?.isRunSession, true)
  }

  /// An Investigate tab's agent runs in its own process: it is not a run session.
  func testAnInvestigateTabIsNotARunSession() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let tab = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: nil, codingAgentSetting: "auto")
    XCTAssertEqual(store.terminals.surface(tab)?.isRunSession, false)
  }

  func testStartIsNoOpWithoutCommand() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    XCTAssertNil(store.runCommand.runTabID(for: t.id))
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// Issue #127: ⌘R/toolbar Run on a target with no run command configured must not silently
  /// no-op — it should open the project's settings with a warning. This is the mandatory
  /// regression test for `runOrFocusRunCommand`'s `.armed/.none` branch: none of this file's other
  /// `runOrFocusRunCommand()` calls exercise the no-command case (they all pre-configure a command).
  func testRunOrFocusPresentsProjectSettingsWithWarningWhenNoCommand() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.runOrFocusRunCommand()

    XCTAssertNil(
      store.runCommand.runTabID(for: t.id), "must not start anything without a configured command")
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
    let pending = try! XCTUnwrap(store.modals.pendingProjectSettings)
    XCTAssertEqual(pending.project.path, "/a")
    XCTAssertTrue(pending.showsRunWarning)
  }

  func testPendingProjectSettingsDefaultsNoWarning() {
    let p = project("/a", workrooms: [])
    XCTAssertFalse(PendingProjectSettings(project: p).showsRunWarning)
  }

  /// Found by the Testing specialist: every other test here stops at "the sheet opens" or "no
  /// warning shown" — none confirmed the fix's actual payoff, that configuring a command from the
  /// warned sheet lets a subsequent ⌘R really run it.
  func testRunOrFocusStartsAfterConfiguringCommandFromTheWarnedSheet() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.runOrFocusRunCommand()
    XCTAssertNotNil(store.modals.pendingProjectSettings)

    // Simulates the request handed to Settings ▸ Projects, and a command saved there.
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    store.modals.pendingProjectSettings = nil

    store.runOrFocusRunCommand()

    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// Value: protects=a run command saved in Settings ▸ Projects (or any window) re-renders every
  /// window's Run controls; fails_when=a window reading the config isn't told it changed;
  /// why_new=Settings has no store of its own; seam=a shared RunCommands; no_claim=the toolbar's
  /// rendering
  func testARunCommandSavedFromSettingsReachesEveryWindow() {
    let shared = RunCommands()
    let window = AppStore(runCommands: shared)
    let changed = observeChange { _ = window.runCommands.hasRunCommand(forProject: "/a") }

    shared.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")

    XCTAssertTrue(changed.happened, "a window showing the run command wasn't told it changed")
    XCTAssertTrue(window.runCommands.hasRunCommand(forProject: "/a"))
  }

  /// Issue #127-eng-4 (outside-voice review): the owner-elsewhere branch takes precedence over the
  /// new no-command branch, and unlike every other test in this file, it exercises the real
  /// `WindowRegistry.shared` singleton, which registers each window with the two windows' shared
  /// `RunCommands` — registrations are unwound in `tearDown` via `registeredWindows`.
  func testRunOrFocusFocusesOwnerWindowInsteadOfStartingDuplicate() {
    let runCommands = RunCommands()
    let ownerStore = makeStore([project("/a", workrooms: ["main"])], runCommands: runCommands)
    ownerStore.runCommands.setRunConfig(
      RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let ownerTarget = target(ownerStore, "/a", "main")
    ownerStore.startRunCommand(for: ownerTarget)  // owner is now actually running this target

    let selectingStore = makeStore([project("/a", workrooms: ["main"])], runCommands: runCommands)
    let selectingTarget = target(selectingStore, "/a", "main")
    selectingStore.selectedTargetID = .workroom(project: "/a", name: "main")

    let winOwner = NSWindow()
    let winSelecting = NSWindow()
    WindowRegistry.shared.register(window: winOwner, store: ownerStore)
    WindowRegistry.shared.register(window: winSelecting, store: selectingStore)
    registeredWindows = [winOwner, winSelecting]

    selectingStore.runOrFocusRunCommand()

    XCTAssertNil(
      selectingStore.runCommand.runTabID(for: selectingTarget.id),
      "must not start a duplicate run — the owner window already runs it (issue #70)")
    XCTAssertNil(
      selectingStore.modals.pendingProjectSettings,
      "owner-elsewhere takes precedence over the no-command branch — no project settings either")
  }

  // MARK: Per-target Run (issue #139)

  /// The whole reason `runOrFocusRunCommand(for:)` exists. Each workroom pane now owns a Run button, so
  /// pressing one on a co-displayed but non-selected split member must run THAT workroom's command —
  /// the selection-scoped door would silently have run the selected one instead.
  func testRunOrFocusForTargetActsOnThePassedTargetNotTheSelection() {
    let store = makeStore([project("/a", workrooms: ["main", "other"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let selected = target(store, "/a", "main")
    let pressed = target(store, "/a", "other")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.runOrFocusRunCommand(for: pressed)

    XCTAssertTrue(
      store.runCommand.isRunCommandRunning(for: pressed.id),
      "the pressed workroom should be running")
    XCTAssertNil(
      store.runCommand.runTabID(for: selected.id),
      "the SELECTED workroom must be untouched — that was the bug this overload fixes")
  }

  /// Pressing Run on a non-selected member also raises it. Without this, `.running`'s focus branch
  /// switches a tab inside a dimmed, non-focused pane and the click looks like it did nothing.
  func testRunOrFocusForTargetRaisesThePressedPane() {
    let store = makeStore([project("/a", workrooms: ["main", "other"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.runOrFocusRunCommand(for: target(store, "/a", "other"))

    XCTAssertEqual(store.selectedTargetID, .workroom(project: "/a", name: "other"))
    XCTAssertEqual(store.selectedProjectID, "/a")
  }

  /// `isEditingTextField` guards the AMBIENT ⌘R — it must not reach a deliberate button click. The
  /// guard lives on the selection-scoped overload only, so the per-target one runs regardless of what
  /// holds first responder. Proven here by driving the overload directly (a unit test can't make a real
  /// field editor first responder, which is exactly why this seam has to be structural, not conditional).
  func testRunOrFocusForTargetIgnoresTheTextFieldGuard() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = nil  // no selection at all: the ⌘R path would bail here

    store.runOrFocusRunCommand(for: t)

    XCTAssertTrue(
      store.runCommand.isRunCommandRunning(for: t.id),
      "a button press carries its own target and must not depend on the selection")
  }

  /// A missing directory is refused on the per-target path too, not just via the selection.
  func testRunOrFocusForTargetRefusesAMissingWorkroom() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let live = target(store, "/a", "main")
    let missing = TerminalTarget(
      id: live.id, title: live.title, path: live.path, isMissing: true)

    store.runOrFocusRunCommand(for: missing)

    XCTAssertNil(store.runCommand.runTabID(for: missing.id))
  }

  /// The single-owner-across-windows hop keys on the PASSED target. Same scenario as
  /// `testRunOrFocusFocusesOwnerWindowInsteadOfStartingDuplicate`, but pressed on a workroom that isn't
  /// the selection — the branch reads `runStates[target.id]`, so a regression that reverted it to the
  /// selection would fork a second dev server on the same port.
  func testRunOrFocusForTargetChecksOwnerForThePassedTarget() {
    let runCommands = RunCommands()
    let ownerStore = makeStore(
      [project("/a", workrooms: ["main", "other"])], runCommands: runCommands)
    ownerStore.runCommands.setRunConfig(
      RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    ownerStore.startRunCommand(for: target(ownerStore, "/a", "other"))

    let pressingStore = makeStore(
      [project("/a", workrooms: ["main", "other"])], runCommands: runCommands)
    let pressed = target(pressingStore, "/a", "other")
    pressingStore.selectedTargetID = .workroom(project: "/a", name: "main")

    let winOwner = NSWindow()
    let winPressing = NSWindow()
    WindowRegistry.shared.register(window: winOwner, store: ownerStore)
    WindowRegistry.shared.register(window: winPressing, store: pressingStore)
    registeredWindows = [winOwner, winPressing]

    pressingStore.runOrFocusRunCommand(for: pressed)

    XCTAssertNil(
      pressingStore.runCommand.runTabID(for: pressed.id),
      "the other window already runs THIS workroom — no duplicate (issue #70)")
  }

  /// Value: protects=a closed window's run stops counting as the workroom's owner, so another
  /// window's Run starts its own (#70); fails_when=RunCommands still counts a window WindowRegistry
  /// dropped; why_new=RunCommands keeps its own list of the registered windows; seam=a local
  /// WindowRegistry; no_claim=the run's own stop when its window closes.
  func testAClosedWindowNoLongerOwnsItsWorkroomsRun() {
    let runCommands = RunCommands()
    let registry = WindowRegistry()
    let ownerStore = makeStore([project("/a", workrooms: ["main"])], runCommands: runCommands)
    ownerStore.runCommands.setRunConfig(
      RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    ownerStore.startRunCommand(for: target(ownerStore, "/a", "main"))
    let pressingStore = makeStore([project("/a", workrooms: ["main"])], runCommands: runCommands)
    let id = target(pressingStore, "/a", "main").id
    let winOwner = NSWindow()
    let winPressing = NSWindow()
    registry.register(window: winOwner, store: ownerStore)
    registry.register(window: winPressing, store: pressingStore)
    XCTAssertTrue(
      runCommands.runOwner(for: id, excluding: pressingStore.runCommand) === ownerStore.runCommand,
      "precondition: the owner window runs it")

    registry.unregister(window: winOwner)

    XCTAssertNil(runCommands.runOwner(for: id, excluding: pressingStore.runCommand))
  }

  /// The command goes to the daemon as typed: quoting it for the login shell is the run
  /// supervisor's, where it runs (`workroomd run-supervisor`, #522).
  func testTheCommandReachesTheRunSessionAsTyped() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo 'x'", autoRun: false), forProject: "/a")
    store.startRunCommand(for: target(store, "/a", "main"))
    XCTAssertEqual(captured.last, "echo 'x'")
  }

  func testStartDoesNotDuplicateRunTab() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let first = store.runCommand.runTabID(for: t.id)
    store.startRunCommand(for: t)  // already exists → no-op (issue #67: no re-focus)
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), first)
    XCTAssertEqual(store.terminals.tabCount(forTargetID: t.id), 1)
  }

  // MARK: Child-exit / stop / restart

  func testChildExitFlipsToStoppedButKeepsPane() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tabID = store.runCommand.runTabID(for: t.id)

    store.applyRunStatus("exited 0", for: t)

    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), tabID, "pane should stay open after exit")
  }

  func testRunOrFocusReRunsAStoppedTab() {
    // Stopped-but-open pane: the supervisor exited, so `restartRunCommand` takes the respawn path
    // (signalSupervisor returns false → respawnRunCommand) → fresh tab.
    let store = makeStoreDeadSupervisor([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.startRunCommand(for: t)
    let first = store.runCommand.runTabID(for: t.id)
    store.applyRunStatus("exited 0", for: t)  // now stopped-but-open
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))

    store.runOrFocusRunCommand()  // ensure-running: stopped → re-run (OV-B)
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertNotEqual(
      store.runCommand.runTabID(for: t.id), first, "re-run spawns a fresh tab (dead supervisor)")
  }

  /// A stopped run-tab whose command is cleared:
  /// a run stops (pane stays open), the command is cleared via Project Settings, and the next ⌘R
  /// used to hit `respawnRunCommand`'s `hasRunCommand` guard and just close the pane — no warning,
  /// indistinguishable from ⌘R doing nothing at all. It must now surface the same warning sheet the
  /// `.armed`/`.none` no-command branch already shows, and leave the stopped pane alone.
  func testRestartWithClearedCommandWarnsInsteadOfClosing() {
    let store = makeStoreDeadSupervisor([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.startRunCommand(for: t)
    let tabID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.applyRunStatus("exited 0", for: t)  // now stopped-but-open
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))

    // cleared
    store.runCommands.setRunConfig(RunConfig(command: "", autoRun: false), forProject: "/a")
    store.runOrFocusRunCommand()  // ⌘R again — dead supervisor → respawnRunCommand's guard

    XCTAssertEqual(
      store.modals.pendingProjectSettings?.project.path, "/a",
      "clearing the command must surface the same warning sheet as the no-command case")
    XCTAssertEqual(store.modals.pendingProjectSettings?.showsRunWarning, true)
    XCTAssertEqual(
      store.runCommand.runTabID(for: t.id), tabID,
      "the stopped pane must stay open — the fix is to warn, not to silently destroy it")
  }

  /// The other entry state `respawnRunCommand`'s no-command guard has to handle: `restartRunCommand`
  /// reaches it from `.running`/`.restarting`/`.stopped` alike (its shared branch when
  /// `signalSupervisor` reports the supervisor gone), not only `.stopped`. Restarting while the store
  /// still says `.running` — a dead supervisor that never got the chance to report its exit — must
  /// not leave that stale "running" state behind once the warning sheet takes over; otherwise the
  /// toast/sidebar dot keeps claiming a pid that's already confirmed gone.
  func testRestartFromRunningWithClearedCommandStopsReportingAsRunning() {
    let store = makeStoreDeadSupervisor([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.startRunCommand(for: t)
    // Still .running — no exit reported yet.
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))

    // cleared
    store.runCommands.setRunConfig(RunConfig(command: "", autoRun: false), forProject: "/a")
    store.restartRunCommand(for: t)  // dead supervisor → respawnRunCommand's no-command guard

    XCTAssertFalse(
      store.runCommand.isRunCommandRunning(for: t.id),
      "a confirmed-dead supervisor must not leave the state reporting .running")
    XCTAssertEqual(store.modals.pendingProjectSettings?.project.path, "/a")
  }

  func testClosingRunTabClearsState() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tabID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.terminals.closeTab(tabID, for: t)

    XCTAssertNil(store.runCommand.runTabID(for: t.id))
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// Value: protects="press any key to close" on a stopped run tab and on an Investigate tab;
  /// fails_when=the surface's `.closeRequested` stops reaching `RunCommandController.closingRunTab` and the
  /// close; why_new=no test raised `.closeRequested` before or after the one-sink refactor;
  /// seam=the event the surface's keyDown raises, sent without a live libghostty surface;
  /// no_claim=keyDown itself, or the graceful stop of a run that is still live.
  func testAKeyAtTheClosePromptClosesAStoppedRunTabAndAnInvestigateTab() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let run = try XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.applyRunStatus("exited 0", for: t)
    XCTAssertEqual(runView(store, t)?.closesRunOnKeyPress, true, "at the close prompt")

    runView(store, t)?.onEvent?(.closeRequested)

    XCTAssertNil(store.terminals.tab(run, for: t))
    XCTAssertNil(store.runCommand.runTabID(for: t.id))

    let investigate = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: nil)
    XCTAssertNotNil(store.terminals.tab(investigate.id, for: t))

    store.terminals.surface(investigate)?.onEvent?(.closeRequested)

    XCTAssertNil(store.terminals.tab(investigate.id, for: t))
    XCTAssertNil(store.runCommand.inProcessTabs[investigate.id])
  }

  /// A key must not quit the supervisor between Restart and its first new status.
  func testRestartDisarmsTheClosePromptUntilTheRunStopsAgain() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let view = try XCTUnwrap(runView(store, t))
    store.applyRunStatus("exited 0 1", for: t)
    XCTAssertTrue(view.closesRunOnKeyPress)

    store.restartRunCommand(for: t)
    XCTAssertFalse(view.closesRunOnKeyPress, "delivered, still waiting for the next status")
    store.applyRunStatus("exited 0 1", for: t)  // a reconnect's snapshot of the previous launch
    XCTAssertFalse(view.closesRunOnKeyPress, "the old exit cannot bring the prompt back")
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    store.applyRunStatus("stopped 2", for: t)
    XCTAssertTrue(view.closesRunOnKeyPress)

    store.runCommand.signalSupervisorForTesting = { _, _ in
      XCTAssertFalse(view.closesRunOnKeyPress, "before the daemon replies")
      return .unknown("no answer")
    }
    store.restartRunCommand(for: t)
    XCTAssertTrue(view.closesRunOnKeyPress, "an unconfirmed restart restores the prompt")
  }

  func testUnconfirmedRestartRestoresThePromptInTheWindowThatTookTheRun() throws {
    let projects = [project("/a", workrooms: ["main"])]
    let runs = RunCommands()
    let origin = makeStore(projects, runCommands: runs)
    let destination = makeStore(projects, runCommands: runs)
    let window = NSWindow()
    WindowRegistry.shared.register(window: window, store: destination)
    registeredWindows.append(window)
    runs.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(origin, "/a", "main")
    origin.startRunCommand(for: t)
    let tab = try XCTUnwrap(origin.runCommand.runTabID(for: t.id))
    origin.applyRunStatus("stopped 1", for: t)
    origin.runCommand.signalSupervisorForTesting = { [weak origin] _, _ in
      origin?.moveWorkroom(.workroom(project: "/a", name: "main"), to: destination)
      return .unknown("no answer")
    }

    origin.restartRunCommand(for: t)

    XCTAssertNil(origin.runCommand.runStates[t.id])
    XCTAssertEqual(destination.runCommand.runStates[t.id], .stopped(tab: tab))
    XCTAssertEqual(runView(destination, t)?.closesRunOnKeyPress, true)
  }

  func testGracefulRestartReplacesTabAfterExit() {
    // Under the supervisor model, restart signals SIGUSR1 and the SAME tab stays —  no surface
    // free/respawn. Drive completion with `applyRunStatus("running 1")`.
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let first = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.restartRunCommand(for: t)  // running → SIGUSR1 → .restarting (same tab)
    XCTAssertTrue(signals.contains { $0.1 == .restart }, "restart must send SIGUSR1")
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(
      store.runCommand.runTabID(for: t.id), first, "tab stays put — supervisor handles the restart")

    store.applyRunStatus("running 1", for: t)  // supervisor relaunched the child

    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), first, "same tab throughout the restart")
  }

  /// Put the run tab in a split (run tab + one sibling), then restart it. The split must survive
  /// unchanged — the supervisor restarts the child in place, so no tab replacement occurs (issue #40).
  func testGracefulRestartKeepsRunTabInSplit() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")

    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    let sibling = store.terminals.addTab(for: t).id  // a second pane to split against
    // Split: [sibling, run].
    store.terminals.moveTabIntoSplit(runID, ontoEdge: .right, of: sibling, for: t)
    XCTAssertEqual(store.terminals.split(for: t)?.tabIDs, [sibling, runID])

    store.restartRunCommand(for: t)  // SIGUSR1 → .restarting, tab unchanged
    XCTAssertTrue(signals.contains { $0.1 == .restart }, "restart must send SIGUSR1")

    store.applyRunStatus("running 1", for: t)  // child relaunched by supervisor

    XCTAssertEqual(store.runCommand.runTabID(for: t.id), runID, "same run tab — no surface respawn")
    let split = try! XCTUnwrap(store.terminals.split(for: t), "split must survive the restart")
    XCTAssertEqual(split.tabIDs, [sibling, runID], "split layout unchanged")
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// The stopped-but-open re-run path (⌘R on an exited run tab): with a dead supervisor the app
  /// respawns a fresh surface and the new tab takes the old one's slot in the split (issue #40).
  func testStoppedReRunKeepsRunTabInSplit() {
    // Supervisor is gone after the run exited, so restartRunCommand takes the respawn path.
    let store = makeStoreDeadSupervisor([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    let sibling = store.terminals.addTab(for: t).id
    store.terminals.moveTabIntoSplit(runID, ontoEdge: .left, of: sibling, for: t)  // [run, sibling]
    store.applyRunStatus("exited 0", for: t)  // run tab now stopped-but-open
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))

    store.runOrFocusRunCommand()  // stopped → re-run in place (dead supervisor → respawn)

    let newRun = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    XCTAssertNotEqual(newRun, runID, "re-run spawns a fresh tab")
    let split = try! XCTUnwrap(store.terminals.split(for: t), "split must survive the re-run")
    XCTAssertEqual(split.tabIDs, [newRun, sibling], "new run tab takes the old one's slot")
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
  }

  func testArmedAutoRunBackgroundsRunAndOpensShell() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: true), forProject: "/a")
    let t = target(store, "/a", "main")

    // Armed auto-run + the always-on "open a terminal in new workrooms": the run starts as a
    // BACKGROUNDED tab #1 (running, not focused) and a plain shell opens as the focused tab #2 the user
    // lands on (issue #67 / Arch #5).
    store.runCommand.armAutoRun(forWorkroom: t.id)
    store.ensureInitialTerminal(for: t)  // the terminal pane mounting

    XCTAssertNotNil(
      store.runCommand.runTabID(for: t.id), "armed auto-run should start the command on mount")
    XCTAssertTrue(
      store.runCommand.isRunCommandRunning(for: t.id), "run still starts, just in the background")
    XCTAssertEqual(store.terminals.tabCount(forTargetID: t.id), 2, "run tab + shell tab")
    let active = store.terminals.activeTab(for: t)?.id
    XCTAssertNotNil(active)
    XCTAssertNotEqual(
      active, store.runCommand.runTabID(for: t.id), "the shell is focused, the run is backgrounded")
  }

  func testInitialTerminalOpensShellWhenNotArmed() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")

    // Not armed (auto-run off) → mounting a pane with no terminals always opens a single plain shell,
    // no run tab: a newly created workroom and an existing workroom/root selected with none open both
    // land the user in a terminal. A configured-but-not-auto run command must not start here.
    store.ensureInitialTerminal(for: t)

    XCTAssertNil(store.runCommand.runTabID(for: t.id), "no auto-run → no run tab")
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(store.terminals.tabCount(forTargetID: t.id), 1, "one shell terminal opened")
  }

  func testInitialTerminalIdempotentAcrossRemounts() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")

    store.ensureInitialTerminal(for: t)
    store.ensureInitialTerminal(for: t)  // a re-mount (navigate away and back) must not re-open

    XCTAssertEqual(store.terminals.tabCount(forTargetID: t.id), 1, "no duplicate shell on re-mount")
  }

  func testReapClearsRunState() async {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))

    await store.terminals.reap(t.id)

    XCTAssertNil(store.runCommand.runTabID(for: t.id))
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// Regression: closing the run tab mid-restart (before the supervisor completes the child restart)
  /// must clear state. A fresh run started afterwards must not be mistaken for a pending respawn.
  func testClosingTabMidRestartDoesNotRespawnTheNextRun() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")

    store.startRunCommand(for: t)
    store.restartRunCommand(for: t)  // SIGUSR1 → .restarting
    let firstTab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.terminals.closeTab(firstTab, for: t)  // user ⌘W before the supervisor restarts
    XCTAssertNil(store.runCommand.runTabID(for: t.id))

    // A fresh run; its natural exit must NOT trigger a respawn (no stale pendingRestart).
    store.startRunCommand(for: t)
    let freshTab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.applyRunStatus("exited 0", for: t)

    // Pump the main queue so any (buggy) deferred respawn would have run before we assert.
    let pumped = expectation(description: "no respawn")
    DispatchQueue.main.async { pumped.fulfill() }
    wait(for: [pumped], timeout: 1)

    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id), "exited run stays stopped")
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), freshTab, "must not respawn a new tab")
  }

  /// Stop is one press: SIGUSR2 to the supervisor, which then SIGINTs the child and waits for it to
  /// exit (keeps the pane). `applyRunStatus("stopped")` drives the state to `.stopped`.
  func testStopShowsPendingStateUntilSupervisorConfirms() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.runCommand.stopRunCommand(for: t)  // SIGUSR2 → .running(interrupted), pane stays
    XCTAssertTrue(signals.contains { $0.1 == .stop }, "stop must send SIGUSR2")
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), tab, "stop keeps the pane open")
    XCTAssertTrue(
      store.runCommand.isRunCommandRunning(for: t.id),
      "still running until supervisor confirms stop")
    XCTAssertEqual(
      store.runCommand.runStates[t.id]?.isStopping, true, "Stop gives immediate feedback")

    // Supervisor confirms the stop via the status file.
    store.applyRunStatus("stopped", for: t)
    XCTAssertEqual(
      store.runCommand.runTabID(for: t.id), tab, "pane stays open after stop (wait_after_command)")
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(store.runCommand.runStates[t.id]?.isStopping, false)
  }

  func testDelayedRunningReportsKeepStopPendingUntilRestart() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    store.runCommand.stopRunCommand(for: t)

    for report in ["starting", "running 123"] {
      store.applyRunStatus(report, for: t)
      XCTAssertEqual(store.runCommand.runStates[t.id]?.isStopping, true, report)
    }

    store.restartRunCommand(for: t)
    XCTAssertEqual(store.runCommand.runStates[t.id]?.isStopping, false)
    store.applyRunStatus("running 456", for: t)
    XCTAssertEqual(
      store.runCommand.runStates[t.id],
      .running(tab: store.runCommand.runTabID(for: t.id)!, interrupted: false))
  }

  /// Regression (#3): a Stop pressed right after a Restart must send SIGUSR2 (graceful),
  /// not hard-kill. The supervisor serializes this internally.
  func testStopAfterRestartIsGracefulNotImmediateHardKill() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.restartRunCommand(for: t)  // SIGUSR1 → .restarting
    XCTAssertTrue(signals.contains { $0.1 == .restart }, "restart must send SIGUSR1")

    signals.removeAll()
    store.runCommand.stopRunCommand(for: t)  // Stop after Restart → SIGUSR2, pane stays
    XCTAssertTrue(signals.contains { $0.1 == .stop }, "stop after restart must send SIGUSR2")
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), tab, "pane must stay open on stop")

    store.applyRunStatus("stopped", for: t)
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// The gate the **sidebar** row buttons use: a present target whose project has a command — not a
  /// missing directory (where startRunCommand silently no-ops), and not a project without a command
  /// (review #9/#14).
  ///
  /// Note this is no longer the gate the workroom pane header uses. Its Run button is always shown for a
  /// present target (issue #139 follow-up) and a press with no command configured opens Project Settings
  /// with the warning, exactly as ⌘R does — a visible button that teaches you how to configure it beats
  /// no button at all. A sidebar *row* is a different case: it's a list of many workrooms, where a button
  /// per row that only opens the project's settings would be noise.
  func testCanRunCommandGate() {
    let store = makeStore([])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let present = TerminalTarget(
      id: .workroom(project: "/a", name: "x"), title: "main", path: "/a/main", isMissing: false)
    let missing = TerminalTarget(
      id: .workroom(project: "/a", name: "y"), title: "gone", path: "/a/gone", isMissing: true)

    XCTAssertTrue(store.canRunCommand(for: present, inProject: "/a"))
    XCTAssertFalse(store.canRunCommand(for: missing, inProject: "/a"), "missing → no run controls")
    XCTAssertFalse(
      store.canRunCommand(for: present, inProject: "/b"), "no command → no run controls")

    // A workroom whose setup script is still writing its worktree: `startRunCommand` refuses it
    // (issue #167), so offering the button was offering a silent no-op (issue #171). The pane header
    // reads `creatingWorkrooms` directly, since its Run isn't gated on a configured command.
    store.lifecycle.creatingWorkrooms.insert(present.id)
    XCTAssertFalse(
      store.canRunCommand(for: present, inProject: "/a"), "mid-create → no run controls")
    store.lifecycle.creatingWorkrooms.remove(present.id)
    XCTAssertTrue(store.canRunCommand(for: present, inProject: "/a"), "and back when it lifts")
  }

  // MARK: Graceful teardown (issue #7, Option B) — a live run command (e.g. Puma) gets a SIGTERM
  // to the supervisor and a wait for it to actually exit before its surface is freed, so it isn't
  // orphaned by the bare PTY hangup (SIGHUP, which Puma ignores) → "A server is already running"
  // on the next start. Tests run without a real PTY, so `liveProcessOverrideForTesting` stands in
  // for a live child process.

  /// A small async settle so a scheduled `pollUntilExited` tick (asyncAfter 0.1s) runs before asserting.
  /// Only for asserting something has NOT happened — a dwell is the only way to show that. For the
  /// positive direction use `waitUntil`.
  private func settle(_ seconds: TimeInterval = 0.25) {
    let done = expectation(description: "settle")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
    wait(for: [done], timeout: seconds + 1)
  }

  /// Pump the main runloop in short slices until `condition` holds, then assert it did.
  ///
  /// `pollUntilExited` notices an exit on a 0.1s main-queue timer, so every "…once the process has
  /// exited" assertion here is really waiting on a timer tick. Sleeping a flat interval instead makes
  /// the test a race against machine load: under the parallel suite a 0.1s tick can slip past a 0.2s
  /// sleep, which is exactly how this suite flaked (a one-off failure of the graceful-stop-all test
  /// that then passed 60/60 in isolation). Waiting on the OUTCOME is load-proof — a generous ceiling
  /// can absorb any delay, and the wait still returns the moment the tick lands, so it costs no time
  /// in the common case.
  private func waitUntil(
    timeout: TimeInterval = 5, _ message: String, _ condition: () -> Bool,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      settle(0.02)
    }
    XCTAssertTrue(condition(), message, file: file, line: line)
  }

  func testRequestCloseWaitsForLiveRunCommand() {
    // Under the supervisor model, closing the run tab (requestCloseTerminalTab) when a live process
    // is present sends SIGTERM via gracefullyStopRuns and waits before freeing. Simulated here by
    // stopping the command and then requesting a close.
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    let view = try! XCTUnwrap(runView(store, t))
    view.liveProcessOverrideForTesting = true  // a dev server still running

    // Request close while the process is alive — must wait, not close immediately. (`makeStore` has
    // already pinned the confirm off for this store.)
    store.requestCloseTerminalTab(tab, for: t)
    XCTAssertEqual(
      store.runCommand.runTabID(for: t.id), tab, "close must wait while the process is alive")
    XCTAssertTrue(signals.contains { $0.1 == .quit }, "close must send SIGTERM to supervisor")

    view.liveProcessOverrideForTesting = false  // process exits
    waitUntil("tab closes once the process has exited") {
      store.runCommand.runTabID(for: t.id) == nil
    }
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id))
  }

  /// A stopped run's pane keeps a live process (the parked supervisor, or the relay holding a gone
  /// session's notice), but no dev server is going: quit must not ask about it, and closing it must
  /// not wait on a stop nothing will answer (#522).
  func testAStoppedRunWithALivePaneIsNotALiveRun() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    try! XCTUnwrap(runView(store, t)).liveProcessOverrideForTesting = true
    store.applyRunStatus("exited 1", for: t)

    XCTAssertFalse(
      store.runCommand.hasLiveRun, "a stopped run is no dev server to keep or stop at quit")
    XCTAssertFalse(store.runCommand.hasLiveRunCommand)
    signals.removeAll()
    store.requestCloseTerminalTab(tab, for: t)
    XCTAssertNil(store.runCommand.runTabID(for: t.id), "closing a stopped run tab must not wait")
    XCTAssertFalse(signals.contains { $0.1 == .quit })
  }

  func testGracefullyStopAllWaitsForEveryLiveCommandThenCompletes() {
    let store = makeStore([project("/a", workrooms: ["main", "two"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t1 = target(store, "/a", "main")
    let t2 = target(store, "/a", "two")
    store.startRunCommand(for: t1)
    store.startRunCommand(for: t2)
    let v1 = try! XCTUnwrap(runView(store, t1))
    let v2 = try! XCTUnwrap(runView(store, t2))
    v1.liveProcessOverrideForTesting = true
    v2.liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommand.hasLiveRunCommand)

    var completed = false
    // A deliberately unreachable timeout: this test is about the wait ENDING because both processes
    // exited, so the fallback firing on a slow machine would be a false pass on the last assertion —
    // and a false failure on the two "still waiting" ones. The timeout path has its own test below.
    store.runCommand.gracefullyStopAllRunCommands(timeout: 300) { completed = true }
    XCTAssertFalse(completed, "waits while processes are alive")
    // SIGTERM must be sent to both supervisors.
    XCTAssertTrue(
      signals.filter { $0.1 == .quit }.count >= 2,
      "SIGTERM must be sent to each live supervisor")

    v1.liveProcessOverrideForTesting = false  // only one exited
    settle(0.2)  // a dwell, not a race: several poll ticks pass and must NOT complete
    XCTAssertFalse(completed, "still waiting on the second run command")

    v2.liveProcessOverrideForTesting = false  // both exited
    waitUntil("completes once every run command has exited") { completed }
  }

  func testGracefullyStopAllCompletesImmediatelyWhenNothingLive() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    store.startRunCommand(for: target(store, "/a", "main"))  // no override → no live PTY
    XCTAssertFalse(store.runCommand.hasLiveRunCommand)

    var completed = false
    store.runCommand.gracefullyStopAllRunCommands(timeout: 2) { completed = true }
    XCTAssertTrue(completed, "no live process → completes synchronously")
  }

  func testGracefullyStopAllFallsBackAfterTimeout() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let v = try! XCTUnwrap(runView(store, t))
    v.liveProcessOverrideForTesting = true  // a wedged server that never exits

    var completed = false
    store.runCommand.gracefullyStopAllRunCommands(timeout: 0.2) { completed = true }
    XCTAssertFalse(completed)
    waitUntil("a wedged process still proceeds after the timeout (SIGHUP fallback)") { completed }
  }

  // MARK: Terminals opened by another app

  func testExternalFoldersOpenFreshTabsAtTheRequestedDirectory() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let owner = target(store, "/a", "main")
    for folder in ["/a/main/first", "/a/main/second"] {
      XCTAssertTrue(store.openLocalTerminal(in: folder, executable: nil, owner: owner))
      XCTAssertEqual(store.selectedTarget?.id, owner.id)
      let tab = try XCTUnwrap(store.terminals.focusedTab(for: owner))
      XCTAssertEqual(store.terminals.surface(tab)?.workingDirectory, folder)
    }
    XCTAssertEqual(store.terminals.tabCount(forTargetID: owner.id), 2)
    let ordinary = store.terminals.addTab(for: owner)
    XCTAssertEqual(store.terminals.surface(ordinary)?.workingDirectory, owner.path)

    XCTAssertTrue(store.openLocalTerminal(in: "/other folder", executable: nil, owner: nil))
    let standalone = try XCTUnwrap(store.selectedTarget)
    XCTAssertTrue(standalone.id.isStandaloneTerminal)
    XCTAssertEqual(store.terminals.tabCount(forTargetID: standalone.id), 1)
    let tab = try XCTUnwrap(store.terminals.focusedTab(for: standalone))
    XCTAssertEqual(store.terminals.surface(tab)?.workingDirectory, "/other folder")
  }

  func testExternalProgramDoesNotReplaceTheProjectRunOrSurviveRestore() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.register(store.runCommand)
    let owner = target(store, "/a", "main")
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    store.startRunCommand(for: owner)
    let run = try XCTUnwrap(store.runCommand.runTabID(for: owner.id))
    let directory = "/a/main/sub folder"
    let program = directory + "/it's $HOME; demo.command"
    XCTAssertTrue(store.openLocalTerminal(in: directory, executable: program, owner: owner))
    let tab = try XCTUnwrap(store.terminals.focusedTab(for: owner))
    let view = try XCTUnwrap(store.terminals.surface(tab))
    XCTAssertNotEqual(tab.id, run)
    XCTAssertEqual(view.workingDirectory, directory)
    let command = try XCTUnwrap(captured.last ?? nil)
    XCTAssertTrue(command.hasSuffix(" '/a/main/sub folder/it'\\''s $HOME; demo.command'"))
    XCTAssertFalse(view.isRunSession)
    XCTAssertEqual(view.surfaceRequests, 1, "start without waiting for a mount")
    XCTAssertNil(TabSession(key: "external", tab: tab))
    view.liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommands.hasLiveInProcessCommand(for: [owner.id]))
    XCTAssertTrue(store.runCommands.hasLiveProgramsAtQuit(quickTerminal: nil))
    view.handleChildExited(exitCode: 0)
    XCTAssertFalse(store.runCommands.hasLiveInProcessCommand(for: [owner.id]))
    XCTAssertFalse(
      store.runCommands.hasLiveProgramsAtQuit(quickTerminal: nil),
      "the server alone can survive quit")
    XCTAssertEqual(store.runCommand.runTabID(for: owner.id), run)
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: owner.id))
    XCTAssertEqual(store.terminals.focusedTab(for: owner)?.id, tab.id, "output stays visible")
    XCTAssertTrue(signals.isEmpty)
  }

  func testExternalProgramRejectsRemoteAndStaleOwnersWithoutOpeningAShell() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let owner = target(store, "/a", "main")
    var remote = owner
    remote.remoteHost = UUID()
    XCTAssertFalse(store.openLocalTerminal(in: "/tmp", executable: "/tmp/demo", owner: remote))
    store.projectStore.projects = []
    XCTAssertFalse(store.openLocalTerminal(in: "/tmp", executable: "/tmp/demo", owner: owner))
    XCTAssertTrue(captured.isEmpty)
    XCTAssertTrue(store.openLocalTerminal(in: "/tmp", executable: "/tmp/demo", owner: nil))
    let standalone = try XCTUnwrap(store.selectedTarget)
    XCTAssertTrue(standalone.id.isStandaloneTerminal)
    XCTAssertEqual(captured.count, 1)
    XCTAssertNil(store.runCommand.runTabID(for: standalone.id))
    store.runCommands.register(store.runCommand)
    let tab = try XCTUnwrap(store.terminals.focusedTab(for: standalone))
    try XCTUnwrap(store.terminals.surface(tab)).liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommands.hasLiveProgramsAtQuit(quickTerminal: nil))
    XCTAssertFalse(store.runCommands.hasAnyLiveRun, "not a server the user could keep running")
  }

  // MARK: Investigate (issue #146)

  private func investigateBanner(_ target: TerminalTarget) -> CodingAgentBannerState {
    .awaitingDiagnose(
      FailedCommand(
        command: "npm test", cwd: target.path, exitCode: 1, shell: nil, output: "",
        isRunTab: false, isRemote: false))
  }

  func testStartInvestigateBuildsCommandAndTracksTab() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let bannerState = investigateBanner(t)

    let tab = store.runCommand.startInvestigate(
      bannerState: bannerState, target: t, surface: nil, codingAgentSetting: "auto")

    XCTAssertEqual(captured.last, CodingAgentPrompt.investigateCommandLine(for: bannerState))
    XCTAssertEqual(store.runCommand.inProcessTabs[tab.id], t.id)
  }

  /// An Investigate tab is named by its agent with the failed command faded after it, not by its
  /// command line; the tooltip shows the whole command line, prompt and all.
  func testAnInvestigateTabIsNamedByItsAgentAndTheFailedCommand() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let bannerState = investigateBanner(t)

    let tab = store.runCommand.startInvestigate(
      bannerState: bannerState, target: t, surface: nil, codingAgentSetting: "claude")

    XCTAssertEqual(
      tab.content.titleParts, TerminalTitle(name: "claude", folder: "npm test", isCommand: true))
    XCTAssertEqual(
      tab.content.fullTitle(tab.content.title),
      CodingAgentPrompt.investigateCommandLine(for: bannerState, agent: .claude))
  }

  /// The "Investigate with" setting picks the agent the Investigate tab runs.
  func testStartInvestigateRunsTheChosenAgent() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let bannerState = investigateBanner(t)

    store.runCommand.startInvestigate(
      bannerState: bannerState, target: t, surface: nil, codingAgentSetting: "codex")

    XCTAssertEqual(
      captured.last, CodingAgentPrompt.investigateCommandLine(for: bannerState, agent: .codex))
  }

  // Value: protects=Auto Investigate opens codex when the failed diagnosis was claude-not-found; fails_when=startInvestigate stops passing bannerState.claudeMissing (auto then opens claude); why_new=other tests use a non-cliNotFound state, so the claudeMissing wiring is unpinned; seam=none; no_claim=real agent launch (captured command line only)
  func testStartInvestigateAutoOpensCodexWhenClaudeIsMissing() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    guard case .awaitingDiagnose(let failure) = investigateBanner(t) else {
      return XCTFail("investigateBanner should be awaitingDiagnose")
    }
    let missing = CodingAgentBannerState.failure(failure, .cliNotFound)

    store.runCommand.startInvestigate(
      bannerState: missing, target: t, surface: nil, codingAgentSetting: "auto")

    XCTAssertEqual(
      captured.last, CodingAgentPrompt.investigateCommandLine(for: missing, agent: .codex))
  }

  /// Value: protects=Investigate from a diagnosis popover brings its new tab to the front (#598);
  /// fails_when=a surface that becomes first responder while another tab's focus is still being
  /// rendered takes focus back; why_new=no test covered AppKit handing first responder back to the
  /// old surface as the popover closes, which made the Investigate tab open behind the run tab;
  /// seam=the `.focused` event the surface's becomeFirstResponder raises, sent with no window;
  /// no_claim=the popover close itself (TerminalCodingAgentUITests covers the click path).
  func testAFirstResponderRestoreDoesNotPullFocusOffANewInvestigateTab() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let runSurface = try XCTUnwrap(runView(store, t))

    let investigate = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: runSurface)
    XCTAssertEqual(store.terminals.focusedTab(for: t)?.id, investigate.id)

    // The popover closing hands the window's first responder back to the run surface, whose
    // Investigate replacement has not been put on screen yet.
    runSurface.onEvent?(.focused)

    XCTAssertEqual(
      store.terminals.focusedTab(for: t)?.id, investigate.id,
      "the Investigate tab keeps focus while it is still being shown")
  }

  /// Value: protects=a click into a pane still focuses it once the focused tab is on screen (#598's
  /// guard must not block it); fails_when=the guard ignores `.focused` whenever another tab is
  /// focused; why_new=the guard above is new; seam=the focused tab's surface in a real `NSWindow`,
  /// as `TerminalFocusAdoptionTests` does; no_claim=mouseDown itself.
  func testAFirstResponderChangeFocusesItsTabOnceTheFocusedTabIsOnScreen() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let run = try XCTUnwrap(store.runCommand.runTabID(for: t.id))
    let runSurface = try XCTUnwrap(runView(store, t))
    let investigate = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: runSurface)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled], backing: .buffered, defer: true)
    let investigateSurface = try XCTUnwrap(store.terminals.surface(investigate))
    investigateSurface.frame = window.contentView!.bounds
    window.contentView!.addSubview(investigateSurface)
    defer { investigateSurface.removeFromSuperview() }

    runSurface.onEvent?(.focused)

    XCTAssertEqual(store.terminals.focusedTab(for: t)?.id, run)
  }

  /// Value: protects=Investigate from the dimmed member of a workroom split brings that workroom
  /// forward with its new tab focused (#611); fails_when=Investigate opens the tab but leaves the
  /// other member selected; why_new=#598's guard rightly dropped the stale first-responder restore
  /// that used to promote the member by accident, and nothing else did; seam=`AppStore.investigate`,
  /// the pane host the status bar and the tab strip's ✦ popover call; no_claim=the surface taking
  /// first responder once it mounts (`wantsFocus` follows the selection).
  func testInvestigateInTheUnselectedSplitMemberSelectsItAndFocusesTheNewTab() throws {
    let store = makeStore([project("/a", workrooms: ["main", "feature"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let a = SidebarID.workroom(project: "/a", name: "main")
    let b = SidebarID.workroom(project: "/a", name: "feature")
    store.terminals.addTab(for: target(store, "/a", "main"))
    let tb = target(store, "/a", "feature")
    store.startRunCommand(for: tb)
    store.insertWorkroomSplit(b, beside: a, edge: .right)
    store.selectedTargetID = a  // b is co-displayed and dimmed
    XCTAssertTrue(store.isWorkroomSplitVisible, "precondition: the split is on screen")
    let runSurface = try XCTUnwrap(runView(store, tb))

    let investigate = store.investigate(investigateBanner(tb), in: tb, surface: runSurface)

    XCTAssertEqual(store.selectedTargetID, b, "Investigate brings its workroom forward")
    XCTAssertEqual(store.terminals.focusedTab(for: tb)?.id, investigate.id)
    XCTAssertEqual(
      store.history.entries.last?.tab, investigate.id,
      "history records the Investigate tab, in the workroom it opened in")
  }

  /// Value: protects=Investigate from the ✦ on a flat tab whose workroom isn't on screen (#1005) goes
  /// to that workroom, on its new tab; fails_when=the window stays where it is and the agent waits
  /// unseen, unstarted, for its pane to show; seam=`AppStore.investigate`; no_claim=the start itself.
  func testInvestigateInAWorkroomOffScreenGoesThere() {
    let store = makeStore([project("/a", workrooms: ["main", "feature"])])
    let b = SidebarID.workroom(project: "/a", name: "feature")
    let tb = target(store, "/a", "feature")
    store.terminals.addTab(for: tb)
    store.terminals.addTab(for: target(store, "/a", "main"))
    store.selectedTargetID = .workroom(project: "/a", name: "main")

    let investigate = store.investigate(investigateBanner(tb), in: tb, surface: nil)

    XCTAssertEqual(store.selectedTargetID, b)
    XCTAssertEqual(store.terminals.focusedTab(for: tb)?.id, investigate.id)
    XCTAssertEqual(store.history.entries.last?.tab, investigate.id)
  }

  func testInvestigateLivenessClearsViaChildExitAndViaTabRemoval() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let bannerState = investigateBanner(t)
    XCTAssertFalse(store.runCommand.hasLiveRunCommand)

    let tab1 = store.runCommand.startInvestigate(bannerState: bannerState, target: t, surface: nil)
    let surface1 = try! XCTUnwrap(store.terminals.surface(tab1))
    surface1.liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommand.hasLiveRunCommand)

    // Cleanup path 1: the process exits (`.childExited`) — independent of the tab closing.
    surface1.handleChildExited(exitCode: 0)
    XCTAssertNil(store.runCommand.inProcessTabs[tab1.id])
    XCTAssertFalse(store.runCommand.hasLiveRunCommand)

    // Cleanup path 2: the tab is closed/reaped (`.tabsRemoved`) — independent of `.childExited`
    // ever firing (it isn't guaranteed to, per libghostty exit-reporting flakiness).
    let tab2 = store.runCommand.startInvestigate(bannerState: bannerState, target: t, surface: nil)
    let surface2 = try! XCTUnwrap(store.terminals.surface(tab2))
    surface2.liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommand.hasLiveRunCommand)

    store.terminals.closeTab(tab2.id, for: t)
    XCTAssertNil(store.runCommand.inProcessTabs[tab2.id])
    XCTAssertFalse(store.runCommand.hasLiveRunCommand)
  }

  func testGracefullyStopAllCompletesImmediatelyWithOnlyInvestigateTabLive() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let tab = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: nil)
    let surface = try! XCTUnwrap(store.terminals.surface(tab))
    surface.liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommand.hasLiveRunCommand)

    // `runStates` is empty — an Investigate-only session has no supervisor to SIGTERM, so this must
    // resolve immediately rather than wait on a `runStates` entry that will never appear (issue #146).
    var completed = false
    store.runCommand.gracefullyStopAllRunCommands(timeout: 2) { completed = true }
    XCTAssertTrue(completed, "no runStates entries to iterate → completes synchronously")
  }

  /// `RunCommands.hasLiveInProcessCommand` (issue #146) — used to warn before
  /// deleteWorkroom/deleteProject reap a target's surfaces, since neither goes through
  /// `hasLiveRunCommand`. Must see a live session registered in ANY window, and must not match an
  /// unrelated target id.
  func testHasLiveInvestigateSessionAcrossWindows() {
    let registry = WindowRegistry()
    let store = makeStore([project("/a", workrooms: ["main", "other"])])
    registry.register(window: NSWindow(), store: store)
    let t = target(store, "/a", "main")
    let other = target(store, "/a", "other")
    let runCommands = store.runCommands

    XCTAssertFalse(runCommands.hasLiveInProcessCommand(for: [t.id]))

    let tab = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: nil)
    try! XCTUnwrap(store.terminals.surface(tab)).liveProcessOverrideForTesting = true

    XCTAssertTrue(runCommands.hasLiveInProcessCommand(for: [t.id]))
    XCTAssertFalse(
      runCommands.hasLiveInProcessCommand(for: [other.id]),
      "must not match an unrelated target id")
  }

  /// A third teardown path, distinct from `closeTab`/quit: deleting a workroom/project reaps the
  /// target directly (`reapTargetLocally`), which must also purge `inProcessTabs` via the same
  /// `.tabsRemoved` route — this exercises that specific caller, not just `closeTab`.
  func testInvestigateTabsClearedWhenTargetReapedWithLiveInvestigateTab() async {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let tab = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: nil)
    try! XCTUnwrap(store.terminals.surface(tab)).liveProcessOverrideForTesting = true
    XCTAssertTrue(store.runCommand.hasLiveRunCommand)

    await store.reapTargetLocally(t.id)

    XCTAssertNil(store.runCommand.inProcessTabs[tab.id])
    XCTAssertFalse(store.runCommand.hasLiveRunCommand)
  }

  /// `inProcessTabs` allows many tabs per target (unlike the one-slot-per-target `runStates`) —
  /// a second live Investigate session on the same target must not be shadowed by the first one's
  /// (possibly already-dead) liveness, and closing just the live one must drop `hasLiveRunCommand`.
  func testHasLiveRunCommandTrueWithMultipleConcurrentInvestigateTabsOnSameTarget() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let bannerState = investigateBanner(t)
    let tab1 = store.runCommand.startInvestigate(bannerState: bannerState, target: t, surface: nil)
    let tab2 = store.runCommand.startInvestigate(bannerState: bannerState, target: t, surface: nil)
    try! XCTUnwrap(store.terminals.surface(tab1)).liveProcessOverrideForTesting = false
    try! XCTUnwrap(store.terminals.surface(tab2)).liveProcessOverrideForTesting = true

    XCTAssertTrue(
      store.runCommand.hasLiveRunCommand,
      "a second live Investigate tab on the same target must still count")

    store.terminals.closeTab(tab2.id, for: t)
    XCTAssertFalse(store.runCommand.hasLiveRunCommand, "closing the only live tab drops liveness")
  }

  // Note: a direct `WindowCloseGuard.windowShouldClose` test for the "defer, then gracefully stop"
  // branch was attempted here and dropped — that branch calls `sender.close()` on the passed
  // `NSWindow`, and a bare `NSWindow()` with no real window-server backing crashes XCTest's
  // post-test memory checker (SIGSEGV in `objc_release` during
  // `XCTMemoryChecker._assertInvalidObjectsDeallocatedAfterScope:`), not the app itself. The
  // underlying logic this branch depends on (`hasLiveRunCommand`, `gracefullyStopAllRunCommands`
  // resolving immediately with no `runStates` entries) is already covered above; this specific
  // AppKit-glue path is verified manually (see the plan's Verification section) — matching the
  // existing precedent in `MultiWindowTests.swift` for a similarly NSWindow-bound case ("isn't
  // cleanly unit-testable; it's verified live").

  // MARK: Background run, status outcomes, run toast (issue #67)

  func testStartRunsInBackgroundWithoutStealingFocus() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    let shell = store.terminals.addTab(for: t).id  // a tab the user is on (addTab focuses it)

    store.startRunCommand(for: t)  // issue #67: starts in the background

    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertEqual(
      store.terminals.activeTab(for: t)?.id, shell, "a background start must not steal focus")
    XCTAssertNotEqual(store.terminals.activeTab(for: t)?.id, store.runCommand.runTabID(for: t.id))
  }

  func testToggleStartDoesNotNavigate() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = nil  // unrelated selection state

    store.toggleRunCommand(for: t)  // sidebar ▶ → start

    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id))
    XCTAssertNil(store.selectedTargetID, "issue #67: starting from the sidebar must not navigate")
  }

  func testCleanExitMapsToExitedOutcome() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)

    store.applyRunStatus("exited 0", for: t)

    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .exited(code: 0))
  }

  func testNonZeroExitMapsToFailedOutcome() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)

    store.applyRunStatus("exited 137", for: t)

    XCTAssertEqual(
      store.runCommand.runOutcomes[t.id], .exited(code: 137), "a non-zero exit is recorded as such")
  }

  /// The supervisor ends an outcome with its launch number (#522), so a restart that fails the
  /// same way again still arrives; the code is still the second word.
  func testARestartThatFailsTheSameWayEndsTheRestart() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    store.applyRunStatus("exited 127 1", for: t)
    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .exited(code: 127))

    store.restartRunCommand(for: t)
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id), "restarting")
    store.applyRunStatus("exited 127 2", for: t)
    XCTAssertFalse(store.runCommand.isRunCommandRunning(for: t.id), "the restart's failure ends it")
    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .exited(code: 127))
  }

  func testUserStopThenExitMapsToStopped() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)

    store.runCommand.stopRunCommand(for: t)  // SIGUSR2 → .running(interrupted: true)
    store.applyRunStatus("stopped", for: t)  // supervisor confirms the stop

    XCTAssertEqual(
      store.runCommand.runOutcomes[t.id], .stoppedByUser, "a user Stop is not a failure")
  }

  func testRunToastShownWhenBackgroundedHiddenWhenViewing() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)  // a focused shell, so the run isn't the visible tab

    store.startRunCommand(for: t)  // background
    XCTAssertEqual(store.runToastItems.map(\.targetID), [t.id], "a backgrounded run shows a toast")
    XCTAssertEqual(store.runToastItems.first?.status, .running)

    // Open the run terminal → it becomes the visible tab → the toast hides (not dismissed).
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.terminals.focus(runID, for: t)
    XCTAssertTrue(store.runToastItems.isEmpty, "no toast for the run you're looking at")
  }

  func testBackgroundRunToastShowsStoppingUntilConfirmed() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)
    store.startRunCommand(for: t)
    XCTAssertEqual(store.runToastItems.first?.status, .running)

    store.runCommand.stopRunCommand(for: t)
    XCTAssertEqual(store.runToastItems.first?.status, .stopping)
    XCTAssertEqual(store.runToastItems.first?.status.isTerminal, false)

    store.applyRunStatus("stopped", for: t)
    XCTAssertTrue(store.runToastItems.isEmpty)
  }

  func testLiveRunToastOnlyForSelectedWorkroom() {
    // issue #73: two workrooms running in the background must not pop a live toast each — only the
    // selected workroom's backgrounded run shows a "running" toast; the other's stays silent.
    let store = makeStore([project("/a", workrooms: ["main", "two"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t1 = target(store, "/a", "main")
    let t2 = target(store, "/a", "two")

    // main selected, both runs backgrounded (a focused shell on each, so neither run is visible).
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t1)
    _ = store.terminals.addTab(for: t2)
    store.startRunCommand(for: t2)  // the other workroom's run, started first
    store.startRunCommand(for: t1)  // the selected workroom's run

    XCTAssertEqual(
      store.runToastItems.map(\.targetID), [t1.id],
      "only the selected workroom's live run toasts — not every open workroom (issue #73)")

    // Switch selection → the toast follows the selected workroom, still just one.
    store.selectedTargetID = .workroom(project: "/a", name: "two")
    XCTAssertEqual(
      store.runToastItems.map(\.targetID), [t2.id],
      "the live toast tracks the selected workroom, never both at once")
  }

  func testDismissRunToastHidesItWithoutStoppingTheRun() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)
    store.startRunCommand(for: t)
    XCTAssertFalse(store.runToastItems.isEmpty)

    store.runCommand.dismissRunToast(for: t.id)

    XCTAssertTrue(store.runToastItems.isEmpty, "✕ dismisses the toast")
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id), "but the run keeps running")
  }

  func testRunOrFocusFocusesAnAlreadyRunningBackgroundRun() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    let shell = store.terminals.addTab(for: t).id
    store.startRunCommand(for: t)  // background; the shell stays focused
    XCTAssertEqual(store.terminals.activeTab(for: t)?.id, shell)

    store.runOrFocusRunCommand()  // ⌘R while running → "show me the run"

    XCTAssertEqual(
      store.terminals.activeTab(for: t)?.id, store.runCommand.runTabID(for: t.id),
      "⌘R on a running background run focuses it")
  }

  /// Regression (issue #7): ⌘R / toolbar Run pressed right after a Stop (a Ctrl-C is in flight,
  /// `.running(interrupted: true)`) must RESTART the run — wait out the stop and respawn — not
  /// silently focus a dying server. Before the fix this start was swallowed (the pane just focused)
  /// and the user was left with nothing running after a quick Stop → Run.
  func testRunOrFocusAfterStopRestartsRatherThanSwallowing() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    // SIGUSR2 → .running(interrupted: true), stop in flight.
    store.runCommand.stopRunCommand(for: t)
    signals.removeAll()

    store.runOrFocusRunCommand()  // ⌘R during the stop → must restart, not swallow

    XCTAssertTrue(
      signals.contains { $0.1 == .restart },
      "⌘R during a stop must restart (SIGUSR1), not silently focus a dying run")
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), tab, "restart keeps the same run tab")
  }

  func testRestartPreservesFocusWhenRunTabWasFocused() {
    // Under the supervisor model, restart signals SIGUSR1 and the same tab stays.
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.terminals.focus(runID, for: t)  // user opened the run terminal

    store.restartRunCommand(for: t)  // SIGUSR1 → .restarting (same tab)
    XCTAssertTrue(signals.contains { $0.1 == .restart }, "restart must send SIGUSR1")

    store.applyRunStatus("running 1", for: t)  // supervisor relaunched the child

    XCTAssertEqual(store.runCommand.runTabID(for: t.id), runID, "same tab throughout the restart")
    XCTAssertEqual(
      store.terminals.activeTab(for: t)?.id, runID,
      "restart keeps the run focused when it was focused (codex correction)")
  }

  func testBackgroundRestartStaysBackground() {
    // Under the supervisor model, restart signals SIGUSR1 and the same tab stays; focus is preserved.
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    let shell = store.terminals.addTab(for: t).id  // focused
    store.startRunCommand(for: t)  // background
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    XCTAssertEqual(store.terminals.activeTab(for: t)?.id, shell)

    store.restartRunCommand(for: t)  // SIGUSR1 → .restarting (same tab, no focus change)
    XCTAssertTrue(signals.contains { $0.1 == .restart }, "restart must send SIGUSR1")

    store.applyRunStatus("running 1", for: t)  // child relaunched by supervisor

    XCTAssertEqual(store.runCommand.runTabID(for: t.id), runID, "same tab throughout the restart")
    XCTAssertEqual(
      store.terminals.activeTab(for: t)?.id, shell,
      "a background restart stays backgrounded — focus stays on the shell")
  }

  func testRunVisibleInSplitHidesToastEvenWhenNotFocused() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    store.startRunCommand(for: t)  // background
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    let sibling = store.terminals.addTab(for: t).id
    // Split [sibling, run] — both panes visible at once.
    store.terminals.moveTabIntoSplit(runID, ontoEdge: .right, of: sibling, for: t)
    store.terminals.focus(sibling, for: t)  // focus the sibling, not the run

    XCTAssertTrue(
      store.runToastItems.isEmpty,
      "a run visible in a split hides its toast even when the sibling is focused (split-aware)")
  }

  func testFailedToStartWhenSurfaceSpawnFails() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    // Simulate `ghostty_surface_new` returning nil for the backgrounded run surface.
    store.terminals.makeView = { _, cwd, command in
      let v = GhosttySurfaceView(workingDirectory: cwd, command: command, spawnsSurface: false)
      v.spawnFailOverrideForTesting = true
      return v
    }
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")

    store.startRunCommand(for: t)  // background; spawn "fails"

    XCTAssertFalse(
      store.runCommand.isRunCommandRunning(for: t.id), "a failed spawn is not 'running'")
    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .failedToStart)
    XCTAssertEqual(
      store.runToastItems.first?.status, .failedToStart, "the toast surfaces the failure, not a lie"
    )
  }

  func testRunToastAutoDismissesAfterTerminalState() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    var pending: [DispatchWorkItem] = []
    store.runCommand.scheduleRunToastDismiss = { _, body in
      let work = DispatchWorkItem(block: body)
      pending.append(work)
      return work
    }
    // background (no selection → no live toast; terminal toast below)
    store.startRunCommand(for: t)

    store.applyRunStatus("exited 0", for: t)  // terminal → schedules the auto-dismiss
    XCTAssertEqual(pending.count, 1)
    XCTAssertFalse(store.runToastItems.isEmpty, "the toast lingers right after the run ends")

    pending[0].perform()  // the linger elapses
    XCTAssertTrue(store.runToastItems.isEmpty, "the toast auto-dismisses after the linger")
  }

  func testRestartCancelsStaleAutoDismissTimer() {
    // With a dead supervisor (seam returns false), restartRunCommand takes the respawn path
    // (respawnRunCommand), which calls resetRunToast → cancels the stale timer.
    let store = makeStoreDeadSupervisor([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    var pending: [DispatchWorkItem] = []
    store.runCommand.scheduleRunToastDismiss = { _, body in
      let work = DispatchWorkItem(block: body)
      pending.append(work)
      return work
    }
    store.startRunCommand(for: t)
    store.applyRunStatus("exited 0", for: t)  // .stopped → schedules pending[0]
    XCTAssertEqual(pending.count, 1)

    store.restartRunCommand(for: t)  // .stopped + dead supervisor → respawn → resetRunToast

    XCTAssertTrue(pending[0].isCancelled, "restart cancels the stale auto-dismiss timer")
    XCTAssertTrue(store.runCommand.isRunCommandRunning(for: t.id), "and the fresh run is running")
  }

  func testRunningToastAutoHidesAfterLinger() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(
      RunConfig(command: "npm run dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)  // focused shell → the run is backgrounded + toasted
    var pending: [DispatchWorkItem] = []
    store.runCommand.scheduleRunToastDismiss = { _, body in
      let work = DispatchWorkItem(block: body)
      pending.append(work)
      return work
    }
    store.startRunCommand(for: t)
    store.applyRunStatus("running", for: t)  // live edge → schedules the running-toast auto-hide

    XCTAssertEqual(pending.count, 1)
    XCTAssertEqual(
      store.runToastItems.first?.status, .running, "the live toast shows while running")

    pending[0].perform()  // the running linger elapses

    XCTAssertTrue(store.runToastItems.isEmpty, "the live toast auto-hides after the linger")
    XCTAssertTrue(store.runCommand.runningToastAutoHidden.contains(t.id))
    XCTAssertFalse(
      store.runCommand.dismissedRunToasts.contains(t.id), "auto-hide isn't a permanent dismissal")
  }

  func testRunningToastAutoHideDoesNotSuppressLaterTerminalToast() {
    // Regression guard: a run that quietly auto-hid its "still running" toast must still surface a
    // failure toast if it later crashes — the two dismissal sets are independent.
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(
      RunConfig(command: "npm run dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)
    var pending: [DispatchWorkItem] = []
    store.runCommand.scheduleRunToastDismiss = { _, body in
      let work = DispatchWorkItem(block: body)
      pending.append(work)
      return work
    }
    store.startRunCommand(for: t)
    store.applyRunStatus("running", for: t)
    pending[0].perform()  // the running toast auto-hides
    XCTAssertTrue(store.runToastItems.isEmpty)

    store.applyRunStatus("exited 1", for: t)  // the run later crashes

    XCTAssertEqual(
      store.runToastItems.first?.status, .failed(code: 1),
      "a later failure toast isn't swallowed by the earlier running auto-hide")
  }

  func testRestartReArmsRunningToastAfterAutoHide() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(
      RunConfig(command: "npm run dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)
    var pending: [DispatchWorkItem] = []
    store.runCommand.scheduleRunToastDismiss = { _, body in
      let work = DispatchWorkItem(block: body)
      pending.append(work)
      return work
    }
    store.startRunCommand(for: t)
    store.applyRunStatus("running", for: t)
    pending[0].perform()  // auto-hidden
    XCTAssertTrue(store.runToastItems.isEmpty)

    store.restartRunCommand(for: t)  // alive supervisor → SIGUSR1 → .restarting, re-arms the toast

    XCTAssertFalse(
      store.runCommand.runningToastAutoHidden.contains(t.id),
      "restarting clears the stale auto-hide flag")
    XCTAssertEqual(store.runToastItems.first?.status, .restarting)

    store.applyRunStatus("running", for: t)  // restart completes

    XCTAssertEqual(store.runToastItems.first?.status, .running)
  }

  func testRunOutcomeBannerWorthiness() {
    // A genuine failure warrants a banner; a clean exit or a user Stop does not (Arch #7).
    XCTAssertTrue(RunCommandController.runOutcomeIsBannerWorthy(.exited(code: 1)))
    XCTAssertTrue(RunCommandController.runOutcomeIsBannerWorthy(.exited(code: 137)))
    XCTAssertTrue(RunCommandController.runOutcomeIsBannerWorthy(.failedToStart))
    XCTAssertFalse(RunCommandController.runOutcomeIsBannerWorthy(.exited(code: 0)))
    XCTAssertFalse(RunCommandController.runOutcomeIsBannerWorthy(.stoppedByUser))
    XCTAssertFalse(RunCommandController.runOutcomeIsBannerWorthy(nil))
  }

  func testTappingRunToastOpensTheRunAndDismissesIt() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)  // focused shell → the run is backgrounded + toasted
    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    XCTAssertFalse(store.runToastItems.isEmpty)

    // What a card tap fires (see ToastStack): open the run terminal AND dismiss the toast.
    store.openRunToast(for: t.id)
    store.runCommand.dismissRunToast(for: t.id)

    XCTAssertEqual(store.terminals.activeTab(for: t)?.id, runID, "the tap opens the run terminal")
    XCTAssertTrue(
      store.runCommand.dismissedRunToasts.contains(t.id), "the tap dismisses the toast for good")
    XCTAssertTrue(store.runToastItems.isEmpty)
  }

  // MARK: Success/failure detection (issue #79)

  func testRunOutcomeIsFailure() {
    XCTAssertFalse(
      RunCommandController.RunOutcome.exited(code: 0).isFailure, "a clean exit is not a failure")
    XCTAssertTrue(RunCommandController.RunOutcome.exited(code: 1).isFailure)
    XCTAssertTrue(RunCommandController.RunOutcome.exited(code: 137).isFailure)
    XCTAssertTrue(RunCommandController.RunOutcome.failedToStart.isFailure)
    XCTAssertFalse(
      RunCommandController.RunOutcome.stoppedByUser.isFailure, "a user stop is not a failure")
  }

  func testRunFailedTracksOutcome() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    XCTAssertFalse(store.runCommand.runFailed(for: t.id), "no run yet → not failed")
    store.startRunCommand(for: t)
    XCTAssertFalse(store.runCommand.runFailed(for: t.id), "running → not failed")
    store.applyRunStatus("exited 1", for: t)
    XCTAssertTrue(
      store.runCommand.runFailed(for: t.id), "a non-zero self-exit → failed (drives the red icon)")
  }

  func testCleanExitIsNotFailed() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    store.applyRunStatus("exited 0", for: t)
    XCTAssertFalse(store.runCommand.runFailed(for: t.id), "a clean exit shows no red icon")
  }

  func testFailureToastShowsEvenWhenViewingRunTab() {
    // #79: terminal-state toasts bypass the hide-when-visible rule (live toasts keep it).
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.terminals.focus(runID, for: t)  // viewing the run tab
    XCTAssertTrue(store.runToastItems.isEmpty, "no LIVE toast for the tab you're watching")

    store.applyRunStatus("exited 1", for: t)
    XCTAssertEqual(
      store.runToastItems.first?.status, .failed(code: 1),
      "a failure toast shows even on the focused run tab (#79 always-show)")
  }

  func testSuccessToastShowsEvenWhenViewingRunTab() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.terminals.focus(runID, for: t)

    store.applyRunStatus("exited 0", for: t)
    XCTAssertEqual(
      store.runToastItems.first?.status, .exited,
      "a success toast shows even on the focused run tab")
  }

  func testUserStopShowsNoToast() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)

    store.runCommand.stopRunCommand(for: t)  // SIGUSR2 → interrupted
    store.applyRunStatus("stopped", for: t)  // supervisor confirms

    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .stoppedByUser)
    XCTAssertTrue(store.runToastItems.isEmpty, "a user-initiated stop shows no toast (#79)")
    XCTAssertFalse(store.runCommand.runFailed(for: t.id), "and no red icon")
  }

  func testRestartShowsNoTerminalToast() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)

    store.restartRunCommand(for: t)  // SIGUSR1 → .restarting

    XCTAssertFalse(
      store.runToastItems.contains { $0.status.isTerminal },
      "a restart never surfaces a success/failure toast (#79)")
  }

  func testClosingRunTabClearsFailureOutcome() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "echo hi", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let runID = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.applyRunStatus("exited 1", for: t)
    XCTAssertTrue(store.runCommand.runFailed(for: t.id))

    store.terminals.closeTab(runID, for: t)

    XCTAssertNil(store.runCommand.runOutcomes[t.id], "closing the run tab clears the outcome (#79)")
    XCTAssertFalse(store.runCommand.runFailed(for: t.id), "so the red icon resets")
  }

  // MARK: Phantom respawn after teardown (issue #7)

  /// The flaky "A server is already running" bug: a run tab's surface view can be re-mounted by
  /// SwiftUI/AppKit AFTER its tab closed (a `closeTab` teardown racing a still-pending view update).
  /// `viewDidMoveToWindow` → `createSurface` would then relaunch the run command on the dead view,
  /// spawning a SECOND, UNTRACKED supervisor + dev server the app can't stop — which orphans on the
  /// port and makes the next start fail with "A server is already running". `tearDown()` must make the
  /// view permanently unable to re-spawn. (The process-level half is covered by the supervisor PTY
  /// integration test, `macapp/Tests/run-supervisor/test_supervisor.py`.)
  func testTornDownRunViewNeverRespawns() {
    // spawnsSurface: true so the test exercises the real spawn-eligibility predicate (not the test
    // no-op seam) — `canSpawnSurface` is true for a fresh view and must flip to false after teardown.
    let view = GhosttySurfaceView(
      workingDirectory: "/tmp", command: "bin/rails s", spawnsSurface: true)
    // A fresh view must be eligible, or a fix that over-broadly blocks legitimate (re)spawns (the
    // background-run off-window spawn, a normal window mount) would pass.
    XCTAssertTrue(view.canSpawnSurface, "a fresh run view is eligible to spawn its surface")
    XCTAssertFalse(view.isTornDown)

    view.tearDown()

    XCTAssertTrue(view.isTornDown, "tearDown marks the view dead")
    XCTAssertFalse(
      view.canSpawnSurface,
      "a torn-down view must NEVER re-spawn — a re-mount can't relaunch the command (phantom server)"
    )
  }

  /// The run state lives on `RunCommandController`, which the toolbar's Run/Stop toggle reads, so a
  /// write must invalidate that read.
  func testAReadThroughTheStoreIsInvalidatedByARunStateWrite() {
    let store = makeStore([])
    let invalidated = observeChange {
      _ = store.runCommand.isRunCommandRunning(for: .root(project: "t"))
    }
    store.runCommand.armAutoRun(forWorkroom: .root(project: "t"))
    XCTAssertTrue(invalidated.happened, "a forwarded read must track RunCommandController")
  }

  /// A run-state write that changes nothing notifies no one, so the sidebar, tab bar and toolbar
  /// reading it do not redraw. An in-place write to a stored `@Observable` property notifies even
  /// when the value is equal; the controller's setters make it a whole-value write, which does not.
  func testARunStateWriteThatChangesNothingNotifiesNoOne() {
    let store = makeStore([])
    let id = TerminalTarget.ID.root(project: "t")
    store.runCommand.runningToastAutoHidden.insert(id)
    let notified = observeChange {
      _ = store.runCommand.runStates
      _ = store.runCommand.runningToastAutoHidden
    }
    store.runCommand.runStates[id] = nil
    store.runCommand.runningToastAutoHidden.insert(id)
    XCTAssertFalse(notified.happened, "a write that changed nothing must not redraw")
    store.runCommand.runStates[id] = .armed
    XCTAssertTrue(notified.happened, "a write that changes the state still notifies")
  }

  /// What is known of a run is its tab's, kept in cells the app-wide registry does not observe, so
  /// a view that read a run before anything was known of it must still hear the first thing that is.
  /// Value: protects=the red run icon and the toast appear when a run first fails, and a repeat of
  /// the same outcome redraws nothing; fails_when=a run's bookkeeping cell is made on its first
  /// write, after a view read through the pointer and found none; why_new=run bookkeeping moved to
  /// the run tab in C1; seam=none; no_claim=the views themselves.
  func testARunsFirstOutcomeRedrawsWhatReadItBefore() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let tab = store.terminals.addRunTab(for: t, command: "a", cwd: "/a", focus: false)
    store.runCommand.runStates[t.id] = .stopped(tab: tab.id)
    let failed = observeChange { _ = store.runCommand.runFailed(for: t.id) }

    store.runCommand.runOutcomes[t.id] = .exited(code: 1)

    XCTAssertTrue(failed.happened, "the run's first outcome redraws what read it")
    XCTAssertTrue(store.runCommand.runFailed(for: t.id))
    let again = observeChange { _ = store.runCommand.runFailed(for: t.id) }
    store.runCommand.runOutcomes[t.id] = .exited(code: 1)
    XCTAssertFalse(again.happened, "the same outcome again redraws nothing")
  }

  // MARK: Run sessions (#522)

  /// A run tab the store has reattached from a saved session, as `TerminalPanes.restore`
  /// reports one.
  private func restoredRun(_ store: AppStore, _ t: TerminalTarget) -> TerminalTab {
    let tab = store.terminals.addRunTab(
      for: t, command: "bin/dev", cwd: t.path, focus: false, runSession: true)
    store.terminals.onEvent?(.runTabRestored(t.id, tab.id))
    return tab
  }

  /// A reattached run that is still going is the target's run again, and says nothing about it:
  /// no "Running" toast at launch (Q13).
  func testARestoredRunStillGoingShowsNoRunningToast() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.selectedTargetID = .workroom(project: "/a", name: "main")
    _ = store.terminals.addTab(for: t)  // a focused shell, so the run is in the background
    // The control: a run started here does show its Running toast in this same setup.
    store.startRunCommand(for: t)
    let started = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    XCTAssertEqual(store.runToastItems.map(\.status), [.running], "the control must show a toast")
    store.terminals.closeTab(started, for: t)

    let tab = restoredRun(store, t)
    XCTAssertTrue(store.runToastItems.isEmpty, "nor before its daemon has said how it is")
    store.terminals.onEvent?(.runStatus(t.id, tab.id, "running 4123"))

    XCTAssertEqual(store.runCommand.runStates[t.id], .running(tab: tab.id, interrupted: false))
    XCTAssertTrue(store.runToastItems.isEmpty, "a reattach is not a start: no Running toast")
    XCTAssertFalse(store.runCommand.restoredRuns.contains(t.id))
  }

  /// A run that failed while the app was closed comes back with its outcome (Q7).
  func testARestoredRunThatFailedComesBackFailed() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    let tab = restoredRun(store, t)

    store.terminals.onEvent?(.runStatus(t.id, tab.id, "exited 1"))

    XCTAssertEqual(store.runCommand.runStates[t.id], .stopped(tab: tab.id))
    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .exited(code: 1))
    XCTAssertTrue(store.runCommand.runFailed(for: t.id))
  }

  /// A reattached run whose session is gone (a reboot, a daemon that died) stays as a stopped Run
  /// tab, starts nothing, and Run starts it again (Q8).
  func testARestoredRunWhoseSessionIsGoneComesBackStopped() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    let tab = restoredRun(store, t)

    store.terminals.onEvent?(.runSessionGone(t.id, tab.id))

    XCTAssertEqual(store.runCommand.runStates[t.id], .stopped(tab: tab.id))
    XCTAssertTrue(store.runToastItems.isEmpty)
    XCTAssertTrue(signals.isEmpty, "nothing was started or signalled")
  }

  func testUnconfirmedRestartDoesNotTurnALostSessionNoticeIntoAClosePrompt() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let tab = restoredRun(store, t)
    store.terminals.onEvent?(.runSessionGone(t.id, tab.id))
    let view = try XCTUnwrap(runView(store, t))
    store.runCommand.signalSupervisorForTesting = { _, _ in .unknown("no answer") }

    store.restartRunCommand(for: t)

    XCTAssertEqual(store.runCommand.runStates[t.id], .stopped(tab: tab.id))
    XCTAssertFalse(view.closesRunOnKeyPress)
  }

  /// Gone matters only for a run that has not reported since it was reattached: a run that was
  /// going ends through its own tab's process, which says how (`markRunExited`).
  func testAGoneSessionOfARunThatWasGoingChangesNothing() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.terminals.onEvent?(.runSessionGone(t.id, tab))

    XCTAssertEqual(store.runCommand.runStates[t.id], .running(tab: tab, interrupted: false))
  }

  /// A remote run that was going whose session ended while its link was down (its host
  /// restarted, say) stops: its pane holds on the daemon's ended notice, so no exit of its own
  /// would ever say the run is over, and it would read as running for good (#522).
  func testAGoneSessionOfARunReattachingAfterItsLinkDroppedStopsIt() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    try! XCTUnwrap(runView(store, t)).attachment.reattachingOverrideForTesting = true

    store.terminals.onEvent?(.runSessionGone(t.id, tab))

    XCTAssertEqual(store.runCommand.runStates[t.id], .stopped(tab: tab))
    XCTAssertEqual(store.runCommand.runOutcomes[t.id], .stoppedByUser, "an end it didn't fail by")
    XCTAssertTrue(signals.isEmpty, "nothing was started or signalled")
  }

  /// A stop its daemon can't confirm (R9) keeps the run as it is, stopping, and starts nothing.
  func testAnUnconfirmedStopStartsNothing() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.runCommand.signalSupervisorForTesting = { _, _ in .unknown("no answer") }

    store.runCommand.stopRunCommand(for: t)

    XCTAssertEqual(store.runCommand.runStates[t.id], .running(tab: tab, interrupted: true))
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), tab, "nothing replaced the run")
  }

  /// Closing a window stops its runs first, a run whose pane was never mounted too: closed with it
  /// still going, it would keep running with no tab, unsaved, and the next Run would start a second
  /// server on its port (#522).
  func testAWindowHoldingAnUnmountedRunStopsItBeforeClosing() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    XCTAssertFalse(store.runCommand.stopsRunsBeforeClosing, "nothing to stop")
    store.startRunCommand(for: t)
    let view = try! XCTUnwrap(runView(store, t))
    view.awaitsMountOverrideForTesting = true
    giveRunSession(store, t)

    XCTAssertTrue(store.runCommand.stopsRunsBeforeClosing)
  }

  /// A run restored in a remote workroom not opened since launch has no process in this app, but
  /// it is still going on its host: a quit that stops dev servers counts it, asks its daemon to
  /// stop it and leaves its tab out of the saved layout (#522).
  func testAQuitStopsARunWhosePaneWasNeverMounted() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    let view = try! XCTUnwrap(runView(store, t))
    view.awaitsMountOverrideForTesting = true  // never mounted, so no live process
    giveRunSession(store, t)
    XCTAssertFalse(view.hasLiveProcess)

    XCTAssertTrue(store.runCommand.hasLiveRun, "quit asks about it")
    store.runCommands.quitStopsRuns = true
    XCTAssertFalse(
      store.captureWindowSession().targets.contains {
        $0.tabs.contains { $0.terminal?.run == true }
      },
      "its tab is left out")
    var completed = false
    store.runCommand.gracefullyStopAllRunCommands(timeout: 300) { completed = true }
    XCTAssertTrue(signals.contains { $0.0 == t.id && $0.1 == .quit }, "its supervisor is told")
    waitUntil("the stop ends once its daemon has answered") { completed }
    XCTAssertEqual(store.runCommand.runTabID(for: t.id), tab)
  }

  /// A restart whose daemon holds no such session starts a fresh one; one it cannot confirm starts
  /// nothing, so a lost reply can never double a server (R9).
  func testARestartReplacesTheRunOnlyWhenItsSessionIsGone() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let first = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))

    store.runCommand.signalSupervisorForTesting = { _, _ in .unknown("no answer") }
    store.restartRunCommand(for: t)
    XCTAssertEqual(
      store.runCommand.runTabID(for: t.id), first, "an unconfirmed restart replaces nothing")
    XCTAssertEqual(store.runCommand.runStates[t.id], .running(tab: first, interrupted: false))

    store.runCommand.signalSupervisorForTesting = { _, _ in .gone }
    store.restartRunCommand(for: t)
    let second = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    XCTAssertNotEqual(second, first, "a gone supervisor's run starts again in a fresh session")
  }

  /// A stop whose daemon holds no such session finds the run stopped already.
  func testAStopOfAGoneRunStopsIt() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    store.startRunCommand(for: t)
    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    store.runCommand.signalSupervisorForTesting = { _, _ in .gone }

    store.runCommand.stopRunCommand(for: t)

    XCTAssertEqual(store.runCommand.runStates[t.id], .stopped(tab: tab))
  }

  /// A run tab is saved, as a run, so it comes back; an Investigate tab, whose agent dies with
  /// the app, is not (Q1, Q2).
  func testARunTabIsSavedAndAnInvestigateTabIsNot() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let run = store.terminals.addRunTab(
      for: t, command: "bin/dev", cwd: t.path, focus: false, runSession: true)
    let investigate = store.runCommand.startInvestigate(
      bannerState: investigateBanner(t), target: t, surface: nil, codingAgentSetting: "auto")

    XCTAssertEqual(TabSession(key: "r", tab: run)?.terminal?.run, true)
    XCTAssertNil(TabSession(key: "i", tab: investigate))
  }

  /// A quit that stops dev servers leaves their run tabs out of the saved layout, so they don't
  /// come back saying the run ended while Workroom was closed (owner, 2026-10-23). A run that had
  /// already stopped before the quit is not one the quit stops, and still comes back (Q5).
  func testAQuitThatStopsRunsLeavesTheirTabsOutOfTheLayout() {
    let store = makeStore([project("/a", workrooms: ["main", "two"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let live = target(store, "/a", "main")
    let parked = target(store, "/a", "two")
    store.startRunCommand(for: live)
    store.startRunCommand(for: parked)
    try! XCTUnwrap(runView(store, live)).liveProcessOverrideForTesting = true
    try! XCTUnwrap(runView(store, parked)).liveProcessOverrideForTesting = true
    store.applyRunStatus("exited 1 1", for: parked)
    func savedRunTabs() -> [String] {
      store.captureWindowSession().targets.filter { target in
        target.tabs.contains { $0.terminal?.run == true }
      }.map(\.targetID)
    }
    XCTAssertEqual(
      Set(savedRunTabs()), [live.id.encoded, parked.id.encoded],
      "both are saved while Workroom runs")

    store.runCommands.quitStopsRuns = true
    XCTAssertEqual(savedRunTabs(), [parked.id.encoded], "the run the quit stops is left out")
  }

  /// A saved run tab comes back as the target's run, reattached and waiting for its state.
  func testARestoredRunTabIsTheTargetsRun() {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    let session = UUID()
    let saved = TargetSession(
      targetID: t.id.encoded,
      tabs: [
        TabSession(
          key: "r", kind: TabSession.terminalKind,
          terminal: TerminalPayload(
            defaultTitle: "Run", cwd: nil, sessionID: session.uuidString, run: true))
      ])

    store.terminals.restore(saved, for: t)

    let tab = try! XCTUnwrap(store.runCommand.runTabID(for: t.id))
    XCTAssertTrue(store.runCommand.restoredRuns.contains(t.id))
    XCTAssertEqual(store.terminals.view(forTab: tab, inTarget: t.id)?.isRunSession, true)
    XCTAssertEqual(captured.last, "bin/dev", "a run session of the project's command")
  }

  /// A run tab is named by its command on one line, cut at its end, and its session is labelled
  /// with that name; the tooltip shows the command as written.
  func testARunTabIsNamedByItsCommand() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let tab = store.terminals.addRunTab(
      for: t, command: "  bundle exec\n  foreman start ", cwd: t.path, focus: false,
      runSession: true)
    guard case .terminal(let state) = tab.content else { return XCTFail("not a terminal") }
    XCTAssertEqual(tab.content.title, "bundle exec foreman start")
    XCTAssertTrue(tab.content.titleParts.isCommand, "cut at its end")
    XCTAssertEqual(state.sessionLabel, "bundle exec foreman start")
    XCTAssertEqual(
      tab.content.fullTitle(tab.content.title), "bundle exec\n  foreman start")
    XCTAssertEqual(tab.content.accessibilityKey, "Run", "UI tests still find the chip")

    let blank = store.terminals.addRunTab(
      for: t, command: "  ", cwd: t.path, focus: false, runSession: true)
    XCTAssertEqual(blank.content.title, "Run", "a blank command keeps the name Run")
  }

  /// A run tab saves the command it was started with and comes back named by it, even once the
  /// project's run command has changed; one saved before that was kept is named by the project's.
  func testARestoredRunTabIsNamedByTheCommandItWasStartedWith() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    let run = store.terminals.addRunTab(
      for: t, command: "bin/dev", cwd: t.path, focus: false, runSession: true)
    let saved = try XCTUnwrap(TabSession(key: "r", tab: run))
    XCTAssertEqual(saved.terminal?.runCommand, "bin/dev")
    XCTAssertEqual(saved.terminal?.defaultTitle, "Run", "what older builds read is unchanged")

    store.runCommands.setRunConfig(
      RunConfig(command: "npm run dev", autoRun: false), forProject: "/a")
    func restored(_ payload: TerminalPayload) throws -> TerminalTab {
      let other = makeStore([project("/a", workrooms: ["main"])])
      let t = target(other, "/a", "main")
      other.terminals.restore(
        TargetSession(
          targetID: t.id.encoded,
          tabs: [TabSession(key: "r", kind: TabSession.terminalKind, terminal: payload)]),
        for: t)
      return try XCTUnwrap(other.terminals.tabs(for: t).first)
    }
    var payload = try XCTUnwrap(saved.terminal)
    payload.sessionID = UUID().uuidString
    XCTAssertEqual(try restored(payload).content.title, "bin/dev", "what it was started with")
    XCTAssertEqual(captured.last, "npm run dev", "its surface is still given the project's")

    payload.runCommand = nil
    XCTAssertEqual(try restored(payload).content.title, "npm run dev", "the project's, unsaved")
  }

  /// On a second Mac, Run shows the run already going on the workroom's host (D7): only a run
  /// session of THIS workroom counts, never a shell or another workroom's run.
  func testOnlyThisWorkroomsRunSessionsCount() {
    func session(_ tags: [String: String]) -> SessionDescriptor {
      SessionDescriptor(
        identifier: SessionIdentifier(UUID()), shellProcessID: 1, ttyDevice: 0,
        workingDirectory: "/w", isAttached: false,
        metadata: tags.map { SessionEnvironmentEntry(key: $0.key, value: $0.value) })
    }
    // As the daemon lists a live run: its foreground program as `command` (#836's negative
    // control: the run's command must not be read from there).
    let mine = session([
      "command": "node", SessionMetadataKey.workroom: "W", "kind": "run",
      SessionMetadataKey.title: "web", SessionMetadataKey.runCommand: "bin/dev",
    ])
    let shell = session([SessionMetadataKey.workroom: "W"])
    let other = session([SessionMetadataKey.workroom: "X", "kind": "run"])
    // An agent's `workroom new --run` in the workroom (#693): its command, not the project's Run.
    let opened = session([SessionMetadataKey.workroom: "W", "kind": "run", "opened_by": "outside"])

    XCTAssertEqual(
      RunCommands.runSessions(in: [shell, mine, other, opened], workroom: "W"),
      [RunCommands.LiveRun(id: mine.identifier.uuid!, command: "bin/dev", label: "web")],
      "with its command and its label, as the Mac that started it gave them")
  }

  /// The run tab a second Mac adopts, its daemon's label weighed as a snapshot of it would be.
  private func adopted(
    _ store: AppStore, _ t: TerminalTarget, runCommand: String?, label: String?
  ) throws -> (tab: TerminalTab, action: SessionLabelRule.Action) {
    let tab = store.terminals.addRestoredRunTab(
      for: t, command: "bin/dev", sessionID: UUID(), runCommand: runCommand, label: label,
      focus: false)
    guard case .terminal(let state) = tab.content else { throw XCTSkip("not a terminal") }
    let applied = try XCTUnwrap(store.terminals.sessionLabel(ofTab: tab.id, in: t, applying: label))
    let action = SessionLabelRule.action(
      heard: TerminalPanes.cleanedName(label), live: false, local: state.sessionLabel,
      applied: applied, synced: state.syncedLabel)
    return (tab, action)
  }

  /// A second Mac adopting a run another Mac started with another command names its tab by the
  /// command its daemon lists: the label that is that command names it nothing, so it isn't pinned
  /// and the program's own title outranks it.
  func testARunAdoptedFromAnotherMacIsNamedByTheCommandItsDaemonLists() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    store.runCommands.setRunConfig(RunConfig(command: "bin/dev", autoRun: false), forProject: "/a")
    let t = target(store, "/a", "main")
    let (tab, action) = try adopted(store, t, runCommand: "npm  run dev", label: "npm run dev")
    guard case .terminal(let state) = tab.content else { return XCTFail("not a terminal") }

    XCTAssertEqual(tab.content.title, "npm run dev", "the other Mac's command")
    XCTAssertNil(state.userTitle, "not a rename")
    XCTAssertEqual(captured.last, "bin/dev", "its surface is still given this Mac's")
    XCTAssertEqual(action, .agree, "the daemon's label agrees, so nothing pins it")
    state.liveTitle = "vite"
    XCTAssertEqual(tab.content.title, "vite", "the program's own title outranks it")
  }

  /// A run renamed on the Mac that started it keeps that name as a rename on the Mac that adopts
  /// it: it outranks the program's title, and clearing it shows the command (Codex on #836).
  func testARunRenamedOnAnotherMacIsAdoptedAsARename() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let (tab, action) = try adopted(store, t, runCommand: "npm run dev", label: "server")
    XCTAssertEqual(action, .take, "the label is a name the user gave it")

    store.terminals.applySessionLabel("server", forTab: tab.id, in: t)
    let renamed = try XCTUnwrap(store.terminals.tab(tab.id, for: t))
    guard case .terminal(let state) = renamed.content else { return XCTFail("not a terminal") }
    XCTAssertEqual(state.userTitle, "server", "a rename, so clearing it here has one to clear")
    state.liveTitle = "vite"
    XCTAssertEqual(renamed.content.title, "server", "it outranks the program's title")

    state.liveTitle = nil
    store.terminals.applySessionLabel("npm run dev", forTab: tab.id, in: t)
    let cleared = try XCTUnwrap(store.terminals.tab(tab.id, for: t))
    XCTAssertEqual(cleared.content.title, "npm run dev", "cleared, it shows the command")
  }

  /// From a daemon that lists no run's command (one from before #836), the label names the tab as
  /// the name it has unnamed; a label naming no command leaves this Mac's.
  func testARunAdoptedFromAnOlderDaemonIsNamedByItsLabel() throws {
    let store = makeStore([project("/a", workrooms: ["main"])])
    let t = target(store, "/a", "main")
    let (tab, action) = try adopted(store, t, runCommand: nil, label: "npm run dev")
    XCTAssertEqual(tab.content.title, "npm run dev")
    XCTAssertEqual(action, .agree)

    for label in [nil, "Run", "Terminal 3"] {
      let (other, _) = try adopted(store, t, runCommand: nil, label: label)
      XCTAssertEqual(other.content.title, "bin/dev", String(describing: label))
    }
  }
}
