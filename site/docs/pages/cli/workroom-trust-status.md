---
title: workroom trust status
description: "Say whether a project's setup and teardown scripts are approved."
---

<!-- Generated from the workroom binary's commands by `make docs-cli`. Don't edit by hand. -->

## Synopsis

Say whether the setup and teardown scripts a create or delete would run next are approved. Exits 0 when every script there is approved or ignored by git, 1 when one is not, and 2 when it cannot tell. With --pretend it fetches nothing, and warns that the start it judges may be out of date.

Runs on a Mac only, and fails with `MacOnly` elsewhere.

```text
workroom trust status
```

## Options

```text
  -h, --help[=true|false]   help for status
      --project string      Project directory (defaults to the current directory)
```

## Options inherited from parent commands

```text
      --json[=true|false]      Emit machine-readable JSON (exactly one object on stdout)
  -p, --pretend[=true|false]   Run through the command without making changes (dry run)
  -v, --verbose[=true|false]   Print detailed and verbose output
```

## See also

* [Trusted script](../learn/workrooms-ready-to-work-in.md#trusted-script)	 - The idea behind it, in Learn
* [workroom trust](workroom-trust.md)	 - Approve a project's setup and teardown scripts so Workroom runs them
