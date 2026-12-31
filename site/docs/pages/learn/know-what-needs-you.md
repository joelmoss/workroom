---
title: Know what needs you
description: How Workroom tells which terminal is waiting, working, finished or failed, and when it alerts you.
---

<!-- stable -->

Five terminals are running. One of them asked you a question ten minutes ago, and nothing has happened
there since. You find out when you get to its tab.

A terminal can't tell you by itself that its program is stuck. Workroom learns it in two ways: from the
program, and from the shell.

## Program status

**Program status** is what a program reports about itself. Claude Code and Codex both do it. Workroom
shows the status as a mark on the terminal's tab and on its row in the sidebar:

| Mark | Meaning |
| --- | --- |
| A raised hand | The program is waiting on you: a permission, a question or a sign-in |
| A red line under the tab, a red exclamation mark in the sidebar row | The program failed |
| A moving line under the tab, a busy mark in the sidebar row | The program is working |
| A check mark | The program finished its [turn](coding-agents.md#turn) |

Press <kbd>⇧⌘M</kbd> to go to the terminal that has waited longest.

Looking at a terminal clears its finished or failed mark, so no mark usually means nothing is new. A
program that doesn't report its status shows no mark either, even while it waits for you.

## Command result

An ordinary command, such as a test run, reports nothing about itself. Its shell can still say when the
command ended, and how. Workroom keeps the answer as the **command result**, for any command that ran for
10 seconds or longer:

```sh
sleep 12; false
```

Run the line, then switch to another tab. After 12 seconds, the terminal's tab shows the failed mark,
because `false` always fails. A command that succeeds leaves a check mark. One you stop with
<kbd>⌃C</kbd> leaves nothing.

### Shell integration

**Shell integration** is how the shell tells Workroom where each command starts and ends, and which
folder it is in. Workroom turns it on for you in zsh, bash and fish, among other shells.

<!-- aside: Get command results in macOS's own bash -->

macOS's `/bin/bash` is version 3.2, which ignores the integration. Homebrew's bash works: see
[Terminals have no shell integration under bash](../help/troubleshooting.md#terminals-have-no-shell-integration-under-bash).

<!-- /aside -->

## Notification

A mark helps when you are looking at Workroom. A **notification** reaches you when you aren't.

- When a program starts waiting on you, Workroom alerts you once.
- When a program finishes its turn, Workroom tells you too.
- A command result only leaves its mark.

With Workroom in front, the alert is a toast in the window. Otherwise it is a desktop banner. Workroom
stays quiet about the terminal you are looking at. Every notification also waits under the bell, at the
bottom of the window. See [Notifications](../app/notifications.md) for the bell, the menu bar and the
settings.

## What builds on it

Program status is also how one coding agent can wait for another. [Coding agents](coding-agents.md) shows
how.
