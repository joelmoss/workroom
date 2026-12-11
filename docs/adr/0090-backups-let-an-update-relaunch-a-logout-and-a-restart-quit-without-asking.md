# Backups let an update relaunch, a logout and a restart quit without asking

Decided 2026-12-11 (owner). Status: accepted.

Workroom keeps a backup of every dirty buffer on this Mac (#899), written at most every 2 s, and restores it as a dirty buffer on the next launch. Because of that, a quit that the user didn't start at the keyboard no longer stops on the unsaved changes question:

- **An update relaunch, a logout and a restart quit without asking.** Before quitting, Workroom writes every pending backup straight away. After the relaunch, each backed-up buffer comes back dirty in a file tab, ready to save or discard.
- **They skip the other quit questions too.** The **Quit Workroom?** confirmation, on by default, isn't shown, and the question about running dev servers isn't asked: the setting decides, and while it is still Ask the servers keep running, as for an update relaunch.
- **⌘Q and Quit from the menu still ask** Save, Don't Save or Cancel (#898). A user who quits on purpose decides about their edits then, and Don't Save removes the backups.
- **A backup that can't be written makes the quit ask.** If any dirty buffer's latest backup failed (disk full, permissions), that update relaunch, logout or restart asks, as ⌘Q does.

A logout, a restart and a shutdown are recognised by the reason the system's quit Apple event carries (`kAEQuitReason`), and an update relaunch by Sparkle's install callback. A shutdown is treated as a restart is. Any other quit asks, including a script's `quit`, which carries no reason. The power-off notification was not used: it stays set when another app cancels the logout, and a later ⌘Q would then skip the question.

Rejected: asking on every quit (a sheet blocks a logout or restart until the user comes back to it, and an update installed while the user is away never relaunches). Rejected: no quit question at all, as with macOS autosave (a deliberate quit is the moment users expect to decide, and Workroom never writes the file itself, so the edits would sit in backups the user may not know about). Rejected: writing backups only at quit time (a crash or a force quit would lose everything since the last save).
