---
title: Why Workroom
description: Two tasks in one checkout get in each other's way. Workroom gives each task a checkout and terminals of its own.
---

<!-- stable -->

You are halfway through a feature when a bug report arrives. Your checkout holds one branch at a time, so
you put the feature away before you start on the fix:

```sh
git stash
git switch -c fix-login origin/main
npm install
npm run dev
```

The fix takes ten minutes. Around it, you stop the feature's dev server and install dependencies twice.
Then you undo every step to get back to where you were.

## Coding agents need room too

A coding agent, such as Claude Code or Codex, can work on a task for minutes without you. You could give
a second agent another task in the meantime. In one checkout, though, both agents edit the same files,
and each one's tests run against the other's half-finished work.

## A worktree is half the answer

Git can check out several branches at once. `git worktree add` makes a second folder for the same
repository, on a branch of its own. Each task starts in its own folder and edits its own copy of the
files.

A new worktree holds only the files git tracks, however. You install its dependencies and copy in your
`.env`. You open terminals in it, and remember which terminal belongs to which task. When the task is
done, you remove the folder. One worktree is little work. Five of them need looking after all day.

<!-- anchor: highlights -->
<!-- anchor: four-ideas -->
## What Workroom does

Workroom is a Mac app that looks after your worktrees. It makes a worktree for each task, gets the
worktree ready and keeps its terminals together. Workroom calls the result a
[workroom](projects-and-workrooms.md#workroom).

- **Tasks stay apart.** Each workroom has its own checkout and its own branch, so an agent that works in
  its own folder leaves the other tasks alone.
- **A new workroom is ready to work in.** A script in your repository installs its dependencies, and
  Workroom copies in your `.env`. See [Workrooms ready to work in](workrooms-ready-to-work-in.md).
- **Terminals keep running.** Dev servers and agents carry on when you switch workrooms, and when you
  quit the app. See [Terminals that keep running](terminals-that-keep-running.md).
- **You know who is waiting.** A raised hand marks the terminal where an agent needs an answer. See
  [Know what needs you](know-what-needs-you.md).
- **You review and ship in the same window.** Read the diff, commit it and follow the pull request to its
  merge. See [Review and ship](../guides/review-and-ship.md).
- **Work can leave your Mac.** A workroom can run on a cloud host, where an agent keeps going while your
  Mac sleeps. See [Workrooms on other hosts](workrooms-on-other-hosts.md).

<!-- anchor: the-app-and-the-cli -->
## The app and the workroom command

You work in the app. The app includes a command-line tool, `workroom`, and runs it for you, so you can
leave it alone until you want it. Scripts and coding agents use it to work with your terminals: see
[Terminal API](coding-agents.md#terminal-api).

## Features that aren't in every build

Workroom updates itself to each stable release. If you want betas too, choose the pre-release channel:
see [Release channels](../app/updates-and-channels.md#release-channels). A **Nightly** badge marks a
feature that no stable release has yet.

<!-- aside: Get a feature marked Nightly, or one in Labs -->

Workroom Nightly is a separate app, built every day. It runs beside the stable app, so you can try a new
feature without giving up the release you rely on. See [Nightly](../app/updates-and-channels.md#nightly).

**Labs** features are in the app you already have, but still experimental. Each one stays off until you
turn it on in [Settings ▸ Labs](../app/settings.md#labs).

<!-- /aside -->

## Where to go next

[Projects and workrooms](projects-and-workrooms.md) explains what a workroom is made of. To make one
first, [install Workroom](../get-started/install.md) and follow
[Your first workroom](../get-started/your-first-workroom.md).
