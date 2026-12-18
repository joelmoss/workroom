# Program status: seeing which terminal needs you

A program running in a Workroom terminal can say what it is doing: working, waiting on you, finished,
or failed. Workroom shows it beside the terminal and, when the program is waiting on you, can alert
you. This is the OSC 7501 [program status protocol](https://www.superlogical.com/rex/docs/build/program-status),
which Claude Code 2.1.295 and later, Codex 0.163 and later, Pi and Oh My Pi speak. Issues #358 and #481; the
design decisions are [ADR 0050](adr/0050-program-status-service.md) and
[ADR 0052](adr/0052-unprobed-programs-alert-and-one-notification-per-request.md).

## What you see

| Mark | Means | Where |
|---|---|---|
| ✋ (`hand.raised.fill`) | The program is waiting on you: a permission, a question, a sign-in | Terminal tab, sidebar terminal row, workroom row (with a count), collapsed project header, switcher rail |
| Red mark | The program failed | Where the error mark already shows |
| Spinner / sweep | The program is working | As before |
| ✓ (`checkmark.circle.fill`) | The program finished its turn | Terminal tab and sidebar terminal row only |

Only one mark shows per place, in this order: waiting, failed, working, finished. The exception is
a failed shell command (see Long shell commands below), which ranks below working. Hover a mark for
what the program said; the last line says it came from the program in that terminal.

- Clicking the ✋ on a workroom row, a project header or a rail card goes to the terminal that has
  waited longest. **Go ▸ Go to Terminal That Needs You** (⇧⌘M) does the same across every window,
  and repeating it steps through the others.
- With **Settings ▸ Labs ▸ Agents** on (#760), Workroom watches program status on every host it is
  connected to from launch, not only those with a tab open, so ⇧⌘M also reaches a session no tab
  shows (its window was closed, say). It opens there as the Agents view will: the tab that last
  showed it; else a new tab in the window already showing its workroom; else a new tab in the
  current window. The new tab reattaches to the session, so the program is still waiting there,
  never restarted. Such a session is not counted in the Dock badge or the menu bar's list, which
  still count what an open tab shows. Turning the switch off goes back to watching only the hosts
  with a tab open.
- A finished or failed mark clears when you move focus into that terminal. A finish you watched
  happen leaves no mark behind.
- A program that left a request behind (it crashed mid-question, say) can be cleared by hand:
  right-click the tab or the sidebar row, then **Clear Status**.
- When the link to a host drops, its marks stay with a small clock beside them, and the tooltip says
  they may be out of date, until Workroom reconnects. Clear Status waits for the link too: the host
  keeps the request, and reconnecting would bring the mark straight back.

A terminal with no mark is **not reporting**, which is not the same as "not waiting". The tooltip's
last line says "Program status: not reported", or "unavailable on this host" for a daemon too old
to keep status.

### Alerts and the Dock badge

When a program starts waiting on you and you are not looking at its terminal, Workroom posts a
notification ("Terminal 2 in fix-auth needs you": the terminal's own name and its workroom, never the title its program gave the tab) and counts the request in the Dock badge and the menu bar. The
count goes down when the request is answered, here or on another Mac, or the program ends; reading
the notification does not lower it. The menu bar's list shows requests under **Waiting for you**
and other notifications under **Unread notifications**. Notifications are one list for the whole app
(ADR 0064): every window's bell shows that list and the same count as the Dock badge and the menu bar,
and the Quick Terminal's terminals, which run in daemon sessions too, raise the same alerts.

One request makes one notification. A program's own notification about a request Workroom has
alerted is folded into that alert, however late it comes: Claude Code posts its own about 6
seconds after it starts waiting, and if you answer within those 6 seconds, Claude never alerts at
all. Codex posts its own just before it reports the request, so Workroom holds a program's
notification for half a second while that program is reporting; the request it announces then
alerts at once, with the program's text (Codex's report has none). A held notification that
announces no request is shown as it would have been, half a second late.

With Settings ▸ Labs ▸ Agents on, a request Workroom's hook holds (see Answering below) needs you
whatever its program reports (#771). Codex reports `working` while its hook holds, and its terminal
shows only "Running hook", so the held request alone alerts once, with its summary and its answer
actions, counts in the Dock badge and the menu bar, puts ✋ on its tab and is reached by ⇧⌘M; it is
withdrawn when the hold ends. Claude Code reports `blocked` for the whole hold: its blocked record
and the held request are one request, one notification, whichever arrives first and whichever
ends first, showing the held request's text. With the switch off, a held request alerts nothing.

**Settings ▸ Notifications ▸ Notify when a terminal needs me** turns Workroom's alerts and their
Dock count off. The marks stay, and the requests still show in the menu bar list. Programs' own
notifications still arrive as before.

### A finished turn

When a program finishes its turn and you are not looking at its terminal, Workroom posts an
ordinary notification ("Terminal 2 in fix-auth finished", then what the program said). It alerts
once per turn, focusing the terminal reads it, and the terminal's next finish replaces it, so a
session running turns on its own (`/loop`) leaves one entry and one count, not one per turn. A finish you watched, one already there at
launch, and a shell command's result (see Long shell commands below) only show the ✓. So does the
finish of a program that never answered the probe (Codex): its own notification arrives as before.
So does a Claude Code turn that left a background subagent running, which will wake it (A stopped
turn with background work, below).

After a finish, the program's own notification is dropped until its next turn starts: Claude
Code's "Claude is waiting for your input", a minute after the turn, says the same thing again. A
notification the program writes just before its finish is folded into the alert.
**Settings ▸ Notifications ▸ Notify when a terminal finishes** turns the alert off, and the
program's own notification stays dropped (#875): off means no word of the finish but the ✓, not
a vaguer one a minute later. A program that never answered the probe (Codex) is not followed to
its finish, so its own notification still arrives.

A program's own notification that is shown is titled with its terminal ("Terminal 2 in
fix-auth"), as Workroom's alerts are, with the program's text below, led by the program's title
when the text doesn't name it ("Codex: Approval requested"). Each terminal keeps only its newest
one in the list (#875).

A tab with a ✋, or a program's ✓, shows no unread dot: the mark already says it. A shell
command's ✓ carries no notification, so the dot still shows beside it.

A program that asked whether the terminal supports the protocol (the probe, below) can alert you at
once. One that never asked, as Codex doesn't (the spec allows it: "a program MAY send reports
without querying first"), alerts once it has shown it is a running program: still alive and in the
foreground 1 second after it started waiting, which the daemon checks every 2 seconds, so its alert
comes 1 to 3 seconds in. A report printed by anything else (`cat`ing a file, say) shows its mark
but never alerts: `cat` has exited by then, or the shell's prompt has dropped the request. Neither
does a report printed by the shell itself, nor a probe and a report printed back to back: a prober
has to read the reply before it reports. A replayed recording of a session that probed can still
alert, because a screen of output separates its probe from its report and the daemon reads them
apart.

## Which terminals support it

Every terminal whose shell runs under the daemon (`workroom serve`), which is every workroom terminal, on this Mac and
on remote hosts, once the host's daemon speaks protocol 8 or later. The daemon, not the terminal you
see, keeps the status, so it survives closing the window, relaunching Workroom, an app update and a
second Mac attaching to the same session.

## Long shell commands

A shell command that runs for 10 seconds or more leaves a **command result** (#473): ✓ when it
exits 0, the failed mark for any other exit, and nothing when you stop it with ^C (exit 130). So a
build or test run that ends in a background tab, or on a remote host while your laptop is closed, says how it went
without your opening the terminal. Quicker commands leave nothing, and a later quick command or ^C
keeps the last result; the next long command replaces it.

- The tooltip says "Command finished" or "Command failed (exit 1)", then the command line, then
  "Reported by the shell in this terminal". No shell sends the command line itself, so it is the
  title the shell gives the command, which zsh and bash do while the integration's `title` feature
  is on. Without that it is left out, or shows the first title the command's program set.
- It needs Ghostty's shell integration (OSC 133), which marks where each command starts and ends.
  Workroom turns it on for zsh, bash, fish, elvish and nu, except macOS's own `/bin/bash` 3.2, which
  never shows one.
- It follows the same rules as a program's finished and failed marks: focusing the terminal clears
  it, a ✓ you watched clears itself, and it never alerts or counts in the Dock badge.
- A failed command result ranks below anything running in the pane, a program's working state or
  OSC 9;4 progress: start `claude` after a failed test run and the pane shows working, not failed.
- Whichever came last shows. If a program reports after the command ended, the older command
  result is hidden; a command that ends after a program's finished or failed mark hides that mark.
  A program's waiting or working mark always stays.
- Only terminals whose shell runs under the daemon show it. Run tabs and fallback panes don't
  (#476).
- A command still running when Workroom hands its daemon off on an update leaves no result.

## Time in state

The daemon stamps when each state began (#762), so the app can say how long a terminal has been
waiting or working. Each record, the command result and the session as a whole carry `changedAt`
in the `status` event: wall-clock milliseconds since the Unix epoch.

- A record's `changedAt` is when its state last changed. A report in the state the record was
  already in (a new `msg`, progress) keeps it.
- The session's `changedAt` is when its rolled-up state last changed: a record's state, a record
  appearing or going (a prompt, CLEAR, Clear Status, focusing a finished terminal), or the command
  result, or a held permission request starting or ending (#770). A run session's state line and
  a coding agent's hook reports don't change it.
- Both survive a hand-off. A record handed off by a daemon that predates the stamps reads 0 (not
  known) until the session's next change stamps it.

## Coding agents' hooks (experimental)

With Agents on in Settings ▸ Labs and the hooks installed, Claude Code and Codex run
`workroom hook claude` or `workroom hook codex` on each hook event (ADR 0084). Pi and Oh My Pi
load a shared extension that translates events into the same format for `workroom hook pi` or
`workroom hook omp`. Each command reads the event's input and reports it through the terminal
API's `session.hook` to the session its process runs in
(by its ancestry, never by an inherited `WORKROOM_PANE`); outside a Workroom session it does
nothing, prints nothing and exits 0 within 1 second. The daemon keeps the
report beside the session's records and sends it as `agent` in the `status` event (null until the
first): the conversation's id, transcript path and title, the folder the program runs in (the
latest `cwd` reported, where the app resumes it once its terminal has ended), the last prompt, the tool running now and
its one-line summary, the subagents and the tool each runs, the todo list (Claude Code's
`TaskCreate`/`TaskUpdate`, or `TodoWrite`), when it last reported, and whether the conversation
ended. It follows the pane's outermost conversation: a nested `claude -p` or `codex exec` run
through the agent's shell reports into the same pane, and is ignored until the outer conversation
ends, its program's process goes, or the shell's prompt comes back; the outer program moving to
another conversation itself (`/clear`, `/new`) is followed. A report that changes nothing but when
it came sends no event, and every `status` event ends with `now`, the daemon's clock, which the app
measures the stamps against. Program status stays the source of state: a hook report never makes a mark, but for one
case, a stopped turn (below). Its texts are
made safe and cut as a record's message is (512 bytes), and its lists are capped (32 subagents, 100
todo items). `testdata/coding-agent-hooks/` holds sample inputs. Files named `*-constructed.json`
are examples built from the format, not recordings.

A Pi or Oh My Pi child that inherits the parent conversation reports as its subagent, using
the parent's program and id without replacing its working folder. An extension reload in the
same process isn't a child. A main conversation without a saved transcript still reports its
`sessionId` and live detail, but `transcriptPath` is null. Workroom has no command to
resume it. While the extension's handlers are active, Oh My Pi waits for a full batch of tasks
before launching its subagents. They can still run in parallel.

### A stopped turn with background work

Claude Code keeps its root record `working` while background work it started runs: a shell run
with `run_in_background`, or a background subagent. That work wakes it with a turn of its own when
it ends, but until then nothing runs and its prompt is up. So a Claude Code `Stop` hook that names
background work ends the turn (`program_status/stopped.rs`), once Claude Code's own next report
confirms it: Claude Code runs every `Stop` hook, Workroom's included, before it acts on the stop,
and reports (`working`, "1 shell still running") only when it does stop. A `Stop` hook of your own
that refuses the stop (exit 2) gets no report, and the turn goes on until its next `Stop`. From
the confirmed stop the daemon publishes the session as finished, whatever Claude Code still
reports, until a new turn of the main agent starts. That is a `UserPromptSubmit` (a typed prompt,
or the notification of the work that woke it), or a `PreToolUse` or `PermissionRequest` with no
`agent_id`. A `working` report doesn't end it. Nor does a background subagent's own tool call, or
the `SubagentStop` Claude Code sends after every `Stop`. Claude Code's other states (blocked, done,
error, idle) are published as they come. Once the app has seen the finished turn, the root is
published `idle`: no mark, as for a seen `done`, while `sessions` still lists the agent and its
work. The program's exit, its shell's prompt, Clear status and another conversation all forget the
stop. A `Stop` that names no background work changes nothing: Claude Code sends `done` itself,
and a `Stop` hook of your own (a "tests must pass" gate, a loop) may continue the turn, which
must not show finished, nor alert, while it works. Codex's `Stop` changes nothing either.

The `Stop` names the work in `background_tasks`, and Claude Code keeps one record per task (`id`
the task's id, `title` its description) until the task ends. While the turn is stopped those
records are not published as working; the daemon lists them instead, as `backgroundWork` in the
`status` event and `coding_agent.background_work` in `sessions`, each gone as its record goes. A
task with no record (a Claude Code that sends none) stays listed as the stop named it,
`tracked: false`. The finished mark's tooltip names the work: "The turn finished with 1 background
task still running: Watch PR 847's checks". A finish whose work includes a subagent (`kind`
`subagent`) only shows the mark: the subagent's end wakes the agent with a turn of its own, so the
app alerts the turn that ends with no subagent left (`ProgramStatusAlerts.followFinish`), and a
turn with three parallel subagents alerts once, not once per subagent. A finish that left only
shells alerts as any finish does: a dev server or a watcher may never end, and nothing else would
alert. A finish is the quiet one's for as long as its `changedAt` is: one that changed at another
time is a new turn's, and alerts, even with no `working` seen since (a remote link down while the
woken turn ran). A notification the program wrote just before a quiet finish goes with it, and
its own notification after it is dropped as after any finish. A background subagent that needs
permission is never
silent, though the stop stands: Claude Code (2.1.336) sends its `PermissionRequest`, which
Workroom's hook holds while an app answers, and otherwise blocks its root record, so it alerts as
any request does (the traces below). Two subagents asking at once are one held request and one
asked in the terminal: a newer hold releases the older, which Claude Code then asks itself. As
recorded with 2.1.332, Claude Code asked nothing, so its subagent waited unseen. Without Workroom's hooks there is no `Stop`, so the mark says working until the
work wakes Claude Code and its turn ends (see Known limits).

### Past conversations from their own transcripts (#772)

The ProgramStatus service's `transcripts` request lists conversations Claude Code, Codex, Pi and
Oh My Pi recorded on the daemon's machine, including ones Workroom never saw end. On a host, they
are the host's: its daemon lists them, and their resume command runs there.

- **Request**: `{"method": "transcripts", "cwd"?: path, "under"?: [path], "limit"?: n}`. With
  `cwd`, it lists the conversations whose recorded cwd is that path (this workroom). With `under`,
  it lists those whose cwd is one of the paths or inside one (the project). With neither, it lists
  all of them. The limit is 200 by default and at most 1000. Sending both `cwd` and `under`, a
  relative path or a non-integer limit gets `unsupported`, which is also what an older daemon
  answers. Each path matches as given and, when it exists, as `realpath` resolves it, so a
  workroom reached through a symlink matches the cwd the program recorded either way. Only the
  request's paths are resolved, never a transcript's.
- **Reply**: `{"transcripts": [row…], "truncated": bool}`, newest first by the file's modification
  time. `truncated` means older ones may exist: the limit, the file cap, the read budget, the
  reply's one envelope or the 20 s deadline stopped the list. `pending: true` is there only on a
  deadline's reply, whose scan hadn't finished: the list is what was found so far, and asking
  again later finds more. `busy` means too many scans were already waiting (see Scheduling). Each
  row:

  ```json
  {"program": "claude", "sessionId": "11111111-1111-4111-8111-111111111111",
   "cwd": "/work/app", "branch": "main", "model": "claude-opus-4-5", "title": "My login work",
   "messages": 6, "messagesCapped": false, "firstPrompt": "Fix the failing login test",
   "updatedAt": 1795255200000, "transcriptPath": "/Users/me/.claude-work/projects/-work-app/11111111-….jsonl",
   "configDir": "/Users/me/.claude-work",
   "resume": {"argv": ["claude", "--resume", "11111111-…"], "env": {"CLAUDE_CONFIG_DIR": "/Users/me/.claude-work"}}}
  ```

  A Codex row has `"program": "codex"`, `codexHome` in place of `configDir`, a null `title` and
  `resume` `codex resume <id>` (with `CODEX_HOME`). `configDir` and `codexHome`, and the variable
  in `env`, are there only when the profile isn't the default (`~/.claude`, `~/.codex`). They name
  the folder that was scanned, never anything a file says. `branch`, `model` and `firstPrompt` may
  be null. The resume command runs in `cwd`.

  A Pi row has `"program": "pi"` and an Oh My Pi row `"program": "omp"`. Its `title` is the
  session's name or null, and `branch` is null. Resume runs `pi --session <id>` or
  `omp --session <id>` in `cwd`. For a nondefault agent folder the row has `agentDir` and
  `resume.env` sets `PI_CODING_AGENT_DIR` to that folder. Both programs read this variable.
- **`running`**: a row whose conversation a live program holds right now has `running`. It is
  worked out for every reply (the scan's, a deadline's `pending` one, each request's cut of a
  shared scan), never cached. It runs on a thread of its own, one at a time, since a profile on
  a hung mount could stall it and the thread that replies must always answer: a reply waits for
  it up to 2 s. When it takes longer, fails, or an earlier reply's is still running, the reply
  carries no `running` at all; the thread finishes on its own, and the app asks again. Contract
  fixture:
  `testdata/program-status/transcripts-running.json`.
  - Absent: not known to be running. `{}`: marked running without a known process, for example
    a Codex thread its app-server holds with no client to match or a Pi conversation with
    several possible owners. `{"pid": N}`: running in process N.
    `{"pid": N, "session": "<uuid>"}`: and process N runs inside this daemon's Workroom terminal
    session `<uuid>`, found by walking N's ancestors to a session's shell
    (`SessionStore::session_of_process`). `session` never comes without `pid`.
  - Claude Code: each running Claude writes `<profile>/sessions/<pid>.json` in every profile
    scanned, with its `pid`, its conversation's `sessionId` and `startedAt` (ms). A row is running
    when such a file (a regular file of at most 64 KiB, opened `O_NOFOLLOW|O_NONBLOCK`) names the
    row's id, its name's pid is its `pid`, and that pid is alive and started no later than
    `startedAt` plus 5 s, so a pid reused since Claude died isn't taken for it. When that check
    fails or either time is unknown, a process named `claude` counts too: on Linux the start is
    read against the boot time, which a stepped clock (a paused VM, an NTP step) moves, so an old
    Claude's start can read late; and another Claude that took the pid rewrites its file anyway. A stale file (dead pid) is
    ignored. Nothing in the profile is written or removed.
  - Codex: the process that has a thread loaded holds
    `<CODEX_HOME>/thread-writer-locks/<thread id>.lock` with an exclusive `flock`. The daemon
    probes it the way Codex's own sweep does (`codex-rs/rollout/src/writer_lock.rs`), so a probe
    never makes a writer's acquire fail. It takes `.coordination.lock` exclusively without
    waiting, trying for up to 200 ms; if that stays busy, no Codex row in that home is marked this
    reply. It then tries each thread's lock shared without waiting: refused means held. It never
    creates or removes a file; with no coordination file, nothing is held.
  - With Codex's managed app-server (the default since 0.171), the lock's holder is the
    background `codex app-server`, not the `codex` the user runs. After the user's `codex`
    quits, the app-server keeps the thread loaded for about 60 s, so a row stays `running: {}`
    that long after its terminal ends.
  - A held thread's `pid` is a live `codex` client: a process named `codex`, not started by
    another `codex`, whose first word isn't a subcommand that holds no conversation (`app-server`,
    `exec-server`, `mcp-server`, `mcp`, `login`, `logout`, `completion` and the like). Its home is
    its `CODEX_HOME`, else its `$HOME/.codex`, and its folder is its `-C`/`--cd`, else its cwd.
    A client running `codex resume <id>` (or `codex exec resume <id>`) has that thread, or none
    when it isn't held, and is never matched by cwd. The rest are matched per home and canonical
    cwd, newest held thread to newest client, only where the held threads left and the clients
    there are as many. Otherwise those threads are `{}`: a thread the app-server keeps loaded
    after its client quit would take another thread's client. A `fork`'s id is the thread it
    copies, so a fork is matched by cwd. A
    client alone never marks a row whose lock isn't held. A Codex too old to keep writer locks
    (no `thread-writer-locks`) gets no `running`.
  - Pi and Oh My Pi: in a Workroom terminal the daemon can use the live program's authenticated
    OSC 7577 resume record (`pi --session` or `omp --restore`). In other terminals the
    extension opens the selected transcript read-only with `O_NONBLOCK` and `O_NOFOLLOW`.
    `O_APPEND` has no effect on a reader and distinguishes it from Bun's own reads.
    It refreshes the descriptor on session changes and at the end of each Oh My Pi turn
    (a write conflict can change the file), and closes it on shutdown. The
    daemon checks the same user's agent descriptors against the scanned paths, without
    taking a lock or opening a file via another process. No tool or approval hooks run
    there. The following checks also work without the extension.
  - Oh My Pi takes a lease on the first write under `~/.omp/run/session-owners/<id>.lock`
    or `$XDG_STATE_HOME/omp/run/session-owners/<id>.lock`. It applies across agent folders.
    The daemon checks for a live owner without taking the lease. The file alone isn't evidence.
    Without a visible descriptor a conversation can go undetected until Oh My Pi writes to it.
  - Pi has no such lease. The daemon looks for `--session` naming the file or id, or
    `--session-id`. When the arguments don't identify a conversation, the daemon checks for
    a matching agent folder and cwd and a transcript updated during the process's lifetime.
    When several matches are possible, it marks the candidates `running: {}` rather than
    guessing which terminal owns each. A reopened conversation can go undetected before its
    first write if Pi's arguments are unavailable.
  - The `running` objects get 80 KB of the reply's one envelope set aside; past that, no more
    rows are marked.
- **Where it looks**: the Claude profiles are `CLAUDE_CONFIG_DIR` (from the daemon's environment),
  `~/.claude`, and every profile the resume hook's and the coding-agent hooks' records list; it
  reads `projects/<dir>/<uuid>.jsonl` one level down. The Codex homes are `CODEX_HOME`, `~/.codex`
  and the hooks' record; it reads `sessions/YYYY/MM/DD/rollout-*.jsonl`. It does not read Codex's
  compressed rollouts (`.jsonl.zst`), its `archived_sessions` or Claude's subagent transcripts. Two
  profiles that link to one tree are scanned once.
  - Pi and Oh My Pi: `sessions/<folder>/*.jsonl` under `~/.pi/agent`, `~/.omp/agent`, the
    absolute `PI_CODING_AGENT_DIR` from the daemon's environment and recorded agent folders.
    The daemon skips nested subagent files. If only one program uses a tree, its rows use that
    program. A tree named by the override or shared by both profiles is scanned once. Even
    with `cwd` or `under`, all its folders are considered because the two programs encode
    working folders differently.
  - In a shared tree the file takes precedence. Oh My Pi writes a title slot, title changes or
    extra session header fields. Pi uses `session_info`. A `model_change` can also identify
    the writer (`modelId` for Pi, `model` for Oh My Pi). Without that evidence, a folder not
    wrapped in `--` on both sides identifies Oh My Pi. Both programs can write `--…--` folders.
    In that case Oh My Pi wins only if it alone has a default or recorded profile there.
    Otherwise the row uses Pi. The selected program determines the resume command and profile.
- **The fields**: Claude's id comes from the file name, and Codex's from its first `session_meta`.
  Neither is listed unless it is a UUID. The cwd is the first one recorded, and is used only if it
  is an absolute path with no control characters. The branch is the first one recorded. The model
  is the first assistant reply's (Claude), or the first `turn_context`'s (Codex). For Claude
  Code, the user's `/rename` (`custom-title`) wins over the last generated title (`ai-title`).
  - Pi and Oh My Pi: the first `session` header supplies the UUID and cwd. The first
    `model_change` or assistant message with a model supplies the model. The first prompt is
    the first user message with text, either a string or the first text part.
  - The first prompt, for Claude: the first user message that isn't meta, a tool result or a
    command's output. A slash command counts with its arguments (`/review the auth module`). A
    command on its own (`/model`) counts only when there is nothing else.
  - The first prompt, for Codex: the first `user_message` or `item_completed` `UserMessage` event,
    after Codex's `## My request for Codex:` prefix. It is never a `response_item`, which carries
    injected context.
  - `messages` is the number of lines recording a user or assistant message (for Claude, tool
    results and each part of a reply count too), counted by their markers without parsing.
  - Not listed: conversations with no message lines, and Codex sub-agent threads.
  - The same session id seen twice keeps the newest file.
- **Untrusted text**: the first prompt is made safe and cut as a record's message is (512 bytes). So
  are the title, branch and model, cut at 256 bytes. The app shows them as plain text.
- **Scoped walks**: with `cwd` or `under`, only the Claude project folders whose name can be one
  of the request's paths are walked. Claude Code names a cwd's folder
  `cwd.replace(/[^a-zA-Z0-9]/g, "-")` (`/work/my.app` is `-work-my-app`); past 200 characters it
  keeps the first 200 and adds `-<hash>`, which is matched by that prefix. The match is lossy and
  so a superset: the cwd read from the file still decides. A conversation whose first recorded cwd
  doesn't encode to its folder's name is not found by a scoped request, nor is one Claude Code
  filed under the folder `CLAUDE_CODE_PROJECT_DIR_NAME` names (which it honours only with
  `CLAUDE_CONFIG_DIR` set or with no config on disk). Codex's paths hold no
  cwd, so its date folders are walked newest first, and the walk stops once it has 2000 rollouts
  the cache doesn't already know are unwanted. A rollout older than those, even one a resumed
  conversation wrote to since, is not looked at (`truncated`).
- **Bounds**: candidates are stat'd first and sorted newest first, and at most 2000 files are
  looked at. A file the cache already knows this request won't list (another cwd, no messages, a
  Codex sub-agent's) costs no read and isn't counted, so each Refresh of a scoped list reaches
  further back. Nothing below a root is followed through a symlink, and only regular files are
  opened, with `O_NOFOLLOW|O_NONBLOCK`. A file's head is read until its cwd is known, line by
  line. A file the request's scope doesn't want is read no further than the line that shows its
  cwd, and the rest is read only for one it lists.
  - Per file, at most 64 MiB is read, for both the count and the fields. A longer file has
    `messagesCapped: true`.
  - Fields come from the first 8 MiB. A line over 1 MiB is counted but never parsed.
  - Per request, at most 1 GiB of uncached files is read. Past that, the list stops (`truncated`),
    and a count cut short is not cached, so the next Refresh carries on from the cache.
  - The rows stop before the reply passes one envelope (1 MiB).
  - Results are cached in the daemon by path, modification time and size, so a Refresh rereads
    only the files that changed.
  - It needs no terminal state.
- **Scheduling**: one scan runs at a time per daemon, on a thread of its own, so a connection's
  other requests and events don't wait, and a hung filesystem holds one thread however many ask.
  - A request joins the running scan for its scope when that one lists at least as many rows, or
    the queued one for its scope (raising its limit to the larger). Otherwise it queues a scan.
    With 8 scans already queued it gets `busy` at once.
  - A request whose scan hasn't finished 20 s after it came gets the rows found so far (none
    while its scan is still queued), `truncated: true` and `pending: true`. The running scan goes
    on and fills the cache, so the next Refresh lists what it read. A queued scan that no request
    waits for any more is dropped, so it holds none of the 8 places; the next request for its
    scope queues it again. Each request gets exactly one reply. The app's Ended group shows
    Looking… while a reply is pending and asks again after 2 s, then every 5 s.
  - A scan that fails with a bug gets `unavailable` for its requests, and the next one runs.
  - What still stalls every scope: the one worker runs one scan at a time, so a `realpath` of a
    request's path, or a read, that hangs on an unresponsive network volume holds every scope's
    scan until it returns; each request meanwhile gets its deadline reply. And the worker (or the
    deadline's timer) writes each reply itself: a client that stops reading its replies, once its
    connection's buffers fill, stalls that thread until the connection closes. For a client that
    pings (ADR 0075) its watchdog closes it; a local connection, which never pings, holds it
    until its client reads or goes.

### Answering (#770)

On `PermissionRequest` the hook first reports the event as any other, which proves it runs in a
session of a daemon that answers (within the 1 s bound), then asks the daemon to hold the request
(the terminal API's `session.hold`) with a deadline 595 s from its start, 5 s short of the 600 s
timeout its entry gives it. It prints the decision it is handed,
`{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":…}}`, or nothing for none,
and exits 0. A daemon that hangs up (a hand-off) is no decision. A nested run's request (a
`claude -p` the agent runs) is held as the outer one's is; `held.sessionId` names the conversation
that asked, and the outer agent's own blocked record or tool run never ends it.

- **Held only while an app can answer:** an app subscribed to this daemon's program status with
  `answers: true`, which the app sends while Settings ▸ Labs ▸ Agents is on and which covers every
  session, a tab open or not. An `app` client attached to the session doesn't count by itself
  (#845): an app with Agents off shows no held request. With none, the hook is answered no
  decision at once and the program's own prompt asks.
- **While held**, the `status` event carries `held` (null otherwise): `{id, program, sessionId,
  tool, summary, kind: permission|question, options: [{label, description?}], answerable,
  releaseOnFocus?, alwaysLabel, alwaysScope, detail, at, deadline}`. The session counts as
  needing the user (the terminal API lists it as `blocked`) whatever its records say:
  Codex reports nothing while its hook holds a request. The app alerts it and counts it as a
  waiting request (Alerts and the Dock badge, above).
- **What is asked, whole.** `summary` is one line, cut at 512 bytes. `detail` is `{text,
  truncated}`, or null for a question: a shell command whole (Claude's `Bash`, Codex's shell
  tools); an edit's path, then `Replace:` and `With:` its strings (each of a `MultiEdit`'s); a
  write's path, then its content; an `apply_patch` patch; any other tool's input as indented JSON.
  Line feeds and tabs are kept, so a script reads as lines; every other control character is a
  space and invisible formatting characters go, as in a record's message. Cut at 16 KiB on a
  character boundary, with `truncated: true`. Codex's terminal shows nothing while its hook holds,
  so this is all the user sees of what they approve.
- **Oh My Pi approvals** are permissions, even if a tool happens to be named `AskUserQuestion`.
  The extension sends only approvals the program marks answerable. The summary comes from
  `approval.compact` or, if empty, `approval.text`. The detail comes from `approval.text` and
  a request without that text isn't held. An earlier tool input could describe a different
  command because another extension can rewrite it before approval. An answer in the terminal
  ends the hook. Pi has no permission prompts and `session.hold` doesn't accept `pi`.
- **The app answers** with the service's `answer {session, held, decision}`, `decision` one of
  `"allow"`, `"always"`, `"deny"` or `{"option": n}`. The first answer wins, from any Mac. A
  later answer, or one for a request no longer held, is `stale`. One the request doesn't offer
  is `unsupported` and leaves it held.
- **Focus returns a hidden prompt** (#965). For interactive Codex and Claude Code's `McpEvents`,
  the daemon sends `releaseOnFocus: true`. A terminal with keyboard focus then sends
  `releaseForTerminal {session, held}` to end only that request without a decision. A stale id
  cannot release the next request. Nested conversations and `codex exec` keep their answers in
  Workroom. Older daemons omit the field and refuse the new method as `unsupported`.
- **Explicit release.**
  `release {session}` ends the session's current hold with no decision; `release {all:
  true}` (no `session`), which the app sends when the Labs switch turns off, ends every session's
  held request on that daemon and drops every Codex rule (below).
- **What the program is told.** Allow is `{behavior: "allow"}`; Deny is `{behavior: "deny",
  message: "Denied in Workroom"}`. A question (Claude Code's AskUserQuestion) is answered by its
  option: allow with `updatedInput`, the question's input plus `answers: {"<question>":
  "<label>"}`. Several questions, or a multiple choice, are held with `answerable: false`, for the
  terminal to answer.
  For Oh My Pi the extension sends `once` for allow, `deny` for deny, and `session` for
  `{"behavior":"allow","answer":"session"}`. Only a dialog with `approval.session` offers
  Always allow. Its label without "Approve " is the scope, for example "bash for this session".
  File and folder grants stay in the terminal.
- **Always allow never says it covers less than it does.** For Claude Code it is Claude's own
  `permission_suggestions` sent back as `updatedPermissions` with `destination: "session"`, so
  nothing is written to the user's settings; `alwaysLabel` says what it does, as Claude's prompt
  does: `Always allow` for allow rules (`addRules`), `Allow all edits` for `setMode: acceptEdits`
  (with or without `addDirectories`), and null, not offered, for anything else, no suggestions, an
  `addRules` with no rules or a rule naming no tool. Claude may suggest a rule wider than the
  request (a prefix, `Bash(git commit:*)`; a domain, `WebFetch(domain:example.com)`), so
  `alwaysScope`, which the app shows with the button, is null only when every rule is exactly this
  request: a `Bash` rule whose `ruleContent` is the command, character for character, with no `*`
  (which Claude may read as a pattern). Spike 3 saw only that shape; every other rule is taken as
  wider, and the scope is each rule as Claude writes it, `Tool(content)` or a bare `Tool` for a
  whole tool, joined with ", ". Allow all edits' scope is `every edit this session`, plus `; access
  to <directories>` when it adds any. Rules past 2 KiB are counted (`, and 2 more`), never dropped
  unsaid. Codex refuses a decision with `updatedPermissions`, so for Codex it is a plain allow, and
  the daemon keeps a rule (scope null: it is this request exactly): a later request in the same
  Codex conversation with the same tool and identical input is allowed at once, unheld, even with no
  app. A rule ends with its conversation (its `SessionEnd`; its `SessionStart` again, since Codex
  sends no `SessionEnd` and a resume starts it again; or the session's agent data taking up another
  conversation, such as Codex's `/new`) and with `release {all: true}`. Otherwise it lasts through
  a hand-off. Rules are never sent.
- **Every other end is no decision**, so the program's own prompt takes over: the terminal answered
  it (program status leaves `blocked` after the hold started, or the held tool's `PostToolUse`
  or `PostToolUseFailure` arrives, matched by tool name and a digest of each field of the held
  input as the hook cuts it, made when the hold starts, since a `PermissionRequest` has no
  `tool_use_id`); the
  hook's connection closed (Claude Code kills its hook when the terminal says No); a newer request
  in the same session (it replaces the held one, the newest evidence of what the program asks); no
  app left to answer (checked every 200 ms); `release`; or the deadline. A hold is never carried by
  a hand-off.

## The protocol, for program authors

A program first checks for support, then reports. Everything is an OSC with `7501` and a body of
`key=value` pairs separated by colons, ended by ST (`ESC \`) or BEL.

```text
program:   ESC ] 7501 ; ? BEL
terminal:  ESC ] 7501 ; ?:states=idle,working,done,blocked,error:kinds=permission,question,auth BEL
program:   ESC ] 7501 ; state=working:app=my-tool ESC \
program:   ESC ] 7501 ; state=blocked:app=my-tool:kind=permission:msg=<base64> ESC \
program:   ESC ] 7501 ; state=done:app=my-tool ESC \
program:   ESC ] 7501 ; state=clear ESC \
```

The reply ends with the probe's own terminator. A program that gets no reply should treat the
protocol as unsupported; Claude Code reports nothing until it gets one.

| Key | Values |
|---|---|
| `state` | `idle`, `working`, `done`, `blocked`, `error`, or `clear` |
| `kind` | For `blocked`: `permission`, `question`, `auth` (otherwise none) |
| `id` | Which record; empty is the program itself. `a/b` is a child of `a` |
| `app` | The program's name; a record without one takes its nearest ancestor's |
| `title` | Base64. A label for the record |
| `msg` | Base64. One line for people: what it waits for or did |
| `progress` | 0-100. Accepted but not shown |

### Records and how long they last

- The terminal keeps one record per `id`. A report replaces its record completely.
- `state=clear` removes that record and everything beneath it (`a` removes `a/b`, not `ab`); with
  no `id` it removes all.
- When the shell's prompt comes back (Ghostty shell integration, OSC 133), `working`, `blocked` and
  `idle` records go. When the program's process group exits, its `working` and `blocked` records go
  too. `done` and `error` stay until you focus the terminal.
- A full reset (`ESC c`) removes every record.

### Limits

- At most 64 records per terminal; a 65th removes the one updated longest ago.
- `msg` and `title` are cut at 512 bytes. Invisible formatting characters (direction overrides,
  zero-width characters) are removed and control characters become spaces.
- `id` and `app` must be printable ASCII; a report with anything else there is ignored.
- libghostty-vt already refuses a report with an `id` over 128 bytes, an `app` over 32 or a `title`
  over 192.

### Try it

Paste this into a workroom terminal. Each step names the mark you should see.

```sh
b64() { printf %s "$1" | base64 | tr -d '\n'; }
old=$(stty -g); stty raw -echo min 0 time 10
printf '\033]7501;?\033\\'
reply=$(dd bs=1 count=128 2>/dev/null); stty "$old"
case "$reply" in *7501*) echo "supported";; *) echo "no reply: not supported here";; esac
printf '\033]7501;state=working:app=demo\033\\'; echo "spinner for 3 s"; sleep 3
printf '\033]7501;state=blocked:app=demo:kind=permission:msg=%s\033\\' "$(b64 'Apply?')"
printf '✋ "Waiting for your permission / Apply?". Press Enter: '; read _
printf '\033]7501;state=done:app=demo:msg=%s\033\\' "$(b64 'Applied')"; echo "✓ (focus moves it on)"
sleep 3; printf '\033]7501;state=clear\033\\'
```

To check the whole path without Claude Code (no account, no API turn), run
`sh testdata/program-status/mock-claude-code.sh` in a workroom terminal. It replays the sequence
below: it probes, waits for Enter as a prompt, then works, asks for permission (`--question` for a
question), posts Claude's own alert 6 s later, and finishes when you press Enter again. `--auto`
runs it unattended (`MOCK_STEP` paces it, `MOCK_HOLD` keeps the request and the finished turn up);
the daemon's tests use it that way, and so does `ProgramStatusLiveDaemonUITests`, which runs it in a
fixture pane attached through a scratch daemon of its own (`-WorkroomUITestLiveDaemon <dir>`) and
checks the marks, the alert, the merge of Claude's own alert, ⇧⌘M and the focused-terminal case.

## What Claude Code sends

To record native behaviour, start Claude Code in a scratch PTY outside any Workroom session.
Use a clean project with project-only settings and verify that Workroom's hooks aren't active.
Clearing `WORKROOM_PANE` alone doesn't isolate the probe: hook routing follows process ancestry.
Record the version, prompt and permission mode with the terminal output. Capture hook-enabled
runs separately so a request held by Workroom isn't mistaken for native agent behaviour.

Recorded with Claude Code 2.1.299 on 2026-10-14 (the evidence for #358):

```text
0.6 s   ESC]7501;?BEL  ESC[c                         probe, then a DA1 query
9.5 s   ESC]7501;state=idle:app=claude-code BEL      UI ready
18.7 s  ESC]7501;state=working:app=claude-code BEL   prompt submitted
22.9 s  ESC]7501;state=blocked:app=claude-code:kind=permission:msg=<"approve Fetch: https://example.com">
28.9 s  ESC]777;notify;Claude Code;Claude needs your permission BEL     its own alert, 6.0 s later
64.1 s  ESC]7501;state=working:app=claude-code BEL   answered
65.7 s  ESC]7501;state=done:app=claude-code BEL      turn finished; stays until the next turn
exit    ESC]7501;state=clear BEL
```

A question is `kind=question` with `msg` "answer: Do you prefer red or blue? (Red · Blue)". Claude
probes again whenever it redraws the whole screen, and every probe is answered. Without a reply it
sends only OSC 9;4.

A turn that leaves background work running, recorded with Claude Code 2.1.332 on 2026-11-30, the
terminal's reports and the hooks on one clock (the evidence for the stopped turn above; the hooks'
inputs are `testdata/coding-agent-hooks/claude/*-background-*.json`):

```text
background shell                                   background subagent
 0.2 s  state=working                              0.2 s  state=working
 0.3 s  hook UserPromptSubmit                      0.3 s  hook UserPromptSubmit
 2.1 s  hook PreToolUse Bash (run_in_background)   2.8 s  hook PreToolUse Agent
 2.2 s  state=working:id=boaggg65n:title=<task>    3.1 s  state=working:id=a121b18…:title=<task>
 3.9 s  hook Stop background_tasks=[shell]         4.2 s  hook Stop background_tasks=[subagent]
 3.9 s  state=working:msg=<"1 shell still running"> 4.2 s state=working
 5.0 s  hook SubagentStop (an agent never started)  4.7 s hook PreToolUse Bash (agent_id: the subagent's)
22.2 s  state=clear:id=boaggg65n                   5.6 s  hook SubagentStop (an agent never started)
22.2 s  state=working                             21.5 s  hook UserPromptSubmit <agent-message …>
22.3 s  hook UserPromptSubmit <task-notification>  21.6 s state=clear:id=a121b18…
24.4 s  hook Stop background_tasks=[]             22.6 s  hook Stop background_tasks=[]
24.4 s  state=done                                22.6 s  state=done
```

With a `Stop` hook of the user's own that refuses the first stop (exit 2, after 2 s), the same
background shell:

```text
 4.4 s  hook Stop background_tasks=[shell] stop_hook_active=false   no report: the stop is refused
 6.2 s  hook SubagentStop (an agent never started)                  the turn goes on, text alone
 8.2 s  hook Stop background_tasks=[shell] stop_hook_active=true
 8.3 s  state=working:msg=<"1 shell still running">                 the stop took
```

A background subagent that needs permission (default mode), recorded with Claude Code 2.1.336 on
2026-12-04 with no other hooks installed (the inputs are
`testdata/coding-agent-hooks/claude/*-background-subagent.json`). The hooks and the terminal were
logged on two clocks, aligned on `UserPromptSubmit` and the `working` it starts, and timed from
the `Stop`. The 2026-11-30 notes, from 2.1.332, record neither the `PermissionRequest` nor the
`blocked`; the versions between were not recorded.

```text
not answered                                       a hook allows it
 0.0 s  hook Stop background_tasks=[subagent]       0.0 s  hook Stop background_tasks=[subagent]
 0.0 s  state=working                               0.1 s  hook PreToolUse Bash (agent_id)
 0.2 s  hook PreToolUse Bash (agent_id)             0.1 s  hook PermissionRequest Bash (agent_id)
 0.2 s  hook PermissionRequest Bash (agent_id)      0.3 s  hook PostToolUse Bash (agent_id)
 0.2 s  state=blocked:kind=permission:msg=<"approve Bash: python3 -c 'print(6*7)'">
 6.3 s  hook Notification permission_prompt         1.1 s  hook SubagentStop, UserPromptSubmit
 6.3 s  ESC]777;notify;Claude Code;Claude needs your permission
```

The `blocked` is the root record's (no id), while the subagent's own record stays `working`, and
its turn's stop stands. With Workroom's hook installed and an app answering, the hook holds the
request instead, and Claude Code waits on the hook: no `blocked` until the hold ends with no
decision.

Each hook carries a `prompt_id`; the woken turn's is new. From 3.9 s (4.2 s) to 22.3 s (21.5 s)
Claude Code reports working while it sits at its prompt.

## Signals, in one place

- The **mark** on a terminal is what the program in it reports now.
- The **unread dot**, the **bell** and the **Dock badge** count notifications, plus requests waiting on you.
- A finished turn alerts once, in a terminal you are not looking at (see A finished turn above).

## Known limits

- **Without Workroom's hooks, a Claude Code turn that leaves background work running shows working
  until that work wakes it** and the woken turn ends: Claude Code reports `working` throughout, and
  only its `Stop` hook says the turn is over (A stopped turn with background work, above).

- **A background subagent waiting for permission shows nothing under a Claude Code that doesn't
  ask for it**: 2.1.332 neither blocked nor sent a `PermissionRequest` for it (2.1.336 does both),
  so it waited unseen until you opened Claude Code's background agents (↓).

- **After a finish, a session drops every program's own notification, not just the finished
  program's,** until the next turn or until the program exits. Ordinarily nothing else can write
  to that terminal meanwhile. With the program suspended (^Z), or run over `ssh` to a shell without
  OSC 133, another program's notification in that pane (a build's, say) is dropped too.

- **Run commands and other non-daemon panes** never show program status: only a terminal whose
  shell runs under the daemon has one to keep it (see `TODOS.md`).
- **A long-running program can relay someone else's request.** A program that never probed alerts
  once it stays running in the foreground, and that cannot tell a relay (`ssh`, `mosh`, `tmux`,
  which is how Codex on another machine reaches you) from `tail -f` on a raw recording, or a `cat`
  of one inside a nested shell. Those can alert too.
- **A recording with a program's own notification in it alerts briefly.** `cat`ing a raw recording
  that holds both a program's notification and its request, in a terminal you are not looking at,
  raises a "needs you" alert that goes when the shell's prompt comes back. Before #481 the same
  recording showed an ordinary notification.
- **A prompt that appears while you are looking never alerts.** That holds for every program, but
  Workroom trusts a program that never probed (Codex) only 1 to 3 seconds after it starts waiting:
  switch away within that time and you get the ✋ mark and the Dock count, not a banner.
- **One notification, almost always.** On a lagging remote link, a program's own notification can
  be shown, with its sound, before its request arrives. Workroom then withdraws it when the alert
  is raised, but the banner may already have been seen. A program whose own notification comes
  before its first report is not held; Claude Code and Codex both report as they start.
- **A replayed recording can alert.** `cat`ing a raw recording of a session that probed, in a
  terminal you are not looking at, can flash one "needs you" alert: the daemon sees its probe and its
  report in separate reads. The recording's next state takes it back at once.
- **Alerts route to one tab.** With the same session open in two windows, pointing the tab its alert
  went to at another session (Detached sessions › Active tab) leaves the alert opening that tab.
  ⇧⌘M still reaches the window that shows the session.
- **A host in the background can lag.** After a remote host was unreachable, the marks of a workroom
  you have not opened can stay "may be out of date" for up to 30 seconds after it is back. Opening
  the workroom, or a boxd host waking, reconnects at once.
- **A host unreachable since launch:** a request that starts there before Workroom first reaches it
  shows its mark and count, but no alert, since Workroom cannot tell it from one that was waiting
  before the app started.

## Where the code lives

Symbols, not line numbers: grep for the name. Paths under `macapp/` drop the prefix.

| What | Where |
|---|---|
| Answering the probe | `vcs/crates/workroomd/src/terminal/vt.rs` (`PROBE_REPLY`): the shadow terminal answers it |
| Record rules, command results (#473), unprobed programs | `vcs/crates/workroomd/src/terminal/program_status.rs`: `Store` (incl. `promote_unprobed`), `limits` |
| The service: subscribe, `seen`, `clear` | `program_status.rs`: `Hub` publishes, `dispatch` answers |
| Time in state (#762) | `program_status.rs`: `Store::commit_at` stamps `changed_at` |
| Coding agents' hook reports | `program_status/agent.rs` (`apply`, `summary`); `session.hook` in `terminal/api/hook.rs`; `workroom hook` in `commands/hook.rs` |
| Holding and answering permission requests (#770) | `program_status/hold.rs` (`request`, `decision`, `always`, `detail`, `Fingerprint`, rules); `Store::hold`, `end_hold`, `answer`, `release_all`; `session.hold` in `terminal/api/hold.rs`; `answer`/`release` in `program_status.rs`'s `dispatch`; who can answer is `SessionStore::app_can_answer` |
| Past conversations from transcripts (#772) | `program_status/transcripts.rs` (`Roots`, `Request`, `Wanted`, `claude_folder`, `walk`, `list_with`, `Cache`, `Caps`); one scan at a time and the deadline in `transcripts/scanner.rs` (`Scanner`, `SCANNER`); `running` in `transcripts/running.rs` (`annotate`, `parse_claude_session`, `probe_lock_dir`, `codex_arguments`, `match_codex`), the process table from `wr_exec::processes`; `transcripts` in `program_status.rs`'s `dispatch`; profiles from `commands::recorded_agent_profiles`; fixtures in `testdata/agent-transcripts/`; tests in `transcripts/tests.rs` and `tests/transcripts_service.rs` |
| `workroom program-status` | `vcs/crates/workroomd/src/cli/program_status.rs` |
| Wire records, app side | `Packages/DaemonConnection/Sources/DaemonConnection/ProgramStatusWire.swift`; requests in `DaemonClient.swift`; shared fixtures in `testdata/program-status/` |
| Per-host subscriptions, stale clock, reconnect, rollup per session | `WorkroomApp/Core/Terminal/ProgramStatusMonitor.swift` (`ProgramStatusMonitor.shared`, `ProgramStatusRollup`, `seen`); every connected host with Agents on: `watchEveryConnectedHost`, fed by `HostConnectionManager.connectedHosts` |
| Every session with its rollup and identity, pane or not (#760) | `WorkroomApp/Core/CodingAgents/AgentsDirectory.swift` (`AgentsDirectory.shared`, `AgentSession`, `lastFocusedPane`; `start` follows the Labs switch) |
| Opening any session's terminal: last pane, window showing its workroom, current window | `WorkroomApp/Core/CodingAgents/AgentsNavigator.swift` (`AgentsNavigator.plan`, `open(session:)`) |
| Which mark a tab shows | `WorkroomApp/Core/Terminal/TerminalPanes.swift` (`programStatus`, the tab's `indicator`) |
| Rollups onto a window's tabs, seen on focus, run tab states (#522) | `WorkroomApp/Core/Terminal/ProgramStatusBinding.swift` |
| Tooltip and VoiceOver wording | `WorkroomApp/Core/Terminal/ProgramStatusPresentation.swift` |
| The ✋ and ✓ glyphs, the clock | `WorkroomApp/Views/Terminal/ProgramStatusGlyph.swift` (`ProgramStatusGlyph`, `NeedsYouButton`); drawn by `TerminalTabStrip`, `ProjectSidebar`, `WorkroomTabBar`, `SwitcherRailView` |
| Unread dot, and when a mark hides it | `TerminalTabStrip.swift` (`markSaysIt`) |
| Requests, badge count, ⇧⌘M, holding a program's own notification (#481) | `WorkroomApp/Core/Terminal/ProgramStatusAlerts.swift` (`ProgramStatusAlerts.shared`, `goToNextWaiting`, `waitingSessions`) |
| Posting and withdrawing alerts | `WorkroomApp/Core/AppShell/PaneNotifier.swift`: `raiseNeedsYou`, `raiseFinished`, `mergeIntoNeedsYou`, `withdrawNeedsYou`, each host's own (`NotifyingHost`, which `AppStore` forwards); a program's own notification enters at `handleActivity` |
| Notification list and banners | `NotificationCenterStore.swift` (`recordNeedsYou`), `SystemNotifier.swift` |
| Dock badge, menu bar | `DockBadge.swift` (applied from `WindowRegistry`), `MenuBarController.swift`, `WorkroomApp/Views/AppShell/MenuBarNotificationsView.swift` |
| Clear Status | `clearProgramStatus` in `TerminalPanes.swift`; menu items in `TerminalTabStrip` and `ProjectSidebar` |
| Settings | `DefaultsKeys.swift` (`notifyWhenTerminalNeedsMe`, `notifyWhenTurnFinishes`), `WorkroomApp/Views/AppShell/SettingsView.swift` |
| Tests | Rust: `vcs/crates/workroomd/tests/program_status.rs`. App: `ProgramStatusMonitorTests`, `ProgramStatusAlertsTests`, `ProgramStatusConnectionTests`, `ProgramStatusPresentationTests`, `NotificationRoutingTests`, `NotificationStoreTests`, `AgentsNavigatorPlanTests`, `AgentsHostWatchingTests`, `AgentsWaitingSessionsTests`. UI: `ProgramStatusUITests`, `ProgramStatusLiveDaemonUITests`, `AgentsNavigationUITests` |

## Troubleshooting

`workroom program-status` prints what the daemon holds for every session: whether its program is
reporting, its records, whether this daemon keeps terminal state at all, and how many probe replies
it could not deliver. `--json` prints the same with a `schema_version`. Run it on the host the
terminal runs on (on this Mac it is inside the app bundle, `Contents/Resources/workroom`; on a host,
`<daemon dir>/workroom`, a link to the binary, whose file there keeps the old name `workroomd`).

The daemon logs subscribers, dropped replies, evictions and truncations to the log beside its
socket: on this Mac `~/Library/Application Support/<bundle id>/sessions/workroomd.log`, on a remote host
beside the daemon's socket there. The app logs a host going stale and coming back under the `program-status`
category (`log stream --predicate 'category == "program-status"'`).

A mark that never clears on a **remote** host usually means the host has no shell integration
(OSC 133): Workroom pushes it on connect, and without it a request clears only on the next report,
on exit or when its program's process group ends. Clear Status always works while the host is
reachable.
