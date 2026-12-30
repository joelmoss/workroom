# Delegate agent usage to an external installation of CodexBar

Decided 2026-12-16 (owner). Status: accepted. Delivery is incremental.

Workroom currently shows one Codex reading. It can show several Claude accounts only through
cswap. A person can use several subscriptions through different profiles, or use OpenCode without
installing either provider's CLI. The program in the foreground tells us too little to choose an
account, and its local activity tells us too little to calculate the remaining allowance.

After the cutover, Workroom will use the public, versioned JSON output of [CodexBar's dashboard
command](https://github.com/steipete/CodexBar/blob/v0.87.0/docs/dashboard-api.md) as its only
source of subscription usage. Users can install the CodexBar app or the standalone CLI. Only
usage monitoring requires it. CodexBar owns provider configuration, authentication and collection.
Workroom owns the display, refresh requests and the association between a local pane and an account.
If the association is uncertain, the pane shows no meter.

## Alternatives

- Extending the native collectors would keep setup simple for existing users. It would also make
  Workroom responsible for each provider's account discovery, sign-in changes and quota formats.
  Keeping them as fallbacks would leave two sources that can disagree about the same pane.
- Bundling the MIT-licensed CLI would save an installation. Workroom would have to ship provider
  fixes, manage signing and coordinate updates with a separately installed CodexBar. A private
  configuration file alone doesn't isolate CodexBar's account stores and caches.
- An HTTP server could supply live readings, but would add a service to run and configure. Hooks
  alone don't supply a complete account list. Private widget files and a permanent fork would tie
  Workroom to internals that CodexBar can change independently.

## Consequences

Start integrating against dashboard v1 now. It already supplies enough data to build discovery,
snapshot decoding, the account display and explicit pane links for entries with reliable IDs.
Waiting for upstream acceptance would delay testing those parts without improving their design.

Replacing the native collectors requires more. Today's one-shot command can't guarantee fresh,
non-interactive readings for all accounts or a complete cache-only read. We also need reliable
account enumeration and custom Claude profiles with and without cswap. Keep native monitoring
as the working default while developing and testing the replacement separately. Never combine
readings from both collectors to fill gaps.

After the cutover, users will need a compatible CodexBar release. A one-shot public interface
lets CodexBar ship provider fixes independently and lets Workroom reuse shared readings.
Workroom won't change the user's CodexBar settings or switch logins.

The [design and release criteria](../designs/agent-usage.md) distinguish the required upstream
behaviour from proposed flag names. Keep native monitoring until the replacement passes those
checks. If upstream declines an essential capability, revisit this decision before shipping a
workaround.

**Amended 2026-12-27 (owner).** A non-interactive guarantee is no longer required before the Stable
cutover. CodexBar's command can fall back to running Claude Code, so a background read may cause a
sign-in or keychain prompt. We accept and document that risk. Workroom itself still never starts a
sign-in.

A cache-only read is no longer required either. Until CodexBar offers one, Workroom collects live
while the CodexBar app is running, so accounts are polled twice. We document that limitation.

Stable can also ship without several custom Claude profiles, which CodexBar can't list yet. Several
Claude accounts still work through cswap, as they do today. Claude usage leaves the terminal footer,
because a cswap slot can't identify an account. The upgrade notice must say so. The other
requirements stand.

**Amended 2026-12-27 (owner, WORK-518).** CodexBar can't tell us that a folder has signed in to
another account, so a link could show the previous account's usage. For Codex folders the user has
linked, and no others, Workroom reads the account, user and sign-in IDs from `auth.json`. It keeps
only one-way hashes of them, to compare. It never keeps or logs tokens, writes to the file or reads
the keychain. CodexBar still owns sign-in and collection.

**Amended 2026-12-29 (owner, WORK-520).** Workroom now asks CodexBar for full identities instead of
redacted ones. Redacted output numbers every account. It hid claude-swap aliases, and Workroom
couldn't tell when a slot had changed hands, so it dropped a Claude account's label at every
reading. Emails and raw errors stay in memory only while a snapshot is read. Workroom shows an
account's name and its email's domain, and saves only a one-way hash of the email with the user's
label, order and visibility choices. CodexBar's command doesn't return the names users give Codex
accounts in the app. We will ask for that upstream rather than read CodexBar's private
configuration.

**Amended 2026-12-29 (owner, WORK-493).** With CodexBar, usage shows only in the window footer.
Workroom no longer links profiles to accounts, shows usage in terminal footers or reads
`auth.json`. This replaces the WORK-518 amendment, and the parts above about associating a pane
with an account. Only a linked Codex folder could ever have a terminal meter. Claude, Pi, Oh My Pi
and OpenCode terminals had none, because nothing reliable says which account they use. Even for
Codex, keeping the match correct through sign-ins, restarts and reattached terminals took more
code than one agent's meter was worth. Stable's native terminal meter stays until the cutover, when
Codex as well as Claude usage leaves the terminal footer. The upgrade notice must say so.

**Amended 2026-12-30 (owner, WORK-511).** Workroom requires CodexBar 0.88.0, the first release with
`dashboard --all-accounts`, and always passes that flag. Before, it checked for the flag and
accepted 0.87.0, whose saved Codex readings needed separate handling. People on 0.87.0 see
**Update CodexBar** and no meters until they update.

Stable now uses CodexBar too. Everyone who upgrades is told once, unless both usage footers were
off, including people who chose **Don't Ask Again** for Claude's status line. Stable then restores
the status line it had replaced. Where the saved record is empty and Workroom's setting and script
are unedited, it removes the setting. That record can also mean a repair lost the previous value,
but the script prints nothing in either case. Nightly and Dev never change the status line.

The native readers, the terminal meter and the code that installed Claude's status line are
deleted. Workroom keeps only what restores, repairs or removes the status line that 3.3.0 and
earlier installed.
