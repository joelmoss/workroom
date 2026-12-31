---
title: workroom update
description: "Update workroom to the latest version."
---

<!-- Generated from the workroom binary's commands by `make docs-cli`. Don't edit by hand. -->

## Synopsis

Check for and install the latest version of workroom from GitHub Releases.

Use --channel to choose a release channel for this (main) binary:
  stable   GA releases only (default)
  pre      betas / release candidates, plus stable

Passing --channel switches you to that channel (installing its latest build even if that
means a downgrade) and remembers it. Nightly is not a channel switch — it's a separate
side-by-side install (a `workroom-nightly` binary); see the install script's WORKROOM_CHANNEL.

```text
workroom update
```

## Options

```text
  -h, --help[=true|false]    help for update
      --channel string       Release channel: stable or pre (remembered for next time)
  -c, --check[=true|false]   Only check if an update is available
```

## Options inherited from parent commands

```text
      --json[=true|false]      Emit machine-readable JSON (exactly one object on stdout)
  -p, --pretend[=true|false]   Run through the command without making changes (dry run)
  -v, --verbose[=true|false]   Print detailed and verbose output
```

## See also

* [Features that aren't in every build](../learn/why-workroom.md#features-that-arent-in-every-build)	 - The idea behind it, in Learn
* [workroom](workroom.md)	 - Manage development workrooms
