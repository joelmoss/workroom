---
title: Prepare a project
description: Make every new workroom ready to work in, with its dependencies installed, its local files copied and its dev server one key away.
---

A new workroom is a clean checkout of your project. This guide sets your project up so that each one
installs its own dependencies, gets the gitignored files it needs, and can start your dev server with
one key. You do it once per project, and every workroom after benefits.

Everything here lives in your repository, so commit it and your whole team gets the same setup.

## Run a setup script

A setup script runs inside every new workroom, right after it is made. It is the place to install
dependencies, create a database for the workroom, or anything else a fresh checkout needs.

1. Create `scripts/workroom_setup` in your project.
2. Make it executable: `chmod +x scripts/workroom_setup`.

```sh
#!/usr/bin/env bash
set -euo pipefail

# Install dependencies for this workroom.
npm install

# Give the workroom its own database, named after it, so it can't clobber another's.
createdb "myapp_${WORKROOM_NAME}"
```

The script runs with the new workroom as its working directory. Workroom runs the workroom's own copy
of the script, so a workroom made from a newer commit runs that commit's version. If the workroom has
no copy, because the script is gitignored say, Workroom runs the root's copy.

The script runs as if you had started it from a terminal opened in the workroom. It gets what your
login shell sets up in that folder, so tools from your dotfiles are there, and a version manager
picks the versions the workroom pins, such as its `.ruby-version` or `.nvmrc`. It also gets these
variables:

| Variable             | Value                                                               |
| -------------------- | ------------------------------------------------------------------- |
| `WORKROOM_NAME`      | The workroom's name, such as `swift-meadow`.                        |
| `WORKROOM_PATH`      | The workroom's folder.                                              |
| `WORKROOM_ROOT_PATH` | Your root checkout's folder. Not set on a remote host.              |
| `WORKROOM_HOST`      | Where the script runs, such as `local` or `boxd`.                    |

See [Environment variables](../reference/environment-variables.md) for the full list.

> [!NOTE]
> A failed setup script doesn't undo the workroom. It stays, so you can see what went wrong, and the app
> offers to open it anyway or delete it.

## Undo it with a teardown script

A teardown script runs inside a workroom just before it is deleted. Use it to undo anything the setup
script made outside the workroom's folder. Workroom removes the folder itself.

1. Create `scripts/workroom_teardown` in your project.
2. Make it executable: `chmod +x scripts/workroom_teardown`.

```sh
#!/usr/bin/env bash
set -euo pipefail

# Drop the database the setup script made.
dropdb "myapp_${WORKROOM_NAME}" 2>/dev/null || true
```

Workroom looks for it as it looks for the setup script: the workroom's own copy first, then the root's.

### When a teardown fails

If the teardown script fails, the delete stops and nothing is removed, so you can fix the script and try
again. The app shows the script's output and offers **Delete Anyway**, which deletes the workroom without
running it. From the CLI, run [`workroom delete <name> --skip-teardown`](../cli/workroom-delete.md).

### When the folder isn't the workroom's

Workroom runs a teardown script only in a folder Git registers as one of the project's worktrees. If the
workroom's folder has been moved, replaced, or belongs to another project, the delete stops before any
script runs, changes nothing, and reports `WorkspaceNotFound`.

- **You moved the worktree:** run `git worktree repair` in the project, then delete again.
- **The folder is yours, or another project's:** move it out of the workrooms folder, then delete again.
  With no folder there, Workroom forgets the workroom without running its teardown.

## Approve your scripts

Setup and teardown scripts are code from the repository, so Workroom runs one only after you have
approved its exact contents on this Mac. The first create or delete that would run a new script, or one
that changed since you approved it, stops first and shows it to you:

- In the app, a sheet says why it stopped and shows the script with line numbers and colours. The
  button at its top right opens it in a window of its own. Creating a workroom offers **Approve**,
  **Continue Without Script…** (creates the workroom without running it, after asking) and
  **Cancel Creation**. Deleting one offers **Approve**, **Delete Anyway** and **Cancel**. Return
  never approves; click it. The sheet opens as tall as the script needs, and you can
  drag its edges to make it bigger.
- In a terminal, [`workroom create`](../cli/workroom-create.md) and [`workroom delete`](../cli/workroom-delete.md) print the script and ask.
  [`workroom create --skip-setup`](../cli/workroom-create.md) creates without running the setup script.

Skipping a script approves nothing, so the next create asks again. When you include your
uncommitted changes in a new workroom and you've edited the setup script, it's your edited copy that
needs approving, since that's the one that runs.

A remote workroom asks later, once its host is ready and the setup script is about to
run there. See [Setup and teardown scripts](../remote/overview.md#setup-and-teardown-scripts).

A container workroom's `devcontainer.json` is approved the same way, in the app, before a create uses
it. See [Approve it first](../remote/containers.md#approve-it-first).

An approval covers the script's own contents only, not what it runs in turn, such as `npm install` and
the `package.json` it reads. A script that git ignores in your root never needs approving, because a
`git pull` can't change it.

To approve your scripts ahead of time, or check them, run these from the project:

```sh
workroom trust          # show each script a create or delete would run next, and approve it
workroom trust status   # exit 0 if every script is approved, 1 if one isn't
workroom untrust        # forget this project's approvals
```

See [`workroom trust`](../cli/workroom-trust.md).

Only you can approve a script. Run by a coding agent such as Claude Code or Codex,
[`workroom trust`](../cli/workroom-trust.md) approves nothing, and [`workroom create`](../cli/workroom-create.md) never asks about an unapproved setup
script, even in a terminal the agent holds: each tells the agent to ask you to approve it in the app
or in your own terminal. This stops a confused agent, not a determined one. See
[What a coding agent leaves to you](drive-terminals-from-agents-and-scripts.md#what-a-coding-agent-leaves-to-you).

## Copy gitignored files into new workrooms

A clean checkout is missing the gitignored files your project needs to run, such as `.env` or
`config/master.key`. List them in a `.worktreeinclude` file at your project's root, in `.gitignore`
syntax, and Workroom copies them from the root into every new workroom before the setup script runs:

```gitignore
.env
.env.local
config/master.key
certs/
```

- Only files that match a pattern and are gitignored in the root are copied. Tracked files never are.
- A file the workroom already has is left alone. Symlinks are never copied; the **Copy local files** step
  names each one it skipped.
- If a file can't be copied, the workroom is still made, and the step ends with a warning naming it.

Orca, Claude Code and the Codex app read the same file, so you can commit it once for every tool your
team uses.

## Set a run command

A run command is what you run most in a workroom, such as `npm run dev` or `bin/rails server`. Once it is
set, <kbd>⌘R</kbd> starts it in any of the project's workrooms, in a tab of its own.

1. Right-click the project in the sidebar and choose **Project Settings…**. **Settings ▸ Projects**
   opens on the project.
2. Under **Run Command**, enter the command and press <kbd>Return</kbd>.
3. To start it in every new workroom by itself, turn on **Run automatically when a workroom is
   created**.

| Action  | Keys                                    |
| ------- | --------------------------------------- |
| Run     | <kbd>⌘R</kbd>                           |
| Restart | <kbd>⌥⌘R</kbd>                          |
| Stop    | <kbd>⇧⌘R</kbd>                          |

## Choose the branch new workrooms start from

New workrooms start from the default branch on `origin`, freshly fetched. To start them from another
branch, such as `develop`, set the project's base branch in **Settings ▸ Projects**, under **New
Workrooms**. To set a default for every project, use **Settings ▸ General**, under **New Workrooms**.

From the CLI:

```sh
workroom base set develop                 # this project
workroom base set upstream/main --global  # every project that sets none
workroom base clear                       # back to origin's default branch
```

A plain name such as `develop` is a branch on `origin`. Write `upstream/main` to use another remote,
for example to start from the real project's `main` when you work from a fork. See
[`workroom base`](../cli/workroom-base.md).

When you have commits on that branch you haven't pushed, or changes you haven't committed, Workroom
asks whether the new workroom should include them. See
[Include work you haven't pushed](../app/workrooms.md#include-work-you-havent-pushed).
