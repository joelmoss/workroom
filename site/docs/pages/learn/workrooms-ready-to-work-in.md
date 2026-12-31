---
title: Workrooms ready to work in
description: How a project gives each new workroom its files, its dependencies and its dev server, and why Workroom asks before it runs a script.
---

<!-- stable -->

A new workroom has the files git tracks and nothing else. Your app needs more:

```text
$ npm run dev
sh: next: command not found
```

You install the dependencies and try again. Now `.env` is missing. The same steps wait in every workroom
you make, so a project can hold them once and Workroom can do them for you. To set one up, follow
[Prepare a project](../guides/prepare-a-project.md).

## Include file

Git ignores `.env` on purpose, so a new checkout never has it. The **include file**, `.worktreeinclude`
in the root, lists the ignored files a workroom needs:

```gitignore
.env
config/master.key
```

Workroom copies each match from the root into every new workroom. It uses `.gitignore`'s patterns, and
copies only files git ignores.

## Setup script

The **setup script**, `scripts/workroom_setup`, runs inside each new workroom once the included files are
in. It does whatever else a fresh checkout needs:

```sh
#!/usr/bin/env bash
set -euo pipefail

npm install
createdb "myapp_${WORKROOM_NAME}"
```

A database is [shared by every workroom](projects-and-workrooms.md#what-each-workroom-has-to-itself), so
the script makes one named after the workroom. Workroom sets `WORKROOM_NAME`, among
[other variables](../reference/environment-variables.md#variables-your-scripts-receive).

A failed setup script leaves the workroom in place, so you can see what went wrong.

## Teardown script

Deleting a workroom removes its folder, but the database is outside it. The **teardown script**,
`scripts/workroom_teardown`, runs just before the delete and clears away what the setup script made
elsewhere:

```sh
#!/usr/bin/env bash
dropdb --if-exists "myapp_${WORKROOM_NAME}"
```

A failed teardown script stops the delete, and you choose whether to delete anyway.

## Trusted script

Both scripts live in the repository, so a `git pull` can change them. Without a check, anyone who can
push to the repository could run code on your Mac the next time you make a workroom.

Workroom therefore runs a script only after you approve its exact contents on your Mac. An approved
script is a **trusted script**. Change one character and Workroom shows you the script and asks again.

<!-- aside: What an approval covers -->

An approval covers the script's own contents. It doesn't cover what the script runs in turn, such as
`npm install` and the `package.json` it reads. A `git pull` can still change those without asking you.

Workroom runs the workroom's own copy of a script, or the root's when the workroom has none. A script
that git ignores in the root needs no approval, because a `git pull` can't change it.

<!-- /aside -->

You can approve scripts before you need them, with [`workroom trust`](../cli/workroom-trust.md).

## Run command

With a workroom for each task, you type `npm run dev` many times a day. The **run command** holds the
command for you. You set it once for the project, and <kbd>⌘R</kbd> starts it in any of its workrooms, in
a tab of its own. It can also start by itself in each new workroom.

The daemon holds the run command in a [session](terminals-that-keep-running.md#session), so it can go on
after you quit. The first time you quit with one running, Workroom asks what you want and remembers.

After a restart of your Mac, the tab comes back stopped. Press <kbd>⌘R</kbd> to start the command again.

## What builds on it

Each workroom now starts with everything it needs, so you can have several busy at once.
[Know what needs you](know-what-needs-you.md) shows which one to look at.
