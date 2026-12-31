# macapp performance facts

Measured facts about what the app's dependencies already do, so a "skip the work when nothing
changed" guard is proposed only where nothing below it skips the work already. Each was checked by
a probe, not by reading the app's own code; #503 proposed three such guards and two turned out to
exist already.

## Observation skips an equal whole-value set

On Swift 6.2 and later (CI, nightly and release build with Xcode 27.3), the `@Observable` macro's
setter is:

    set {
      guard shouldNotifyObservers(_x, newValue) else { _x = newValue; return }
      withMutation(keyPath: \.x) { _x = newValue }
    }

For an `Equatable` value, assigning a value equal to the stored one stores it and notifies no one.
The `_modify` accessor has no such check: an in-place mutation of the stored property (for example
`observable.dict[key] = value` on the `@Observable` class itself) always notifies, even when the
value is unchanged. Probe (scratch file, `withObservationTracking`): equal array assignment fired 0
observers, equal dictionary assignment 0, equal dictionary subscript write 1.

What follows from it in this app:

- `ProjectStore`'s project list (`projects`), `VCSStatusService`'s status collections
  (`workroomStatuses`, `rootRefs`, the commit and write counters and `creatingWorkrooms`),
  `RunCommandController`'s `runStates` and `pendingRunStarts` (its other run collections read and
  write each run tab's own cell, and write only what changes) and `WorkroomLifecycle`'s create and
  delete sets (`creationRunForTarget`, `deletingWorkrooms`, `deletingProjects`, and its `creatingWorkrooms`
  over the service's) are computed get/set over private stored properties, so even
  `projectStore.projects[i] = p` or `vcsStatus.workroomStatuses[sid] = s` is a whole-value set and
  gets the dedupe. An identical project list (`projects = fresh` on reload) notifies no one. Until
  step 2.1 of the architecture cleanup, `AppStore`'s forwarding proxies gave them this; the status
  collections moved from `ProjectStore` to `VCSStatusService` in step 2.4, and the create and
  delete sets to `WorkroomLifecycle` in step 2.5, with that shape; the creating set moved on to
  `VCSStatusService`, whose probes read it, in the Phase 2 cleanups. Whatever owns these
  collections next keeps that shape, or an unchanged status sweep or relabel redraws the sidebar
  again
  (`testAnUnchangedLocalStatusMergeNotifiesNoOneButKeepsItsClocks`,
  `testARunStateWriteThatChangesNothingNotifiesNoOne`,
  `testAProjectListWriteThatChangesNothingNotifiesNoOne`,
  `testACreateOrDeleteSetWriteThatChangesNothingNotifiesNoOne`).
- `ModalState` keeps its modals as `ActiveModal` values (step 2.2): the command-palette picker in
  a stored slot of its own, every other kind in one stored dictionary, and writing into either in
  place always notifies. Its setters therefore skip a write that changes nothing: raising the
  dialog already up, the error message already shown, or dismissing what isn't up
  (`testAModalWriteThatChangesNothingNotifiesNoOne`). A change to any modal but the picker still
  notifies every reader of the dictionary's modals, which the separate stored optionals before it
  did not; the picker has its own slot because every pane leaf reads `activePicker`, so a sheet
  going up would otherwise redraw them all.
- A field that changes on every write defeats the dedupe for the whole value. `WorkroomStatus`'s
  clocks (`lastChecked` and the rest) compare by presence through `PresenceEquatable` for this
  reason (#503). A view that needs a clock's time to redraw would not refresh under that rule.

## libghostty skips an unchanged size and scale

At the pinned engine (`GHOSTTY_SHA` in `vcs/scripts/build-ghostty-vt.sh`), `ghostty_surface_set_size` lands in
the embedded runtime's `updateSize`, which returns when width and height match the last call
(`src/apprt/embedded.zig:1024-1029`: "Runtimes sometimes generate superfluous resize events even if
the size did not actually change (SwiftUI)"). The core checks again
(`Surface.zig` `sizeCallback`, `self.size.screen.equals`). `ghostty_surface_set_content_scale` ends
in `contentScaleCallback`, which returns once the rounded DPI is unchanged. A Swift-side
comparison before these calls (`GhosttySurfaceView.updateMetalLayerSize`) saves only two FFI calls.

## A title event is cheap, and an agent retitles every frame

Ghostty raises `GHOSTTY_ACTION_SET_TITLE` for every OSC 0/2 it receives, with no dedupe
(`Surface.zig`, `.set_title`). A coding agent's spinner changes the title on every frame
("✳ Working", then "✻ Working"; see the fixtures in `TerminalPanesTests.swift`), so an
"unchanged title" early-out in `PaneLiveState.updateTitle` never fires for an agent. The
foreground-process read (`ghostty_surface_foreground_pid`, then `proc_name`) is skipped for a title
equal to the one shown; a changed title is stored in its own observable (`LiveTitle`), so a repaint
re-renders only the views that show it and does not republish the tab map.

The work per title event is small. Measured 2026-10-18 on an Apple-silicon Mac, 100,000 calls each:

| Call | Cost per call |
|---|---|
| `proc_name` | 0.3 to 0.5 µs |
| `NSImage(named:)`, image exists | about 0.05 µs |
| `NSImage(named:)`, no such image | about 55 µs (AppKit does not cache a miss) |

`ToolLogoRegistry` calls `NSImage(named:)` only for a `registry.json` entry, and every entry has its
`ToolLogo-<id>` asset, so production never misses. A registry entry added without its asset makes
every title event for that tool pay the miss.

## No synchronous file-system call on the main actor in the git and inspector code

A `stat`, `realpath` or directory read on a stalled network mount blocks its thread until the
kernel gives up, and on the main actor that freezes every window. `RepositoryLocation.local`
resolves on GCD (`runBlocking`), so it never blocks the main actor, but awaiting it has no timeout.
On #812 Codex needed three review rounds to find these calls.
`make app-lint` (and so CI's `app` job) runs `macapp/Scripts/check-main-actor-fs.py`, which flags
`realpath(`, `.fileExists(`, `.attributesOfItem(`, `.contentsOfDirectory(`, `.resourceValues(`,
`resolvingSymlinksInPath`, `RepositoryLocation.local(` and `canonicalPath(` under
`Core/VersionControl`, `Core/AppShell` and `Core/Terminal`. The fix is to run the call inside a
`GitRepositoryProbe.blockingRead` closure (`boundedRead` for async work, `localLocation` for a
repository location), off the main actor under a timeout. The only other way through is an entry in
`macapp/Scripts/main-actor-fs-allowlist.txt` with a one-line reason. A `nonisolated` function gets
no exemption, because a synchronous one runs on its caller's actor. A synchronous caller that needs an
answer at once reads a last-known one refreshed off the main actor (`FolderPresence`), and an async
path that builds on that answer, such as a restore, awaits a fresh check first
(`TerminalsSection.checkStartingFolders`). The allowlist tags the `Core/Terminal` calls that predate
its scan as `grandfathered`.

## Diagnosing application hangs

The hang tracker samples the main thread once, roughly two seconds into a stall. The leaf
frame tells you where the sample landed, not where the time went. `SentryConfig` groups hangs
by framework, so one cause can span groups and one group can contain several causes.

Each hang carries `hang.app_active`, `hang.window_visible` and `hang.screen_locked`, because the
SDK reports hangs in the background too. The first two are the last state the main thread recorded
before it stalled, and read `unknown` for a hang early in launch.

Compare nearby events from the same app run across groups. Match the timing, user action and
repeated stack frames before combining reports. A shared trace ID alone doesn't establish a
common cause. For suspected memory pressure, check `usable_memory` alongside `free_memory`:
low free memory alone can reflect reclaimable caches. Confirm the suspected bottleneck with
repeated samples or a profile of the reproduction before changing the code.

## Reading the engine's source

`vcs/scripts/build-ghostty-vt.sh` keeps the pinned engine's source at
`~/.cache/workroom/ghostty-vt/src-<GHOSTTY_SHA>` (`WR_GHOSTTY_VT_CACHE` moves the root), cloned
on the script's first run, unless `WR_GHOSTTY_SRC` or a `vcs/vendor/ghostty` checkout supplies it. GhosttyKit is built from the same upstream sha, so this source answers what a
`ghostty_surface_*` call does (`src/apprt/embedded.zig` for the C API, `src/Surface.zig` for the
core).
