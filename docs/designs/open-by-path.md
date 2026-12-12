# Opening a file by path (#906)

The wire contract between `workroom open`, the daemon and the app for opening a file tab by path,
and the file service's `stat` that a ⌘-click on a host needs (ADR 0091). A file tab reads and
writes a file opened by path in root mode, with its own folder as the root. Terms are CONTEXT.md's: **Opening a file**, **New file**, **Read-only file tab**.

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

### `file.opened` (event)

Sent to every subscriber whose `types` include it (it joins `name::LIVE`), scoped like a session
event: to the caller's scope, or to every subscriber when the request comes from no session.

```json
{"event": "file.opened", "boot": "…", "revision": 12,
 "request": "<uuid>", "path": "/abs/path", "line": 42, "column": 7, "split": "right",
 "wait": true, "new_file": false, "by": "<caller session id or null>",
 "workroom": "<caller's scope id or null>", "hostname": "<Mac or null>",
 "app": "<app instance id or null>"}
```

`hostname` names the Mac that is to open the tab. Every Mac hears the same event and reaches the same
answer, so exactly one acts. The daemon picks it in this order, taking each step only when an app
listens on that Mac:

1. The caller's showing Mac (`lifecycle::showing_mac` over the caller's clients).
2. Else the hostname of the earliest-attached live pane client, among all sessions in the caller's
   scope, on a Mac where an app listens: the first such Mac attached to the caller's workroom.
3. Else the earliest-subscribed listening app's hostname.

`app` names which app on that Mac acts: of the listening apps with that `hostname`, the first to
subscribe, as its subscription's `app` named it; null when it named none. Two apps on one Mac
(Release and Nightly side by side) both hear the event, and only the one named acts.

### Listening apps

`events.subscribe` takes a new optional `hostname` string, which the app sends, and with it an
optional `app` string: an opaque id for the app instance, which the Mac app sends as its bundle id.
A subscription whose `types` include `file.opened` and that sends `hostname` is a **listening app**.
The daemon keeps them in subscription order, each with its `hostname` and `app`, and drops one when
its subscription ends.

`file.open` with none is `AppNotListening` at once. If the Mac step 1 picks has no listening app (an
older app is attached there), the daemon tries step 2, then step 3.

The reports that count are those of the app the event names. The daemon takes as the answerer the
listening subscription on the connection the report came on; failing that, the first listening app
on the named Mac with the named `app`, then the first on that Mac.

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
- A relative path is joined to this process's folder, its `..` kept. The daemon canonicalizes the
  folder and keeps the name as given, so the event's `path` names a link in a working tree as the
  tree's own file; for a file that exists, `real` canonicalizes the whole path, a link at the leaf
  included (`config/app.yml -> /etc/app.yml` says `/etc/app.yml`), and the app opens a link that
  leads out of its tree there. Either way `..` is resolved on disk as `cat` would (`link/../a` is beside where `link`
  leads), not as the shell's `cd` would. The daemon's path lookups run bounded, like the file
  service's.
- `--timeout` without `--wait`, a bad `--split` or `--timeout`, a missing or second PATH, or a
  position of 0 or too large to count is a usage error, exit 1 (`InternalError`), as every
  command's is. A suffix that isn't digits is part of the path.
- The daemon is the one `WORKROOM_DAEMON` names, else the daemon above. From outside every pane with
  none named, it is this Mac's daemon (`local_socket`), never started. A missing one is
  `DaemonUnreachable` (7).
- Success prints nothing. `--json` prints the success envelope of the `file.open` result: the first
  reply, or with `--wait` the last, which has `saved`.
- `--wait` exits 0 whether saved or not. A timeout exits 8.

## File service version 4: `stat`

The app reads and writes a file opened by path in the file service's ordinary root mode: `root` is
the file's own folder and `path` is its name. `read`, `write` and `resolve` are unchanged, and
`file.open` grants nothing.

Version 4 adds one method, **`stat`**, in root mode:
`{"method": "stat", "root": <absolute folder>, "path": <relative, may be a single name>}` →
`{"kind": "file"|"directory"|"missing", "size": <int|null>, "real": <absolute path|null>}`.

- `real` is where the path resolves, links followed (null when `missing`). A file tab reads within
  its root, so the app opens a ⌘-clicked link that leads out of its working tree by `real`, as a
  file opened by path.

- The path is joined to the root by `read`'s rule: relative, with no `.` or `..` part, never
  absolute.
- Links are followed, at the leaf and on the way, wherever they lead. A link to nothing, or round a
  loop, is `missing`, as is a path through a file. A root that doesn't exist is no error: what is asked for
  in it is `missing`.
- Anything there that is not a folder is a `file` (a FIFO, socket or device too), with its size.
  `size` is null for `directory` and `missing`.
- It runs under the filesystem timeout and counts towards the cap on abandoned operations, as a
  `read`'s open does.

⌘-click on a host uses it to tell a folder from a missing path. A request is answered in the
version it was asked in, as ever: `stat` asked in an older version is `Unsupported` ("stat needs
file service version 4"). The app probes 4 and falls back.

## App

- **Subscription.** The app subscribes `file.opened` (with `hostname` and `app`, its bundle id) on this Mac's daemon from
  launch, not only once a pane mounts, and on each host it watches.
- **Ownership.** A path belongs to the deepest root or workroom whose working tree holds it, on the
  daemon's host. Under `<root>/.git/worktrees/<name>/` it belongs to the workroom whose worktree that
  is (owner decision, 2026-12-12). Elsewhere under `<root>/.git/` it belongs to the root. Any other
  path belongs to the caller's target, or with no caller is `NoTarget` when it's in no known target.
- **Window.** The window showing the caller's pane, if the owner is the caller's target. Else the
  frontmost window showing the owner. Else a new window for the owner (owner decision, 2026-12-12).
- **Focus.** The tab takes keyboard focus only when the caller's pane had it. The app comes to the
  front only for `wait`.
- **Real paths.** On this Mac, ownership weighs where things really are, read off the main actor
  and bounded: the file, and each candidate's folder with links followed (each folder read on its
  own key and remembered a minute, so one on a stalled mount costs one wait, not one per open), so
  a project added through a link still owns its files. A file a working tree holds opens by the
  name the Files tree gives it, a link included, so it shares the tree's buffer. A link that leads
  out of its tree opens by where it leads, since a file tab reads within its root. A file opened by
  path is named by its real path, so one file is one buffer however it was reached. `file.opened`
  carries `path` (its folder's links followed, its name kept) and `real` (where it really is); on a
  host, `stat`'s `real` says the same for a ⌘-click, and the root's own `real` when the root is
  reached through a link (a root that can't be stat'd leaves the file to open by where it leads).
- **A caller gone meanwhile.** A caller whose pane closed while the disk was read is dropped: the
  file opens by the owner rule alone.
- **Never run what a terminal printed.** A ⌘-clicked file that a tab can't show opens in its
  default app only when it resolves (links and aliases followed) to an image, audio, video, PDF or
  font that isn't executable; anything else shows in Finder. The placeholder's Open with Default
  App, a deliberate click, is off only for a file that would run when opened (an executable, an app
  or installer, a script or a location file), and is off while the file is checked. Both checks
  run off the main actor, bounded; one that can't be told in time counts as one that runs.
