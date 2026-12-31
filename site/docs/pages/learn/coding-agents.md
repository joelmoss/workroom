---
title: Coding agents
description: What Workroom knows about a coding agent, how one works with your other terminals, and what it leaves to you.
---

<!-- stable -->

An agent in one tab changes your API. The dev server in the next tab prints an error. You copy the error
across, the agent fixes it, and you copy the next one. You have become the cable between two terminals.

The agent could read the other terminal itself, if something let it in.

## Coding agent

A **coding agent** is an AI tool you run in a terminal, such as Claude Code or Codex. Workroom needs no
special setup for one: open a workroom's terminal and start `claude` or `codex`. The agent's work goes on
in a [session](terminals-that-keep-running.md#session), and its
[status](know-what-needs-you.md#program-status) shows on the tab.

### Turn

A **turn** is what one prompt sets the agent doing. It begins when you send the prompt, and ends when the
agent finishes or stops to ask you something. Workroom can alert you at the end of a turn, and a script
can wait for it.

### Conversation

A **conversation** is the agent's own record of a chat. The record outlives the program, so an agent can
carry it on later. When Claude Code [resumes](terminals-that-keep-running.md#resume) after a restart of
your Mac, it opens the conversation it was in.

## Terminal API

The **terminal API** lets a program in one terminal work with the others. Coding agents and scripts use
it through the `workroom` command, which is on the `PATH` of every Workroom terminal. The agent from the
start of the page can now help itself:

```sh
workroom sessions
workroom capture "dev server"
workroom command tests -- npm test
workroom prompt reviewer 'Review the last commit' --wait
```

The first line lists the workroom's terminals. The second reads one's screen. The third runs the tests in
a terminal and returns their output and exit code. The last gives another agent a prompt, and waits for
its turn to end.

Agents learn the commands from [`workroom help agents`](../cli/workroom-help-agents.md), or from a skill
Workroom can install. See
[Drive terminals from agents and scripts](../guides/drive-terminals-from-agents-and-scripts.md).

### Target

In the example, `tests` and `reviewer` are targets. A **target** names one terminal. Workroom looks for a
match in order, and the first kind that matches decides:

1. the session's full id
2. the end of its id, 4 characters or more
3. its label
4. its live title, which the program in it sets

When two terminals match, the command does nothing and lists both. To see what a target names, run
[`workroom sessions TARGET`](../cli/workroom-sessions.md).

### Label

A **label** is a terminal's name. Rename a tab to `tests` and you have labelled it, so
[`workroom command tests`](../cli/workroom-command.md) finds it. The name stays when the program's title
changes, which makes a label the safest target.

## What a coding agent leaves to you

An agent that can type anywhere could also approve its own setup script, or delete the workroom you are
working in. Workroom keeps two decisions for a person:

- approving a project's [scripts](workrooms-ready-to-work-in.md#trusted-script)
- deleting a workroom or a project

Run by a coding agent, the commands for them do nothing. They fail with `NeedsTheUser` and tell the agent
to ask you. Creating a workroom works, unless its setup script needs your approval.

The rule stops a confused agent. An agent set on getting around it still can, for example by typing the
command into another terminal.

<!-- aside: How Workroom recognises a coding agent -->

Workroom looks at the programs that started the command. When one of them is a coding agent, the command
counts as the agent's. So does a command you type into Claude Code with `!`: run it in your own terminal
instead.

Workroom recognises Claude Code, Codex and the tools the Claude app runs. It can't recognise an agent
built into an editor, such as Cursor's or GitHub Copilot's, because its commands look like yours.

Commands that only read, such as [`workroom list`](../cli/workroom-list.md), run as they do for you. So
does [`workroom delete --pretend`](../cli/workroom-delete.md), which shows what a delete would remove and
removes nothing.

<!-- /aside -->

## What builds on it

An agent works for as long as its computer is awake.
[Workrooms on other hosts](workrooms-on-other-hosts.md) moves it to one that doesn't sleep when you close
your Mac.
