---
title: Use the CLI on its own
description: Install the workroom command without the app, then make a workroom, list your workrooms and delete one from any terminal.
---

<!-- stable -->

You can make and delete workrooms from any terminal, without the app. This quick start takes a few minutes. It needs a Mac, [Git](https://git-scm.com/) and a repository you have already cloned.

On Linux, the commands that make, list and delete workrooms fail with `MacOnly`. To use a Linux host, see [Work on a remote host](../guides/work-on-a-remote-host.md).

## Install the command

```sh
curl -fsSL https://raw.githubusercontent.com/joelmoss/workroom/master/install.sh | sh
```

If the installer says `~/.local/bin` isn't on your `PATH`, add the line it prints to your shell profile and open a new terminal. Then check that it works:

```sh
workroom version
```

If you have the app, [use its own copy of the command](install.md#use-the-workroom-command-in-your-shell) instead.

## Make a workroom

Run [`workroom create`](../cli/workroom-create.md) in your repository's folder:

```sh
cd ~/dev/my-app
workroom create
```

```text
Workroom 'lush-finch' created successfully at ~/workrooms/lush-finch.
```

Your workroom has a name of its own. It is a new folder with a new branch, `workroom/lush-finch`, which starts from the latest [base branch](../learn/where-a-workroom-starts.md#base-branch) on `origin`. Without a remote, it starts from your current commit.

Workroom may ask you something along the way:

- **What to include,** if you have work on the base branch that you haven't pushed or committed. See [Work you haven't pushed](../learn/where-a-workroom-starts.md#work-you-havent-pushed).
- **Whether to approve the setup script,** if your project has one you haven't approved on this Mac. If you say no, Workroom makes nothing.
- **Whether to open the workroom in your editor,** if you have `EDITOR` set.

## Work in it

Go to the folder and work as you would in any checkout:

```sh
cd ~/workrooms/lush-finch
git status
```

The CLI doesn't keep terminals running. The app does that: see [Terminals that keep running](../learn/terminals-that-keep-running.md).

## List your workrooms

Run [`workroom list`](../cli/workroom-list.md) in the repository's folder:

```sh
workroom list
```

```text
  lush-finch  ~/workrooms/lush-finch
```

If you install the app later, it shows the same project and workrooms.

## Delete it

[`workroom delete`](../cli/workroom-delete.md) removes the folder, with any uncommitted changes and ignored files, and doesn't warn you about them. Commit what you want to keep. Your commits stay on the branch, pushed or not.

Go back to the repository and delete the workroom:

```sh
cd ~/dev/my-app
workroom delete lush-finch
```

It asks you to confirm. If your project has a teardown script, it runs first, once you have approved it. The branch is kept, and Workroom tells you how to delete that too:

```text
Workroom 'lush-finch' deleted successfully.

Note: Git branch 'workroom/lush-finch' was not deleted.
      Delete manually with `git branch -D workroom/lush-finch` if needed.
```

## Next steps

- [Projects and workrooms](../learn/projects-and-workrooms.md) explains what you just made.
- [Prepare a project](../guides/prepare-a-project.md) so new workrooms install their dependencies.
- [JSON output and exit codes](../reference/json-output.md) for using the command in scripts.
