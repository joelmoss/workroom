---
title: Coding agents
description: Run coding agents in workrooms, check usage, get help with failed commands and use voice input.
---

You run coding agents in a workroom's terminal like any other program. Workroom can alert you when an agent needs you, show usage, help diagnose failed commands and give voice mode access to the microphone.

## Run agents in workrooms

Start `claude` or `codex` in a workroom's terminal. Give each agent its own workroom, and they work on separate branches without getting in each other's way. Switch away and the agent keeps running. See [Run agents in parallel](../guides/run-agents-in-parallel.md).

Nightly only. Start Pi with `pi` or Oh My Pi with `omp`. [Agents](agents-view.md) can show their tools and subagents, resume saved conversations and let you answer Oh My Pi approvals. You can also send both programs a prompt with [workroom prompt](../cli/workroom-prompt.md). As with Claude Code and Codex, only you can [approve setup scripts or delete workrooms and projects](../guides/drive-terminals-from-agents-and-scripts.md#what-a-coding-agent-leaves-to-you).

Workroom shows when an agent needs you. See [Notifications](notifications.md#when-a-terminal-needs-you). [Agents](agents-view.md) lists every coding agent in one place, answers their requests and resumes their past conversations.

## Let agents drive other terminals

An agent in one terminal can work with the others through the `workroom` command: list them, read their screens, run a command in one and get its exit code, wait for a dev server to say it is ready, or give the agent in another terminal a prompt and wait for its turn to end. `workroom help agents` explains every command to an agent.

To have Claude Code and Codex know this by themselves, turn on **Settings ▸ AI Agents ▸ Install the Workroom skill for Claude Code and Codex**. Workroom adds its skill to your Claude Code and Codex skill folders on your Mac, and on each host after it next connects, and removes it when you turn the setting off. See [Drive terminals from agents and scripts](../guides/drive-terminals-from-agents-and-scripts.md).

## Carry on a Claude Code conversation after a restart

When your Mac restarts, or a terminal's session ends with its daemon or host, a terminal that was running Claude Code starts it again in the same conversation. This works while **Resume programs after a restart** is on in [Settings ▸ Terminal](settings.md#resume-programs-after-a-restart), which it is by default.

Claude Code doesn't tell the terminal how to carry on yet, so Workroom adds a `SessionStart` hook to Claude Code's settings for it: the `hooks.SessionStart` list in `~/.claude/settings.json`, and in the settings of the profile `CLAUDE_CONFIG_DIR` names when you set it, on your Mac and on each host after it next connects. Workroom removes the hook when you turn the setting off. Your own hooks and settings stay as they are, in your order and spacing, and a `settings.json` that isn't valid JSON is left alone, with a note under the setting.

Each time a conversation starts, or starts again after `/clear`, the hook tells the terminal to run `claude --resume <conversation>` with the options you started `claude` with that shape the session, such as `--model`, `--permission-mode`, `--dangerously-skip-permissions` and `--add-dir`. Your prompt is left out. A profile other than the default comes back as `env CLAUDE_CONFIG_DIR=… claude --resume …`. Claude Code started with `-p`, or with an option the hook doesn't know, isn't brought back. Neither is a Claude Code installed with npm whose process title has replaced the options it was started with: the hook can't tell what they were, and brings nothing back rather than resume without them.

The hook does nothing outside a Workroom terminal. Claude Code may ask you to trust the folder before it runs the hook.

Codex gets no hook. A Codex terminal will come back in its conversation once Codex reports how to itself.

## Diagnose a failed command

When a command fails in a terminal, the pane footer shows **Command failed (exit N)** in red. Click it to open the diagnosis.

The diagnosis has these buttons:

- **Diagnose** asks a coding agent for the cause and a suggested fix.
- **Insert fix** types the suggested command into the terminal without running it. Press <kbd>Return</kbd> yourself to run it. If the command looks destructive, Workroom asks you to confirm before it inserts it. A suggestion that runs over more than one line is dropped, because a line break could run it before you review it, so that diagnosis has no **Insert fix**. Use **Investigate** instead.
- **Investigate** opens an interactive Claude Code or Codex session in the same folder, seeded with the failure, to dig deeper. **Settings ▸ AI Agents ▸ Investigate with** picks which. It appears once a diagnosis has arrived. Its tab is named after the agent and the command that failed, such as **claude npm test**; hover it for the whole prompt.
- The **x** button dismisses it.

The diagnosis always uses the Claude Code command-line tool installed on your Mac, with its tools turned off, so nothing in the failed command's output can make it run anything. Codex has no such mode, so it never runs the diagnosis. If Claude Code is not found, the footer says so, and when Codex is installed and is your pick for **Investigate with**, it still offers **Investigate**. If neither is installed, it tells you to install one. If Claude Code is not signed in, the footer tells you to run `claude login`. In a remote workroom it warns that a local diagnosis may be inaccurate.

Failed-command detection needs shell integration. See [Terminals and tabs](terminals-and-tabs.md#shell-integration).

### Settings for diagnosis

These are in **Settings ▸ AI Agents**. In Nightly, look under **Failed Commands**.

- **Investigate with** picks the agent **Investigate** opens: **Auto (Claude, else Codex)**, **Claude** or **Codex**. **Auto** opens Claude Code, or Codex when Claude Code is not installed.
- **Diagnose automatically** runs the diagnosis as soon as a command fails, instead of waiting for you to click **Diagnose**.
- **Redact obvious secrets before sending** masks obvious secrets in the output before it reaches the agent. The pane says that redaction is best-effort, not a guarantee.

A failed command's text and output go to the local CLI to get a suggested fix.

## Usage

Workroom reads how much of each coding agent's usage allowance you have used and shows it as small bars.

### Usage from CodexBar {nightly}

Nightly and local Dev builds read usage from [CodexBar](https://github.com/steipete/CodexBar) 0.87.0 or newer. Stable keeps its own readings, described in the rest of this section, and there is no setting to choose between the two. If Workroom can't find CodexBar, **Settings ▸ AI Agents ▸ Usage** offers **Get CodexBar for free**, **Locate CodexBar…** and **Check Again**. Set up your accounts in CodexBar; Workroom doesn't sign you in or switch accounts.

When you update, Nightly keeps your footer settings and leaves your Claude status line alone. If you already had usage meters, you may see a one-time notice above the footer. Choose **Set Up Usage…** to install or locate CodexBar, or **Usage Settings…** if it's already connected. You can dismiss the notice and keep working without meters.

If you use `cswap`, open **CodexBar ▸ Settings ▸ Providers ▸ Claude**, turn on **Read accounts from claude-swap** and choose your `cswap` executable.

Workroom asks CodexBar for fresh readings, using `--all-accounts` where your CodexBar supports it. These reads can make CodexBar or a coding agent ask you to sign in or allow access to the keychain. If the CodexBar app is also running, both it and Workroom check usage, so your accounts are polled twice.

Click a meter to see when the account was last checked. **Refresh** can return the same reading because CodexBar and `cswap` check accounts on their own schedules. Workroom marks saved Codex and `cswap` readings as stale after 15 minutes, and other readings after six minutes. If a check fails, Workroom warns you right away.

CodexBar may not report every account, and readings may be missing or mixed when you use several accounts or custom Claude profiles. An account with no reading isn't shown.

Each meter shows the account's `cswap` alias, or a number such as **Account 1**. To use your own name, select the account in **Settings ▸ AI Agents ▸ Usage** and type a **Label**. Names you give Codex accounts in CodexBar don't appear, because CodexBar doesn't share them with Workroom yet.

Workroom keeps your label, order and visibility choices for each account. If you sign in to a different Claude account in the same `cswap` slot, that account starts without your label. If CodexBar can't tell Workroom an account's email, your changes last only until the next reading, and Settings says so. Workroom shows only the domain of your email, and saves a one-way hash of it to recognise the account.

When you remove a Codex account that CodexBar 0.88 or newer manages, its meter disappears the next time Workroom reads a complete list of your Codex accounts. Until then, Workroom keeps the old reading with a warning. If you remove your last Codex account, its meter can stay until you restart Workroom. Your label, order and terminal link are kept in case the account comes back.

### The window footer

The footer along the bottom of the window shows each coding agent's usage on the left, once Workroom has a reading, whether or not an agent is running. Each agent has its logo and one bar per usage window. Hover a bar for the numbers, or click it to open the details: **Session** and **Weekly** percentages used, when each resets, and a note on your pace. The refresh button at the bottom reads the usage again.

Workroom checks for fresh usage shortly after the first workroom window appears, then every three minutes. Local readings can appear sooner. Opening usage details or pressing Refresh checks immediately.

Nightly only. If you leave the details open, the countdown updates every minute. When a window resets, its previous percentage disappears until Workroom gets a new reading.

Hide the footer usage with **Settings ▸ AI Agents ▸ Usage ▸ Show in the window footer**.

<!-- stable -->
### The terminal footer

**Show in the terminal footer** (**Show in the pane footer** in Stable) adds the agent’s usage to the bottom of the terminal while the agent is running. It is off by default. Workroom hides it in remote workrooms, whose agents may use a different login.

Nightly only. Terminal meters require a linked Codex account. In a linked Codex folder, Workroom reads which account `auth.json` is signed in to, and keeps only one-way hashes to compare. If you sign in to another account there, the link pauses until you sign in to the first account again or link another. If you switch accounts inside a running Codex, the old meter can stay until the next usage check, up to about three minutes. Signing in again, even to the same account, also hides the meter in terminals already running Codex. A meter returns when you next start Codex in that terminal. Terminals already running Codex when you link its folder in Settings, or when you first update to a version with this check, also show no meter until then. If Codex keeps its login in the keychain, Workroom can’t notice the change, so change the link yourself.

Nightly only. Workroom can’t reliably match Claude accounts to terminals. If you previously used only terminal meters, choose **Show in Window Footer** in the upgrade notice when CodexBar is connected, or turn on the window footer under **Settings ▸ AI Agents ▸ Usage**. This shows all visible accounts and leaves terminal meters enabled.

### Several Claude accounts

In Stable, if you use [cswap](https://github.com/realiti4/claude-swap) to manage more than one Claude account, the footer shows every account it manages, each labelled with its alias, shortened to 8 characters, or with `#` and its slot number when it has no alias. The details show the alias and slot together. When there is no room for all of them, a **+N** button lists the rest. Click an account's bars to see its organisation and email.

### Claude usage without cswap

Stable reads Claude’s usage from Claude’s status line when you don’t use cswap. Nightly uses CodexBar instead and doesn’t need the status line. To enable it in Stable:

1. Once you have run Claude Code in a pane, click **Enable usage…** in the footer.
2. Read the prompt. It says Workroom will update `~/.claude/settings.json` to run its status-line wrapper. The wrapper stores only Claude's `rate_limits` data and passes the original status-line input, unchanged, to your current status-line command.
3. Click **Enable**.

Click **Don’t Ask Again** to stop the footer offering it. You can still turn it on later from **Settings ▸ AI Agents ▸ Usage ▸ Claude usage ▸ Enable…**.

To undo it, open the Claude usage details and click **Remove**, which restores your own status line. If Workroom's wrapper is installed but its saved details are gone, the button reads **Repair** instead.

#### Recover your Claude status line {nightly}

In **Settings ▸ AI Agents ▸ Claude status line**, you can check the bridge even if there’s no reading. Nightly shares the bridge with Stable and leaves it alone. Use Stable to make changes.

**Remove** restores the previous setting when Workroom can verify it. **Repair** restores a missing wrapper for an existing installation. If the saved setting is missing or uncertain, check `statusLine` in `~/.claude/settings.json` against a backup. Older versions used the same record for a missing setting and a lost backup.

If `~/.claude` or its settings file is a symbolic link, or if the file has multiple hard links or contains invalid JSON, Workroom leaves it alone. After you restore a regular settings file and your own status line, click **Check Again**.

After **Remove**, the pane and window footers stop showing the bridge’s cached reading. When you enable usage again, Workroom waits for a new reading. Accounts from cswap still appear.

### Codex usage

Codex usage comes from the Codex app server, or from its local session files.

### When there is no reading

If cswap has no reading for one of your Claude accounts, that account shows a grey bar with an exclamation-mark icon, and the tooltip says its usage is unavailable. Click it to see why. An agent with no reading at all is not shown.

## Codex alerts

Codex does not ask Workroom whether it supports program status, so Workroom treats it differently from Claude Code. It alerts you when Codex has been waiting, in the foreground, for about a second, and the alert reaches you 1 to 3 seconds in. See [Notifications](notifications.md#the-alert) for how Workroom folds Codex's own notification into the alert.

## Voice mode

Workroom carries the microphone entitlement macOS needs, so a program in a terminal can use your microphone. Claude Code's voice mode is the main example. The first time a program asks, macOS shows a prompt: **Programs Workroom runs, including terminal commands, repository setup scripts and coding agents, can use your microphone.**

If you do not see the prompt after updating Workroom, close every terminal, quit Workroom, wait about 30 seconds and open it again. Terminals keep running under a helper the previous version started, and new terminals do too while it lives, so opening a new terminal is not enough. If voice still fails, look for Workroom in **System Settings ▸ Privacy & Security ▸ Microphone**. See [Troubleshooting](../help/troubleshooting.md#a-coding-agents-voice-mode-never-asks-for-the-microphone).

> [!NOTE]
> Without the entitlement, macOS refuses microphone access before it ever asks, and voice fails with no prompt and no error.
