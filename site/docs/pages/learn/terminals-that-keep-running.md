---
title: Terminals that keep running
description: Why a terminal carries on when you switch workrooms or quit the app, what ends it, and what comes back after a restart.
---

<!-- stable -->

You start a dev server in a terminal window, then close the window by mistake. The server stops, because
it belonged to the window. A [coding agent](coding-agents.md#coding-agent) halfway through a task would
stop the same way.

In Workroom, a window only shows a terminal. Something else keeps it running.

## Tabs and panes

Each [workroom](projects-and-workrooms.md#workroom) has its own tabs. A **tab** holds one terminal, or
one file or diff. A **pane** is the area on screen that shows a tab. Press <kbd>⌘T</kbd> for a new tab,
or <kbd>⌘D</kbd> to split the pane and see two terminals side by side.

### Terminals outside a workroom

Some terminals belong to no project, such as one for a quick look at your home folder.

<!-- aside: Standalone terminals, terminal groups and the Quick Terminal -->

- A **standalone terminal** has a tab of its own and no project. Press <kbd>⌥⌘T</kbd>. See
  [Terminals with no project](../app/terminals-and-tabs.md#terminals-with-no-project).
- A **terminal group** keeps several of them together under one name. See
  [Terminal groups](../app/terminals-and-tabs.md#terminal-groups).
- The **Quick Terminal** slides in over any app with one shortcut. See
  [Quick Terminal](../app/terminals-and-tabs.md#quick-terminal).

They keep running as a workroom's terminals do.

<!-- /aside -->

## Session

A **session** is a terminal's shell, with everything running in it. Workroom's **daemon**, a program that
runs in the background, holds every session. The app connects to the daemon and shows the session in a
pane.

Quitting the app closes the pane and leaves the session alone. Try it in a workroom's terminal:

```sh
npm run dev
```

Press <kbd>⌘Q</kbd>, then ask the server for a page from another terminal app:

```sh
curl -I http://localhost:3000
```

The server still answers.

### Reattach

When you open Workroom again, each pane **reattaches**: it connects to its session and shows the screen
as it is now. Output printed while the app was closed is there too. An app update works the same way, so
your terminals run through it.

### What ends a session

A session ends when you close its tab, or when its shell exits. Closing a tab asks first while something
is running. A session can also lose its tab and go on running, and then it is **detached**.

<!-- aside: Find a detached session, or see who else is showing one -->

A button with a count appears in the pane footer when the workroom has detached sessions. It lists them,
so you can open or stop each one. See
[Detached sessions](../app/terminals-and-tabs.md#detached-sessions).

Two Macs can show one session on a [remote workroom](workrooms-on-other-hosts.md#remote-workroom). Each
place that shows it is a **client**. See
[Who is attached to a terminal](../app/terminals-and-tabs.md#who-is-attached-to-a-terminal).

<!-- /aside -->

## Resume

Restarting your Mac ends the daemon and every session with it, so there is nothing to reattach to. A
program can prepare for a restart by telling Workroom how to start it again. When Workroom next opens,
the terminal **resumes** the program: it opens a new shell in the same folder and runs the program's
command.

Claude Code resumes in the conversation it was in. A program that never said how to resume comes back as
an empty shell.

| What happened | The session | What you see next |
| --- | --- | --- |
| You quit, or the app updated | Still running | The pane reattaches |
| Your Mac restarted | Gone | The program resumes, or you get a new shell |

<!-- aside: When a program doesn't resume -->

Programs resume in zsh and in bash, but macOS's own `/bin/bash` can't do it. A program you had already
quit doesn't come back either. See
[Programs that resume after a restart](../app/terminals-and-tabs.md#programs-that-resume-after-a-restart)
for every case, and [Make your own program resume](../guides/make-your-program-resume.md) to add it to a
script.

<!-- /aside -->

## What builds on it

A dev server can now outlive the app. [Workrooms ready to work in](workrooms-ready-to-work-in.md) starts
one in every workroom, and [Know what needs you](know-what-needs-you.md) watches the terminals you aren't
looking at.
