# Subscription usage in Workroom

Agreed 2026-12-16. [ADR 0093](../adr/0093-delegate-agent-usage-to-codexbar.md) records the
decision. Start Workroom integration now. Nightly already replaces native monitoring (see
**Current rollout** below); Stable's replacement waits on the Nightly trial and owner sign-off.

The window footer answers "How much have I used on each subscription?" The pane footer answers
"Which allowance is this terminal using?" Workroom can answer the first question even when it
can't answer the second. A missing pane meter is preferable to the wrong account's reading.

## What we can build now

**Current rollout.** Dev and Nightly replace native monitoring with live CodexBar reads by default,
without waiting for the upstream changes below. Stable keeps native monitoring until Nightly has
run this way for 7 days and the owner signs off. There is no interim setting to choose between
the two in either channel. Nightly requires CodexBar 0.87.0 or newer and passes `--all-accounts`
where the installed release supports it. Live reads can trigger authentication or keychain
prompts, and a running CodexBar app polls the same accounts, so users may see duplicate polling.
Nothing guarantees correct handling of mixed and custom accounts. An account missing from a
complete `--all-accounts` list is removed, but its saved link is kept. The guidance below about
separate testing and not polling the current command applies to Stable and to the pre-rollout work.

Keep native monitoring as the default in Stable. Build and review the following
increments against CodexBar 0.87.0's public dashboard v1 without waiting for upstream acceptance.
The remaining sections describe the target behaviour unless explicitly marked otherwise.

| Workroom can build now | What still needs CodexBar support |
| --- | --- |
| Find the app or CLI, run version checks and decode `codexbar dashboard --no-cost` JSON. | Establish the minimum release for cutover once the required behaviours ship. |
| Display reported quota windows, saved managed Codex readings and available cswap rows. Handle partial errors, missing times and expired windows. | Collect fresh readings with stable IDs across all accounts and expose complete inventories. Several custom Claude profiles are not required for Stable. |
| Build settings, grouped meters, overflow, visibility and ordering. Detect local profiles and support manual links to reliable entries. | Automatic matching and deduplication need trustworthy evidence. Optional upstream references can extend coverage later. |
| Implement scheduling, timeout handling and recovery against fixtures. Test upgrade and rollback with isolated homes. | Reusing app readings needs an opt-in, cache-only interface. |

Test the new path separately using fixtures and deliberate integration runs. `--no-cost` skips
cost collection. It doesn't prevent live requests or prompts. Don't poll the current command in
the background, run both collectors for the same refresh or substitute native data for missing
CodexBar rows. Until completeness is known, missing entries can't invalidate saved links.
Keep user-facing migration, setup prompts and bridge restoration out of these increments.

For a one-shot check, add `-WorkroomDashboardOnce /absolute/path/to/fixture-cli` to an isolated
Debug launch with `-WorkroomUITestFixture 1`. The executable must answer `--version` with
`CodexBar 0.87.0` or newer and `dashboard --no-cost --identity full` with dashboard v1 JSON.
Use future reset times for active windows. The footer groups default readings, saved managed
Codex accounts and claude-swap accounts by provider. An account shows its name from CodexBar, such
as a claude-swap alias, or a number if CodexBar has only its email. Workroom reads full identities
to do this, but shows no more than an email's domain and never shows raw error text.
In **Settings ▸ AI Agents ▸ Usage**, select an account to change its visibility or window
label. Settings from a usage meter selects that account directly. Click **Diagnostics** or its
arrow to see the last check time and connection details.
Drag account rows or provider handles, or use the arrow buttons
to reorder providers and accounts. Clear a local label to restore CodexBar's name or the number.
**Restore CodexBar Order** keeps labels and visibility choices. Choices for a managed Codex account
are saved against its UUID. A claude-swap slot or default login can change hands, so its choices
are saved against the entry ID and a one-way hash of the email. Without an email, choices are
temporary and last for this snapshot alone.

The run skips native collection and automatic refreshes. For the pane-link fixture, use
`macapp/WorkroomAppUITests/SyntheticCodexBar.sh` with `WR_DASHBOARD_FIXTURE=profiles` and
`-usageInPaneFooter YES`. This seeds two local Claude profiles and repeats the first in Quick
Terminal. Use `WR_DASHBOARD_FIXTURE=codex-profiles` for Codex with an unset `CODEX_HOME` in
the first pane and an explicit `/fixture/.codex` in the second. This fixture's `fixture:blue`
and `fixture:green` entries simulate reliable IDs. You can also manually link a Codex profile to
a saved `codex-managed:` entry with a unique UUID. The UUID identifies the saved entry. It cannot
establish which subscription a pane uses. A selected `claude-swap:` slot remains ineligible.
To test Settings without a running agent, use `WR_DASHBOARD_FIXTURE=associations` with the same
synthetic executable. In **AI Agents ▸ Usage**, click **Link Account…**, choose Claude Code
and **Account 1**, then select **Default** and click **Link Account**.
Relaunch with `changed` to simulate a conflicting login or `missing` to simulate
an unavailable profile. `/fixture/work` keeps its verified automatic link throughout. Use
`-WorkroomUITestResetDashboardLinks 1` only on the first launch to clear earlier fixture choices.
Fixture mode isolates Workroom, not a real CLI's accounts. Use a synthetic executable for tests.

For setup alone, launch Debug with `-WorkroomUITestFixture 1 -WorkroomCodexBarSetup /absolute/fixture-directory`.
Use a fresh, private directory without a colon in its path. Automatic discovery searches only that
directory for `codexbar`. Start with it empty, then copy the executable `SyntheticCodexBar.sh`
there as `codexbar` and click **Check Again** in Usage. Move or replace the file to test recovery.
**Locate CodexBar…** runs the selected executable with `--version`, so choose a trusted fixture.
Use the same directory across launches to retain the selection and prompt dismissal. The one-shot
flag takes precedence. Neither the setup fixture nor ordinary launches start real automatic discovery.

To preview the transition to installed accounts, put the synthetic `codexbar` in the directory
before launch. Both switches default to off and keep saved choices across launches.
Omit `-usageInWindowFooter YES` because it overrides
changes made in Settings. Set `WR_DASHBOARD_FIXTURE=preferences` and
`WR_CODEXBAR_SETUP_CLI=$PWD/macapp/WorkroomAppUITests/SyntheticCodexBar.sh` from the repo root.
Automatic discovery waits for **Check Again**. A successful check loads the four accounts from
the specified synthetic script once. The discovered CLI is only used for the version check.

At integration, supply `CodexBarInstallation.discover(minimum:selected:rejections:)` to the shared
`CodexBarConnection` for real discovery. The monitor can observe `installation` on the main actor
and call `executableFailed(_:)` with the attempted URL on launch failure. Account errors don’t
trigger discovery. `check(retry: true)` is the explicit retry that clears rejected versions.

## Who owns what after cutover

Users configure their accounts, providers, custom collection profiles and optional claude-swap
integration in CodexBar. Workroom reads the public dashboard output from an external installation.
It doesn't install CodexBar, sign users in, switch accounts or edit CodexBar's storage.

Workroom owns display preferences and [pane associations](../../CONTEXT.md#coding-agents).
Choosing a profile in Workroom links a running configuration to an account that CodexBar already
knows. It doesn't register another source of usage. Launching a coding agent with a chosen
profile is outside this release.

For example, two Codex terminals can run with different homes. Each pane should show its own
account, even when the user switches windows. If both homes share a subscription, the window
footer needs just one meter. Running an OpenCode terminal alone tells us neither the provider
nor the account in use.

## Installation and setup

Under **Settings ▸ AI Agents ▸ Usage**, Nightly keeps native monitoring's defaults when CodexBar is
installed: the window footer on and the terminal footer off. An explicit choice to turn the
window footer off is respected. Preserve explicit choices across upgrades.

1. Respect a user-selected executable until the user returns to automatic discovery. Otherwise
   try the running CodexBar app's bundled CLI, an installed app found through macOS, then
   `codexbar` on the login shell's `PATH`. Prefer the first compatible candidate. Before probing
   an app automatically, verify the Developer ID signatures of both CodexBar and its bundled CLI
   against the publisher, including when a `PATH` symlink points to that helper. Standalone CLIs
   remain discoverable on `PATH`. Users can select a custom build explicitly.
2. Check the minimum supported release, required capabilities and dashboard schema. Set the
   minimum version once upstream ships the contract. Check capabilities without collecting usage.
   Accept additional fields. Stop polling an incompatible executable until it changes or the user
   asks to check again.
3. Recheck on activation, relevant app launches and quits, opening Usage settings, and executable
   failures. A user can install, upgrade, move or remove CodexBar without restarting Workroom.
   Avoid a continuous filesystem search.

If CodexBar is missing, show **Show Agent Usage…** unless the user dismissed it or explicitly
disabled window usage. Showing the prompt does not enable monitoring.
It opens Usage settings with **Get CodexBar for free**, **Locate CodexBar…** and **Check Again**. Offer
**Don't show again** and keep setup accessible through **AI Agents ▸ Usage**. For an incompatible install,
show the installed and required versions and offer an update link. For an empty account list,
explain where to configure accounts. Offer **Open CodexBar** only when the app is installed.

Show connection state, version, installation source, collection mode, last check and available
and unavailable account counts in Diagnostics. **Copy diagnostics** excludes personal paths,
emails, credentials and raw provider responses. Keep failures in Settings and the footers.
Workroom's own background work must never open an app, request sign-in or trigger a permission
prompt. CodexBar or a provider CLI may still prompt during a read. ADR 0093 accepts that risk for
Stable too, so document it for users.

## Public CodexBar contract

[Dashboard v1](https://github.com/steipete/CodexBar/blob/v0.87.0/docs/dashboard-api.md) already
has account rows, usage windows and partial failures. In 0.87.0 the one-shot command projects
saved managed Codex readings. The server supports broader live enumeration. The separate
`usage --all-accounts` JSON lacks the dashboard's stable entry IDs. Joining those two outputs by
display label or position would risk assigning one person's usage to another.

Use a one-shot dashboard command as the only transport. The following examples are **proposals
for upstream**, not installation instructions. Preserve existing defaults for other clients.

```sh
codexbar dashboard --all-accounts --cached --no-cost
codexbar dashboard --all-accounts --non-interactive --no-cost
codexbar dashboard --provider claude --all-accounts --non-interactive --no-cost
```

### Required before replacing native monitoring

- **Live collection.** Enumerate all enabled accounts, including default and custom Codex homes.
  Support one Claude profile without cswap and several accounts through it. Keep failures local to
  the affected entries. Non-interactive collection is an improvement to request, not a requirement.
- **Identity and completeness.** Supply stable, provider-scoped entry IDs and indicate whether
  each provider's inventory is complete. Distinguish a successful empty list from an incomplete
  list or a failed source. Report the original usage timestamp for each reading, including a
  provider with only one account. Preserve privacy settings in every mode.
- **Compatibility.** Return one versioned JSON snapshot on stdout. A valid document may have
  zero accounts or failures on every row. Command failure means no usable snapshot. Keep existing
  dashboard behaviour unless the caller opts in to the new features.

### Improvements to request

Ask for shared readings through an opt-in, cache-only request. It returns original measurement
times, missing readings and sharing status. It must never contact providers, start a provider CLI,
prompt, or fall back to live collection. ADR 0093 accepts double polling until this exists.

Ask for several Claude profile directories, with stable entry IDs, both without cswap and alongside
it. ADR 0093 accepts shipping Stable without them, and without Claude usage in the terminal footer.

Ask for an opaque subscription ID where the allowance is known, plus optional profile references
with a documented way to match a known local profile without exporting all paths. Neither depends
on exposing emails. Allow a missing identity without treating the reading as a failure.

Ask for provider filtering, structured account errors and a retry deadline. Categories should
cover authentication, interaction required, rate limiting, network failure, timeout, missing
configuration, unavailable and unknown. Use generic recovery guidance for unknown errors rather
than parsing prose. Request a way to inherit privacy settings and discover dashboard capabilities
using CodexBar's existing conventions. Exact names and syntax are open to upstream feedback.

## Reading a snapshot

Keep the last successful readings in memory. Persist only preferences, associations and migration
state. Workroom doesn't need a second on-disk usage cache.

1. Validate the document and each provider's inventory independently. Preserve healthy accounts
   on partial errors, even when the process exits successfully with other rows in error. A failed
   cost or status lookup doesn't invalidate usable quota windows.
2. Match by provider and opaque entry ID. In expanded snapshots the selected provider summary
   can repeat an account. Don't render it twice. Respect the contract for any separate default
   account. A selection flag says what CodexBar selected, not what a pane uses.
3. Combine readings only for the same verified allowance or an explicit user link. Keep the
   underlying entries in Settings. Use the newest valid measurement for the same window, never
   sum percentages. Keep ambiguous entries separate. A conflicting identity suspends the link.
4. Treat absence as removal only after a complete inventory for that provider. A filter, timeout,
   unavailable cache or failed enumeration can't establish removal. Hide confirmed removals from
   the window and keep broken associations available to relink. An `--all-accounts` list is complete
   when it has rows and no `accountsError`. CodexBar omits the list when no account is left, so
   removing the last one can't be confirmed.

## Refresh and failure handling

Share one monitor across all windows and Quick Terminal. Combine overlapping equivalent requests.
Bound each invocation, stop a hung subprocess and allow the next attempt. Preserve completed
sibling results when CodexBar reports a partial timeout. Discard late results for superseded
installations, profiles or accounts.

| Situation | Action |
| --- | --- |
| CodexBar without a cache-only read | Collect live every three minutes, even while its app is running. |
| Cache-only read supported, app running, sharing enabled | Read cached snapshots every 60 seconds. |
| Cache-only read supported, app running, sharing disabled | Explain how to enable sharing. Offer independent live collection only by explicit choice. |
| Standalone CLI or installed app not running | Collect live every three minutes without launching the app. |
| Both footers off or no Workroom window visible | Suspend scheduled collection. |
| First display, wake, foreground or opening details | Show available readings immediately. Refresh if due or stale. |
| Explicit Refresh | Show progress and request fresh data at the narrowest supported scope, subject to cooldowns and the user's collection choice. |

Keep the schedule automatic. Track failures per account even if requests cover a provider or the
whole inventory. For consecutive failures retry after 3, 6, 12, 24 and then 30 minutes. Respect
longer provider deadlines. Reset the delay on success. Avoid retrying a healthy sibling solely
for another account where filtering permits. Manual refresh can bypass local backoff, never a
provider cooldown.

Use the account's usage `updatedAt`, not `generatedAt`, receipt time or a provider timestamp
that may describe credits or service status. A repeated measurement doesn't become newer.
`staleAfterSeconds` applies to the dashboard's `generatedAt`, not an account's `updatedAt`.
Allow two live intervals (six minutes) for account readings. Allow 15 minutes for saved Codex
and claude-swap readings. Their sources poll independently, and an idle claude-swap account
can wait ten minutes plus jitter before the next check. Workroom then needs to poll again.
Treat unknown measurement times as unverified rather than current.

| State | What the user sees |
| --- | --- |
| First read | A subdued placeholder and "Checking usage…" in details. |
| Current or refreshing | Normal meters. Keep existing values during refresh and show progress in details. |
| Stale or temporary failure | Dim the last valid reading. Show its age, the reason and a recovery action. |
| Reset reached | Mark only that window unknown and request a refresh when allowed. Never infer 0%. |
| No reading or 24 hours since measurement | Show an unavailable meter with a warning and the last successful timestamp if known. |
| Authentication or interaction required | Explain the required action in details. Leave other accounts working. |

## Window and pane presentation

Show every enabled provider with meaningful quota windows, including newly added accounts.
Group accounts under one provider logo. Start in CodexBar's order. Allow users to hide accounts,
override labels, drag providers and entries within groups, and restore the original order.
Never reorder by usage or focus.

Show a window label only when several accounts for that provider are visible. Limit it to eight
characters, truncate at the end and disambiguate collisions. Provide the full permitted label on
hover and to assistive technology. Show up to two primary windows per account. Follow CodexBar's
used or remaining preference, falling back to used. Respect idle windows and unknown values.
Group overflow by provider under **+N**, counting hidden accounts. Subtly highlight the focused
pane's account without moving it. Clear the highlight when attribution becomes uncertain.

Clicking a meter opens that account's details with the permitted identity and plan, every
applicable window, reset times, pace and source where available, age, errors, Refresh and Settings.
Respect redaction in labels, tooltips, accessibility text and details. Check keyboard navigation,
VoiceOver, contrast, increased text size, reduced motion and narrow and wide windows.

Window visibility doesn't control the pane footer. Show a pane label when the provider has several
configured accounts, even if the user hid all but one in the window.

### Checking the compact footer in a VM

Run the one-shot fixture with `SyntheticCodexBar.sh` and `WR_DASHBOARD_FIXTURE=overflow`.
At the minimum window width, count the inline meters and the accounts under **+N**. They should
total 21, in order: ten Codex accounts, ten Claude accounts and Other. Widen the window and
check that the same accounts stay first. Repeat with larger text and Increase Contrast.

With Keyboard Navigation on, Tab through the meters and **+N**. Check that focus stays visible.
Use Space to open the menu, the arrow keys to move between accounts, Return to open details and
Escape to dismiss them. With VoiceOver, check that each meter announces the provider, full account
label and quota states. The fixture's private label should never appear or be spoken. With Reduce
Motion on, check that hovering no longer animates the meter background.

## Establishing and maintaining pane associations

Detect the actual foreground Claude Code or Codex profile on the local Mac. Extend the daemon's
existing `claude_profile` reporting to cover `CODEX_HOME`. For sessionless panes, including
Quick Terminal and fallback panes, use the foreground process after it settles. Preserve the
distinction between an unset variable, an explicit default path and an unreported profile.
`CLAUDE_CONFIG_DIR` set to `~/.claude` can differ from leaving it unset.

- Apply an association across local projects, windows and workrooms. Keep host identity in the
  model. Suppress remote meters even if the paths match. Defer OpenCode pane attribution until
  the provider and account can be identified as the running conversation changes.
- Match automatically only with reliable profile evidence. A sole configured account, email,
  label, path pattern, slot number or global selection alone is insufficient. For a known unmatched
  profile, offer **Link Account…** with accounts from that provider and **Ignore Profile**. For an
  unknown profile, show nothing.
- A Codex folder can sign in to another account while it is linked, and two terminals can run in it
  with different logins. Pause the link when the account in `auth.json` changes. Show a terminal's
  meter only while the folder still holds the sign-in that its command started with. The terminal
  used to make a link vouches for a Codex that was already running there. Any other terminal shows
  nothing until Codex starts again. With the login in the keychain there is no file to compare, so
  a change goes unnoticed.
- In Settings, show automatic and manual associations, allow adding, changing and removing manual
  links without a running terminal, and let users undo Ignore. Preserve manual links across restarts
  and upgrades. Several profiles can share an account. Manual choices take precedence until evidence
  contradicts them.
- Reassess on launch, foreground confirmation, restore, reattachment and relevant identity changes.
  Clear pane state on command completion or session replacement. Ignore late results from earlier
  commands. A global account switch doesn't prove a running terminal changed accounts.
- Keep links through refresh failures. Mark a missing directory or removed account in Settings.
  Recover automatically only when the same stable identity returns. On a changed login or reused
  slot, discard the previous reading for that profile and suspend a conflicting manual link.
   Use **Remove Link** before choosing another account. Automatic links may follow a verified change.

## Migration and rollback

Keep the current collectors working through acceptance testing. Replace them together in one
release only after the [release checks](#delivery-and-release-checks) pass.
Remove direct cswap polling, Codex app-server and session-file usage collection, and the Claude
status-line collection and installation paths. Retain removal and recovery for skipped upgrades.

The existing `usageInWindowFooter` defaults to true. `claudeSessionSeen` only records a running
program. Neither proves a meter was used. A bridge installation, recorded reading or explicit pane
opt-in is evidence of collection or configuration, not proof someone saw it. Use positive evidence
for a one-time, non-modal migration notice. Explain the CodexBar dependency and how existing cswap
users enable it there. Honour `claudeUsageDeclined` for the new prompt. Avoid duplicate prompts.

Stable and Nightly have separate preferences but share `~/.claude/settings.json` and the bridge
under `Workroom/Agent Usage` in Application Support. Nightly must leave the user's bridge intact.
Exercise automatic migration with isolated settings and homes. At the Stable cutover:

1. Re-read the current status line and validate Workroom's saved installation and restoration
   metadata. Require an exact match to Workroom's own installed command and setting. Preserve
   unrelated edits and leave changed or uncertain settings alone.
2. Restore the previous value, or remove the setting only when the original record proves there
   was none. Write atomically before cleaning up any proven Workroom files. On failure keep the
   wrapper runnable and the recovery information intact. Repeating migration must be harmless.
3. Keep **Remove** and **Repair** accessible directly in Settings without a reading or CodexBar.
   Missing metadata cannot reconstruct a previous status line. Never treat a rebuilt empty record
   as proof of prior absence. Explain the uncertainty and leave manual recovery to the user.
   Recovery must never install a new bridge.

Keep preferences additive. Verify that rolling back preserves user configuration and doesn't
require recreating CodexBar accounts. An older release may need its bridge enabled again.

## Delivery and release checks

1. Start the independent Workroom increments above. In parallel, propose one-shot account
   expansion upstream, then cached and non-interactive collection. Coordinate identity and Claude
   profile support with the maintainer. If discussion stalls, prepare a small first contribution.
2. Integrate each public capability as it becomes available. Keep incomplete UI out of releases.
   If upstream declines an essential behaviour, retain native monitoring and revisit the design.
   Optional improvements can follow the first release.
3. Once the required behaviours are available, verify the replacement independently in Nightly
   against the matrix below. Nightly may use an upstream development build. Keep the native path
   available throughout validation, with only one collector active per test run.
4. Switch defaults, migrate users and remove native collection together only after the matrix
   passes, Nightly sign-off is complete and a compatible CodexBar release is published. Update
   `site/docs/` with the user-facing change. Upstream acceptance alone doesn't trigger cutover.

Test Workroom's behaviour with synthetic dashboard fixtures and isolated upgrade data. Leave
provider collection tests upstream. Verify the integration with both real installation types.

| Scenario | Required result |
| --- | --- |
| Missing, old, moved, both installed, later installed or removed | Prompt, recovery and compatible selection work without relaunch. |
| One Claude profile without cswap, several accounts through cswap, several ChatGPT subscriptions | Independent readings and failures. The upgrade notice says Claude usage leaves the terminal footer. |
| Shared allowance, renamed entry, reused slot, changed login, incomplete inventory | No duplicate verified allowance, lost link or borrowed reading. |
| OpenCode alone, another quota provider | Demonstrate a supported configuration without provider CLIs before advertising it. Document limits. |
| Concurrent panes, restore, Quick Terminal and remote panes | Correct local attribution, no misleading remote or ambiguous meter. |
| Several windows, hidden windows, sleep, wake, CodexBar app open and closed | One schedule across windows. Record problems from double polling with the app as a limitation. |
| Timeout, all-error snapshot, expired login, reset and offline recovery | Healthy siblings survive. No fabricated percentage. Record any prompt as a limitation. |
| Stable and Nightly side by side, skipped upgrade, damaged metadata, custom status line, rollback | Preserve settings, honour prior dismissal and keep manual recovery reachable. |

Run Nightly for at least seven days and observe a weekly reset. Block release on wrong account
attribution, lost configuration or unsafe restoration. Record the tested CodexBar versions,
demonstrated provider combinations and any prompts seen at sign-off.
