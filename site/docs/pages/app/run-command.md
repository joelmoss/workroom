---
title: Run command
description: Start, stop and restart a project's run command, and what happens to it when you quit or restart.
---

<!-- stable -->

This page covers using a project's [run command](../learn/workrooms-ready-to-work-in.md#run-command). To set one, see [Projects](projects.md#run-command).

## Start and stop it

| To do this | Use |
| --- | --- |
| Run, or jump to the run if it is already going | <kbd>⌘R</kbd> (**Room ▸ Run**) |
| Restart | <kbd>⌥⌘R</kbd> (**Room ▸ Restart**) |
| Stop | <kbd>⇧⌘R</kbd> (**Room ▸ Stop**) |
| Go to the run terminal | **Room ▸ Go to Run Terminal** |

Nightly only. When the run is going and its terminal has the keyboard, <kbd>⌘R</kbd> restarts it instead of jumping to it. Holding the key restarts it once.

You can also use:

- **The workroom's title bar,** which shows **Run** when idle, and **Restart** and **Stop** while a run is going.
- **The right-click menu** of a project's row, a workroom or the run tab. A project's row controls the project's root.
- **The sidebar,** where a root's or workroom's row shows a control while its run is going. Click it to stop the run.

**Stop** sends the command Ctrl-C. If it hasn't exited after about six seconds, Workroom force-quits it. The run tab's footer says **Stopping…** until it ends.

## The run tab

The command runs in a tab of its own, in your login shell, in the workroom's folder. The pane footer shows the run's state. If a run ends or fails while you are looking elsewhere, a toast tells you.

The tab is named after the command that is running, such as **npm run dev**. Hover over the tab for the whole command. A name you give the tab, or a title its program sets, shows instead.

A stopped run tab keeps its output, and Run or Restart starts the command again. When it prompts you to press any key to close it, you can restart instead.

Nightly only. Once you ask for a restart, typing in the tab no longer closes it while you wait for the command to start.

## Quit with a run going

A run can keep going after you quit. The first time, Workroom asks whether to keep your dev servers running or stop them, and remembers your answer. Change it in **Settings ▸ General ▸ When quitting with dev servers running**: **Ask**, **Keep running** or **Stop**. An app update always keeps them running.

When you open Workroom again:

| The run | Its tab |
| --- | --- |
| Is still going | Reattaches |
| Was stopped by quitting, with **Stop** | Doesn't come back |
| Was stopped by you | Comes back stopped, with its output |
| Exited or failed while Workroom was closed | Comes back stopped, with a toast that says how it ended |
| Ended because your Mac or its host restarted | Comes back stopped, and says so |

Nothing starts by itself. Press Run to start a stopped one. If Workroom's daemon isn't running, the run tab says so, and pressing Run tries again.

## On a remote workroom

The command runs on the workroom's host, in its folder there, in the host user's login shell. If a container is stopped, Run and Restart start it first, but Stop never does.

A run started on one Mac shows on another that opens the same workroom. Pressing Run there shows the run that's going.

If a run ends while Workroom is reconnecting to its host, the tab stops and says: "This run ended while Workroom was reconnecting to its host. Press Run to start it again."

To open a remote dev server in your Mac's browser, see [Port forwarding](../remote/port-forwarding.md).
