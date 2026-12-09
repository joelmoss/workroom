---
name: curate-release
description: Workroom's tag-driven release process — channel architecture (stable/pre vs the side-by-side Nightly build), keeping the channel-classification logic in lockstep across Rust/Swift/shell, signing off a Nightly, and curating GitHub release notes after a tag publishes.
---

Tag-driven (see `docs/contributing/releasing.md`). After a release publishes, **curate its GitHub release
notes** — replace GitHub's generated notes (the release is created with `--generate-notes`) with a
short summary. The list of changes is what the git log is for.

**Keep release notes concise and in plain English** (the model is `v3.1.0`). Shape: a `## Workroom X.Y` headline, one line naming the highlights, then `### New`, `### Changed` and `### Fixed` (omit an empty section). One short bullet per item: what the user gets or what was broken, not how it works. No implementation detail, internal names (daemon flags, file paths, ticket numbers) or edge-case lists. Write a fix as the symptom the user saw ("Line numbers drifted after resizing"). Go into detail only for a **breaking change** (say what stopped working and what to do instead) or an important bug fix (data loss, security, crashes). Leave out minor polish entirely.

**Before a Nightly is signed off, or a release tagged from one,** the owner runs the manual checklist in `docs/contributing/nightly-sign-off.md` (update, quit and reopen, a remote and a container workroom, the run tab, the terminal API with real agents, the Workroom skill, the coding-agent guards); point them to it rather than running it for them.

**After a stable release, clear its Nightly badges in the docs.** `site/docs/` marks features no stable release has yet: `nightly: true` in a page's front matter, ` {nightly}` at the end of a heading, and, for CLI pages, the `NIGHTLY` list of top-level commands in `vcs/crates/workroomd/src/commands/docs.rs` (format: `site/README.md`). For each feature the new stable tag includes, remove its marker, run `make docs-cli` and `make docs-check`, and open a docs PR. Leave the markers on features still only on master. `make docs-check` (`whats_new_since_the_stable_release_is_marked_nightly` in `vcs/crates/wr-site/tests/contract.rs`) enforces the other direction: what is new since the latest stable tag on master carries a marker or `<!-- stable -->`.

**Never hard-wrap paragraph or bullet text at a fixed column.** Write each paragraph and each
bullet as one unbroken line, however long. The in-app "What's New" viewer renders a literal `\n`
as a line break instead of reflowing it, so a source line wrapped at ~90 cols shows up as a
sentence broken mid-clause. Markdown block structure (headers, blank lines between paragraphs,
`-` bullets, blockquotes) is unaffected — only the wrapping *within* a block must go.

**Release channels** (issue #91) ship as **two products**. The **main** product (`workroom` CLI +
"Workroom" app) tracks `stable` or `pre`, chosen at runtime (`workroom update --channel stable|pre`;
the app's Settings picker). **Nightly** is a **separate side-by-side install** — a `workroom-nightly`
binary (the Rust `workroom` built with `WORKROOM_RELEASE_CHANNEL=nightly`, installed under that
name) and a distinct "Workroom Nightly" app (`Nightly` build
config in `project.yml`: bundle id `…workroom.nightly`, `AppIcon-Nightly`, `WorkroomReleaseChannel`
Info.plist marker). Channel is a runtime pref for stable/pre, a build identity for nightly, so
nothing can drift/collide (the main binary rejects `--channel nightly`).

**Branching.** `master` is always the next minor; patch releases come off a lazily-cut
`release/X.Y` branch (`git branch release/2.0 v2.0.0`), fixes **cherry-picked** from master, never
merged back — release-branch tags must stay unreachable from master or the nightly's `git describe`
base goes wrong. `release.yml` has no branch filter, so a tag on a release branch just works. CI
covers `release/**`. Full runbook: `docs/contributing/releasing.md` "Patch releases", including the one open caveat
(patching an *old* minor makes it GitHub's "Latest" by creation date and misleads the stable
updater).

Canonical tag→channel classification is the CLI's `vcs/crates/workroomd/src/commands/channel.rs`,
mirrored by `macapp/Scripts/channel-helper.sh`; both share `testdata/channel_cases.tsv` —
**keep them in lockstep**. `macapp/WorkroomApp/Core/AppShell/ReleaseChannel.swift` classifies no
tags: its channel raw names must match what `appcast.sh` writes. Nor does the site generator:
`vcs/crates/wr-site/src/download.rs` picks `/download` from the appcast by `<sparkle:channel>`
(stable and `pre`, never Nightly), and `wr-site`'s `tests/download.rs` reads the same fixture, so
a new channel there fails it until `/download` decides whether to offer it. **Two Sparkle feeds**, both assets on the fixed `appcast` release: `appcast.xml` (stable + pre)
and `appcast-nightly.xml` (one rolling item). Nightly needs its own because Sparkle offers every
UNTAGGED item to every client whatever `allowedChannels` says — on the shared feed a Nightly
install was offered the main DMG the moment a stable build number outran the newest nightly item,
then failed Sparkle's code-signing check ("improperly signed"). `SUFeedURL` is templated on
`$(WORKROOM_APPCAST)`, overridden by the `Nightly` config; `Scripts/test-invariants_test.sh` pins
it. Do NOT collapse the feeds back together.

The updater selects per channel (stable = `/releases/latest` for byte-parity;
pre = `/releases` list, newest stable-or-prerelease; nightly = the fixed `nightly` release by tag),
orders nightlies by the monotonic commit-count and everything else by semver, and verifies against
`checksums.txt`. Nightly's version base is next-**minor** off the latest tag reachable from master
(a stable `v2.0.0` → `2.1.0-nightly.N`), so it can never sort below a `v2.0.1` cut on a release
branch. Nightly is a scheduled build (`.github/workflows/nightly.yml`, daily cron;
`CONFIGURATION=Nightly make app-release`) on a fixed `nightly` prerelease; all appcast-writing
workflows share a `concurrency: appcast-feed` group.
