# Workroom

Workroom is a native macOS app for working on several branches of a git project at once. Each branch gets its own workroom, a git worktree with its own terminals, history and diffs. One Rust binary, `workroom`, is the engine under the app: its commands do every project and workroom operation, and run as the daemon (`workroom serve`) it keeps terminal sessions alive and serves version control and file reads, on this Mac or on a remote host (ADR 0078).

## Naming rules

- **workroom** names the binary, the CLI the app bundles and a host runs; a **command** is `workroom <command>` (`workroom create`, `workroom sessions`). "workroomd" (the Rust daemon's binary before ADR 0078) and "Go CLI" (the CLI before it, retired by #682) survive only as old names: in older code and history, the crate's folder `vcs/crates/workroomd`, and the daemon's file on a host.
- **Daemon** means the Workroom daemon, the `workroom serve` role, and nothing else (renamed from "the agent" by #525, ADR 0057). Claude Code, Codex, Pi and Oh My Pi are **coding agents**; names for them say `CodingAgent` (`CodingAgentRunner`, `TerminalCodingAgentManager`). Bare "agent" names nothing: say daemon or coding agent. The retired Swift `workroom-session` is the **legacy session helper**, never a daemon.
- **Host** is the one word for remote compute. Do not call one a machine, a box, a VM or a base. Provider-facing names (boxd and exe.dev call theirs machines and VMs, Railway calls its sandboxes) and older code keep their words; new names say host.
- **Base** means a base branch only. It no longer names a machine that remote workrooms are derived from.
- Use the terms below in code, issues, tests and docs. A name that is not here either belongs to one of the contexts below or is a gap to add.

## Workroom management

Owns projects, workrooms, setup and teardown, and the labels the sidebar shows. The `workroom` binary's commands are the engine; the app is a client of their `--json` contract.

**Project**:
A git repository registered with Workroom, identified by its canonical path.

**Workroom**:
A branch of a project, `workroom/<name>`, that Workroom creates for one line of work, with its own terminals. On this Mac it is a linked git worktree; on a host it is its own clone.
_Avoid_: Workspace

**Root**:
A project's own checkout, shown in the sidebar beside its workrooms.

**Target**:
A root, a workroom, a terminal group or a standalone terminal, as the thing a window selects and opens terminals in. A create's pane before its workroom has a name is one too (`TargetID`).

**Base branch**:
The branch a new workroom starts from, set per project or for all projects.
_Avoid_: Base (alone)

**Start point**:
The commit a new workroom's branch starts from: the remote's copy of the base branch, or the local branch when the user includes local work.
_Avoid_: start ref, base commit

**Create question**:
A create that stops to ask the user something before anything exists: whether to approve its setup script, or where it starts when the root has local work. Answering continues the same create from its start point; it is not a Try Again, which starts over and reads the base branch afresh.
_Avoid_: retry, restart (for an answered question)

**Setup script**, **Teardown script**:
The project's hooks, `scripts/workroom_setup` and `scripts/workroom_teardown`, run inside a workroom when it is created and before it is deleted, on every kind of workroom: the CLI runs them locally, the app runs them on a remote workroom's host through `workroom run-script`. A failed teardown stops the delete; **Delete Anyway** deletes without it.

**Trusted script**:
A setup or teardown script whose exact contents this Mac has approved, recorded per project. Workroom runs no other script, except a root copy that git ignores, which never arrives by a pull. A changed script needs approving again. Only a person approves one: `workroom trust` run under a coding agent (one of its parent processes is `claude` or `codex`) approves nothing and is `NeedsTheUser`, as are `delete` and `delete-project` (#793).
_Avoid_: allowed script, whitelisted script

**Include file**, **Included files**:
The include file is the root's `.worktreeinclude`, a list of `.gitignore`-style patterns. The included files are the root's gitignored files that match it, such as `.env`, copied into every new workroom, on this Mac or on a host.
_Avoid_: Shared files, synced files

## Version control

Owns repositories, changesets, diffs, history, working status, and the commit and pull request actions. Local reads and reads routed through a host's daemon answer the same questions.

**Repository**:
The git data behind a project or a workroom, wherever it is read from.

**Changeset**:
The files one commit changes, with its message and authors. The working tree's changes are shown as Changes, not as a changeset.

**Diff**:
The patch for one file in a changeset.

**Files tree**:
The inspector's tree of a workroom's working tree, folder by folder. Besides opening files, it creates, renames, duplicates and deletes them, one item at a time. On this Mac a delete moves the item to the Bin; a host has no Bin, so there a delete is permanent and asks first.
_Avoid_: File browser, Files panel (the code's name for its view)

**File tab**:
A content tab showing one file, which the user can edit and save, on this Mac or on a host. Usually a working-tree file; a file opened by path (`workroom open`, ⌘-clicking a path in a terminal) can be any file on the terminal's machine (ADR 0091). Workroom opens supported image files in **image tabs** and other files in file tabs, never in an outside editor. Opening by path and the diff viewer's Edit File open a normal tab, never a preview tab.
_Avoid_: File viewer, file editor, Open in Editor

**Image tab**:
A read-only **tab** showing an image opened from a terminal or the **Files tree**. It shows an image file from this Mac or a **host**, or a snapshot of an **inline image**.

**Inline image**:
An image a terminal program displays inside a **pane**, with or without a file path. An **image tab** keeps the image as it was when opened, even if the program replaces it or it scrolls out of view.

**Buffer**:
The text of one file open in one workroom, shared by every file tab, split and window showing that file. Typing changes the buffer; saving writes it to the file.

**Dirty**:
A buffer whose text differs from what it last loaded or saved. Its file tabs show a dot in place of the file icon.
_Avoid_: Modified, unsaved file (the file on disk is unchanged; the buffer is what differs)

**Backup**:
A copy of a dirty buffer that Workroom keeps on this Mac, so a crash, a force quit, an update relaunch, a logout, a restart or a shutdown doesn't lose it. On the next launch it comes back as a dirty buffer in a file tab. It goes when its buffer is saved, discarded or undone to clean.
_Avoid_: Crash backup, autosave (nothing is written to the file itself)

**Unsaved changes sheet**:
The one sheet that lists every dirty buffer a close, quit or delete would drop, with Save All (never for a delete), Discard and Cancel. One dirty buffer gets the single-file Save, Don't Save or Cancel question instead.
_Avoid_: Dirty files sheet (the file on disk isn't what's dirty)

**Changed on disk**:
A dirty buffer whose file something else changed since the buffer loaded it, such as an agent, a git command or another editor. The user chooses Reload (take the file), Keep Mine (the next save replaces the file) or Compare. A clean buffer never is changed on disk: it reloads.
_Avoid_: Conflict (that is the save refused because the file changed)

**New file** (buffer):
A buffer for a path that doesn't exist yet, opened with `workroom open` into a folder that does (⌘-clicking a missing path opens nothing). It starts empty, its first save creates the file, and closing it without saving creates nothing.

**Deleted on disk**:
A buffer whose file was removed while it was open. The buffer keeps its text, and saving it recreates the file in its folder.

**Read-only file tab**:
A file tab that refuses typing because Workroom won't write the file: no write permission, inside `.git/` (unless it was opened by path with `workroom open`, as `git commit` does with `workroom open --wait` as its editor), not UTF-8, or on a host whose daemon is too old to save. A lock takes the place of the file icon in its title bar.

**Go to File**:
Finding a file by typing part of its path, and opening it in a file tab. It searches the focused target's repository: a workroom's or project's working tree, or, for a standalone terminal, the git repository containing its folder. Files inside ignored folders are never found.
_Avoid_: Quick Open, file picker

**Find in Workroom**:
Searching the text of every file in one repository, the focused target's as with Go to File, on the host that holds its files, and opening a match in a file tab. Ignored files are searched only when asked. Replacing across files comes later (#905). Find on its own means searching within one tab.
_Avoid_: Project search, global search

**History**:
The log of commits on a workroom's branch.
_Avoid_: Navigation history (a different thing, see App shell)

**Working status**:
Whether a workroom's working copy has uncommitted changes, and how many lines they add and remove.

## Terminal

Owns panes, tabs, splits, sessions, surfaces and run commands. The terminal is libghostty, and sessions outlive the panes that show them.

**Tab**:
One terminal, or one diff, file, image or changeset view, opened in a target.

**Terminal name**:
What a terminal is labelled with: the name the user gave it, kept across a quit, or else the title its program sets, or else its program and folder, `<program> <folder>` ("zsh ~/dev/workroom", "claude ~/workrooms/calm-dune"), drawn with the program bright and the folder faded, and joined by a space wherever it is plain text. The program is the terminal's foreground process by its short name; the folder is the shell's live folder, else where it started, in full with the home folder as `~`. This holds for every terminal, in a workroom, a terminal group or standalone, and nothing numbers two alike apart. A terminal that runs a command is named by the command in place of its program and folder: a run tab by the command it was started with, on one line ("npm run dev"), and an Investigate tab by its agent with the failed command faded after it ("claude npm test"); both are cut at their end, and their tooltip shows the whole command. Any terminal can be renamed.

**Standalone terminal**:
A terminal that belongs to no project and no terminal group, with a sidebar row and a workroom tab of its own. It runs on this Mac, starts in the folder the user chose for them, and comes back after a quit like a workroom's terminals. It has no version control of its own, but its inspector follows its shell's folder and the git repository that folder is in. The app calls it just a terminal; say standalone where it must be told apart.
_Avoid_: Loose terminal, free terminal

**Terminal group**:
A set of terminals belonging to no project, with its own starting folder. A window selects and uses one as it does a workroom, but no branch or worktree backs it, so it has no version control, run commands or host of its own. Its inspector follows the focused terminal's folder, and the git repository that folder is in, as a standalone terminal's does. The user makes one by dropping one standalone terminal on another, or asking for a new one; splitting a standalone terminal opens another beside it instead. It is named when it is made. Clearing its name numbers it ("Group 1", the lowest number free then, kept until it is named again; never its terminals' titles, which change), and a numbered one goes when one terminal is left, which becomes standalone again. Named or not, a group goes with its last terminal across every window, but never at a quit. The Quick Terminal's group is never deleted. Deleting one makes its terminals standalone.
_Avoid_: Group (alone), workroom (for a terminal group)

**Split**:
A tree that lays several of a target's tabs, or several workrooms in a window, out side by side or stacked.

**Pane**:
The area on screen that shows one tab.

**Popped-out pane**:
A pane moved into a window of its own (Pop Out, Move to New Window), its tab still held by the workroom window it came from. It keeps its slot there: its tab's place in the strip and its pane in a split. That slot shows a placeholder (the terminal is open in another window, with Go to Window and Pull Back Here), and the pane docks back into the same slot. Closing its tab closes the terminal and its window, and so does its window's own close (ADR 0069).
_Avoid_: Detached pane (in user-facing copy), torn-off pane

**Pane footer**:
The strip along the bottom of a pane about that pane alone: its tab's live state and the coding agent running in it.
_Avoid_: Status bar, terminal footer

**Pane host**:
What a pane asks about where it is shown, and acts through: the workroom window it belongs to (also when the pane is popped out into a window of its own), or the Quick Terminal (`PaneHost`). A pane reaches no further into either than its host offers.

**Session**:
A persistent pseudo-terminal held by the daemon, so a pane's shell outlives the pane, the window and the app.

**Saved layout**:
The tabs, splits and windows a Mac restores on its next launch: `session.json` for this Mac's targets (`SavedLayout.swift`, `SavedLayoutStore`), and the host layout for a remote workroom's (ADR 0044). Not a session: restoring a layout reattaches its panes' sessions, which the daemon kept alive.
_Avoid_: Session (for the saved layout), session snapshot

**Surface**:
The libghostty view that renders a tab's terminal.

**Reattach**:
Reconnecting a pane to a session that is still running and repainting its screen.

**Resume**:
Starting a program again in a pane's new session, as the program last reported it should be, when the pane's session is gone after a reboot, a daemon crash or a host restart: a coding agent carries on its conversation. Any program that reports how to resume itself (OSC 7577, the Program Resume Protocol) resumes; Claude Code reports through a hook Workroom installs, and Codex will once it reports itself. A program that never reported comes back as a new shell, and a run command as a stopped tab.
_Avoid_: Restore (the saved layout's), reattach (a live session's)

**Resume record**:
How a program in a session last said it should be started again, its command and folder, kept for that session until the program exits, clears it or the tab closes; a session that dies keeps it, so its pane can resume.
_Avoid_: Snapshot, resume report (the message a record comes from)

**Run command**:
A command the user sets to run in a workroom, such as `npm start`, started in a tab. It runs where the workroom lives, this Mac or its host, and its tab survives quit like any terminal (ADR 0058). The daemon runs it as a **run session**, under the run supervisor.

**Run terminal**:
The terminal for a root's or workroom's **run command**, even after the command stops. It has keyboard focus when typing goes to that terminal, not merely when its **tab** is selected or its **pane** is visible in a split.

**Program status**:
What the program in a session (Claude Code, say) reports about itself over OSC 7501: working, waiting on the user, finished or failed. The daemon keeps it per session and the app shows it as a mark; not progress (OSC 9;4), which only says a command is busy.

**Command result**:
How the last long shell command in a session ended, passed or failed, as the shell reports it. The daemon keeps it beside program status and the app shows it with the same finished and failed marks; not program status, which the program reports about itself.

## Remote hosts

Owns hosts, their drivers, provisioning, the credential relay and port forwarding. A remote workroom is a workroom whose files, shells and daemon live on a host.

**Host**:
The compute that holds a remote workroom: a VM or container a host driver made for it, on a provider or in a container runtime on this Mac, or an SSH host.
_Avoid_: Machine, box, VM, base

**SSH host**:
A Linux server the user already has and reaches with their own ssh, which can hold several remote workrooms, each in its own folder. Workroom never creates or destroys one.
_Avoid_: Generic host, BYO host, server

**Host driver**:
The adapter for one kind of host that reaches it, and creates and destroys it where Workroom makes it: a local container runtime, boxd, exe.dev, Railway or SSH.

**Host options**:
What a boxd, exe.dev or Railway host is created with: its host image and its size, and on Railway its region. Set for all projects, for one project, or for a single create; the most specific choice wins.
_Avoid_: Machine options, create flags

**Host image**:
What a boxd, exe.dev or Railway host is created from: a container image on exe.dev, a snapshot on boxd, Railway's default image or a checkpoint on Railway.
_Avoid_: Machine image, template, base, snapshot (alone)

**Provisioning**:
Readying a host for one remote workroom: the driver creates it (on an SSH host, makes the workroom's folder instead), and the repository is cloned and checked out.

**Provider credentials**:
The GitHub access a remote provider gives its own hosts (boxd's git integration, exe.dev's GitHub integration), which a host on that provider fetches and pushes with. Workroom gives such a host none. Railway gives its hosts none, so Workroom gives a Railway host the user's `gh` token.

**Credential relay**:
How a local container workroom's git asks this Mac's own `gh` for GitHub credentials, over the app's connection.

**Port forward**:
A loopback port on the host of a container workroom, or of a workroom on an SSH host, made reachable on this Mac for as long as the app is attached: the ports its `devcontainer.json` declares, and any the user adds. A Railway host's ports are forwarded the same way, through Railway's relay. boxd and exe.dev publish ports themselves, so their workrooms have none.

## Daemon connection

Owns the daemon's wire protocol, its transport and its hand-off. The Mac's end of the connection is the app; the far end is the daemon.

**Daemon**:
The `workroom` binary run as `workroom serve`, which holds sessions and serves version control, files, exec and port forwarding over one multiplexed stream, on this Mac or a host.
Users meet it by this name too: the app's copy and the user docs say "Workroom's daemon" or "the daemon".
_Avoid_: Agent, Server (an SSH host and a run command's dev server are both called servers), workroomd (its old name), background helper (its old name in the app's copy and the user docs)

**Service**:
One capability the daemon serves over its stream, such as terminal sessions, version control or file reads.

**Hand-off**:
Replacing a running daemon's program with a newer binary in place, keeping its process and every session.

**Restart**:
The user replacing this Mac's daemon (Workroom ▸ Restart Daemon…, Settings ▸ About, `workroom daemon restart`): a hand-off to a fresh program when the daemon can keep its sessions, and otherwise, once the user agrees, stopping it and starting a new one, whose panes then come back as after a crash, coding agents resuming.
_Avoid_: Hand-off (which never ends a session), relaunch (which is the app's)

**Bin folder**:
The daemon's folder holding one link, `workroom`, to its copy of the binary it runs, re-pointed after every hand-off. It is first on every session's PATH, and its path is `WORKROOM_BIN_DIR` (#695).
_Avoid_: the Bin (which is the Trash)

**The Bin**:
Where a deleted project's files, and a file or folder deleted from the Files tree on this Mac, go: the macOS Trash, from which Finder's Put Back restores them.
_Avoid_: Bin folder (the daemon's folder of binaries)

**Terminal API**:
The daemon's public, versioned service for reading, typing into, waiting on and watching sessions, used by coding agents and the user's scripts from inside a pane. Its commands are `workroom` subcommands (#360, ADR 0078). It's a public contract that only ever adds fields (ADR 0079).
_Avoid_: Agent API

**Live title**:
The title a session's program last set for its terminal (OSC 0 or 2), which changes as the program runs; not the session's label.

**Label**:
A session's name in the terminal API, and the name of its tab in the app on every Mac: one name, so renaming the tab labels the session and a label set through the API renames the tab (#694, ADR 0079). It is the name the user gave the terminal, or one the app gave a tab it shows ("Run"); a terminal that shows its default name has none. A terminal group's name is no session's label.

**Target**:
How a terminal API command names one session: its id, the end of its id, its label or its live title. A target that names more than one session names none.

**Event**:
Something the terminal API's `workroom events` reports as it happens: a session created, ended or moved to another workroom, a change of its coding agent's program status, a run state, a client attaching or detaching, a send typed into it, naming its sender, or a label it was given. Each is numbered by the daemon's boot and its revision, so a script that reconnects goes on from the last one it saw (ADR 0079).
_Avoid_: Notification (the app's own, shown to the user)

**Client** (of a session):
Something attached to a session, which is shown its output and has a size: a pane of the app, the app's own connection, or a `workroom attach` someone ran. `workroom sessions --clients` lists each with its kind, its machine, when it attached, its size, whether it owns the size and its keepalive (ADR 0079). The terminal API's own commands never attach, so they are no session's clients.

**Send**:
Typing into a session through the terminal API (`workroom send`) without attaching to it: text, as a bracketed paste when its program turned that on, then named keys encoded for its keyboard modes. A send is no client: it takes no size and counts as nobody attached. Its **sender** is the session it came from, which its event names (ADR 0079).
_Avoid_: Inject, attach (a send never attaches)

**Prompt** (through the terminal API):
Giving the coding agent in a session a prompt in one step (`workroom prompt`): its text as a bracketed paste, then Enter, typed as a send is. Only into a **coding-agent session**, one whose foreground program is `claude` or `codex`, or whose program status came from the program in its foreground now; and only while that agent can take one, not working, waiting on the user or without its prompt up (ADR 0079).

**Opening a terminal** (through the terminal API):
`workroom new`: a session made as the caller's pane was, in its workroom, that the Mac showing that pane opens as a tab, or a split beside it; every other Mac lists it with the detached sessions. `workroom close` ends one, and the app closes its tab or split; `workroom run-control` restarts or stops a run session's command (ADR 0079).
_Avoid_: Spawn, create (a workroom is created; a terminal is opened)

**Opening a file** (through the terminal API):
`workroom open <path>[:line[:col]]` opens a supported image in an **image tab** or another file in a **file tab** at the requested position. The Mac showing the caller's pane opens the tab or a split beside it, or focuses the file if already shown. The file belongs to the root or workroom whose working tree holds it, and its tab opens where that target is shown; any other file belongs to the caller's target (ADR 0091). A file Workroom can't show opens as a file tab with its placeholder; only ⌘-clicking one on this Mac opens it in the default app instead. A relative path is from the caller's folder. `--wait` returns once no tab shows the file. A position past the file's end goes to its end. Workroom never sets `$EDITOR`; a user may set it to `workroom open --wait`.
_Avoid_: Edit, launch

**Opening a file from another app**:
A file on this Mac that Finder, `open` or another app hands to Workroom, with no pane calling. It opens a normal file tab where the root or workroom whose working tree holds it is shown; any other file belongs to the frontmost window's selected target (ADR 0092). Settings ▸ Editor's **Open text files in Workroom** makes the running build the system's default app for text files; Workroom is otherwise only listed under Open With.
_Avoid_: Default editor, Open in Editor (Workroom opens nothing in an outside editor; this is the other way round)

**Turn** (of a coding agent):
What one prompt sets a coding agent doing: from the `working` it reports, to the first program status after it that isn't `working` (done, blocked, idle or error), or to the agent's stop as Workroom's hooks report it when that stop leaves background work running, whichever comes first. A turn can end with **background work** still running, the shells and subagents the agent left going; when that work wakes the agent, what it does is a turn of its own. `prompt --wait` and `wait --turn` wait for one to end, never taking the status the last turn left for this one's end (ADR 0079).

**Bootstrap**:
Putting the bundled Linux `workroom`, with Ghostty's terminfo and shell integration, on a host that has none or an older one, and handing a running older daemon off to it. It runs on every connect. A provider or container's supervisor starts the daemon; on an SSH host, the app starts it when nothing is listening.

## Coding agents

Owns subscription usage across providers (ADR 0093), failure diagnosis, investigating a failed command, banners, the Agents view, tab and panel, and the hooks Workroom installs in coding agents.

**Coding agent**:
An AI coding tool the user runs in a terminal and the app reads or calls, such as Claude Code, Codex, Pi or Oh My Pi.
_Avoid_: Agent

**Conversation**:
A **coding agent**'s own record of one chat, named by its id. A saved conversation outlives the program that had it, so the same coding agent can carry it on later.
_Avoid_: Session (the daemon's term), thread

**Diagnosis**:
A coding agent's summary of the cause, and a suggested fix command, for a command that just failed.

**Investigate**:
A banner action on a failed command that opens a coding agent in a terminal to look into it.

**Usage provider**:
The service that meters an allowance, such as Claude, ChatGPT or OpenCode Go. The program running
in a pane can use more than one provider.

**Subscription**:
An allowance a usage provider meters separately. Several profiles can draw on the same subscription.

**Usage window**:
The period over which a provider measures usage against a limit. A subscription can have several
windows at once, such as five hours and a week.

**Usage**:
How much of a subscription's allowance has been used in each usage window, regardless of which
coding agent used it.

**Usage reading**:
An account's usage as measured at a particular time. A reading can be stale for one window and
still useful for another. Receiving the same reading again does not make it newer.

**Workroom skill**:
The skill that teaches Claude Code and Codex the terminal API, the text of `workroom help agents`. Settings ▸ AI Agents installs it in each coding agent's skills folder (`$CLAUDE_CONFIG_DIR` or `~/.claude`, and `~/.agents`), on the Mac and each host, only while turned on; a marker Workroom writes in the folder is what makes it Workroom's to update or remove (#697).
_Avoid_: Agent skill

**Coding agent account**:
A provider login in the organisation or workspace whose usage is metered separately. A personal
plan and a work plan can have separate allowances even when they share an email address.
_Avoid_: cswap account, slot (for the account itself)

**Account entry**:
One account as configured in CodexBar. Two entries can represent the same subscription. An entry
can also refer to a different account after a change of login.

**Coding agent profile**:
The default or custom configuration a **coding agent** runs with on a **host**. Several profiles can use the same **coding agent account**, and a profile can change accounts when the user signs in again.
_Avoid_: Config dir, session (the daemon's term)

**Pane association**:
The link between a coding agent profile on a host and the account whose usage belongs in panes
running that profile. Several profiles can share an account. Each profile has at most one active
association, established automatically or by the user.

**Coding agent hooks**:
The plugin for Claude Code and Codex and the extension for Pi and Oh My Pi that the user can install together from Agents in Labs (ADR 0084). They report what the **coding agent** is doing and let Workroom answer requests from Claude Code, Codex and Oh My Pi.
_Avoid_: Hooks (alone), Workroom hooks, project hooks

**Agents view**:
The sidebar's third view, beside Open Tabs and Projects (ADR 0083's switcher; ⌃⌘A): a compact list of every coding agent, grouped by status, whose rows go to their terminals, headed by an Overview row that opens the Agents tab (#754). Shown only while Agents is on in Labs.
_Avoid_: Coding Agents view, agents section, dock

**Agent card**:
What the Agents view shows beside a row the pointer rests on, or the row chosen with the arrow keys: everything the row cuts short, and what matters for its status, such as a held request and its answers, or the screen's last lines. It belongs to the Agents view alone.
_Avoid_: Hover card, tooltip, popover, quick look

**Peek**:
An agent card grown to show the coding agent's screen as it is now, live, without going to its terminal.
_Avoid_: Preview (the Agents panel's), quick look, expanded card

**Agents tab**:
A tab like any other (⇧⌘A, Go ▸ Agents; at most one per window or Quick Terminal panel, standalone when opened, movable anywhere a terminal moves; ADR 0077), listing every coding agent in every window and on every host, grouped by status, where requests can be answered and any terminal opened (#754). Shown only while Agents is on in Labs.
_Avoid_: Coding Agents tab, dashboard, overview (alone)

**Agents panel**:
The floating panel summoned from any app with ⌥⌘A, showing the same coding agents as the Agents tab, keyboard first, with a live preview of the selected one's screen (#754). Its shortcut is registered only while Agents is on in Labs.
_Avoid_: HUD, switcher (the app's window switcher), quick panel

**Held request**:
A coding agent's permission request that Workroom's permission hook is holding until a Workroom app answers it. It is held only while a Workroom app that answers (one with Agents on in Labs) is connected to the session's daemon. Workroom releases it without a decision when the last such app goes, when the terminal answers, or just before the hook's timeout. Focusing the terminal also releases a request from its interactive Codex conversation or a Claude Code MCP event subscription so the program can show its prompt. Requests from nested conversations stay in Workroom. The first answer from any Mac wins (ADR 0084).
_Avoid_: Pending permission, blocked request

## App shell

Owns windows, selection, navigation, inspector layout, notifications and theme. It is the composition root that wires the other contexts together.

**Window**:
One app window, with its own selection and layout. Windows share projects.

**Window footer**:
The strip along the bottom of a window about the whole app, such as every coding agent's usage and notifications; not tied to any pane.

**Grouped tabs**:
The title bar showing one **workroom tab** per target, with each target's own tabs in a strip above its panes. One of the two ways a window shows its tabs; the other is **flat tabs**.
_Avoid_: Project mode, project tabs (the grouping is by target, not project)

**Flat tabs**:
The title bar showing every tab open in the window in one row, whichever target each belongs to, with no strip above any target's panes. Each target's tabs stand together after its name, which folds them away and shows them again; only a **standalone terminal**, with any file opened beside it, and a workroom still being created have none.
_Avoid_: Ungrouped tabs, unified tab bar, non-project mode

**Workroom tab**:
With **grouped tabs**, a chip in a window's title bar for one target that has terminals open in that window; choosing it selects that target. **Flat tabs** have none.
_Avoid_: Tab (alone), chip

**Open Tabs view**:
The sidebar's list of the targets with tabs in this window, in the order of their **workroom tabs**, each unfolding to its tabs. Grouped by None it is every tab in one list, which with **flat tabs** is the title bar's own order. It shows exactly what the title bar and the tab strip show, so a standalone terminal or terminal group is in it only while it has tabs. The sidebar's switcher shows it or the Projects view, one at a time, and each window keeps which (ADR 0083).
_Avoid_: Open view or Open alone (reads as a verb), Open section (before ADR 0083), Terminals section (retired). Code keeps `open` and `OpenTabs` in its names.

**Projects view**:
The sidebar's tree of every project, its root and workrooms and their terminals: the other view the sidebar's switcher shows.
_Avoid_: Projects section (before ADR 0083)

**Selection**:
The target a window's sidebar has chosen.

**Navigation history**:
A window's back and forward trail through targets, tabs and what each tab showed.
_Avoid_: History (alone)

**Inspector**:
The right-hand column of Details, Changes, History, Pull Request and Files sections, under a header naming what it is about: the selected workroom or project, or, for a standalone terminal or terminal group, the folder its focused terminal is in and the git repository containing it. That folder is the shell's live one, else where it started, and the inspector follows it as the shell moves; outside a repository the version-control sections say "Not a git repository". Each window's inspector follows only that window's selection, and the Quick Terminal never changes it.

**Notification**:
A badge or desktop banner raised when a program in a terminal asks for attention with an OSC notification sequence. The app keeps one list of them for all windows.
_Avoid_: Alert (for an entry in that list)

**Quick Terminal**:
The built-in terminal group, which can't be deleted, that a global shortcut also slides in from any app as a panel of its own. Its terminals are ordinary ones: they survive a quit and move in and out like any other.

**Shortcut**:
The keys bound to one of Workroom's own actions. The user can record another, reset it to its default, or unset it so the action has no keys and terminals get them back. Standard items macOS supplies (Quit, Hide, Settings…, Copy, Paste) are not shortcuts in this sense.
_Avoid_: Hotkey, keybinding

**Global shortcut**:
A shortcut that works from any app, not only while Workroom is in front. There are two: Show/Hide Workroom and the Quick Terminal's, and a third, the Agents panel's, while Agents is on in Labs.

**Shortcut conflict**:
Two shortcuts bound to the same keys. Keeping the new one unsets the other.

**Labs**:
The Settings pane of experimental features, each off by default with its own switch. While a feature's switch is off, nothing of it appears in the app and nothing it would install is installed; turning it off undoes what it installed. Agents (#754) is the first.
_Avoid_: Beta, experiments, feature flags (for the pane)

**Appearance**:
Whether Workroom is light or dark: System (follow macOS), Light or Dark.
_Avoid_: Theme preference, colour scheme, mode (alone)

**Theme**:
A colour scheme for the terminals and the interface, either bundled or one of the user's own. Every theme is either light or dark, judged by its background.
_Avoid_: Colour scheme, palette, variant

**Light theme**:
The theme Workroom uses while its appearance is light. It is chosen apart from the dark theme.

**Dark theme**:
The theme Workroom uses while its appearance is dark. It is chosen apart from the light theme.

**Theme family**:
A bundled preset pairing one light theme with one dark theme, such as Catppuccin (Latte and Mocha). Choosing it sets both, and either can then be changed on its own. The user's own themes never form a family.
_Avoid_: Theme (alone, for a family), pair, theme set

## Site

The public website at workroom.computer, which explains Workroom, gets it downloaded and teaches it.

**Site**:
The whole public website at workroom.computer: the landing page, the docs and the download link. It presents Workroom as a product of its own.
_Avoid_: Website (for one part of it), Codaset page

**Landing page**:
The site's home page, `/`, which explains Workroom to someone deciding whether to download it.
_Avoid_: Homepage (for the docs home), marketing site

**Docs**:
The user documentation under `/docs`, for people who use Workroom. Contributor documentation is not part of the docs.
_Avoid_: Help, manual, docs site (for the whole site)
