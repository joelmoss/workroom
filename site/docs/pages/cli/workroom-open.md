---
title: workroom open
description: "Open a file in a file tab in the Workroom app."
nightly: true
---

<!-- Generated from the workroom binary's commands by `make docs-cli`. Don't edit by hand. -->

## Synopsis

Open a file in a file tab in the Workroom app.

PATH is a file on this machine, relative to this folder or absolute, with :LINE or :LINE:COL to put the caret there (only when no file has the literal name). A path that doesn't exist, in a folder that does, opens as a new file, which its first save creates. The Mac showing this terminal opens it, as a tab beside this one, or with --split as a split. If a file tab already shows the file, that tab is focused and moved to the position instead.

With --wait it returns once no file tab shows the file, saved or not, so `workroom open --wait` can be your $EDITOR. Workroom never sets $EDITOR itself.

```text
workroom open PATH[:LINE[:COL]] [flags]
```

## Options

```text
  -h, --help[=true|false]   help for open
      --split string        Open it as a split beside this pane, right or down, rather than as a tab
      --wait[=true|false]   Return once no file tab shows the file, saved or not, as $EDITOR needs
      --timeout string      With --wait, give up after this long (such as 30s or 2m), exiting 8; no limit when not given
```

## Options inherited from parent commands

```text
      --json[=true|false]      Emit machine-readable JSON (exactly one object on stdout)
  -v, --verbose[=true|false]   Print detailed and verbose output
```

## How to use it

Opens a file in a file tab in the Workroom app, for the user to read or edit: as a tab beside your pane, or as a split with `--split right` or `--split down`. PATH is relative to this folder or absolute; `PATH:LINE` or `PATH:LINE:COL` puts the caret there. A path that doesn't exist, in a folder that does, opens as a new file that its first save creates. When a file tab already shows the file, that tab is focused instead. With `--wait` it returns once no file tab shows the file, saved or not; with `--json` the result's `saved` says which. Give a `--wait` a `--timeout` unless the user is the one closing the tab. Opening a file never changes it. It needs the app: `AppNotListening` (7) when no Workroom app on a Mac is listening, `NoTarget` (3) when run outside every pane for a path in no project the app knows, `NotFound` (3) when the path's folder doesn't exist.

## See also

* [Tabs and panes](../learn/terminals-that-keep-running.md#tabs-and-panes)	 - The idea behind it, in Learn
* [workroom](workroom.md)	 - Manage development workrooms
* [workroom help agents](workroom-help-agents.md)	 - The terminal API, for coding agents
* [Terminal API reference](../reference/terminal-api.md)	 - Every method, event and error of the terminal API
