# Repository Guidelines

## Project map

Workroom is a native macOS app. `Contents/Resources/workroom` is both the CLI the app calls and the
daemon (`workroom serve`). Releases ship the same Rust binary standalone for macOS and Linux (ADR 0078).

- For app work, follow [macapp/AGENTS.md](macapp/AGENTS.md). `macapp/WorkroomApp/` groups `Core/`
  services and `Views/` by domain. Look in `macapp/Packages/` for shared types, engines and drivers.
  App tests live in `macapp/WorkroomAppTests/` and `macapp/WorkroomAppUITests/`.
- `vcs/crates/workroomd` is the `workroom` crate in the `vcs/` workspace. Its `src/commands/`
  table drives CLI help, completion and generated docs. Cross-language fixtures live in `testdata/`.
- For setup and operations read [Contributing](CONTRIBUTING.md), [architecture](docs/contributing/architecture.md)
  and [repository notes](docs/repository-notes.md). For domain decisions use [the glossary](CONTEXT.md)
  and relevant `docs/adr/` records as described in [domain docs](docs/agents/domain.md).

## Build and test

Run `make` at the repo root to list targets. Run the relevant linters and tests before submitting.
Cover changed behaviour and regressions. Use temporary repositories for VCS tests. Never use
personal workrooms as destructive test fixtures.

Never run tests from `git rebase --exec` or hooks that export repository variables. Inherited
`GIT_DIR` or `GIT_WORK_TREE` can redirect fixture writes into the real checkout. Test individual
commits in a separate worktree from an ordinary shell.

- Rust: `make vcs-lint`, `make vcs-test` and `make contract-test` use the project's tooling.
  For Linux-only code on a Mac use `make vcs-lint-linux` and `make vcs-test-linux`.
  Narrow tests with `VCS_TEST_FLAGS="-p workroom --test <name>"`.
- Preserve the CLI `--json` contract. Breaking changes require a `SCHEMA_VERSION` bump in
  `vcs/crates/workroomd/src/commands/envelope.rs`. `WORKROOM_CONTRACT_UPDATE=1` rewrites goldens.
- After a `Cargo.lock`, Swift package or vendored dependency change, run `make notices` and
  `make notices-check` ([release tooling](docs/contributing/releasing.md)).
- Before pushing, commit everything, rebase onto `origin/master` if behind and run `make pre-push`
  even for guidance-only changes. It selects the relevant checks. Keep history linear. CI runs no
  macOS jobs on our own PRs to `master`, so this is their only macOS check before the merge.
- After pushing, run `make pre-push-status`. It reports the pass as the `local / macos` status and
  refuses a commit `make pre-push` didn't pass. Never merge one of these PRs without that status on
  its head. Add the `full-ci` label to run the hosted macOS jobs too.

## Sessions, routing and remote hosts

- After daemon, bootstrap, CLI or remote-host changes run `make app-test-remote`. Ordinary
  `make app-test` skips the remote-host and container suites.
- For any change under `vcs/crates/workroomd/` or `macapp/WorkroomApp/Core/Terminal/Session/`,
  or to `VCSProviding`/`VCSWriting` routing, dispatch an independent adversarial reviewer.
  Give it the diff, intent and evidence requirements below. Self-review cannot replace this pass.
- For terminal-session and repository-routing changes, read and quote the source supporting
  each load-bearing premise. If an unchanged classifier behaves differently, compare its inputs.
  Give each fix a negative control: name and test the neighbouring property it could damage
  (locks, parser state, cancellation or caller error handling). See [review history](docs/macapp/session-review-history.md).
- Before connecting, executing, running scripts or deleting on a remote host, read
  [host states](docs/remote-host-states.md). A remote workroom path is not a path on this Mac.
  Check changes against every reachable host state and the plan's local-parity rows where applicable.

## Coding style

Use the agent's file-editing tool for reviewable diffs, not shell rewrites such as Python heredocs
or `sed -i`. Keep changes focused and preserve established abstractions. Follow adjacent Rust
conventions and rustfmt. Rust tests sit beside code or in a crate's `tests/`. Swift uses two-space
indentation, a 100-column limit, UpperCamelCase types and lowerCamelCase members. Use XCTest/XCUITest
with `*Tests.swift` files and `test…` methods.

## Commits and pull requests

Update `site/docs/` in the same PR for changes to user-facing behaviour, controls, wording users
rely on, CLI commands, configuration or script variables. Purely cosmetic changes (such as spacing
or colour alone) are exempt. If the path-based docs check flags a cosmetic-only change or internal
refactor, use `NO_DOCS=1` locally and the `no-docs` PR label.

Mark features absent from Stable as Nightly ([site format](site/README.md)). After changing a CLI
command or flag, a terminal API method or event, a daemon request or an error kind, run `make docs-cli`.
Validate user docs with `make docs-check`.

Use concise commit subjects such as `fix(macapp): …` or plain imperatives. PRs explain behaviour
changes, quote the card's number (`WORK-12`), report validation and skipped checks, and include screenshots
for visible UI changes. After every push to a PR branch, run the [PR watcher](docs/agents/pr-watching.md)
and report its verdict before calling the work done.

## Reviews and reported bugs

Before fixing, filing or raising a finding, check it against plausible use. State all three
answers in the finding:

- **Trigger:** What does the user do, what does the environment do and what timing is required?
- **Likelihood:** Identify an ordinary path or real failure such as an outage, quit mid-operation
  or corrupt config. A click inside one actor hop or input the code never produces doesn't qualify.
- **Cost:** Lost or corrupted data, a paid resource left running, misleading UI, or nothing lasting?

Fix it only when likely or costly enough. Otherwise reply with the reasoning and close the thread.
File a card only if a future change could make it reachable. Comment wording, test-timing
hypotheticals and style suggestions never justify another review round. Treat findings listed as
reviewed and skipped in a PR body as decided unless the diff changes the code they name.

Ground findings in what programs and hosts actually send. For [program status](docs/program-status.md),
Claude Code sends one record with no id and Codex never answers the probe.

For deletion or movement of a path the code didn't create in this run, require proof of ownership
before touching it. A matching name alone can include a user's file, another live run or an earlier
build's output. Name the proof (an exclusive marker, a live owner's lock, a process known gone)
and what each other matching entry would lose. Check symlinks and FIFOs without following links
or opening in blocking mode. Deletion without proof blocks approval. Get a design review of the
ownership rule before patching more edge cases (#637).

## Shared agent instructions

Maintain instructions in `AGENTS.md` files for all agents. Do not add `CLAUDE.md` files.
Use relevant skills through the client's supported mechanism. Edit repository skills only in
`.agents/skills/`; `.claude/skills` links there. `make ci-scripts-test` checks the alias,
relative Markdown links in agent guidance and new ADR number collisions.

Codaset is the only tracker: cards such as `WORK-12`, through the `codaset` CLI. Before you read,
create, claim or close one, or name one in a commit or PR, read
[the tracker commands](docs/agents/issue-tracker.md). Merging a PR doesn't close its card: close each
one it names. Statuses and types stand in for [triage labels](docs/agents/triage-labels.md).

Before closing an enhancement as Won't do because it is rejected, record why in
`.out-of-scope/<concept>.md`: one file per concept, listing every card that asked for it. Name that
file in the closing comment.
