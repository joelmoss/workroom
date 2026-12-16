# macOS app guidelines

Use the repo-root instructions too. For user-facing wording, follow [app copy](../docs/app-copy.md);
for interface changes, follow native macOS interaction conventions.

## Build and test

- Edit `macapp/project.yml` rather than generated Xcode projects.
- For Swift changes and app builds, follow the [building-macapp skill](../.agents/skills/building-macapp/SKILL.md)
  for the command order, additional package tests, test verdicts and GUI isolation.
- For test infrastructure or benchmark helpers, start with `make app-test-preflight`; the full
  packaging/helper gate is `make app-test-scripts`.
- SourceKit "No such module 'WorkroomDomain'" errors are false until, once per checkout or worktree
  and after a `make app-build`, you run `make app-lsp` (writes the gitignored `buildServer.json`).
- See the [build reference](../docs/macapp/build-and-test.md) for red-proof, flaky tests, stalled
  builds, package boundaries, test-host/module problems and SourceKit setup.

## Isolation

- For manual QA use fixture mode or a disposable VM. A temporary `HOME` alone is insufficient.
  Before destructive actions and after any relaunch, [verify isolation](../docs/macapp/build-and-test.md#manual-qa).
  Stop if you can't confirm the process, test data and effective configuration.
- Preserve `APP_ID_FLAGS` on every app build. Use `make app-identity` to identify this workroom's
  app. Stop only that identity through `Scripts/stop-dev-app.sh`; never kill apps by name.
- Every app preference key declares `suite: .app`. Hosted tests must use the isolated app suite.
  See the [runtime reference](../docs/macapp/runtime.md) for identity and preference mechanics.

## Find the relevant detail

Before changing or reviewing an area, read its reference:

| Area | Reference |
| --- | --- |
| VCS routing, libgit2 reads, subprocesses, PTYs, backend ownership, hand-off or daemon packaging | [VCS and sessions](../docs/macapp/vcs-and-sessions.md) |
| Workroom creation, provider drivers, host credentials or remote config | [Creation and remote hosts](../docs/macapp/remote-hosts.md) |
| App identity, preferences, Ghostty entry point, engine pin or child environment | [Runtime](../docs/macapp/runtime.md) |
| Menus, shortcuts, quick switchers, layout or Escape automation | [UI conventions](../docs/macapp/ui.md) |
| Diagnosing hangs, skipping unchanged work or checking what a `ghostty_surface_*` call does | [Performance facts](../docs/macapp-perf-facts.md) |
| How libghostty actually behaves (its shaders, config propagation, what a `ghostty_*` call does) | Its source at the pinned commit: `~/.cache/workroom/ghostty-vt/src-<GHOSTTY_SHA>`, the sha in `vcs/scripts/build-ghostty-vt.sh` |
| Release channels, versioning, Sparkle feeds or update notes | [Release process](../docs/contributing/releasing.md); use the curate-release skill when available |
