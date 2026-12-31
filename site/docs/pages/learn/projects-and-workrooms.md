---
title: Projects and workrooms
description: What a project, its root and a workroom are, what each workroom keeps to itself, and what workrooms share.
---

<!-- stable -->

You can give a task its own checkout by hand:

```sh
git fetch origin
git worktree add ../myapp-fix-login -b fix-login origin/main
cd ../myapp-fix-login
cp ../myapp/.env .
npm install
```

You choose the folder and the branch each time. Weeks later, you find the folder again and wonder whether
it is safe to remove. Workroom keeps track of both for you, starting from the repository.

## Project

A **project** is a git repository you have added to Workroom. You add it once, and the sidebar lists it
from then on. See [Add a project](../app/projects.md#add-a-project).

### Root

The **root** is your own checkout of the project, the folder you added. Making a workroom leaves the
root's files and branch as they are, so you can start one in the middle of anything.

You can open the root in Workroom too, and work in it as you always have.

## Workroom

A **workroom** is a branch of a project, checked out in a folder of its own, with its own terminals. You
make one for each task. In the app, press <kbd>⌘N</kbd>, pick the project and press <kbd>Return</kbd>. In
a terminal, run the command from the root:

```sh
cd ~/dev/myapp
workroom create
```

Workroom makes up a name, such as `swift-meadow`, and uses it for the folder and the branch. A workroom
on your Mac is a git worktree, so git lists it beside the root:

```text
$ git worktree list
/Users/you/dev/myapp                9b2f490 [main]
/Users/you/workrooms/swift-meadow   9b2f490 [workroom/swift-meadow]
```

Your editor and every git command work in the folder as they do in any checkout. The folder keeps tasks
apart but locks nothing: a program given the root's full path can still change files there.

<!-- aside: Use a workroom's branch somewhere else -->

Git checks a branch out in one worktree at a time. While the workroom has `workroom/swift-meadow`,
switching the root to the branch fails with `already used by worktree`. To look at the branch's commit
from the root, run `git switch --detach workroom/swift-meadow`. To move the branch there, delete the
workroom first.

<!-- /aside -->

### What each workroom has to itself

| Its own | Shared with the root and other workrooms |
| --- | --- |
| Files, and the changes you haven't committed | Commits and branches |
| The branch it has checked out | Remotes, such as `origin` |
| Dependencies installed in its folder, such as `node_modules` | Ports on your Mac |
| Terminals | Databases, and anything else outside its folder |

Ports catch people out. Two dev servers that both want port 3000 clash, even in different workrooms, so
give each one a port of its own:

```sh
PORT=3001 npm run dev
```

## When the task is done

You delete the workroom. Workroom ends its terminals and removes its folder, along with any changes you
haven't committed. On your Mac, the branch stays in the project with everything you committed. Remove the
branch yourself when you no longer need it:

```sh
git branch -D workroom/swift-meadow
```

## What builds on workrooms

- [Where a workroom starts](where-a-workroom-starts.md) covers the branch and commit it is made from.
- [Terminals that keep running](terminals-that-keep-running.md) covers what you run in it.
- [Workrooms ready to work in](workrooms-ready-to-work-in.md) covers its dependencies and other files.
