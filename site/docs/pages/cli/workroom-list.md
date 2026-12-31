---
title: workroom list
description: "List all workrooms for the current project."
---

<!-- Generated from the workroom binary's commands by `make docs-cli`. Don't edit by hand. -->

<!-- anchor: synopsis -->

Runs on a Mac only, and fails with `MacOnly` elsewhere.

```text
workroom list
```

## Options

```text
  -h, --help[=true|false]   help for list
      --project string      Limit JSON output to a single project directory
      --warnings string     Warning detail for --json: none, fast, or full (default "fast")
```

## Options inherited from parent commands

```text
      --json[=true|false]      Emit machine-readable JSON (exactly one object on stdout)
  -p, --pretend[=true|false]   Run through the command without making changes (dry run)
  -v, --verbose[=true|false]   Print detailed and verbose output
```

## See also

* [Workroom](../learn/projects-and-workrooms.md#workroom)	 - The idea behind it, in Learn
* [workroom](workroom.md)	 - Manage development workrooms
