---
title: Workrooms on other hosts
description: What a remote workroom is, what runs on its host and what stays on your Mac, and how it reaches GitHub and your browser.
---

<!-- stable -->

You give a [coding agent](coding-agents.md#coding-agent) a long task, close your Mac and go home. The Mac
sleeps, and the agent stops with it. In the morning, the task is where you left it.

The agent needs a computer that stays awake.

## Host

A **host** is where a workroom runs when it doesn't run on your Mac directly: another computer, or a
container. You choose one as you create the workroom:

| Host | What it is | Runs while your Mac sleeps |
| --- | --- | --- |
| [boxd](../remote/boxd.md), [exe.dev](../remote/exe-dev.md) or [Railway](../remote/railway.md) | A cloud host made for one workroom | Yes, unless you or the provider puts it to sleep |
| [SSH](../remote/ssh.md) | A Linux server you already have, which several workrooms can share | Yes |
| [Container](../remote/containers.md) | A Linux container on your Mac, made for one workroom | No |

A container stops working while your Mac sleeps. Choose one for a Linux environment kept apart from your
Mac's own files.

## Remote workroom

A **remote workroom** is a workroom on a host, containers included. You work in it from the same window,
with the same tabs.

On your Mac, a workroom is a worktree of the [root](projects-and-workrooms.md#root). A host can't reach
the root, so a remote workroom is a fresh clone from GitHub. Two rules follow:

- The project's `origin` must be on github.com, and must have the
  [base branch](where-a-workroom-starts.md#base-branch).
- Only pushed work reaches the host.

Scripts lose the root too. A setup script that copies a file from the root has nothing to copy from, so
list the file in the [include file](workrooms-ready-to-work-in.md#include-file). Workroom sends it from
your Mac.

## What runs where

| On the host | On your Mac |
| --- | --- |
| The workroom's files | The app, its windows and its settings |
| Terminals, coding agents and the run command | Your approval of each script |
| Setup and teardown scripts | Pull requests and CI checks, read with your `gh` |

Workroom runs its [daemon](terminals-that-keep-running.md#session) on the host, so the sessions are there
too. Close your Mac and a cloud host's sessions carry on. When your Mac is back, each pane
[reattaches](terminals-that-keep-running.md#reattach). See [Reconnecting](../remote/reconnecting.md).

## GitHub access

The host clones and pushes, so it needs access to GitHub. Where the access comes from depends on the
host:

| Host | GitHub access |
| --- | --- |
| boxd, exe.dev | You connect GitHub with the provider |
| Railway | Workroom copies your Mac's `gh` token to the host |
| SSH | What you set up on the server yourself |
| Container | Your Mac's `gh`, asked each time while Workroom is open |

Anything running on the host can use the access, a coding agent included.

## Port forward

A dev server on a host listens there, so `localhost:3000` on your Mac finds nothing. A **port forward**
joins the two: it makes a port on the host answer on your Mac. Workroom forwards ports from containers,
Railway and SSH hosts.

List the ports in your repository's `devcontainer.json`, and Workroom forwards them when you open the
workroom:

```json
{ "forwardPorts": [3000] }
```

boxd and exe.dev publish ports themselves. See [Port forwarding](../remote/port-forwarding.md).

### A container's own file

A container is built from the same `devcontainer.json`, when the repository has one.

<!-- aside: Why Workroom asks you to approve devcontainer.json -->

The file decides which of your Mac's folders the container can see, and it can run a command on your Mac
before the container exists. Workroom therefore treats it as a
[setup script](workrooms-ready-to-work-in.md#trusted-script), and asks you to approve its exact contents.
See [Approve it first](../remote/containers.md#approve-it-first).

<!-- /aside -->

## When the task is done

Push before you delete. Deleting a remote workroom removes its clone, and any commit you haven't pushed
goes with it. The host goes too, unless it is your own SSH server.

[Work on a remote host](../guides/work-on-a-remote-host.md) takes you through your first one.
