---
name: building-macapp
description: Use for Swift edits, file additions or removals under macapp/, and macOS builds, launches, formatting, lint or tests. Covers make targets, sandbox requirements, test results and concurrent workrooms.
---

# Building the macOS app

Run `make` targets from the repository root. A bare `xcodebuild` can use another checkout's app
identity. Run formatting and tests outside the command sandbox when it blocks in-place writes or
Xcode's system temporary paths. Builds that need those paths also require unsandboxed execution.

## Swift changes

Run in order, fixing failures before continuing:

1. After adding or removing Swift files, `make app-generate` regenerates the Xcode project.
2. `make app-format` formats in place.
3. `make app-build` builds Debug.
4. `make app-lint` checks formatting and the app's additional lint rules.
5. `make app-test` runs the hosted unit and integration tests.
6. For local package changes also run `make app-package-test`. The app suite excludes them.

Before landing app changes, confirm both lint and app tests pass. Read the canonical `Tests:`
counts and `FAIL` lines for app and UI tests. Report skips: a skipped test asserted nothing.
Use `sh macapp/Scripts/test-summary.sh <bundle.xcresult>` for downloaded results rather than
querying the bundle manually.

## Launch and isolation

`make app-run` replaces this checkout's running dev app and stops its persisted session helpers.
Launch only with permission. Prefer `make app-uitest-vm` for UI tests ([VM setup](../../../docs/designs/parallel-workroom-testing.md)).
`make app-uitest` takes over the host GUI and requires explicit permission. Report any macOS
permission prompt that needs a person.

Builds and tests sharing DerivedData queue within a checkout. Let them finish: interrupting
Xcode can leave a half-written bundle. Across workrooms, unit tests share the GUI lock while
host UI tests and focus-dependent benchmarks hold it exclusively. Inspect waits with
`python3 macapp/Scripts/gui-lock.py status`. Reserve `WR_GUI_LOCK=off` for VMs.
