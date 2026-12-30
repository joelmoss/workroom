# Subscription usage in Workroom

Agreed 2026-12-16. [ADR 0093](../adr/0093-delegate-agent-usage-to-codexbar.md) records the
decision. Every channel now reads usage from CodexBar (see **Current rollout** below). Stable gets
it in the first release after 3.3.0.

The window footer answers "How much have I used on each subscription?" Terminal footers don't show
usage from CodexBar, because Workroom can't reliably tell which account a terminal is using (see
[No terminal meters](#no-terminal-meters)).

## What we can build now

**Current rollout.** Every channel replaces native monitoring with live CodexBar reads, without
waiting for the upstream changes below. The owner signed off on Nightly's readings with real
accounts on 2026-12-30. The native readers have been deleted (WORK-511). Workroom requires
CodexBar 0.88.0 or newer, the first release with `dashboard --all-accounts`, and always passes that
flag. Live reads can trigger authentication or keychain prompts, and a running CodexBar app polls
the same accounts, so users may see duplicate polling. Nothing guarantees correct handling of mixed
and custom accounts. An account missing from a complete `--all-accounts` list is removed, but its
label, order and visibility choices are kept. The guidance below about separate testing and not
polling the current command applied before the rollout.

Before the rollout, the plan was to build and review the following increments against CodexBar's
public dashboard v1 without waiting for upstream acceptance. The remaining sections describe the
target behaviour unless explicitly marked otherwise.

| Workroom can build now | What still needs CodexBar support |
| --- | --- |
| Find the app or CLI, run version checks and decode `codexbar dashboard --no-cost` JSON. | Establish the minimum release for cutover once the required behaviours ship. |
| Display reported quota windows, managed Codex accounts and available cswap rows. Handle partial errors, missing times and expired windows. | Collect fresh readings with stable IDs across all accounts and expose complete inventories. Several custom Claude profiles are not required for Stable. |
| Build settings, grouped meters, overflow, visibility and ordering. | Automatic deduplication needs trustworthy evidence that two entries share an allowance. |
| Implement scheduling, timeout handling and recovery against fixtures. Test upgrade and rollback with isolated homes. | Reusing app readings needs an opt-in, cache-only interface. |

Test the new path separately using fixtures and deliberate integration runs. `--no-cost` skips
cost collection. It doesn't prevent live requests or prompts. Don't poll the current command in
the background, run both collectors for the same refresh or substitute native data for missing
CodexBar rows. Until completeness is known, a missing entry doesn't mean the account was removed.
Keep user-facing migration, setup prompts and bridge restoration out of these increments.

For a one-shot check, add `-WorkroomDashboardOnce /absolute/path/to/fixture-cli` to an isolated
Debug launch with `-WorkroomUITestFixture 1`. The executable must answer `--version` with
`CodexBar 0.88.0` or newer and `dashboard --no-cost --identity full --all-accounts` with
dashboard v1 JSON. Use future reset times for active windows. The footer groups default readings,
managed Codex accounts and claude-swap accounts by provider. An account shows its name from
CodexBar, such as a claude-swap alias, or a number if CodexBar has only its email. Workroom reads
full identities to do this, but shows no more than an email's domain and never shows raw error text.
In **Settings ▸ AI Agents ▸ Usage**, select an account to change its visibility or window
label. Settings from a usage meter selects that account directly. Click **Diagnostics** or its
arrow to see the last check time and connection details.
Drag account rows or provider handles, or use the arrow buttons
to reorder providers and accounts. Clear a local label to restore CodexBar's name or the number.
**Restore CodexBar Order** keeps labels and visibility choices. Choices for a managed Codex account
are saved against its UUID. A claude-swap slot or default login can change hands, so its choices
are saved against the entry ID and a one-way hash of the email. Without an email, choices are
temporary and last for this snapshot alone.

The run reads once and never refreshes. `macapp/WorkroomAppUITests/SyntheticCodexBar.sh`
is the synthetic executable, and `WR_DASHBOARD_FIXTURE` chooses its accounts.
Fixture mode isolates Workroom, not a real CLI's accounts. Use a synthetic executable for tests.

For setup alone, launch Debug with `-WorkroomUITestFixture 1 -WorkroomCodexBarSetup /absolute/fixture-directory`.
Add `-WorkroomUsageUpgrade 1` to see the upgrade notice instead of the new-install prompt.
Use a fresh, private directory without a colon in its path. Automatic discovery searches only that
directory for `codexbar`. Start with it empty, then copy the executable `SyntheticCodexBar.sh`
there as `codexbar` and click **Check Again** in Usage. Move or replace the file to test recovery.
**Locate CodexBar…** runs the selected executable with `--version`, so choose a trusted fixture.
Use the same directory across launches to retain the selection and prompt dismissal. The one-shot
flag takes precedence. Neither the setup fixture nor ordinary launches start real automatic discovery.

To preview the transition to installed accounts, put the synthetic `codexbar` in the directory
before launch. The window footer switch defaults to off and keeps its saved choice across launches.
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
It doesn't install CodexBar, sign users in, switch accounts or edit CodexBar's storage. Workroom
owns only its display preferences.

## Installation and setup

Under **Settings ▸ AI Agents ▸ Usage**, Nightly keeps native monitoring's default when CodexBar is
installed: the window footer is on. An explicit choice to turn it off is respected. Preserve
explicit choices across upgrades.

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

[Dashboard v1](https://github.com/steipete/CodexBar/blob/v0.88.0/docs/dashboard-api.md) already
has account rows, usage windows and partial failures. Since 0.88.0 the one-shot command reads
every account live with `--all-accounts`. The separate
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
it. ADR 0093 accepts shipping Stable without them.

Ask for an opaque subscription ID where the allowance is known. It doesn't depend on exposing
emails. Allow a missing identity without treating the reading as a failure.

Ask for provider filtering, structured account errors and a retry deadline. Categories should
cover authentication, interaction required, rate limiting, network failure, timeout, missing
configuration, unavailable and unknown. Use generic recovery guidance for unknown errors rather
than parsing prose. Request a way to inherit privacy settings and discover dashboard capabilities
using CodexBar's existing conventions. Exact names and syntax are open to upstream feedback.

## Reading a snapshot

Keep the last successful readings in memory. Persist only preferences and migration state. Workroom
doesn't need a second on-disk usage cache.

1. Validate the document and each provider's inventory independently. Preserve healthy accounts
   on partial errors, even when the process exits successfully with other rows in error. A failed
   cost or status lookup doesn't invalidate usable quota windows.
2. Match by provider and opaque entry ID. In expanded snapshots the selected provider summary
   can repeat an account. Don't render it twice. Respect the contract for any separate default
   account. A selection flag says what CodexBar selected, not what a terminal uses.
3. Combine readings only for the same verified allowance. Keep the underlying entries in Settings.
   Use the newest valid measurement for the same window, never sum percentages. Keep ambiguous
   entries separate.
4. Treat absence as removal only after a complete inventory for that provider. A filter, timeout,
   unavailable cache or failed enumeration can't establish removal. Hide confirmed removals from
   the window and keep the account's choices for its return. An `--all-accounts` list is complete
   when it has rows and no `accountsError`. CodexBar omits the list when no account is left, so
   removing the last one can't be confirmed.

## Refresh and failure handling

Share one monitor across all windows and Quick Terminal. Combine overlapping equivalent requests.
Bound each invocation, stop a hung subprocess and allow the next attempt. Preserve completed
sibling results when CodexBar reports a partial timeout. Discard late results for superseded
installations or accounts.

| Situation | Action |
| --- | --- |
| CodexBar without a cache-only read | Collect live every three minutes, even while its app is running. |
| Cache-only read supported, app running, sharing enabled | Read cached snapshots every 60 seconds. |
| Cache-only read supported, app running, sharing disabled | Explain how to enable sharing. Offer independent live collection only by explicit choice. |
| Standalone CLI or installed app not running | Collect live every three minutes without launching the app. |
| Window footer usage off or no Workroom window visible | Suspend scheduled collection. |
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
Allow two live intervals (six minutes) for account readings. Allow 15 minutes for claude-swap
readings. claude-swap polls independently, and an idle account can wait ten minutes plus jitter
before the next check. Workroom then needs to poll again.
Treat unknown measurement times as unverified rather than current.

| State | What the user sees |
| --- | --- |
| First read | A subdued placeholder and "Checking usage…" in details. |
| Current or refreshing | Normal meters. Keep existing values during refresh and show progress in details. |
| Stale or temporary failure | Dim the last valid reading. Show its age, the reason and a recovery action. |
| Reset reached | Mark only that window unknown and request a refresh when allowed. Never infer 0%. |
| No reading or 24 hours since measurement | Show an unavailable meter with a warning and the last successful timestamp if known. |
| Authentication or interaction required | Explain the required action in details. Leave other accounts working. |

## Window presentation

Show every enabled provider with meaningful quota windows, including newly added accounts.
Group accounts under one provider logo. Start in CodexBar's order. Allow users to hide accounts,
override labels, drag providers and entries within groups, and restore the original order.
Never reorder by usage or focus.

Show a window label only when several accounts for that provider are visible. Limit it to eight
characters, truncate at the end and disambiguate collisions. Provide the full permitted label on
hover and to assistive technology. Show up to two primary windows per account. Follow CodexBar's
used or remaining preference, falling back to used. Respect idle windows and unknown values.
Group overflow by provider under **+N**, counting hidden accounts.

Clicking a meter opens that account's details with the permitted identity and plan, every
applicable window, reset times, pace and source where available, age, errors, Refresh and Settings.
Respect redaction in labels, tooltips, accessibility text and details. Check keyboard navigation,
VoiceOver, contrast, increased text size, reduced motion and narrow and wide windows.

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

## No terminal meters

Terminal footers show no CodexBar usage, and Workroom doesn't match terminals to accounts. Nightly
could once link a Codex folder to an account. Claude, Pi, Oh My Pi and OpenCode terminals never had
a meter, because nothing reliable says which account they use. ADR 0093 records why the Codex meter
was removed too. The daemon no longer reads or sends a terminal's Claude profile. If 3.3.0
runs against a newer daemon, such as after a rollback, someone with claude-swap accounts sees no
Claude meter in that terminal. Without claude-swap its meter is unchanged.

## Migration and rollback

The collectors are replaced together in one release. Direct cswap polling, Codex app-server and
session-file usage collection, and the Claude status-line collection and installation paths are
gone. Removal and recovery stay for skipped upgrades. They recognise only the version 1 record and
the script that releases 2.1.0 to 3.3.0 wrote. The script's text must never change, because
restoring depends on recognising it.

Everyone who upgrades sees a one-time, non-modal notice, unless both footers were off (decided
2026-12-30, owner). Stable 3.3.0 never recorded that a meter was shown, so there is no better
evidence than having run before. That includes people with `claudeUsageDeclined`, which turned down
Claude's status line and not Codex usage. A new install sees only the setup prompt, which still
honours `claudeUsageDeclined`. `NativeUsageMigration.decideAtLaunch` tells the two apart before the
first window, which writes the preferences that show an install has run.

Stable and Nightly have separate preferences but share `~/.claude/settings.json` and the bridge
under `Workroom/Agent Usage` in Application Support. Nightly and Dev must leave the user's bridge
intact. Exercise automatic migration with isolated settings and homes. Stable and pre-release
builds restore the status line at every launch, because someone can roll back and enable the bridge
again:

1. Re-read the current status line and validate Workroom's saved installation and restoration
   metadata. Require an exact match to Workroom's own installed command and setting. Preserve
   unrelated edits and leave changed or uncertain settings alone. Leave an edited wrapper connected
   too, whatever the record says: only **Remove** in Settings disconnects it.
2. Restore the previous value. An empty record means either that there was none or that Repair lost
   it. Remove the setting then, but only if the wrapper is exactly Workroom's own: it prints nothing
   either way (decided 2026-12-30, owner). Write atomically, and keep the wrapper and record.
   Repeating migration must be harmless.
3. Keep **Remove** and **Repair** accessible directly in Settings without a reading or CodexBar.
   Missing metadata cannot reconstruct a previous status line. In Settings, never treat an empty
   record as proof of prior absence. Explain the uncertainty and leave manual recovery to
   the user. Recovery must never install a new bridge.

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
| One Claude profile without cswap, several accounts through cswap, several ChatGPT subscriptions | Independent readings and failures. The upgrade notice says usage leaves the terminal footer. |
| Shared allowance, renamed entry, reused slot, changed login, incomplete inventory | No duplicate verified allowance, lost label or borrowed reading. |
| OpenCode alone, another quota provider | Demonstrate a supported configuration without provider CLIs before advertising it. Document limits. |
| Terminals, including restored, Quick Terminal and remote ones | No CodexBar usage in any terminal footer. |
| Several windows, hidden windows, sleep, wake, CodexBar app open and closed | One schedule across windows. Record problems from double polling with the app as a limitation. |
| Timeout, all-error snapshot, expired login, reset and offline recovery | Healthy siblings survive. No fabricated percentage. Record any prompt as a limitation. |
| Stable and Nightly side by side, skipped upgrade, damaged metadata, custom status line, rollback | Preserve settings, honour prior dismissal and keep manual recovery reachable. |

Before the cutover, the owner confirms from everyday Nightly use with real accounts that readings
are right and that a weekly reset shows correctly. This replaces the seven-day validation (decided
2026-12-29, owner, WORK-510). Block release on a reading under the wrong
account, lost configuration or unsafe restoration. Record the tested CodexBar versions,
demonstrated provider combinations and any prompts seen at sign-off.
