# Opening a file by path (#906)

The wire contract between `workroom open`, the daemon and the app for opening a file tab by path, and
the file service's by-path mode that lets a file tab read and write any file on the terminal's
machine (ADR 0091). Terms are CONTEXT.md's: **Opening a file**, **New file**, **Read-only file tab**.

## Terminal API (revision 4)

Revision 4 adds `file.open`, `file.report` and the `file.opened` event. All additive (ADR 0079).

### `file.open` (CLI and scripts → daemon)

Params:

| field | type | |
| --- | --- | --- |
| `path` | string, required | An absolute path on the daemon's machine. The CLI resolves a relative one against its folder before sending. |
| `line` | integer ≥ 1 | The line to put the caret on. |
| `column` | integer ≥ 1 | Its column; only with `line`. |
| `split` | `"right"` \| `"down"` | Open the file tab as a split beside the caller's pane. |
| `wait` | boolean, default false | Answer again once no file tab shows the file. |
| `timeout_ms` | integer ≥ 0 | With `wait` only: `WaitTimeout` once this long has passed. |

The daemon checks the path first:

- A NUL, or a path that isn't absolute: `InvalidRequest`.
- A folder: `InvalidRequest` ("is a folder").
- Missing, in a folder that exists: opened as a **new file** (`new_file: true`).
- Missing, in a folder that doesn't exist: `NotFound`.

It answers `AppNotListening` at once when no app listens (below). Otherwise it publishes `file.opened`
and waits for the app's `file.report`:

- No report within 15 s: `AppNotListening` ("no app answered").
- `failed`: that report's error kind (`NoTarget`, `NotFound` or `InternalError`) and message.
- `opened` or `focused`: the first reply,
  `{"request", "path", "line", "column", "workroom", "tab": "opened"|"focused", "new_file", "caller"}`,
  where `line` and `column` are those asked (null when not), and `workroom` is the scope id of the
  target the app opened it in (null for none). Without `wait` that reply is the last (`more: false`).
- With `wait`, that reply says `more: true`, and a second, last reply follows when the app reports
  `closed`: the same fields plus `"saved": true|false`.
- With `wait`, a wait the timeout ends answers `WaitTimeout`. One whose app stops listening first,
  meaning the subscription that answered ends or its connection drops (checked every 200 ms), answers
  `AppNotListening` ("the app stopped listening before the file tab closed").

`file.open` is answered from a thread of its own, as `session.hold` is. Its connection closing drops
the request. Pending requests aren't carried across a hand-off. The CLI treats a hang-up before the
first reply as `DaemonUnreachable`, and never sends the request again, since that would open the
file twice. A hang-up after the first reply of a wait is `WaitInterrupted` (3), as for `workroom wait`.

**Grant.** A `file.open` whose path the daemon accepted grants the file service by-path access to
that path (below) for the daemon's life. That covers the path itself and, for a new file, the file
created there.

### `file.opened` (event)

Sent to every subscriber whose `types` include it (it joins `name::LIVE`), scoped like a session
event: to the caller's scope, or to every subscriber when the request comes from no session.

```json
{"event": "file.opened", "boot": "…", "revision": 12,
 "request": "<uuid>", "path": "/abs/path", "line": 42, "column": 7, "split": "right",
 "wait": true, "new_file": false, "by": "<caller session id or null>",
 "workroom": "<caller's scope id or null>", "hostname": "<Mac or null>"}
```

`hostname` names the Mac that is to open the tab. Every Mac hears the same event and reaches the same
answer, so exactly one acts. The daemon picks it in this order:

1. The caller's showing Mac (`lifecycle::showing_mac` over the caller's clients).
2. Else the hostname of the earliest-attached live pane client among all sessions in the caller's
   scope: the first Mac attached to the caller's workroom.
3. Else the earliest-subscribed listening app's hostname.

A Mac acts when `hostname` is its own.

### Listening apps

`events.subscribe` takes a new optional `hostname` string, which the app sends. A subscription whose
`types` include `file.opened` and that sends `hostname` is a **listening app**. The daemon keeps them
in subscription order and drops one when its subscription ends.

`file.open` with none is `AppNotListening` at once. If the Mac picked by steps 1 and 2 has no
listening app (an older app is attached there), the daemon falls back to step 3.

### `file.report` (app → daemon; for the app, unstable)

Params:
`{"request": "<uuid>", "state": "opened"|"focused"|"closed"|"failed", "workroom": string|null, "saved": bool, "error": {"kind", "message"}}`.

- `workroom` goes with `opened` and `focused`.
- `saved` goes with `closed`.
- `error` goes with `failed`; its `kind` is one of `NoTarget`, `NotFound` or `InternalError`.

The result is `{}`. A request the daemon doesn't hold (answered already, timed out or dropped) is
`TargetNotFound`, which the app ignores. The first of `opened`, `focused` or `failed` answers the
request, and a later one is ignored. `closed` before any of them is taken as `opened` followed by
`closed`.

## Error kinds (registry, ADR 0013)

| kind | exit | meaning |
| --- | --- | --- |
| `AppNotListening` | 7 | No Workroom app listens to the daemon for file opens, or the one that answered stopped listening during `--wait`. |
| `NoTarget` | 3 | Opened from outside any Workroom terminal, and the path is in no root or workroom the app knows. |
| `NotFound` | 3 | The path's folder doesn't exist. |

## `workroom open`

`workroom open <path>[:line[:col]] [--split right|down] [--wait] [--timeout <secs>] [--json]`

- `path:line[:col]`: the literal path is tried first. Only when it doesn't exist and has a trailing
  `:N` or `:N:M` is that suffix taken as the position. `~` is the shell's.
- A relative path is resolved against this process's folder, lexically. The daemon canonicalizes the
  folder.
- `--timeout` without `--wait`, a bad `--split` or a zero or garbage position is a usage error (2).
- The daemon is the one `WORKROOM_DAEMON` names, else the daemon above. From outside every pane with
  none named, it is this Mac's daemon (`local_socket`), never started. A missing one is
  `DaemonUnreachable` (7).
- Success prints nothing. `--json` prints the success envelope of the `file.open` result: the first
  reply, or with `--wait` the last, which has `saved`.
- `--wait` exits 0 whether saved or not. A timeout exits 8.

## File service version 4: by path

Every method that takes `root` + `path` (`read`, `write`, `resolve`) also takes a **by-path** form:
no `root`, `path` absolute, plus `by_path: true` and an optional `session` (a session id of this
daemon).

Access is allowed only when one of these holds:

- `session` names a live session of this daemon: the app acting on a ⌘-click in that terminal.
- The path, after canonicalizing its folder, was granted by a `file.open`.

Otherwise the request is `Refused` ("not opened by path").

In by-path mode:

- **`read`** follows links wherever they lead. It keeps the descriptor checks, the timeouts and the
  8 MiB cap. `.git` never makes it unwritable. Only permission and folder permission do (`unwritable`:
  `file`, `folder`, never `git` or `outside`).
- **`write`** keeps the hash guard and `expect_absent`. It writes atomically in the file's real
  folder, with no root containment and no `.git` refusal.
- **`stat`** (new, by-path only) returns `{"kind": "file"|"directory"|"missing", "size"}`. ⌘-click on
  a host uses it to tell a folder from a missing path.

A request is answered in the version it was asked in, as ever. By-path fields need version 4. The
app probes 4 and falls back.

## App

- **Subscription.** The app subscribes `file.opened` (with `hostname`) on this Mac's daemon from
  launch, not only once a pane mounts, and on each host it watches.
- **Ownership.** A path belongs to the deepest root or workroom whose working tree holds it, on the
  daemon's host. Under `<root>/.git/worktrees/<name>/` it belongs to the workroom whose worktree that
  is (owner decision, 2026-12-12). Elsewhere under `<root>/.git/` it belongs to the root. Any other
  path belongs to the caller's target, or with no caller is `NoTarget` when it's in no known target.
- **Window.** The window showing the caller's pane, if the owner is the caller's target. Else the
  frontmost window showing the owner. Else a new window for the owner (owner decision, 2026-12-12).
- **Focus.** The tab takes keyboard focus only when the caller's pane had it. The app comes to the
  front only for `wait`.
