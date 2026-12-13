# Workroom — macOS app

A native SwiftUI app that manages projects and their workrooms and opens a built-in
terminal (libghostty) in each. It integrates the `workroom` Go CLI by **bundling the
binary** and shelling out over its `--json` contract — no cgo, no duplicated logic.

> Status: **builds clean.** `xcodegen generate` + `xcodebuild` compiles the app and links
> the libghostty xcframework with zero warnings in our sources, embeds + (ad-hoc) signs the Go helper,
> and the helper speaks the `--json` contract. Runtime behaviour (terminals, mutations,
> shell reaping) still wants hands-on QA in Xcode. The CLI contract is unit-tested in
> the parent Go module.

## Prerequisites

- Xcode 15+ (macOS 14+ deployment target)
- Rust through rustup, with cargo-zigbuild and the musl targets (to build the embedded `workroom`;
  see `Scripts/build-daemon.sh`)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- Zig, at the `ZIG_VERSION` in `vcs/scripts/build-ghostty-vt.sh` (through mise when it is available),
  which `xcodegen generate` uses to build GhosttyKit on its first run

> **Runtime (not build):** the inspector's pull-request / CI section shells out to the GitHub CLI.
> It needs **`gh` ≥ 2.57.0** on `PATH` and an authenticated active account — the auth probe uses
> `gh auth status --active`, and `--active` landed in gh 2.57.0 (issue #50).

## Build & run

```bash
cd macapp
xcodegen generate          # writes WorkroomApp.xcodeproj (gitignored) from project.yml
open WorkroomApp.xcodeproj  # then ⌘R in Xcode
```

Or use the repo-root Makefile — the single entry point for every dev task, with the app
namespaced under `app-*` (run from the **repo root**):

```bash
make app-run        # xcodegen (if needed) → xcodebuild (Debug) → relaunch the app
make app-build      # build only
make app-test       # run WorkroomAppTests
make app-test-scripts # shell-script tests (build-daemon architectures, channel classification)
make app-format     # swift-format, rewrite sources in place
make app-lint       # swift-format --strict
make app-generate   # force-regenerate the .xcodeproj
make app-release    # notarized Release build + DMG installer (see below)
```

> **Adding a source file?** Run `make app-generate` first. XcodeGen expands the `WorkroomApp/`
> source glob into explicit file references in the (gitignored) `.xcodeproj`, so a newly added
> `.swift` file stays invisible to Xcode and `xcodebuild` until the project is regenerated.
> (`make app-run`/`make app-build` only regenerate when the `.xcodeproj` is missing, so
> regenerate by hand after adding files.)

Xcode resolves the local GhosttyKit package, and the `Build & embed workroom`
script phase (`Scripts/build-daemon.sh`) compiles the one Rust `workroom` binary (ADR 0078:
the CLI, and the daemon as `workroom serve`) into `Workroom.app/Contents/Resources/workroom`
and signs it, with its static Linux builds beside it as `workroom-linux-<arch>`. (Resources,
not `Contents/MacOS`: a binary named `workroom` there would collide with the `Workroom` app
executable on the case-insensitive filesystem.)

The binary is built **once per architecture in `ARCHS` and `lipo`'d**. The app is arm64 only
(ADR 0061), and that is asserted, not assumed: `release.sh` refuses to notarize a bundle
containing any Mach-O without an arm64 slice, or a second binary beside `workroom`, and
`Scripts/build-daemon_test.sh` covers the arch matrix and the one binary.

## Signing & distribution

The project is configured for team **B898J443L9**:
- **Debug** (`⌘R`): automatic signing with your *Apple Development* cert.
- **Release**: manual signing with *Developer ID Application*, hardened runtime, secure
  timestamp. `Scripts/build-daemon.sh` signs the embedded `workroom` the same way before the
  app's final signature.

Every configuration (Debug, Release and Nightly) signs with
`WorkroomApp/Workroom.entitlements`, which grants two hardened-runtime keys. Each exists
because macOS attributes what a terminal child does to the app that owns the terminal, so the
app has to declare it:

- `com.apple.security.automation.apple-events` + `NSAppleEventsUsageDescription` let macOS
  ask for permission when a local terminal command or script uses Apple Events to control
  another app, for example when `osascript` asks Finder about a folder.
- `com.apple.security.device.audio-input` + `NSMicrophoneUsageDescription`: the microphone grant
  covers every program Workroom runs with itself as responsible process: terminal commands,
  repository setup scripts and agent CLIs (Claude Code's voice mode is the motivating case).
  Without the entitlement the hardened runtime refuses before TCC is consulted and voice fails
  with no prompt at all; the usage string is what the one-time prompt shows. Ghostty and iTerm2
  declare the same pair.

Usage strings live in `project.yml`'s `info.properties`; `make app-generate` renders them into
the checked-in `Info.plist`. `Scripts/test-invariants_test.sh` checks both entitlements and
their usage descriptions. Terminals keep running under the session helper the previous version
started, and new terminals do too while that helper lives, so an update does not change which
app instance macOS attributes them to. The helper stays alive while Workroom is open, so if
voice input does not prompt after an update, close every terminal, quit Workroom, wait about
half a minute (or until `pgrep -f 'workroomd? serve'` shows the helper has exited), then
relaunch. If it still fails, check System Settings › Privacy & Security ›
Microphone for the Workroom entry.

To produce a notarized, stapled `Workroom.dmg` installer (the app inside is notarized +
stapled too), first install `create-dmg` and store notary credentials once (app-specific
password from appleid.apple.com — not your Apple ID password):

```bash
brew install create-dmg
xcrun notarytool store-credentials "workroom-notary" \
    --apple-id "you@example.com" --team-id B898J443L9 --password "abcd-efgh-ijkl-mnop"
```

Then:

```bash
make app-release   # Release build → notarize → staple → drag-to-Applications DMG (Scripts/release.sh)
```

CI authenticates notarytool with an App Store Connect API key instead of the keychain
profile — set `NOTARY_KEY_PATH` (a `.p8`), `NOTARY_KEY_ID`, and `NOTARY_ISSUER_ID` and the
script uses those automatically.

Prefer not to use XcodeGen? Create a SwiftUI macOS App target manually, link the output of
`vcs/scripts/build-ghostty-vt.sh --kit` to `GhosttyKit/GhosttyKit.xcframework`, add the
`GhosttyKit/` package, add the `WorkroomApp/` sources, and add `Scripts/build-daemon.sh`
as a Run Script phase **after Compile Sources**.

## Auto-update (Sparkle)

The app self-updates via [Sparkle](https://sparkle-project.org): it polls an *appcast* feed and
installs newer, EdDSA-signed DMGs. Wiring lives in `Core/AppShell/Updater.swift` (the "Check for
Updates…" menu item and the Settings toggle); the `SU*` keys in `project.yml` set the feed URL,
the public key, and automatic checks (on by default). The update artifact is the same notarized
DMG we ship, signed with an Ed25519 key whose **public** half is embedded as `SUPublicEDKey`.

The appcast is hosted as `appcast.xml` on a fixed **`appcast`** GitHub release
(`…/releases/download/appcast/appcast.xml`); each `v*` release appends an item to it via
`Scripts/appcast.sh`. **Workroom Nightly reads its own feed**, `appcast-nightly.xml`, on the same
release — Sparkle always offers untagged (stable) items to every client whatever `allowedChannels`
says, so a shared feed offered the Nightly app the main Workroom DMG and it failed the
code-signing check with *"The update is improperly signed"* (see [Auto-update](../docs/contributing/releasing.md#auto-update-sparkle-appcast)).
`project.yml` templates `SUFeedURL` on `$(WORKROOM_APPCAST)` and the `Nightly` config overrides it. Versioning is tag-driven: `release.sh` sets `CFBundleShortVersionString`
from the tag and `CFBundleVersion` to the commit count (monotonic, so Sparkle always sees a newer
release as an upgrade).

The update dialog renders each item's `<description>`, which holds the GitHub release notes.
Because those notes are curated *after* the release publishes (the release ships with GitHub's
generated notes), the `appcast-notes` workflow re-renders the matching item's `<description>` from
the release's current body on every `release: edited` event — so editing a release's notes
refreshes the in-app changelog automatically. Fix a published feed by hand with
`TAG=vX.Y.Z REPO=owner/repo GH_TOKEN=$(gh auth token) Scripts/appcast-notes.sh`.

**One-time setup:**

```bash
# Generate the EdDSA keypair (stores the private key in your login Keychain, prints the public).
DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys      # after a build resolves Sparkle
# → paste the printed public key into project.yml's SUPublicEDKey, then regenerate: make app-generate

# Export the private key and add it as the GitHub Actions secret SPARKLE_PRIVATE_KEY:
…/bin/generate_keys -x sparkle_private_key.txt   # add file contents as the secret, then delete it
```

Until `SUPublicEDKey` is filled in and `SPARKLE_PRIVATE_KEY` is set, the app still builds and
ships — `release.sh` just skips appcast signing (no auto-update yet). The first Sparkle-enabled
release is a baseline; auto-update kicks in for the release after it. **Never delete the
`appcast` release** — old installs poll its URL forever.

## Architecture

- `Core/<Context>/` and `Views/<Context>/` — one folder per `CONTEXT.md` context (`AppShell`,
  `WorkroomManagement`, `VersionControl`, `Terminal`, `RemoteHosts`, `DaemonConnection`,
  `CodingAgents`); a new file goes in the folder of the context that owns it.
- `App/WorkroomApp.swift` — `@main`; sets `PATH` at launch so the helper/terminals find git.
  `App/AppDelegate.swift` holds the launch sequence and the key monitor,
  `App/FocusedValues.swift` the menu's focused values, and `App/Menus/` the menu bar commands.
- `Core/WorkroomManagement/WorkroomCLI.swift` — `Process` wrapper over the bundled binary: locates it in the
  bundle, overlays `PATH` onto the inherited env, drains stdout/stderr concurrently,
  enforces per-command timeouts, and decodes the JSON envelope (`ok` / `error.kind`).
- `Core/AppShell/AppStore/AppStore.swift` — `@MainActor` store; loads via `list --json` (config-only first,
  then `--warnings=fast`), and mutates via `add-project` / `create` / `delete`.
- `Core/Terminal/TerminalPanes.swift` — each window's layout of its live terminals **per workroom**,
  over the app's tabs in `TerminalTabs.swift`, kept for the app session so switching doesn't kill
  running shells (ADR 0069).
- `Views/` — `NavigationSplitView`: projects sidebar · workroom list · terminal detail,
  with empty/error states, a destructive delete confirmation, and a detail toolbar.
- `Core/WorkroomManagement/Models.swift` — `Codable` mirrors of the `--json` contract (lenient decoding).
- `Core/Terminal/SavedLayout.swift` / `SavedLayoutStore.swift` / `SavedLayoutCoordinator.swift` — the saved
  session (issue #46): open panels, split layouts, selection and window frames, restored on the next
  launch. Stored as
  `~/Library/Application Support/Workroom/<bundle id>/session.json` — scoped by bundle id so
  Workroom, Workroom Dev and Workroom Nightly never restore each other's windows. Deleting that file
  is always safe: the app then launches as it would on a fresh install. Ordinary workroom shells
  reattach via the bundled session helper — the `workroom` daemon (`workroom serve`, formerly
  `workroomd`) for anything created since the migration, and the older `workroom-session` for sessions that
  helper is still holding, resolved per session so nothing is taken away mid-use. A pane whose
  session has ended opens a new one in its remembered directory, says so in a toast over the pane, and
  survives quitting from then on. Run tabs survive quit too (#522, ADR 0058): a restored run tab
  reattaches to its still-running server.

## Things to verify on first build (marked `TODO` in code)

1. **libghostty pin**: the `GhosttyKit` xcframework, built from one upstream commit because the
   embedding C API is not yet stable. `GHOSTTY_SHA` in `vcs/scripts/build-ghostty-vt.sh` is the
   single source of truth for the engine — don't restate it here. ✓ the app builds + links.
2. **Terminal teardown** (`TerminalPanes` → `GhosttySurfaceView.tearDown`): ✓ frees the
   surface via `ghostty_surface_free` (callbacks cleared first). Still worth a runtime check:
   switch/delete workrooms repeatedly and confirm no orphaned shells in `ps`.
3. **Signing/notarization**: ✓ configured (Developer ID for Release, team B898J443L9;
   helpers signed by `Scripts/build-daemon.sh` and `Scripts/embed-session-helper.sh`). Run `Scripts/release.sh` to build + notarize
   + staple + package the DMG installer (after the one-time `notarytool store-credentials`
   above). See "Signing & distribution".
4. **Process-group kill** (`WorkroomCLI.run`): the MVP uses `terminate()` + non-interactive
   git env; a full group-kill of git grandchildren would need a `posix_spawn` launch.
