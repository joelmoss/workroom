---
title: Notifications
description: Find out which terminal needs you, from the bell, the menu bar, desktop banners and the marks on tabs.
---

Workroom tells you when a terminal you are not looking at has something for you, so you can keep several coding agents and long commands going at once. This page covers the bell, the menu bar item, desktop banners and the marks that show a terminal is waiting on you.

## The bell

The bell sits at the right of the footer along the bottom of the window. A number on it counts your unread notifications. It also counts requests a terminal is waiting on you for, as the Dock badge does. The footer stays in place when you switch workrooms or hide the sidebars.

Workroom keeps one list of notifications for all your windows and the Quick Terminal. Every window's bell shows the whole list and the same number as the Dock badge and the menu bar.

Click the bell to open the list. Each entry shows the notification's title and text, the workroom it came from and how long ago. A repeat from the same terminal is counted as `×N`. Click an entry to go straight to that terminal. That is whichever window has it, and if the terminal has closed, its workroom opens in the window in front. Right-click an entry for **Delete Notification**, or click **Clear All** at the bottom of the list.

A notification a program sends itself, such as Claude Code's or a build's, is titled with the terminal it came from, such as "claude in fix-auth". A terminal in a workroom or project is named by your name for it, or else its program, and then the workroom or project; its project shows under the title. A terminal in no project, such as the Quick Terminal's, keeps its folder, since that is the only clue to where it is: "zsh ~/scratch", with a deep folder cut to its last two folders, such as "zsh …/macapp/WorkroomApp", and a group's name after it. Its text is the program's, led by the program's name when the text doesn't already name it, such as "Codex: Approval requested". Each terminal keeps only its newest one, so a program that notifies after every turn leaves one entry, not one per turn.

<kbd>⌘</kbd>-click the bell, or press <kbd>⇧⌘N</kbd> (**Go ▸ Next Notification**), to jump to the oldest pending one. Opening it dismisses it, so pressing the key again walks through the backlog from oldest to newest. The bell is off when there are none.

When a terminal in the background posts a notification, its tab and its project in the sidebar show an unread dot. If Workroom is the app in front, a toast pops up. The toast shows in the window in front, whichever window the terminal is in. If Workroom is not in front, you get a desktop banner. Click the toast or the banner to jump to the terminal.

The history keeps the newest 500 entries. Dismissing a notification or clearing the history updates the counts on its terminal and project too. Moving a workroom to another window takes its notifications with it. Closing a window removes the notifications its terminals raised, and their banners.

Rapid foreground notifications share a chime. Bursts of terminal bells are limited
across panes too. Every notification still appears in the history.

## The menu bar

Workroom can show its logo in the macOS menu bar. The logo turns yellow while any of your windows has an unread notification or a request waiting. Turn it on or off with **Settings ▸ Notifications ▸ Show notifications in the menu bar**.
To see how many are pending, turn on **Settings ▸ Notifications ▸ Show unread count in the menu bar**. The count then sits beside the logo, across all your windows.
Click it to open the list. It is the same list every window's bell shows. When there is nothing pending, a click brings Workroom to the front instead. Click an entry to open its terminal.

## When a terminal needs you

A program in a terminal can tell Workroom what it is doing: working, waiting on you, finished, or failed. Claude Code 2.1.295 and later, Codex 0.163 and later, Pi and Oh My Pi report their status without extra hooks. Workroom shows it as a mark, and alerts you once when a program starts waiting on you in a terminal you are not looking at.

### The marks

| Mark | Meaning |
| --- | --- |
| A raised hand | The program is waiting on you: a permission, a question or a sign-in |
| A red line under the tab, a red exclamation mark in the sidebar row | The program failed |
| A moving line under the tab, a busy mark in the sidebar row | The program is working | <!-- stable -->
| A check mark | The program finished its turn |

The marks show on the terminal's tab and its row in the sidebar. The hand also shows on a workroom's row, on a collapsed project, and on the switcher. It shows no count; hover it to read how many terminals are waiting. Only one mark shows in each place. The order is waiting, then failed, then working, then finished.

The sidebar's busy mark is three dots that light up in turn. A row whose terminals are listed under it shows no marks of its own, as each terminal's row shows its own. A standalone terminal's row shows the check mark too.

Hover a mark to read what the program said. A finished or failed mark clears when you move focus into that terminal.

A terminal with no mark is not reporting. A program that doesn't report its status can still be waiting for you.

### Go to the terminal that needs you

Click the hand on a workroom row or on a collapsed project to go to the terminal that has waited longest. While every waiting terminal is on a host Workroom has lost its link to, there is nothing to answer, so the row shows the disconnected mark instead (see [Remote hosts](#remote-hosts)). The switcher shows the hand too, as a mark only. Or press <kbd>⇧⌘M</kbd> (**Go ▸ Go to Terminal That Needs You**), which looks across every window. Press it again to step through the others.

### The alert

When a program starts waiting on you and you are not looking at its terminal, Workroom posts a notification such as "claude in fix-auth needs you", the terminal named as a program's own notification names it. It also counts the request on the Dock badge and turns the menu bar logo yellow. The count drops when you answer the request, on this Mac or another, or when the program ends. Reading the notification does not lower it.

In the menu bar list, requests appear under **Waiting for you** and everything else under **Unread notifications**.

With **Agents** on in [Settings ▸ Labs](settings.md#labs) and Workroom's hooks installed, the banner for a coding agent's permission request offers **Allow** and **Deny**, and one for a question offers its options when it has three or fewer. They answer the request the banner showed without bringing Workroom forward. See [Answer a coding agent's request](agents-view.md#answer-a-coding-agents-request).

One request makes one notification. Workroom folds the program's own notification for the same request into its alert, so you do not get two. Claude Code posts its own about 6 seconds after it starts waiting, and if you answer inside that time it never alerts.

Codex does not ask Workroom whether it supports status. Workroom trusts it once it has stayed running in the foreground for about a second after it started waiting, so its alert comes 1 to 3 seconds in. If you switch away before then, you get the hand and the Dock count but no banner.

### A finished turn

When a program finishes its turn in a terminal you are not looking at, Workroom posts an ordinary notification, such as "claude in fix-auth finished". It alerts once per turn, and the terminal's next finish replaces it. A session that runs turns on its own leaves one entry, not one per turn. A finish you watched happen leaves only the check mark.

With **Agents** on in [Settings ▸ Labs](settings.md#labs) and Workroom's hooks installed, a Claude Code turn that leaves work running in the background, such as a command it ran in the background or a background subagent, shows the check mark as soon as the turn ends. Hover it to see what the turn left running, for example "The turn finished with 1 background task still running: Watch PR 847's checks". When a background subagent is still running, that turn posts no notification, since the subagent wakes Claude Code when it finishes and Claude Code goes on by itself. The terminal then shows working again, and only the turn that ends with no subagent left notifies you. So a turn that runs three subagents in parallel notifies you once, when they are all done, not once for each. A turn that leaves only background commands running, such as a dev server, notifies you as usual, since such a command may never finish. A background subagent that needs your permission still notifies you at once, as any request does. Claude Code 2.1.336 says when a background subagent is waiting for permission, but some older versions don't, and then nothing shows until you open its background agents. Without the hooks, Claude Code reports that it is still working until the background work finishes and the turn it starts ends.

### Turn the alerts off

- **Settings ▸ Notifications ▸ Notify when a terminal needs me** turns off the alerts and the Dock count. The marks stay, and requests still show in the menu bar list. A program's own notifications still arrive as before.
- **Settings ▸ Notifications ▸ Notify when a terminal finishes** turns off the finished-turn alerts. The terminal's check mark still shows. The program's own notification after its turn, such as Claude Code's "Claude is waiting for your input" a minute later, stays off too. A program that doesn't report its status to Workroom, such as Codex, still sends its own, since that is the only word that its turn ended.

### Clear a stuck mark

If a program left a request behind, for example because it crashed in the middle of a question, right-click the tab or the sidebar row and choose **Clear Status**.

### Remote hosts

Marks work in terminals on remote hosts too. When Workroom loses its link to a host, there is nothing to answer, so a terminal's waiting or finished mark gives way to a grey cloud with a line through it. Hover the cloud to read that the connection was lost and Workroom is reconnecting, then what the terminal last showed. A workroom's row shows the cloud only when every terminal waiting in it is cut off: while one can still be answered, the row keeps the hand. The cloud can't be clicked. The menu bar list says how many requests are disconnected. **Clear Status** waits for the link before it clears a mark.

Panes that do not run under Workroom's daemon, such as Investigate tabs, never show program status. A run tab runs under the daemon, so it shows program status too.

### For program authors

The protocol is OSC 7501. Its specification is the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status). A program asks the terminal whether it supports the protocol, then reports its state.

## Command results

A shell command that runs for 10 seconds or longer leaves a result on its pane. A build or test run that ends in a background tab, or on a remote host while your laptop is closed, then tells you how it went without you opening the terminal.

- A check mark means the command exited 0.
- The failed mark means any other exit.
- Nothing shows when you stop the command with <kbd>⌃C</kbd>.
- Quicker commands leave nothing.

Hover the mark to read **Command finished** or **Command failed (exit 1)**, then the command line. Focusing the terminal clears the mark. It never alerts you and never counts on the Dock badge. If you start a program such as `claude` after a failed run, the pane shows that the program is working, not the failure.

It needs Ghostty's shell integration, which Workroom turns on for zsh, bash, fish, elvish and Nushell. macOS's own `/bin/bash` never shows it. See [Terminals and tabs](terminals-and-tabs.md#shell-integration).
