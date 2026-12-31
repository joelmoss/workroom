---
title: Where a workroom starts
description: Which branch and which commit a new workroom starts from, and how to bring along work you haven't pushed.
---

<!-- stable -->

You commit a helper on `main` and leave it unpushed. Then you start the next task, which needs the
helper:

```sh
git commit -m "Add a retry helper"
git worktree add ../myapp-next -b next origin/main
```

The new worktree doesn't have the helper, because `origin/main` doesn't. Starting from your own `main`
would bring the helper, but might miss what your team pushed this morning. Workroom settles the question
in two parts: which branch, then which commit.

## Base branch

The **base branch** is the branch new [workrooms](projects-and-workrooms.md#workroom) start from. Unless
you choose another, it is the default branch on `origin`, usually `main`.

Your team might merge into `develop` instead. Set the base branch once for the project, and every new
workroom starts there:

```sh
workroom base set develop
```

You can also set one for every project. A project's own base branch wins over it. A plain name means a
branch on `origin`, and `upstream/main` means `main` on the remote called `upstream`. In the app, the
setting is in [Settings ▸ Projects](../app/projects.md#base-branch).

## Start point

The **start point** is the commit the new workroom's branch starts from. Workroom fetches the base branch
and starts from the remote's copy, so a workroom begins with your team's latest work.

<!-- aside: When the fetch fails, or the remote has no such branch -->

Offline, Workroom starts from the copy it fetched last, and warns you that the copy may be out of date.
If the remote doesn't have the branch at all, Workroom starts from your local branch, with a warning too.

<!-- /aside -->

### Work you haven't pushed

Unpushed work isn't in the remote's copy. When your base branch has some, Workroom asks what to include
before it creates anything. The app asks in a sheet, and [`workroom create`](../cli/workroom-create.md)
asks in the terminal. You can also answer up front:

```sh
workroom create --start local-with-changes
```

| `--start` | Commits you haven't pushed | Changes you haven't committed |
| --- | --- | --- |
| `origin` | Left out | Left out |
| `local` | Included | Left out |
| `local-with-changes` | Included | Copied in |

Your changes are copied, so the root keeps them too. Including your work means starting from your own
copy of the branch, which lacks anything you haven't pulled. Pull first when you want both.

Changes count only while the root has the base branch checked out. On any other branch, Workroom doesn't
ask about them, and `local-with-changes` doesn't copy them.

Files git ignores, such as `.env`, never come along with your changes. An
[include file](workrooms-ready-to-work-in.md#include-file) brings them.

## What builds on it

A workroom now has the right code in it. [Terminals that keep running](terminals-that-keep-running.md)
covers what you run there.
