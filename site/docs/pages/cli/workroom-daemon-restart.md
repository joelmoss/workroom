---
title: workroom daemon restart
description: "Restart the session daemon, keeping its terminal sessions when it can."
nightly: true
---

<!-- Generated from the workroom binary's commands by `make docs-cli`. Don't edit by hand. -->

## Synopsis

Restart the session daemon, the process that runs every terminal, as when it stops answering. It keeps the terminals running when it can: it starts the daemon's own program again in place, and every terminal and what runs in it carries on. It runs this workroom binary instead only when the daemon's program file is gone. When it can't, such as when a git command is stuck in the daemon, it says why and changes nothing, unless --end-sessions is given: then it ends the daemon and every terminal in it, and starts a new daemon, in which the Workroom app opens each terminal again. Only on a Mac: on a remote host it never ends the daemon, and says to restart it from the Workroom app, which reconnects the host. With no daemon running, it starts one, but never over anything at the socket's path that is not a socket. With --json, `outcome` says which happened: `kept_sessions`, `ended_sessions` or `started`.

```text
workroom daemon restart
```

## Options

```text
  -h, --help[=true|false]           help for restart
      --end-sessions[=true|false]   If the daemon can't keep its terminal sessions, end them and restart it anyway
      --socket string               The daemon's socket (defaults to the daemon of this terminal, else this Mac's)
```

## Options inherited from parent commands

```text
      --json[=true|false]      Emit machine-readable JSON (exactly one object on stdout)
  -v, --verbose[=true|false]   Print detailed and verbose output
```

## See also

* [Session](../learn/terminals-that-keep-running.md#session)	 - The idea behind it, in Learn
* [workroom daemon](workroom-daemon.md)	 - Manage the session daemon, the process that runs every terminal
