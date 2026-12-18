# Agents: build plan and contract (#754)

The working plan for #754 and its sub-issues #760–#772, built on one branch. The product decisions are
#754's body and [ADR 0084](../adr/0084-workroom-installs-coding-agent-hooks-and-answers-permission-requests.md);
this file records what the build adds on top of them: decisions made since, the wire contract between
the daemon, the hooks and the app, and the order of work. #755–#757 are out of scope.

## Decisions since #754 was written

- **The feature is called Agents** (owner, 2026-11-27), not Coding Agents: the Agents tab, the Agents
  panel, the Agents view, Settings ▸ Labs ▸ Agents, **Go ▸ Agents**, **View ▸ Sidebar ▸ Agents**
  and **Show All Agents…**, and in new code (`AgentsLab`, `agentsLab`). The program in a terminal is
  still a *coding agent* in the glossary and in prose; the existing `CodingAgents` context folder
  keeps its name.
- **The switcher tab, the Overview row and ⌃⌘A** below were confirmed by the owner on 2026-11-27.

- **The sidebar entry is a third switcher tab** (owner, 2026-11-27), not a fixed row above the first
  project. #754 predates ADR 0083's Open Tabs / Projects switcher. The switcher bar gets a third glyph,
  Agents, after Projects, with the same tab rules as the other two: tooltip, primary colour when
  shown, accent underline, and the 6 pt attention dot while it's hidden and a request waits.
  - The **Agents view** in the sidebar is a compact list, the prototype's variant D rows: mark,
    task title and time on one line, the right-now line under it, grouped by status (Needs you, Failed,
    Working, Finished, Idle; Ended collapsed). Clicking a row goes to its terminal. Its first row,
    **Overview** (⇧⌘A), opens the Agents tab in the main area.
  - Choosing the switcher tab shows the list and leaves the main area as it is. ⇧⌘A and
    **Go ▸ Agents** open the tab in the main area and show the sidebar's Agents view.
  - **View ▸ Sidebar ▸ Agents** joins Open Tabs and Projects (default ⌃⌘A, next to ⌃⌘T and
    ⌃⌘P). The window saves and restores which of the three views it shows, as it already does for two.
  - With the Labs switch off, the third tab doesn't exist; a window saved with it shown restores to Open Tabs.
- **Layouts come from the prototype** (`Agents Overview.html`, variants A and C; a copy is in
  the session scratchpad). The tab is variant A: a sticky header with the title, status counts, a
  By status / By project segmented control and a filter field, then groups with uppercase headings and
  a hairline rule, then rows. A row is a grid of the status mark (large), a column with the program
  tile, task title and "project / workroom · terminal" (with "· host" and "· *no tab open*"), the
  right-now line under it, then a meta column (subagent dots, diffstat chip, PR chip) and a time
  column. Waiting rows have a tinted background and an action line: the answer buttons (first one
  primary, each with its key) and Go to Terminal at the trailing edge. The panel is variant C: a
  46 pt filter field with counts, a list on the left (selected row in the accent colour), a preview
  on the right (header, meta, right-now line, the live screen fading in at the top, the action bar),
  and key hints along the bottom.
- **Not taken from the prototype:** its Retry on failed rows (#754: failed rows offer only Go to
  Terminal) and its typed-key answers (ADR 0084: answers go through the hook). Its "Allow all edits"
  label becomes **Always allow**, as #754 names it.
- **Always allow never widens what was asked unsaid.** For Claude Code it sends Claude's own
  `permission_suggestions` back as `updatedPermissions` with `destination: "session"`, and the daemon
  keeps no rule; with no suggestions, Always allow isn't offered. Claude can suggest a rule wider
  than the request (a prefix, a domain, a path), so `held.alwaysScope` names what it covers unless
  every rule is exactly the request, and the app shows it with the button (step-3 review). Codex
  fails a `PermissionRequest` output with `updatedPermissions` closed (the hook counts as failed),
  so for Codex the daemon keeps the rule: a later request in the same Codex `session_id` with the
  same tool name and identical `tool_input` is allowed by the daemon without holding. It never
  outlives the session, its conversation, or the Labs switch. Oh My Pi offers its own choice
  of approving a tool for the session. Always allow selects that choice, and `held.alwaysScope`
  gives its label without the leading "Approve". A prompt without that choice gets no Always
  allow. Pi has no permission prompts.
- **Who can answer.** #754 holds a request only while a Workroom app is attached to the session. A
  session with no tab open has no app attached, yet the tab and panel must answer it, so an app also
  counts when it is subscribed to program status on that daemon with `answers: true` (sent only while
  the Labs switch is on). So: hold while some app can answer; release when the last one goes.
  Since #845 only that subscription counts: an attached app with the Labs switch off shows no held
  request, so its attachment alone no longer holds one.
- **Spike 3 (2026-11-27, Claude Code 2.1.332, Codex 0.171.0)** settled the rest:
  - Claude's `permission_suggestions` are `addRules` with the exact Bash command, or for an edit only
    `setMode: acceptEdits` (all edits for the session), sometimes with `addDirectories`. So the third
    button says what it does, as Claude's own prompt does: **Always allow** for `addRules`, **Allow
    all edits** for `setMode: acceptEdits`, and nothing for any other shape. Sent back with
    `destination: "session"`, the repeat skips the hook and the prompt, and nothing is written.
  - AskUserQuestion reaches `PermissionRequest` with `tool_input.questions[{question, header,
    options[{label, description}], multiSelect}]` and no suggestions. Allowing with `updatedInput` =
    the original input plus `answers: {"<question>": "<label>"}` answers it. Only a single
    single-choice question is answered from Workroom; several questions or `multiSelect` are held
    with only Go to Terminal, and released when the terminal answers.
  - During a hold Claude reports `blocked` (permission or question) for the whole hold, and
    `working` once answered, so "status leaves blocked" is the terminal-answer release signal.
  - Installing a plugin through Claude's or Codex's own plugin commands makes those programs record
    it in their own config (`enabledPlugins` and `extraKnownMarketplaces` in Claude's
    `settings.json`, tables in Codex's `config.toml`). Workroom never writes those files itself;
    ADR 0084 is amended to say so. One plugin folder serves both programs: Claude reads
    `.claude-plugin/` and `hooks/hooks.json`, Codex reads `.codex-plugin/plugin.json` whose `hooks`
    names `hooks/codex.json`. Claude reads the folder in place (it must stay where it is); Codex
    copies it and trusts it by a hash of every file, so the folder's bytes are frozen once shipped.
    Workroom never pre-trusts Codex hooks: the user reviews them once in Codex's `/hooks`.
- **Running elsewhere** (owner, 2026-11-28). The past conversations the daemon reads from
  transcripts included ones still running in other terminals, listed as Ended with Resume, which
  would run a conversation twice. The `transcripts` reply now marks each row a live program holds
  (`running`, additive). The Agents tab lists the ones outside Workroom's terminals in a **Running
  elsewhere** group with no Resume. It sits last and is folded by default, since the tab is about
  agents running in Workroom. A row running inside a Workroom terminal is in neither group, because
  its pane's own row already covers it. How the daemon tells (checked on Claude Code 2.1.332 and
  Codex 0.171.0):
  - Claude Code writes `<profile>/sessions/<pid>.json` for each running process, naming its
    conversation. A live pid that started no later than the file says counts.
  - Codex holds `<CODEX_HOME>/thread-writer-locks/<thread id>.lock` under `flock` while the thread
    is loaded. With Codex's managed app-server, the app-server holds it, not the `codex` TUI, and
    keeps it about 60 s after the TUI quits. The daemon probes it the way Codex's own sweep does,
    holding `.coordination.lock` exclusively without waiting, so a probe never fails a Codex
    writer. It then pairs each held thread with a live `codex` client process by its `resume` id,
    or else by Codex home and folder.
  - Inside Workroom, the daemon can match Pi and Oh My Pi by their authenticated resume
    records. Outside Workroom, the installed extension keeps the reopened transcript open
    read-only until the user changes sessions or exits. Without the extension, Oh My Pi
    takes a lease on the first write. Pi has no lease, so the
    daemon checks launch arguments and recent writes in the same profile and working folder.
    See [program status](../program-status.md#past-conversations-from-their-own-transcripts-772)
    for the limits of those checks.
  - Each process inside a Workroom terminal is attributed to that session by its ancestry.
- **Past conversations list everything and refresh on their own** (owner, 2026-11-28). The Ended
  heading's scope control (This Workroom / Project / All) and its Refresh button are gone: the app
  always asks every host for `transcripts` of all its folders (the request keeps `cwd` and
  `under`; the app no longer sends them). In place of Refresh the read runs again quietly every
  30 s while the Agents tab is shown, and when it is shown again after 30 s, so Running elsewhere
  lets a Codex thread go within about a minute of its quitting. A Running elsewhere row shows its
  last-active time in the time column, as a past row in Ended shows its own; the group heading
  says it runs elsewhere, so the row has no action line. No row in the Agents tab (past or ended
  session) offers Open Transcript, Reveal Transcript or Copy Transcript Path: the menus keep Copy
  Resume Command and Copy Session ID.
- **Resume needs no workroom on this Mac** (owner, 2026-11-28). A conversation on this Mac whose
  folder no open project or workroom covers resumes in a new standalone terminal (ADR 0077) in the
  current window, placed and selected as New Standalone Terminal places one; its tab's session
  runs the resume record in the conversation's own folder, and the saved layout brings it back
  after a quit. Standalone terminals are this Mac's only (ADR 0077), so a host's conversation
  still needs a workroom there; without one Resume is off and says its host has no workroom open
  for that folder. Resume is also off, saying why, when the conversation's folder on this Mac is
  gone, rather than on and beeping; the rows ask on every redraw, so each folder's answer is kept
  10 s (`AgentFolderCheck`). Copy Resume Command stays either way.
- **A live row's reply opens on demand** (owner, 2026-11-28; 059e3041e). The Agents tab's rows
  carry no always-open reply field: about 30 pt on every row, and locked on a waiting one. A live
  row's reply field opens from its Reply button (shown on hover, selection or while open, in a slot
  every row keeps so the chips line up), Tab on the selected row, or Reply… in its context menu,
  one row at a time, and closes on Escape or its button. A row waiting on a request offers none:
  its answers answer it. The panel keeps its one field under the preview.
- **By project lists Ended and Running elsewhere too** (owner, 2026-11-28). By project used to
  list only the project groups, with no past conversations and no Running elsewhere. It now lists
  the project groups (and No project), then the same Ended, with its past conversations and
  footer, and Running elsewhere as By status does, at the bottom, with the same folding and
  counts, so the two groupings agree. A row in the Ended status group is listed in Ended, not under
  its project, since a row can sit in only one group.

## Superseded

- The `$CODEX_HOME/hooks.json` merge and the per-app marketplace folder above are replaced by the
  shared plugin folder (spike 3).
- **Codex hooks install into `$CODEX_HOME/hooks.json`.** Codex has no hooks folder or include, so
  Workroom merges its entries into that one file, which it treats as it treats `settings.json` in
  ADR 0082's resume hook: a handler whose command is Workroom's fixed command is Workroom's to
  add or remove, and nothing else is touched. A file that doesn't parse is left alone and reported
  failed. Codex records hook approval by `<path>:<event>:<group>:<handler>`, so Workroom appends its
  group last and never reorders the user's.
- **The Claude Code plugin is a local marketplace.** Workroom writes a marketplace folder of its own
  (`<app support>/claude-plugin/`, with `.claude-plugin/marketplace.json` and the plugin
  `workroom-hooks` with `hooks/hooks.json`) and runs
  `claude plugin marketplace add <dir> --scope user` then `claude plugin install workroom-hooks@workroom --scope user`;
  removal is `claude plugin marketplace remove workroom`. Each Claude profile (`CLAUDE_CONFIG_DIR`)
  gets it, as the resume hook finds profiles. A Mac or host with no `claude` on `PATH` reports
  Claude Code as not installed.

## The contract

### Hooks to the daemon (terminal API, ADR 0079)

Two new methods, added to `METHODS` (so `api.describe` serves them) and bumping `REVISION`:

- `session.hook` `{program: "claude"|"codex"|"pi"|"omp", event: <hook_event_name>, payload: <the hook's stdin JSON>}`
  → `{ok: true}`. Answers at once. The caller is the session the hook's process runs in, found by
  its ancestry only, never by the `WORKROOM_PANE` it inherited (under a tmux server started in
  another pane, that names the wrong one): a hook outside every session's process tree gets
  `target_not_found`, and exits 0 silently. `session.hold` takes its caller the same way.
- **The outermost conversation.** A nested run (`claude -p` or `codex exec` through the agent's
  Bash, or a script that calls one) reports into the same pane. The agent data keeps the first
  conversation until its `SessionEnd`, until its program's process goes (the hook's nearest
  ancestor running the named program, which the daemon keeps), or until the shell's prompt comes
  back (OSC 133) or the session's program exits; another `session_id`'s reports are ignored
  meanwhile (still answered `ok`). The kept program's own process moving to another conversation
  (`/clear`, Codex's `/new`, `/resume`) is followed. With no ancestor by that name, the newest
  conversation wins, as before.
- **A nested run's permission request is held all the same** (decided in the #765 review): holds
  are the pane's, not the conversation's, so `session.hold` holds any conversation's request, and
  `held` carries its own `sessionId` and `program` for the app to tell it from `agent`'s. The one
  slot stays (a newer request replaces the older). Only the held conversation's own `PostToolUse`
  or `PostToolUseFailure` ends it, and program status leaving `blocked` ends it only when the held
  conversation is the one `agent` follows: the program reporting OSC 7501 in the pane is the outer
  one.
- A report that changes nothing but `reported_at` publishes no event.
- `session.hold` `{program: "claude"|"codex"|"omp", payload, deadline_ms}` for `PermissionRequest` (terminal API revision
  3) → one reply when the hold ends: `{decision: null}` (no decision: the program's own prompt
  takes over) or `{decision: {behavior: "allow"|"deny", message?, updatedInput?,
  updatedPermissions?, answer?}}`, the object the hook prints under `hookSpecificOutput.decision`.
  For Oh My Pi, `{behavior: "allow", answer: "session"}` approves the tool for this session,
  a plain allow approves it once and a deny refuses it. The daemon answers `{decision: null}`
  at once unless some app can answer (Who can answer, above).
  `deadline_ms` is when the hook gives up, wall-clock ms (its start plus 595 s, the configured
  timeout minus 5 s), held at most 600 s; the daemon answers no decision at that time. Built in
  step 3: the hook reports the request through `session.hook` first, under the 1 s bound, and only
  then moves its bound past the deadline and holds; a second request in the same session replaces
  the held one, which gets no decision.

The hidden `workroom hook claude|codex|pi|omp` commands read stdin, call `session.hook`, then
`session.hold` for a permission request, print any decision and exit 0. Outside a Workroom session
(no daemon reachable, or `target_not_found`) they exit 0 with no output within 1 s. The Claude Code
and Codex plugin sets `"timeout": 600` on `PermissionRequest` and uses the default on the rest.
The Pi and Oh My Pi extension translates events into the same hook inputs. Both find `workroom`
in `WORKROOM_BIN_DIR`, else on `PATH`.

### Daemon state per session

Kept in memory beside program status, and carried through a hand-off with it, except `held`: its
hook's connection dies with the old daemon, and the hook treats that end of stream as no decision:

- `changed_at`: wall-clock milliseconds when the session's rolled-up state last changed (any record's
  state, a command result, a hold starting or ending). Every record also carries its own `changed_at`.
- `agent` (from hooks, absent until the first report): `program`, `session_id`, `transcript_path`,
  `cwd`, `title` (`session_title`), `prompt` (last `UserPromptSubmit`, cut to 512 bytes,
  sanitised as program status messages are), `tool` `{name, summary, at}` (set on `PreToolUse`,
  cleared on its `PostToolUse`, `PostToolUseFailure` or `Stop`), `subagents`
  `[{id, type, tool?}]` (`SubagentStart` adds, `SubagentStop` removes; a tool event with
  `agent_id` sets that subagent's tool), `todos`
  `{items: [{id?, subject, status, active_form?}]}` (from `TaskCreate`/`TaskUpdate` and
  `TodoWrite`, as #766 says), `reported_at`, and `ended: bool` (`SessionEnd`).
  Pi and Oh My Pi report their `session_id` and a null `transcript_path` until a transcript
  exists. Live detail is still available, but there is no command to resume an unsaved session.
- `held`: the request being held, or none: `{id, program, sessionId, tool, summary, kind: "permission"|"question",
  options: [{label, description?}], answerable, alwaysLabel, alwaysScope, detail: {text, truncated},
  at, deadline}`. `options` is the AskUserQuestion question's options (a question with several
  questions holds the first one's), else empty; `answerable` is false for several questions or a
  multiple choice; `alwaysLabel` is "Always allow", "Allow all edits" or null (spike 3).
  `alwaysScope` is what Always allow covers beyond this request, which the app shows with the
  button (label, detail line and tooltip): null only when every Claude rule is a `Bash` rule whose
  `ruleContent` is the command exactly (no `*`), and for Codex's own rule; otherwise Claude's rules
  as it writes them (`Bash(git commit:*)`, `WebFetch(domain:example.com)`), joined with ", ", or
  "every edit this session" (plus `; access to <directories>`) for Allow all edits (decided in the
  step-3 review). `detail` is the request's full text, null for a question: the whole command, an
  edit's path and old/new strings, a write's content, a patch, any other tool's input as JSON, line
  breaks kept, cut at 16 KiB with `truncated: true`.
  Oh My Pi's permission summary and detail come from the approval dialog (`approval.compact`
  and `approval.text`), not the original tool call, which another extension may have changed.
- Allow rules (Always allow), never sent. A Codex rule ends with its conversation (`SessionEnd`,
  its `SessionStart` again, another conversation taken up) and with `release {all: true}`.

A tool summary is one line: the `Bash` command, an edit's or read's path, a search's pattern, a
fetch's URL, else the tool name.

### Daemon to the app (ProgramStatus service, `SERVICE_VERSION` stays 1)

Additions only, as `resume` and `run` were (decided for step 3): a new app on an old daemon gets
`unsupported` for `answer` and `release`, and an old daemon ignores `subscribe`'s `answers`.

The `status` event gains `changedAt` (ms) on the event and on each record, `agent` (the object above,
camelCased, null for none), `held` (null for none) and, last, `now`: the daemon's wall clock (ms)
when the event was made, which the app measures `changedAt` and the agent's times against, since a
host's clock need not agree with the Mac's. An app that predates them ignores them. New methods:

- `answer` `{session, held, decision: "allow"|"always"|"deny"|{option: <index>}}` →
  `{ok: true}` or `stale` when `held` is no longer the session's held request. The first answer wins.
  An answer the request doesn't offer is `unsupported` and leaves it held.
- `subscribe` takes `answers: true`, sent while the Labs switch is on: that app can answer.
- `release` `{session}`: ends the held request with no decision. `{all: true}`, no `session`, sent
  when the Labs switch turns off: ends every session's held request on the daemon and drops every
  Codex rule.
- `reply` is not added: replying in your own words uses the terminal API's `terminal.send` with
  `enter`, as `workroom send` does.
- `transcripts` `{cwd?, under?: [path], limit?}` → saved Claude Code, Codex, Pi and Oh My Pi
  conversations on that host, by the cwd each records: exactly `cwd` (this workroom), at or
  inside one of `under` (its project), or all; newest first, 200 by default, at most 1000.
  `{transcripts: [{program, sessionId, cwd, branch, model, title, messages, messagesCapped,
  firstPrompt, updatedAt, transcriptPath, configDir?, codexHome?, agentDir?, resume: {argv,
  env}, running?}], truncated, pending?}`, or `busy` with too many scans queued. See
  [program status](../program-status.md#past-conversations-from-their-own-transcripts-772)
  for the scan, shared agent folders and caps.

A held request is released with no decision when the last `answers` subscription ends or
its link drops; program status leaves `blocked` after the hold started; the held tool's
`PostToolUse` or `PostToolUseFailure` arrives; the hold's connection closes; or its deadline passes.

### Install

`workroom agent-hooks install|remove|status [--json]` (hidden), run by the app on the Mac and by each
host's bootstrap on that host, as `resume-hook install|remove` is. `status` reports, per program,
`installed`, `not-installed`, `program-missing` or `failed` with a reason. The app keeps the Mac's
choice in `Defaults` (`agentHooks`: `notOffered`, `dismissed`, `installed`) and, on every host
connect while it is `installed` and Labs is on, runs `install` there; while it isn't, `remove`
(`AgentHooksInstaller`). Remove in Labs runs `remove --all` on the Mac and each connected host at
once, and keeps each other recorded host in `agentHooksRemoveEverywhere` until its next connect
runs it there; an Install clears that list. Removing the hooks, or turning Labs off, puts the choice
back to `notOffered`, so the offer comes back.

**One install for all four programs.** Claude Code and Codex use the plugin. Pi and Oh My Pi
load a separate extension, installed with `pi install` and `omp plugin install`. Its folder
is written only for a configured program. The installer checks the extension files against the
record before replacing or removing them and leaves disabled extensions off. While the extension
is active, Oh My Pi waits for a whole batch of tasks before starting subagents (ADR 0084).

**Shared between channels.** A stable, a Nightly and a Dev app share the plugin and extension
folders (`~/.local/share/workroom/agent-plugin` and `~/.local/share/workroom/pi-extension`)
and one record on the Mac and on each host, each with its own
Labs setting, so each passes `--owner <bundle id>` (a host's bootstrap passes the connecting app's):
the record keeps a set of owners, `install` adds its own (`cli` when none is given), and
`remove --owner` drops its own and uninstalls only when no owner is left. `remove --all` (also bare
`remove`) is the user's "remove everywhere" (Settings ▸ Labs ▸ Remove). Every install and removal
holds an exclusive `flock` on `~/.local/state/workroom/agent-hooks.json.lock` for its whole run.
Every payload carries `owners`. A removal with no record (or an empty one) and no folder returns at
once with no profiles, running no program, since every host connect of a user who never turned
the hooks on asks for one. A removal keeps a recorded profile it couldn't reach: one whose command
failed, and one whose program wasn't found while the profile's folder is still there; the folder
stays while any profile is kept. Each profile it keeps carries `"kept": true` (written only when
true), and the app takes any kept profile as a removal not done: the Mac stays marked
(`agentHooksOnMac`) and, for a Remove everywhere, `local` stays in `agentHooksRemoveEverywhere`,
Remove stays, and Labs says the program wasn't found, so the hooks may still be in that profile.
Every Dev build passes the one owner `com.developwithstyle.workroom.dev`, whatever its own bundle
id (`AgentHooksInstaller.owner(forBundleID:)`), so each workroom's Dev build doesn't leave an owner
behind. Claude Code, Pi and Oh My Pi read their folders in place, so their state depends on
those folders being whole. Codex runs its own copy. The CLI bounds a whole run at 240 s (each
step at 60 s), reporting steps past that
`failed: timed out` while still writing the record; the bootstrap waits 300 s.

### Open before step 3 and step 4

- ~~Whether the ProgramStatus service versions its additions~~: settled in step 3, it stays 1.
- ~~The CLI client's 10 s read timeout~~: settled in step 3, a hold's read lasts to its deadline
  and 10 s more.
- The app's panes attach as `pane`, not `app` (ADR 0079), so in practice an app can answer through
  its `answers` subscription; whether a `pane` from a Labs-on app should count too is step 5's.
- The exact installed hook entries (command string, events, matchers, timeouts) are frozen once
  shipped, since Codex hashes them: settle them in step 4, reusing the resume hook's `COMMAND` shape
  so an entry does nothing when `workroom` is gone.
- Codex plugins as a hook source (instead of merging into `hooks.json`, which ADR 0084 would need
  amending for), and a marketplace location that a stable, a Nightly and a Dev app, and a host,
  don't fight over. Spike the Claude plugin install and `CLAUDE_CONFIG_DIR` in a throwaway HOME.

## Order of work

One commit per step, each with its tests:

1. Labs: `SettingsPane.labs`, the `agentsLab` key (`suite: .app`, default off), the one gate
   (`AgentsLab.isOn`), and the Labs pane UI.
2. Daemon: `changed_at`, `agent`, the hook methods and `workroom hook claude|codex` (#762, #765, #766, #767).
3. Daemon: holds, answers, allow rules, the release paths (#770's daemon half).
4. `workroom agent-hooks` and the host bootstrap step (#768, #769's CLI half).
5. App: app-wide watching on every connected host and the shared open-a-session path; ⇧⌘M uses it (#760).
6. App: the Agents switcher tab, sidebar view, destination, navigation and restore, and the tab (#761, #762, #763).
7. App: the hook offer, Labs' install state and Remove, host install on connect (#768, #769).
8. App: answering in the tab, the pane banner (dropped 2026-11-30), notification actions; the reply field (#770, #771).
9. App: the ⌥⌘A panel and **Show All Agents…** (#764, #771's panel half).
10. Ended sessions and past sessions (#772).
11. Docs: the docs-site page (marked experimental and Nightly), `docs/program-status.md`, `make docs-cli`.
