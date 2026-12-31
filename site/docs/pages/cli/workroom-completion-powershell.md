---
title: workroom completion powershell
description: "Generate the autocompletion script for powershell."
---

<!-- Generated from the workroom binary's commands by `make docs-cli`. Don't edit by hand. -->

## Synopsis

Generate the autocompletion script for powershell.

To load completions in your current shell session:

	workroom completion powershell | Out-String | Invoke-Expression

To load completions for every new session, add the output of the above command
to your powershell profile.

```text
workroom completion powershell [flags]
```

## Options

```text
  -h, --help[=true|false]              help for powershell
      --no-descriptions[=true|false]   disable completion descriptions
```

## Options inherited from parent commands

```text
      --json[=true|false]      Emit machine-readable JSON (exactly one object on stdout)
  -p, --pretend[=true|false]   Run through the command without making changes (dry run)
  -v, --verbose[=true|false]   Print detailed and verbose output
```

## See also

* [The app and the workroom command](../learn/why-workroom.md#the-app-and-the-workroom-command)	 - The idea behind it, in Learn
* [workroom completion](workroom-completion.md)	 - Generate the autocompletion script for the specified shell
