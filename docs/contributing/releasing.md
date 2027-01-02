# Deployment & Releases

Part of the [contributor guide](../../CONTRIBUTING.md). After a release publishes, use the
curate-release skill when your agent has it. Before signing off a Nightly, or tagging a release
from it, run the manual checklist in [Signing off a Nightly](nightly-sign-off.md).

There is no server to deploy — Workroom is a desktop app plus a CLI distributed through **GitHub
Releases**. "Deployment" here means cutting a release: GitHub Actions builds and publishes both
components automatically when you push a version tag.

## Continuous integration

For a background watcher that reports check transitions and failures promptly, see
[PR watching](../agents/pr-watching.md), including the separate review checks before merge.

`.github/workflows/ci.yml` runs on every push to `master` or a `release/**` maintenance branch,
and every PR against either. It calls one workflow per language, each holding that language's jobs:
`ci-actions.yml` (`workflows`), `ci-rust.yml` (`rust`,
`daemon-terminal-state`, `daemon-linux`, `site`), `ci-app.yml` (`app-packages`, `app`, `app-scripts`,
`build-daemon`, `cli-archives`) and
`ci-docs.yml` (`docs-deploy`, master pushes only). Each check is named `<call> / <job>`, such as
`app / app`.

The `ci-app.yml` jobs, the only ones on macOS, are skipped on this repository's own PRs to `master`.
`make pre-push` runs the same checks on the author's Mac (a packaging test may rest on an earlier pass
with the same sources, tools and settings), and `make pre-push-status` reports its pass
as the commit status `local / macos`. A failure that shows only on a clean runner therefore appears
on `master`, after the merge. The hosted jobs still run on branch pushes and on PRs from forks,
Dependabot or against `release/**`. The `full-ci` label runs them unfiltered on any PR, and on each
later push while the label stays (`ci-full.yml`, checks named `full / <job>`). `cli-archives` still
runs on branch pushes only.

CI's macOS jobs run on [Namespace](https://namespace.so) through the runner profile
`namespace-profile-macos`. The profile, not this repository, picks the machine and base image: it
needs macOS 27 with the Xcode that `setup-app-build` pins. Nightly, Nightly UI tests and Release
don't use Namespace: their macOS jobs run on GitHub's `xcode-27` runner. Raising the Xcode pin
means checking both images have the new version first. Linux jobs stay on `ubuntu-latest`.

`ci-docs.yml` asks for the site to be published to workroom.computer: it dispatches `site.yml`
(`gh workflow run site.yml --ref master`, which `actions: write` allows). Only `site.yml` uploads to
production, and it always builds master's tip, in its own queued `site-production` concurrency
group, so an older commit's run cannot overwrite a newer deploy, and a run replaced while it waits
is cancelled in that workflow, never in the CI run that dispatched it. `site.yml` also runs daily
and by hand, and `release.yml`, `nightly.yml` and `appcast-notes.yml` dispatch it once each has
republished the appcast. It calls `site-deploy.yml`, which tests and builds the site with `wr-site`,
then uploads it to the `workroom` Cloudflare Pages project with Wrangler. The upload needs the
`CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` secrets, and without them the run warns and
skips only the upload. `site-preview.yml` calls the same workflow for a pull request that changes
`site/` or `wr-site`: a preview deployment on the Pages branch `pr-<number>` (never the PR's own
branch name, which a fork could set to `master`) and one comment with its URL; a fork's pull
request is only built and checked.

Every push to `master` or `release/**` runs the full CI suites, including both Rust configurations,
all Swift packages, the full app tests, both Linux builds and the Release packaging checks. Only
PRs use the diff in `changes`. It compares the proposed merge with the base branch. Missing diffs and unknown
paths run all PR checks. Skipped jobs still report their status.

On a PR, `scripts/ci/changed_areas.py` selects jobs and tests. Add new inputs there when a test
starts reading files outside its tree. To see what a PR would run locally:

```sh
git diff --name-only --no-renames origin/master...HEAD | python3 scripts/ci/changed_areas.py
```

- Package source changes run the package, its consumers and their dependencies. Changes to package
  tests add only their own package.
- The app job builds the whole test target. It runs the XCTest classes for the changed areas and
  edited test files. Shared inputs and unfamiliar areas run the full target. The PR test host needs
  only the Mac binary. `build-daemon` checks the full Debug bundle when its inputs change.
- Changes to individual Rust integration tests run those binaries and the test that checks how they
  start commands, in both configurations. Shared helpers and source changes run the full Rust suites.
  The Mac daemon and supervisor checks run when their inputs change.

`test_tool_pins.py` fails when a pin is
written two ways: Zig in the install-zig composite and `vcs/scripts/build-ghostty-vt.sh`,
cargo-zigbuild anywhere but its composite, or Rust in the workflows and `mk/vcs.mk`. The build steps the three workflows share
(Xcode and Homebrew; Zig, the rustup targets and cargo-zigbuild; the signing certificate) are
composite actions under `.github/actions/`.

- **`workflows` job** (`ubuntu-latest`): `make actions-lint`, `make app-scripts-lint`, the
  `scripts/ci/` tests and `daemon-name_test.sh`. Never skipped.
- **`rust` job** (`ubuntu-latest`): `cargo fmt --check`, `cargo clippy -- -D warnings`, `cargo doc` with
  `RUSTDOCFLAGS="-D warnings"`, and `cargo test` for the whole `vcs/` Rust workspace, on a pinned
  toolchain. That covers the CLI: its unit tests, the contract suite's groups that run on Linux, and
  the docs-site checks (the CLI pages, and the format and Nightly markers, for which it checks out
  the tags). `make vcs-lint` runs the same format, lint and doc checks locally, plus the
  `daemon-terminal-state` job's clippy pass and a `terminal-state` doc check CI does not run.
- **`app-packages` job** (`namespace-profile-macos`): sets up Xcode 27.3 and runs `make app-package-test`, the local
  Swift packages' own `swift test` suites, beside `app` rather than ahead of its build.
  CI builds the local packages together in a temporary SwiftPM workspace so they compile shared
  dependencies once. Each package still runs its own tests. SwiftPM resolves SyntaxHighlighting's
  pinned grammar revisions from the app's cached Git repositories when available.
  To reproduce the CI build locally, run `make app-package-test CI_SHARED_BUILD=1`. Local builds
  normally use each package's existing build directory, as do Nightly and release builds.
- **`app` job** (`namespace-profile-macos`): sets up Xcode 27.3, `brew install xcodegen`, runs `make app-lint`
  (swift-format `--strict`), restores the sources' mtimes to their landing times (`macapp/Scripts/restore-mtime.py`,
  so the cached build dir rebuilds only what changed since the checkout it was built from), then
  `make app-test` with **ad-hoc signing** flags (hosted runners have no signing cert), e.g.:

  ```
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=
  ```

  The runner builds and tests in one Xcode invocation to avoid resolving packages twice. Local
  builds still run separately so only the tests wait for the GUI lock. Branch pushes exercise
  Xcode's full build phase, including both Linux binaries.

  The app job also runs the few Rust tests that only mean something on macOS: the daemon's `pty::tests`
  and its stale-socket relay tests (macOS sets a new socket's close-on-exec flag in a second call,
  and those tests cover what a child spawned in between inherits), and the whole CLI contract suite,
  whose Mac-only groups are ignored on Linux. Everything else in Rust stays on the `rust` job.
  Master saves the Xcode build when the app tree changes. It saves Cargo artifacts separately
  when the Rust workspace, shared fixtures, project settings or daemon build script change.
  Both caches also track the toolchain. A cache hit still runs the build and tests.
- **`build-daemon` job** (`namespace-profile-macos`): runs the packaging tests against real builds for macOS and
  both Linux architectures. Branch pushes exercise Debug and Release. PRs exercise Debug. Master
  saves Cargo's intermediate files, including Workroom's. Each run starts with an empty output
  directory. A saved Git index keeps changed sources newer than cached products. A toolchain or
  lockfile change starts a new cache. `cli-archives` reuses the dependencies and stamps its own
  versions.

## Release validation

Before tagging Stable or a prerelease, including a patch, run the full matrix on a clean checkout
of the exact commit. Record `git rev-parse HEAD` and each result, including skips. Run one suite
at a time without test filters. PR checks select affected areas, and the scheduled Nightly UI
workflow runs independently of publication.

Run `unset WORKROOM_BIN WR_LINUX_DAEMON` in the validation shell so the CLI contract and remote
tests use binaries built from this checkout. Keep an override only if you can verify and record
that the supplied binary was built from the exact candidate commit.

| Coverage | Run from the repository root |
| --- | --- |
| Workflows and scripts | `make actions-lint`, `make app-scripts-lint`, `make ci-scripts-test` |
| Third-party notices and site | `make notices-check`, `make docs-check`, `make site-js-test` |
| Rust and CLI | `make vcs-lint`, `make vcs-test`, `make contract-test`, `make vcs-lint-linux`, `make vcs-test-linux` |
| App, packages and helpers | `make app-lint`, `make app-test-scripts`, `make app-test-supervisor`, `make app-package-test`, `make app-test` |
| Full UI suite | `make app-uitest-vm APP_UITEST_FLAGS=` clears the usual exclusions, including session restoration. Use `make app-uitest APP_UITEST_FLAGS=` on the host only with explicit permission. |
| Remote hosts and containers | `make app-test-remote` with all [required runtimes](../../CONTRIBUTING.md) available and `REMOTE_SUITES` unset |

Stop on a failure or missing coverage. Resolve unexpected skips before counting a suite as passed.
For a release from Nightly, confirm the owner completed [manual sign-off](nightly-sign-off.md)
on that build. Check the tag target against the recorded SHA before pushing. If the commit
changes, validate the new candidate.

## Cutting a release

Releases are **tag-driven**. Push a `v*` tag and `.github/workflows/release.yml` does the rest:

```bash
git tag v1.4.0
git push origin v1.4.0
```

A clean `vX.Y.Z` tag publishes as a normal ("Latest") release; a tag with a prerelease component
(e.g. `v2.0.0-beta.1`, `v1.4.0-rc1`) is marked as a GitHub **pre-release** so it never becomes
"Latest" (`macapp/Scripts/publish-assets.sh`, which classifies the tag with `channel-helper.sh`).
The `publish` job creates the release as a draft with GitHub's generated notes, uploads every file,
checks them, and only then publishes it, so "Latest" never names a release without its archives.

You can build the standalone archives locally before tagging (ad hoc signed, nothing published).
The output directory must not exist yet:

```bash
VERSION=1.4.0 macapp/Scripts/cli-archives.sh build dist
```

**After a release publishes, curate its GitHub release notes** — replace GitHub's generated
notes with a succinct, themed summary (a headline, a one-line framing, and grouped bullets). Editing
the release notes also triggers `appcast-notes.yml`, which re-renders the Sparkle update dialog's
notes from your curated body.

## Patch releases

`master` is always the **next minor**. Patches to an already-released line ship from a maintenance
branch, so shipping `v2.0.1` never means holding back what's landed on master.

Branch **lazily** — only when the first patch is actually needed, never eagerly at each minor:

```bash
git branch release/2.0 v2.0.0
git push -u origin release/2.0
```

Land the fix on `master` first, then carry it over and tag:

```bash
git checkout release/2.0
git cherry-pick -x <sha>          # -x records the source commit in the message
git push
# After branch CI and full release validation of this cherry-picked commit:
git tag v2.0.1 && git push origin v2.0.1
```

`release.yml` triggers on `push: tags: v*` with no branch filter, so a tag on a release branch cuts
a real release exactly like one on master — nothing to configure.

**Cherry-pick, never merge back.** Merging `release/2.0` into `master` would make `v2.0.1`
reachable from master, and the nightly's `git describe` would then compute its base off a patch tag
that has nothing to do with master's line. Fixes flow master → release branch, one way.

**One caveat if you ever patch an *old* minor** (tagging `v2.0.1` after `v2.1.0` has shipped):
GitHub's `/releases/latest` picks the most recent non-prerelease by **creation date**, not semver,
so `v2.0.1` would become "Latest" and the stable updater — which reads `/releases/latest` for
byte-parity with the download page — would offer 2.1 users a downgrade. If that becomes a real
workflow, the stable updater needs to move to the `pre` channel's list-and-max-semver path.
Patching only the newest released line (the normal case) is unaffected.

## Release channels

Channels are delivered as **two products**, not one switchable install:

- **Main product** — one install (the `workroom` CLI and the "Workroom" app) that tracks **stable**
  or **pre**, chosen at runtime (`workroom update --channel stable|pre`, or the app's *Settings ▸
  About ▸ Release channel*). Mutually exclusive; no side-by-side.
- **Nightly product** — a **separate download** (the `workroom-nightly` CLI and a distinct "Workroom
  Nightly" app: own bundle id `…workroom.nightly`, name, violet icon) pinned to nightly, running
  **alongside** the main install (and the Debug "Workroom Dev" build). Channel here is a *build
  identity*, not a runtime preference, so nothing can drift or collide.

| Channel | Source | Appcast tagging | Delivered as |
| --- | --- | --- | --- |
| `stable` | clean `vX.Y.Z` tags (master, or a `release/X.Y` branch) | untagged (Sparkle default — everyone) | main app / `workroom` |
| `pre` | `vX.Y.Z-beta.N` / `-rc` / `-alpha` tags | `<sparkle:channel>pre</sparkle:channel>` | main app / `workroom` |
| `nightly` | daily build off `master` | `<sparkle:channel>nightly</sparkle:channel>` | Workroom Nightly / `workroom-nightly` |

`stable` and `pre` fall out of the normal tag-driven release above. **Nightly** is a scheduled
build — `.github/workflows/nightly.yml` runs on a daily cron (and `workflow_dispatch`), building the
`Nightly` configuration ("Workroom Nightly" app) and baking the nightly channel
(`WORKROOM_RELEASE_CHANNEL=nightly`) into the binary in the standalone archives. It's hosted on a single fixed **`nightly`** prerelease whose assets and appcast item are
clobbered in place each run (no per-day tags accumulate). Its version is
`<base>-nightly.<commit-count>`, where `<base>` is derived from the latest tag reachable from
master — a prerelease tag targets its own release (`v2.0.0-rc.1` → `2.0.0`), a stable tag bumps the
**minor** (`v2.0.0` → `2.1.0`) because master is the next minor and patches ship from a
`release/X.Y` branch. The commit count is the monotonic key the CLI and Sparkle order nightlies
by. A no-new-commits guard skips a run when nothing changed, and the release title (the version) is
stamped only after assets + appcast publish succeed, so a partial run retries.

Two appcast feeds: `appcast.xml` carries stable + pre for the main app (whose `allowedChannels` is
the picked stable/pre floor), and `appcast-nightly.xml` carries the single rolling nightly item.
They are separate because Sparkle offers every *untagged* item to every client whatever
`allowedChannels` says, so one shared feed offered the nightly app the main DMG — see
[Auto-update](#auto-update-sparkle-appcast) for the failure it caused. Sparkle's bundle-id check
still backstops a cross-product install, but it is a backstop, not the channel filter.

The canonical tag → channel classification lives in the CLI's
**`vcs/crates/workroomd/src/commands/channel.rs`**, mirrored by
`macapp/WorkroomApp/Core/AppShell/ReleaseChannel.swift` and `macapp/Scripts/channel-helper.sh`, on one
shared fixture, `testdata/channel_cases.tsv` — keep the three in sync. All appcast-writing workflows (`release`, `nightly`, `appcast-notes`) share a
`concurrency: appcast-feed` group so they can't
clobber each other's `appcast.xml` edits.

## Required CI secrets

The `publish` job needs only the default `GITHUB_TOKEN`. The `macapp` job, which builds the app and
the standalone archives (their darwin binaries are signed and notarized too), needs Apple
signing/notarization credentials (plus optional Sparkle/Sentry):

| Secret | Purpose |
| --- | --- |
| `MACOS_CERTIFICATE` | Base64-encoded Developer ID Application `.p12` |
| `MACOS_CERTIFICATE_PWD` | Password for the `.p12` |
| `KEYCHAIN_PASSWORD` | Password for the temporary build keychain |
| `NOTARY_KEY` | Base64-encoded App Store Connect API key (`.p8`) |
| `NOTARY_KEY_ID` | App Store Connect API key ID |
| `NOTARY_ISSUER_ID` | App Store Connect issuer ID |
| `SPARKLE_PRIVATE_KEY` | _(optional)_ EdDSA key to sign the DMG for the appcast |
| `SENTRY_AUTH_TOKEN` / `SENTRY_ORG` / `SENTRY_PROJECT` | _(optional)_ dSYM upload to Sentry |

> If the notarization job fails with a `403` / "agreement missing or expired", that's an Apple
> account gate — accept the latest agreement at developer.apple.com, then `gh run rerun <id> --failed`.

## Release artifacts

Each release publishes both components:

| Artifact | Pattern | Example |
| --- | --- | --- |
| CLI archive (macOS/Linux) | `workroom_<version>_<os>_<arch>.tar.gz` | `workroom_1.4.0_darwin_arm64.tar.gz` |
| CLI checksums | `checksums.txt` | `<sha256>  workroom_1.4.0_darwin_arm64.tar.gz` per line |
| macOS app installer | `workroom-macos-app_<version>.dmg` | `workroom-macos-app_1.4.0.dmg` |
| Nightly CLI archive | `workroom_nightly_<os>_<arch>.tar.gz` | `workroom_nightly_linux_amd64.tar.gz` |
| Nightly app installer | `workroom-macos-app_nightly.dmg` | (clobbered on the fixed `nightly` release) |
| Sparkle feed (main app) | `appcast.xml` | published to a fixed `appcast` release |
| Sparkle feed (Nightly app) | `appcast-nightly.xml` | same `appcast` release, single rolling item |

Nightly asset names are **version-independent** (the fixed `nightly` release clobbers them each
run, so download URLs stay stable). `workroom update` on the stable/pre channels resolves the exact
asset URL from the GitHub API rather than constructing it, so those don't share the name-lockstep
constraint below; the constructed path is still used by `install.sh` and the nightly channel.

The CLI archives hold the one Rust `workroom` binary, the CLI and the daemon (ADR 0078), and its
`THIRD-PARTY-NOTICES.txt`, both at the archive's root. `macapp/Scripts/cli-archives.sh build`
makes them in the `macapp` job, for `darwin` and `linux` × `arm64` and `amd64`: with Rust
`VCS_RUST` (`mk/vcs.mk`) and the `terminal-state` feature, as the app's binary is built, and
stamped with the version (`WORKROOM_VERSION`) and, for the Nightly, the channel. darwin is one thin
Mach-O per arch, signed with the Developer ID (hardened runtime, secure timestamp) and notarized;
a bare Mach-O can't be stapled, so Gatekeeper checks its ticket online. linux is a static musl ELF
per arch. Windows builds of the CLI have ended; installed copies keep working but get no updates,
and `install.ps1` is gone with the Go CLI (#682). `cli-archives.sh
check`, which the build and the `publish` job both run, refuses any other set of files, a Go binary,
a binary whose `update` reaches a test server, or a bad checksum, and runs every binary of its own
OS: `version --json` must report exactly the version and channel. So each binary runs before
anything publishes: the darwin ones in the build (the amd64 one under Rosetta), the linux ones in
`publish` (the arm64 one under qemu-user). `publish-assets.sh` then refuses a release holding any
other archive, a Windows one included. `macapp/Scripts/cli-archives_test.sh` builds both channels'
archives for this Mac, checks their names, layout and checksums and that `check` refuses each kind
of bad archive, then runs an older Rust `workroom`'s own `workroom update` into them, stable and
nightly, from a releases server on 127.0.0.1. The release runs the CLI contract suite against the darwin arm64 binary unpacked from its
archive, and the Nightly does too, skipping the four cases whose goldens are the main binary's: the
nightly's baked channel changes `version --json` and refuses `update --channel` by design.

**Dry-run the Nightly** before a change to this pipeline ships: run `nightly.yml` with `dry_run`
(`gh workflow run nightly.yml --ref <branch> -f dry_run=true`). It builds, signs and notarizes as
a night does, then its `dry-run` job uploads into a draft release of its own,
`nightly-dryrun-<run id>`, checks it as `publish` checks the nightly, confirms it isn't GitHub's
Latest, and deletes it. `publish` doesn't run, so the `nightly` release, the appcast, the download
stats and Sentry are untouched; `test-invariants_test.sh` pins those guards.

These are the names the retired Go CLI's goreleaser gave its archives, kept so `install.sh` and
every installed Go CLI's `workroom update` reach the Rust binary. The archive name
(`workroom_<version>_…`) is what `install.sh` builds and what the updaters (`commands/update.rs`, and
the Go CLI's updater in every install before the swap) look up, so the script and those paths must stay in lockstep — a rename in one
without the others breaks `curl | sh` and `workroom update`. Intel Macs keep a standalone CLI
(`darwin_amd64`), though the app is arm64 only (ADR 0061).

## Third-party notices

Workroom's dependencies' licences ask for their copyright and licence text to go with every copy
(#714). `make notices` writes two files, and `make notices-check`, in CI's `rust` job, fails when
either is stale or a shipped crate's licence is not on `third-party/about.toml`'s accepted list:

- `vcs/crates/workroomd/THIRD-PARTY-NOTICES.txt`, the `workroom` binary's: every crate it links on
  its four targets, read by cargo-about from `Cargo.lock`, and the other code compiled into it. The
  binary embeds it, since a remote host is pushed only the binary, and the standalone archives
  carry it beside the binary (from #681).
- `macapp/Resources/THIRD-PARTY-NOTICES.txt`, the app's, at `Contents/Resources/` in the bundle:
  the binary's notices and everything else the bundle ships.

What isn't a crate is listed in `third-party/components.json`, with its licence files under
`third-party/licenses/`. Each entry is pinned to the line that decides its version, such as
`GHOSTTY_SHA` or a `Package.resolved` pin, so bumping one fails the check until the entry and its
licence files are copied from the new version. A new Swift package or vendored grammar fails it
too, until it has an entry. Install the pinned cargo-about with
`cargo install cargo-about --locked --features cli --version <CARGO_ABOUT_VERSION in mk/notices.mk>`.

## The macOS app release pipeline

The `macapp` job runs `make app-release` (`macapp/Scripts/release.sh`) on `xcode-27` with Xcode 27.3:

1. `xcodegen generate`, then `xcodebuild archive` with `MARKETING_VERSION` from the tag and
   `CURRENT_PROJECT_VERSION` from the commit count (a monotonic build number for Sparkle).
2. `exportArchive` with Developer ID signing (re-signs nested helpers, including the embedded
   `workroom` binary, ADR 0078), then checks the bundle holds that one binary and its Linux builds
   and nothing of the former `workroomd` layout.
3. _(optional)_ upload dSYMs to Sentry.
4. Verify signatures, then **notarize** the app (`xcrun notarytool submit --wait`), **staple** the
   ticket, and run a Gatekeeper assessment (`spctl`).
5. Build the DMG (`create-dmg`, signed), notarize + staple the DMG too.
6. _(optional)_ EdDSA-sign the DMG for Sparkle and write `appcast-fields.env`.

The job then builds, signs and notarizes the standalone archives (`macapp/Scripts/cli-archives.sh
build`, [Release artifacts](#release-artifacts)) and, for a tag, runs the CLI contract suite against
the binary in the darwin arm64 one. The `publish` job checks the archives again, creates the release and uploads
them with the DMG, as `workroom-macos-app_<version>.dmg` (`macapp/Scripts/publish-assets.sh`).

## Auto-update (Sparkle appcast)

Existing app installs update themselves via [Sparkle](https://sparkle-project.org). After the DMG is
published, `macapp/Scripts/appcast.sh` merges a new `<item>` (version, build number, minimum system
version, download URL, EdDSA signature, release notes) into `appcast.xml` and uploads it to a fixed
`appcast` GitHub release that serves as the feed. When you later curate the GitHub release notes,
`.github/workflows/appcast-notes.yml` re-renders that item's `<description>` so the in-app update
dialog shows the polished notes instead of raw commits.

**Channels.** `appcast.xml` carries stable and pre: `appcast.sh` tags each item with
`<sparkle:channel>pre</sparkle:channel>` (stable items stay untagged), and the **main app** reads
`Updater.allowedChannels(for:)` = the picked stable/pre floor (from *Settings ▸ About ▸ Release
channel*). Sparkle only offers items whose channel is allowed, and the untagged/default channel is
always allowed, which gives the nested stable ⊂ pre model for free. Pre/GA items are appended and
idempotent on `(channel, build)`.

**Historical exception:** `v2.0.0-beta.22` introduced channel selection. Earlier installs could
only see untagged items, so this prerelease was deliberately left untagged to let them upgrade.
When repairing the main feed, preserve both the missing channel and its `<!-- wr:pre:420 -->`
marker. The marker keeps a repeat publish from inserting a second, channel-tagged copy.

**Workroom Nightly reads a separate feed**, `appcast-nightly.xml` — a single rolling item, rewritten
whole each run so its enclosure signature never goes stale. It gets its own feed precisely *because*
the untagged/default channel is always allowed: on the shared feed, `allowedChannels = {nightly}`
did not stop Sparkle offering a Nightly install the main Workroom DMG, and it happened as soon as a
stable build number outran the newest nightly item — v2.0.0 (build 769) against nightly 767 on
2026-09-10. Sparkle then refused the download at the code-signing check, because the two apps carry
different bundle identifiers by design, and every Nightly user saw *"The update is improperly signed
and could not be validated."* That check is a backstop, not a channel filter; separate feeds are
what actually keeps the two products apart. The feed URL is per-configuration:
`project.yml` templates `SUFeedURL` on `$(WORKROOM_APPCAST)`, which the `Nightly` config overrides.
`Scripts/test-invariants_test.sh` pins all three halves.

The nightly item is *also* still written into `appcast.xml`, so installs predating the split can
reach a build that knows the new URL; drop that dual write once none remain. The app's channel is
separate from the CLI's `workroom update` channel — the app is Sparkle-managed, the standalone CLI
self-updates.

**Upgrade migration (main app).** New installs default to `stable`. But since the app has only ever
shipped betas, an existing user upgrading into the channel-aware build would otherwise be defaulted
to `stable` and stop receiving betas until GA. So on first launch, if the channel preference is unset
*and* the running build is a prerelease, `Updater` opts the user into `pre` — preserving their
existing beta update stream. A legacy `nightly` selection (the first-pass picker briefly offered it)
is coerced to `stable`, since nightly is now the separate Workroom Nightly product. Fresh/stable
installs are untouched; the nightly build skips migration entirely (its channel is fixed).
