# A file opened by path can be any file on the terminal's machine

Decided 2026-12-12 (owner). Status: accepted.

A file tab shows a working-tree file when it's opened from Files, Changes or Go to File. When it's opened by path, with `workroom open` or by ⌘-clicking a path in a terminal (#906), it can be any file that the terminal's machine can read, on this Mac or on a host:

- **The host's file service reads and writes outside the workroom root for an open by path.** Until now it refused any path outside the root. A path outside the root is only accepted when the open came from a terminal on that host, or from the app acting on a ⌘-click in one. The caller is already a shell on that machine running as that user, so the daemon gives no access the shell didn't already have. Files and Go to File stay inside the working tree.
- **An explicit open lifts the `.git/` lock.** A file inside `.git/` opened from Files is a read-only file tab. The same file opened with `workroom open` can be edited. A user who sets `$EDITOR` to `workroom open --wait` gets `git commit`'s `COMMIT_EDITMSG` that way. On this Mac that file isn't in the workroom at all: it's under the root's `.git/worktrees/<name>/`. The permission, encoding and old-daemon locks still apply.
- **The buffer belongs to the target whose working tree holds the path**, root or workroom, and its file tab opens where that target is shown. This keeps one buffer per file even when a workroom opens another workroom's file. A path inside no known target belongs to the caller's target: its workroom, standalone terminal or terminal group.

Rejected: keeping file tabs inside the working tree. `$EDITOR` and ⌘-clicking compiler output that names a system header or a file in `/tmp` would then need an outside editor, which ADR 0086 removed. Rejected: keeping the `.git/` lock and making only git's own message files editable. It's a list of names to maintain as git adds them, and it still wouldn't reach a worktree's git folder outside the workroom. Rejected: giving the caller's workroom a buffer of another workroom's file. The same file would have two buffers, and their dirty and changed-on-disk states would drift apart.
