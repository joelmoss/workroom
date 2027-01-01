---
title: Terminals and tabs
description: Open, name, reorder and close terminals and tabs, find and copy text, and see when something else types into a terminal.
---

This page covers a workroom's terminals and the tabs that hold them. For what tabs, panes and sessions are, see [Terminals that keep running](../learn/terminals-that-keep-running.md).

## Terminals

[libghostty](https://ghostty.org), the engine behind the Ghostty terminal, draws Workroom's terminals. A workroom's terminals start in its folder.

| To do this | Use |
| --- | --- |
| Open a new terminal | <kbd>⌘T</kbd>, or the new-terminal button in the tab strip |
| Open a terminal with no project | <kbd>⌥⌘T</kbd> (**File ▸ New Standalone Terminal**) |
| Rename a terminal | Right-click its tab or its row in the sidebar and choose **Rename…** |
| Focus tab 1 to 9, left to right | <kbd>⌘1</kbd> to <kbd>⌘9</kbd> |
| Next or previous terminal tab | <kbd>⌥⌘→</kbd> and <kbd>⌥⌘←</kbd> |
| Flip to the pane you used last | <kbd>⌃Tab</kbd> (**Go ▸ Last-Used Pane**) |
| Close the tab | <kbd>⌘W</kbd> (**File ▸ Close Tab**), or hover over the tab and click its **✕** <!-- stable --> |
| Scroll to the top or bottom | <kbd>⌘↑</kbd> and <kbd>⌘↓</kbd> |

## Tabs

A workroom can hold as many terminals as you like. Drag a tab along the tab strip to reorder it.

While a well-known program runs, such as Claude Code, Codex, git, gh, Docker, Vim or npm, its tab shows its logo. A tab also shows its program's [status](../learn/know-what-needs-you.md#program-status).

Nightly only. Tabs also show logos for OpenCode, Pi, Oh My Pi (`omp`), Gemini CLI, Amp, Aider, Cursor CLI, GitHub Copilot CLI, Qwen Code, Droid, Crush, Auggie and Kiro CLI. A coding agent that runs under Node or Python, such as Gemini CLI or Aider, shows its own logo.

Right-click a tab for **Split Right**, **Split Left**, **Split Down**, **Split Up**, **Move to New Window** and **Close**. Right-click inside the terminal for **Paste**, **New Terminal** and the same split, window and close commands. See [Splits and windows](splits-and-windows.md) for both.

<!-- stable -->
### Terminals in the sidebar

A workroom or a project's root with two or more terminals can list them under its row. Click the row to open it and show them, and click it again to fold them away. You can also hover over the row and click the arrow that replaces its icon, or right-click and choose **Expand** or **Collapse**. VoiceOver offers both as actions.

While its terminals are listed, the row shows no marks or controls of its own, because each terminal's row shows its own.

### Every tab in one row {nightly}

A new install of Workroom shows every tab open in the window in one row in the title bar, whichever workroom it belongs to. An app you already had keeps a tab for each workroom there, with the workroom's own tabs below. Switch with **Settings ▸ Appearance ▸ Group tabs by workroom**: **Never** is one row, and **In the title bar** is a tab for each workroom. Every window follows at once. Each window remembers its one-row order while you use the other.

In one row, each tab has its program's icon and two lines: its project and workroom, such as **codaset / fix-login**, above its own title. A project root's tab names its project, a [terminal group](standalone-terminals.md#terminal-groups)'s names the group, and a standalone terminal's has only its title. The second line ends with the tab's marks: its program's status, a file's unsaved changes, or a terminal in a window of its own.

- **Order.** Drag a tab anywhere in the row, between another workroom's tabs too. Only its place changes: it stays in its own workroom or group, and dropping one tab on another never groups them. Each window keeps its order after a quit.
- **New tabs.** A new terminal opens after the last of its workroom's tabs, as the sidebar lists them, and a workroom's first at the end of the row. A split's new pane, or a file you open from a terminal, opens beside that terminal.
- **The sidebar.** Moving a tab also reorders the sidebar's **Open Tabs** view, where a workroom's terminals stay together. Reordering the sidebar leaves the title bar as it is, unless the sidebar is grouped by **None**, which lists the tabs in the title bar's order.
- **Move to another workroom.** Use **Move to…** or the sidebar. See [Move a terminal in one row](standalone-terminals.md#move-a-terminal-in-one-row).
- **Split.** Drag a tab into the panes to split them, or out of the window to give it a window of its own. See [Splits with every tab in one row](splits-and-windows.md#splits-with-every-tab-in-one-row).
- **Shortcuts.** <kbd>⌘1</kbd> to <kbd>⌘9</kbd>, <kbd>⌥⌘→</kbd>, <kbd>⌥⌘←</kbd> and <kbd>⌃Tab</kbd> go through every tab in the window. <kbd>⌥⌘1</kbd> to <kbd>⌥⌘9</kbd> go to a workroom, counted in the order the sidebar lists workrooms when grouped by **Workroom**.
- **Closing a tab** takes you to the tab you used last in the window. If the closed tab was in a split, you stay in the split. If it was a standalone terminal side by side with something else, you go to what is beside it.
- **Close Others** and **Close All** close only the tab's own workroom's tabs, and name it, such as **Close Others in codaset / fix-login**. A submenu with the workroom's name has its own actions, such as **Run** and **Delete Workroom…**.
- **Width.** Every tab is the same width. They narrow together until the row scrolls. As you close tabs with their ✕, the next ✕ comes under the pointer, and the tabs widen once you move off the row. A hand at an end of the row marks a terminal out of view that needs you. Click it to go there.

The Quick Terminal keeps a row of tabs of its own.

### Title bar buttons {nightly}

Three buttons stay at the far right of the title bar, whichever way it shows tabs:

- **+** opens a new terminal in the workroom, group or project you're in. Where that can't take one, such as a workroom still being set up, it opens a standalone terminal.
- The cube with an arrow opens a workroom, as <kbd>⌘O</kbd> does.
- The cube with a plus makes a new workroom, as <kbd>⌘N</kbd> does.

### Terminal names

A terminal shows the first of these it has:

1. The name you gave it.
2. The title its program sets.
3. The program running in it and the folder it is in, such as **zsh ~/dev/workroom**.

The third kind follows the terminal as you `cd` and as programs start and end. Terminals in the same folder share a name. When a tab or row is too narrow, the folder is cut in the middle, so the program and the end of the folder stay in view. Hover over a pane's title bar to read a long name in full.

In Nightly, turn off **Settings ▸ Appearance ▸ Show current working directory on tabs** to leave the folder off tabs.

#### Rename a terminal

Right-click a terminal's tab or its row in the sidebar and choose **Rename…**. A row's name is edited in place: press <kbd>Return</kbd> or click away to keep it, or <kbd>Esc</kbd> to leave it as it was. From a tab, a sheet asks for it. The name comes back after a quit. Leave it empty to show the terminal's own name again.

The name is also the terminal's [label](../learn/coding-agents.md#label), so every Mac showing the terminal shows it, and scripts and coding agents can use it. A label a script sets, with [`workroom new --title`](../cli/workroom-new.md) or the terminal API's `session.label`, shows on the tab.

<!-- stable -->
### Close terminals

Closing a terminal ends its shell and anything running in it. Workroom asks first when a process is still running. Turn that off with **Settings ▸ Terminal ▸ Confirm before closing a terminal**, **File ▸ Confirm Before Closing a Terminal**, or **Don't ask me again** in the prompt.

**File ▸ Close Other Tabs** and **File ▸ Close All Tabs** close several at once.

## Find text

Press <kbd>⌘F</kbd> to search the focused terminal's scrollback, or a file you have open in a pane. <kbd>⌘G</kbd> goes to the next match and <kbd>⇧⌘G</kbd> to the previous one. Press <kbd>Esc</kbd> to close the find bar.

## Copy and paste

With **Copy on select** on, as it is by default, anything you select in a terminal is copied to the clipboard straight away. Switch it in **Settings ▸ Terminal ▸ Copy on select** or **Edit ▸ Copy on Select**.

## When something else types into a terminal

A coding agent or a script can type into a terminal with [`workroom send`](../cli/workroom-send.md). The terminal then shows who is typing in a small marker at the top, such as **Claude · tab 2**: the program's logo, its name and the tab it is typing from, with the workroom's name when that is another workroom. For a script run outside any Workroom terminal it reads **Outside Workroom**.

The marker fades out 3 seconds after the last keystroke. When several are typing at once, it names the first and counts the others (**Claude · tab 2 +1**). Hover over it to read them all. It never takes a click or the keyboard from the terminal, and it can't be turned off.

## Shell integration

Workroom turns on Ghostty's [shell integration](../learn/know-what-needs-you.md#shell-integration) for zsh, bash, fish, elvish and Nushell. Failed-command diagnosis, the tab title reset after a command and working-directory tracking depend on it, and so does the [command result mark](notifications.md#command-results).

macOS's own `/bin/bash` doesn't support it. See [Terminals have no shell integration under bash](../help/troubleshooting.md#terminals-have-no-shell-integration-under-bash).

<!-- stable -->
## On pages of their own

<!-- anchor: terminals-with-no-project -->
<!-- anchor: terminal-groups -->
<!-- anchor: move-a-terminal -->

[Standalone terminals and groups](standalone-terminals.md) covers terminals with no project, and moving a terminal somewhere else.

<!-- anchor: quick-terminal -->

[Quick Terminal](quick-terminal.md) covers the shell that slides in over any app.

<!-- anchor: run-a-command -->
<!-- anchor: stop-from-the-sidebar -->
<!-- anchor: run-from-a-context-menu -->
<!-- anchor: quitting-with-a-run-going -->
<!-- anchor: idle-stopped-runs -->
<!-- anchor: run-on-a-remote-workroom -->

[Run command](run-command.md) covers starting, stopping and restarting a project's dev server.

<!-- anchor: terminals-that-outlive-their-tabs -->
<!-- anchor: images -->
<!-- anchor: restoring-hidden-terminals -->
<!-- anchor: programs-that-resume-after-a-restart -->
<!-- anchor: who-is-attached-to-a-terminal -->
<!-- anchor: detached-sessions -->
<!-- anchor: in-a-remote-workroom -->
<!-- anchor: stop-all-detached-terminals -->

[Sessions](sessions.md) covers what comes back after a quit or a restart, and terminals running with no tab.

<!-- anchor: open-file-paths-in-your-editor -->
<!-- anchor: view-an-image -->
<!-- anchor: open-file-paths-in-a-file-tab -->
<!-- anchor: open-a-file-from-the-command-line -->
<!-- anchor: open-a-terminal-from-another-app -->
<!-- anchor: open-text-files-from-finder -->

[Files and other apps](files-and-other-apps.md) covers opening files and images from a terminal, and opening Workroom from Finder and other apps.
