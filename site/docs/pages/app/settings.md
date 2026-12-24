---
title: Settings
description: Every setting in the Workroom app, pane by pane, with what each one does.
---

Open Settings with <kbd>⌘,</kbd> (**Workroom ▸ Settings…**), or click the gear at the bottom of the right-hand activity bar. The window has a list of panes on the left. Changes apply straight away, and Workroom remembers the pane you were on.

Nightly only. On a detail page in **Projects** or **Remote Hosts**, click the pane name in the heading to return to that pane.

Settings that belong to one project, such as its run command, are in the [Projects](#projects) pane.

## General

| Setting | What it does |
| --- | --- |
| **Confirm before quitting** | Asks before Workroom quits. It is on by default. |
| **Default project folder** | The folder new projects start in, shown as its full path: where **Clone a repository…** clones to and **Create new directory…** creates in, and where **Choose…** opens in the New Project sheet. Your home folder is the default. **Choose…** picks another, and **Use Home**, shown only then, goes back. See [Add a project](projects.md#add-a-project). |

**Workroom ▸ Confirm Before Quitting** in the menu is the same switch.

In Nightly, even with this switch off, Workroom warns you before quitting if a program opened from another app or an **Investigate** session is still running. This includes tabs in the Quick Terminal.

### Quitting with dev servers running

| Setting | What it does |
| --- | --- |
| **When quitting with dev servers running** | What quitting does to run commands that are still going. **Ask** (the default) asks the first time and keeps your answer. **Keep running** leaves them going, and their tabs reattach when you reopen Workroom. **Stop** stops each one as Stop does, and its tab does not come back. An update always keeps them running. |

The question appears whether or not **Confirm before quitting** is on. See [Quitting with a run going](terminals-and-tabs.md#quitting-with-a-run-going).

### New Workrooms

| Setting | What it does |
| --- | --- |
| **Base branch** | The branch new workrooms start from in every project that sets none of its own. Leave it empty to use `origin`'s default branch. |
| **Close the checklist automatically when done** | Closes a new workroom's checklist a moment after the workroom is ready, instead of waiting for you to click **Done**. |

New workrooms start from `origin`'s copy of the base branch, otherwise the local branch. Write `upstream/main` to start from another remote's branch, such as a fork's upstream. A project's own base branch in [Projects](#projects) wins. The field saves when you press <kbd>Return</kbd> or leave it. See [Projects](projects.md#base-branch) and [Workrooms](workrooms.md#watch-the-steps).

## Notifications

| Setting | What it does |
| --- | --- |
| **Show notifications in the menu bar** | Shows the Workroom notifications item in the macOS menu bar. Its logo turns yellow while anything is pending. |
| **Show unread count in the menu bar** | Shows how many notifications and requests are pending beside the menu bar logo. Off by default. |
| **Notify when a terminal needs me** | Alerts you, and counts it on the Dock badge, when a program in a terminal waits on you. Off keeps the marks but stops Workroom's alerts. The program's own notifications still arrive. |
| **Notify when a terminal finishes** | Alerts you when a program finishes its turn in a terminal you are not looking at. It replaces the program's own notification after its turn. Off, neither notification arrives, and the check mark still shows. |

See [Notifications](notifications.md).

## Appearance

| Setting | What it does |
| --- | --- |
| **Appearance** | **System**, **Light** or **Dark**. System follows macOS. |
| **Themes** | The family your light theme and dark theme both belong to, or **Custom** when they come from different families. Click it to go to [Themes](#themes). |
| **Glass** | Frosts the window: the desktop shows through it, blurred, behind the theme's colours, and the terminals frost with it. A slider from 70% to 100%: lower shows more through, and 100% (the default) is off. The window is opaque in full screen and while **Reduce transparency** is on in macOS's Accessibility settings. |
| **Show tabs in the title bar** | Shows a tab in the title bar for each open workroom, terminal and terminal group. On by default. Off hides them, leaving the buttons beside them (in Nightly, the [title bar buttons](terminals-and-tabs.md#title-bar-buttons)); the sidebar's [Open Tabs view](projects.md#the-open-tabs-view) still lists everything open, and the shortcuts still switch between them. Right-click the title bar and choose **Show Tabs** to do the same. |
| **Show grouped tabs in title bar** | Nightly only. On puts every tab in the title bar, in [one row](terminals-and-tabs.md#every-tab-in-one-row), with each workroom's and terminal group's together after its name. Off gives each workroom, terminal and terminal group one tab in the title bar, with its own tabs in a second row above its panes. On for a new install, and off if you already used Workroom. |
| **Collapse workrooms and groups you're not in** | Nightly only. Folds a workroom's or terminal group's tabs behind its name when you go to a tab outside it, and shows them again when you go back. Workrooms and groups shown side by side stay unfolded together. On by default. Works only with **Show grouped tabs in title bar** on. See [Every tab in one row](terminals-and-tabs.md#every-tab-in-one-row). |
| **Show current working directory on tabs** | Nightly only. Shows the folder a terminal is in after its program on its tab, such as **zsh ~/dev/workroom**. On by default. Off shows **zsh** alone. The tab's tooltip, the pane's own title bar and the sidebar still show the folder. A tab with a name you gave it, or a title its program set, looks the same either way. |
| **Dim unfocused panes** | Shades every pane except the focused one so the active terminal stands out in a split. On by default. |
| **Automatically resize splits evenly** | When you add or close a pane, or drag one to a new place in its split, the panes in its row or column resize to match. With workrooms side by side, every terminal in the window ends up the same size. Off leaves the dividers where you put them. See [Even out a split](splits-and-windows.md#even-out-a-split). |
| **Diff view** | **Unified** or **Side by Side** for diffs you open from now on. A narrow pane always falls back to unified. |
| **Load author avatars** | Fetches author and reviewer avatars from Gravatar and GitHub. Off shows coloured initials only and makes no network request. |

<kbd>⇧⌘L</kbd> (**View ▸ Light Mode** or **Dark Mode**) flips between light and dark without opening Settings.

## Themes

**Appearance** decides which of your two themes is on screen: the light theme while the appearance is Light, the dark theme while it is Dark. Terminals change with it. The Themes pane has the same **Appearance** switch at the top, beside the name of your theme family, or **Custom** when your two themes come from different families.

Under it, two small Workroom windows show your light theme and your dark theme as the app would look, with the name of each. The one on screen says **On screen**. Click a window to browse themes for that side.

Below the windows, choose what to browse, and search by name:

- **Family** lists the theme families, each as its dark theme beside its light one. Choosing one sets both your light theme and your dark theme.
- **Light** lists only light themes. Choosing one changes only your light theme.
- **Dark** lists only dark themes. Choosing one changes only your dark theme.

Each theme shows a few lines of terminal output in its own colours. Your current choice is outlined and ticked. While browsing the other appearance, such as **Light** while the appearance is Dark, a note says **Applies when the appearance is Light**: your choice is saved, and the screen keeps its theme until the appearance changes.

<kbd>⇧⌘K</kbd> (**View ▸ Theme…**) opens a smaller theme picker from the theme button in the activity bar, with the same **Family**, **Light** and **Dark** tabs over a search field. It opens on the tab for the appearance that is showing. <kbd>↑</kbd> and <kbd>↓</kbd> apply the theme as you move, and <kbd>Return</kbd> or <kbd>Esc</kbd> closes it.

The theme button, and the appearance button that switches between System, Light and Dark, sit in the activity bar at the window's right edge, just above the gear. <kbd>⇧⌘K</kbd> opens the picker from there, to the left of the bar, in every window.

Your own Ghostty theme files in `~/.config/ghostty/themes` are listed too, each with a **Yours** label. Workroom puts each file with the light or dark themes by its background colour. A file with the same name as a bundled theme replaces it. A file Workroom can't read is not listed.

A family is hidden from **Family** while one of its two themes isn't on its own side, for example when a dark file of yours replaces its light theme. You can still choose its other theme on its own.

If your light theme is missing, or is now a dark theme, Workroom shows **Workroom Light** in its place. If your dark theme is missing, or is now a light theme, it shows **Workroom**. The window for that side says so beside the theme's name. Your choice is kept, so the theme comes back when its file does.

### Favourite themes

Star the themes and families you come back to. Each theme and family has a star at the end of its name: it shows while you point at the theme, and stays filled on a favourite. Click it, or choose **Add to Favourites** from the theme's right-click menu, to star or unstar a theme without choosing it. <kbd>⌘D</kbd> stars or unstars the theme you're on: the highlighted one in the <kbd>⇧⌘K</kbd> picker, or your current choice in the Themes pane. A theme is starred by its name, on whichever side it's on, and a family is starred apart from its themes.

The star at the end of the search field, or <kbd>⌘F</kbd>, lists only your favourites, on whichever of **Family**, **Light** or **Dark** you're browsing, and together with the search. The Themes pane and the <kbd>⇧⌘K</kbd> picker share it, and it stays on until you turn it off. A theme you unstar while only favourites are listed stays in the list until you change tab or search, so you can star it again. With no favourites on a tab, the list says so and offers **Show All Themes**.

A favourite whose theme file goes missing keeps its star, and is listed again when the file comes back.

## Terminal

| Setting | What it does |
| --- | --- |
| **Copy on select** | Copies whatever you select in a terminal to the clipboard. On by default. |
| **Confirm before closing a terminal** | Asks before closing a terminal, because that ends its shell and anything running in it, with no undo. |
| **Open file paths in** | In the stable release, choose **Default App** or an installed editor for <kbd>⌘</kbd>-clicked files. Nightly removes this setting. Files open in [file tabs](terminals-and-tabs.md#open-file-paths-in-a-file-tab). |

### Font and cursor

The top of the Terminal pane shows a few lines of terminal in your theme, set the way your terminals will be, with your cursor. Changes reach every open terminal straight away.

| Setting | What it does |
| --- | --- |
| **Font** | The terminal's font: **JetBrains Mono (Built-in)**, or any monospaced font installed on your Mac. |
| **Weight** | How heavy the text is, from the weights the font has. A variable font offers every step from Thin to Black that it covers. Bold text is drawn heavier still. |
| **Style** | **Normal** or **Italic** for the terminal's text. Text a program makes italic stays italic, and bold text follows the weight and style too. Unavailable for a font with no italic. |
| **Size** | The font size in points, from 6 to 72. 13 by default. |
| **Line height** | The space each line takes, from 0.8 to 2 times the font's own. |
| **Shape** | The cursor's shape: **Automatic**, **Block**, **Bar**, **Underline** or **Hollow Block**. Automatic shows a bar at the shell prompt and a block elsewhere. |
| **Blink** | Makes the cursor blink. On by default. |
| **Restore Defaults** | Puts the font and cursor back as they were. |

Programs such as Vim can still change the cursor while they run. With a chosen shape, the shell no longer switches the cursor to a bar at its prompt. At the prompt, a chosen shape and blinking apply to terminals you open after changing them. Remote workrooms keep a blinking bar at their prompt.

### Report terminal as Ghostty

Off by default. New terminals set `TERM=xterm-256color`, which every Mac, server and container knows, so `top`, `sudo vim` and `ssh` to any server work as they do in Terminal. Programs still see `COLORTERM=truecolor` and `TERM_PROGRAM=ghostty`, so full colour and Ghostty detection are unchanged.

On, new terminals set `TERM=xterm-ghostty`. Programs that look a terminal up by that name, tmux among them, then use what Ghostty adds: full colour without a tmux setting, curly and coloured underlines, and synchronized output. The `xterm-ghostty` entry only exists on this Mac, so macOS's `top`, editors under `sudo`, and `ssh` to a server without the entry stop working. See [`top` says "Error opening terminal: xterm-ghostty"](../help/troubleshooting.md#top-says-error-opening-terminal-xterm-ghostty).

The setting applies to terminals you open after changing it. Remote workrooms don't use this setting. They use `xterm-ghostty` once Workroom has installed its entry on the remote machine, and `xterm-256color` until then.

### Resume programs after a restart

On by default. When your Mac restarts or Workroom's daemon stops unexpectedly, programs that support it, such as Claude Code, come back where they were. A terminal you end yourself, by closing its tab or typing `exit`, doesn't come back. See [Programs that resume after a restart](terminals-and-tabs.md#programs-that-resume-after-a-restart).

While it's on, Workroom keeps a hook in Claude Code's settings that lets a Claude Code conversation come back, and takes it out when you turn it off. See [Carry on a Claude Code conversation after a restart](coding-agents.md#carry-on-a-claude-code-conversation-after-a-restart).

Off, a terminal whose session is gone gets a new shell, and a remote workroom's says it has ended, as they did before programs resumed. Terminals you open while it's off can't say how to resume. One opened while it was on still can, and comes back once you turn it on again. A terminal that got a new shell while it was off doesn't bring its old program back later.

The setting applies to terminals you open after changing it, and to a terminal whose session is gone when it comes back. It's set on each Mac: in a remote workroom, it follows the setting on the Mac whose terminal started the session.

### Stop Detached Terminals…

The **Stop Detached Terminals…** button counts the background terminals that no open tab is attached to and asks before it stops them. The note under it explains that terminals keep running after you quit and reattach when you relaunch, and that run commands do too unless you choose to stop them. See [Terminals and tabs](terminals-and-tabs.md#detached-sessions).

### Quick Terminal

| Setting | What it does |
| --- | --- |
| **Slides in from** | The screen edge the Quick Terminal slides in from: **Top** (the default), **Bottom**, **Left** or **Right**. It sits centred along that edge until you drag it somewhere else. Dragging it to another edge changes this setting too. |
| **Slide away when it loses focus** | Hides the Quick Terminal when you click another window or switch to another app. On by default. Off leaves it up until you press its shortcut. With it off, the shortcut brings a Quick Terminal that shows behind another app or window forward, and slides it away only once it has focus. |
| **Starting folder** | The folder the Quick Terminal's new shells start in. **Choose…** picks one, and **Use “New terminals open in”**, shown only then, goes back. Without one it follows [**New terminals open in**](#terminals-with-no-project). |

A Quick Terminal that is only hidden keeps its shells, so a new folder applies from the next new tab. Its global shortcut is <kbd>⌥§</kbd> by default. Change it in [Shortcuts](#shortcuts). See [Terminals and tabs](terminals-and-tabs.md#quick-terminal).

### Terminals with no project

| Setting | What it does |
| --- | --- |
| **New terminals open in** | The folder a new terminal with no project starts in, a standalone terminal's, or a terminal group's or the Quick Terminal's when it has no starting folder of its own, shown as its full path. Your home folder is the default. **Choose…** picks another, and **Use Home**, shown only then, goes back. If the folder is gone, it opens in your home folder. |

## Editor {nightly}

How file tabs show text. These are the editor's own: the Terminal pane's font, size and cursor don't change them. A preview shows a few lines of code in your theme, set the way file tabs will be, with your cursor. Changes reach every open file tab straight away.

| Setting | What it does |
| --- | --- |
| **Open text files in Workroom** | Makes Workroom the app macOS opens text and source code files with, so Finder and the `open` command open them in a file tab. Off by default. See [Open text files from Finder](terminals-and-tabs.md#open-text-files-from-finder). |
| **Font** | The font file tabs show text in: **JetBrains Mono (Built-in)**, or any monospaced font installed on your Mac. |
| **Size** | The font size in points, from 6 to 72. 13 by default. |
| **Line height** | The space each line takes, from 0.8 to 2 times the font's own. |
| **Shape** | The cursor's shape: **Bar**, **Block**, **Underline** or **Hollow Block**. A block shows the character under it in the background's colour. |
| **Blink** | Makes the cursor blink. On by default. |
| **Wrap long lines** | Wraps lines longer than the tab is wide, rather than scrolling sideways to them. On by default. View ▸ Soft Wrap changes it for one file tab. |
| **Open Markdown files as** | **Preview**, the rendered page, or **Source**, the Markdown text. Preview by default. Each tab's Source and Preview switch still changes that tab. |
| **Restore Defaults** | Puts the font, size, line height, cursor and wrapping back as they were. |
| **Indent using** | **Detect**, **Tabs** or **Spaces**: what <kbd>Tab</kbd> and **Editor ▸ Indent** add. **Detect**, the default, follows the lines the file already has, else the file's language. |
| **Indent width** | How many columns one indent level is, from 1 to 8, or **Detect**, the default. |
| **Tab width** | How many columns wide a tab character is drawn, from 1 to 8. 4 by default. Diffs draw tabs at the same width. |
| **Trim trailing whitespace** | Saving takes the spaces and tabs off the end of every line. Off by default. |
| **Insert final newline** | Saving ends the file with a line break when it doesn't end with one. Off by default. A final line break is never taken away. |
| **Auto save** | When file tabs save their changes without <kbd>⌘S</kbd>. **Off**, the default, saves only when you choose **File ▸ Save**. **After Delay** saves a file once you stop typing for the delay below. **On Focus Change** saves a file when its tab loses the keyboard to another tab, pane, window or app, and closing its tab or window saves it without asking. **On Window Change** saves every file when you switch to another window or app. A file changed or deleted on disk isn't saved on its own. |
| **Delay** | Shown for **After Delay**: how long after your last edit a file saves, in milliseconds, from 100 to 600,000. 1000 by default. Trimming trailing whitespace leaves the line you're typing on alone, and no final line break is added after the cursor, until you choose **File ▸ Save**, the tab loses the keyboard or you switch window or app. Nothing saves while you're composing text with an input method. |

A workroom's `.editorconfig` overrides the indentation and on-save settings. See [Indentation](inspector.md#indentation).

<kbd>⌘+</kbd> and <kbd>⌘-</kbd> make one file tab's text larger or smaller, and <kbd>⌘0</kbd> returns it to the size set here. See [Reading a file](inspector.md#reading-a-file).

## Shortcuts

Every Workroom shortcut, grouped by what it acts on, with the global shortcuts first: **Show/Hide Workroom** (<kbd>⌘§</kbd>) and **Quick Terminal** (<kbd>⌥§</kbd>), which work from any app. While **Agents** is on in [Labs](#labs), **Agents Panel** (<kbd>⌥⌘A</kbd>) joins them. Each row can be recorded, reset to its default or removed, and the search field finds a shortcut by its name, by what it does or by its keys. **Workroom ▸ Keyboard Shortcuts…** and **Help ▸ Keyboard Shortcuts…** open this pane. See [Keyboard shortcuts](../reference/keyboard-shortcuts.md) for the defaults and the rules for recording.

## AI Agents

| Setting | What it does |
| --- | --- |
| **Investigate with** | The agent the **Investigate** button opens: **Auto (Claude, else Codex)**, **Claude** or **Codex**. The diagnosis itself always uses Claude Code. |
| **Diagnose automatically** | Runs the diagnosis as soon as a command fails, instead of waiting for you to ask. |
| **Redact obvious secrets before sending** | Masks obvious secrets in a failed command's output before it goes to the agent. Best-effort, not a guarantee. |

See [Coding agents](coding-agents.md#diagnose-a-failed-command).

### Usage

| Setting | What it does |
| --- | --- |
| **Show in the window footer** | Shows every coding agent's usage in the footer of the window. On by default. |
| **Show in the pane footer** | Shows usage at the bottom of the terminal while a coding agent runs there. Off by default. In Nightly, this is called **Show in the terminal footer**. |
| **CodexBar** | Nightly only. Finds CodexBar 0.87.0 or newer, which Nightly uses for all usage readings, with **Get CodexBar for free**, **Locate CodexBar…** and **Check Again**. Stable reads usage itself. |
| **Claude usage ▸ Enable…** | In Stable, turns on Claude status-line readings after you chose **Don’t Ask Again** on the footer’s **Enable usage…** prompt. Nightly leaves your Claude status line alone and reads usage from CodexBar. |

See [Coding agents](coding-agents.md#usage).

### Workroom skill

| Setting | What it does |
| --- | --- |
| **Install the Workroom skill for Claude Code and Codex** | Adds a skill that teaches Claude Code and Codex the `workroom` commands for driving your other terminals to their skill folders, `~/.claude/skills` (or `$CLAUDE_CONFIG_DIR/skills`) and `~/.agents/skills`, on this Mac and on each host, and removes it when turned off. A host gets it, or loses it, after Workroom next connects to it. A line under the setting says when a skill was left alone or failed, on this Mac or a host. Off by default. |

See [Drive terminals from agents and scripts](../guides/drive-terminals-from-agents-and-scripts.md#teach-your-coding-agents).

## Projects

The pane lists your projects. Click one to open its settings, and the back button to return to the list. They are its run command, its base branch and its boxd and exe.dev options. The gear on a project row in the sidebar, and **Project Settings…** in its right-click menu, open this pane on that project. A text field saves when you press <kbd>Return</kbd> or leave it. See [Project settings](projects.md#project-settings).

## Remote Hosts

The pane lists the remote providers: boxd, exe.dev and Railway. Click one to open its page, and the back button to return to the list. Railway's row shows a warning when a create may have left a sandbox behind.

A provider's page holds what Workroom creates each of its new workrooms' hosts with. Railway's page also has **Set Up Railway…**, to sign in, pick a workspace or sign out. Existing workrooms keep the host they were made with. Every provider is listed whether or not you have set it up, and each setting saves as you change it. Each page's **info** link opens [Choose a host's image and size](../remote/overview.md#choose-a-hosts-image-and-size). In a list, the provider's own default is marked **(default)**, and choosing it leaves the choice to the provider. Where the provider doesn't say what its default is, the list shows **Provider default** instead.

| Setting | What it does |
| --- | --- |
| **Snapshot** (boxd) | A snapshot of one of your boxd machines to start new machines from. Pick one from the list, or type a name. A name that the boxd account you're signed in to doesn't have shows a warning, whose **help** link opens [Start from a snapshot](../remote/boxd.md#start-from-a-snapshot). Empty, new machines start fresh. |
| **Size** (boxd) | One of boxd's sizes, up to your org's limit per machine. Your org's default size is marked **(default)**. A machine made from a snapshot keeps the snapshot's size, so this is off while a snapshot is set. |
| **Custom image** (exe.dev) | The container image new VMs start from, with its registry: a name without one, such as `boldsoftware/exeuntu`, is looked up on Docker Hub. Empty, exe.dev uses its own `ghcr.io/boldsoftware/exeuntu`. |
| **CPU**, **Memory**, **Disk** (exe.dev) | The size of new VMs, up to what your plan allows. exe.dev's default CPU and your plan's default disk are marked **(default)**. If Workroom can't read your plan, these are text fields. |

A project can choose its own in [Projects](#projects), and one create can choose its own. See [Choose a host's image and size](../remote/overview.md#choose-a-hosts-image-and-size).

## Labs

Features that are still being built. They're experimental, so they may change or be removed, and may have rough edges. Each one has its own switch, off until you turn it on, and applies to every window.

| Setting | What it does |
| --- | --- |
| **Agents** | See every coding agent at a glance, and answer its requests. Turning it on adds [the Agents view](agents-view.md#the-agents-view) to the sidebar, the Agents tab (<kbd>⇧⌘A</kbd>) and <kbd>⌥⌘A</kbd>. It installs nothing until you ask. |
| **Hooks** | Under the Agents switch: whether Workroom's hooks are installed on this Mac, with **Install** and **Remove**. See [Agent hooks](#agent-hooks). |

### Agent hooks

Workroom's hooks tell the Agents tab what Claude Code and Codex are doing, including the current tool, subagents and last prompt. Once Agents is on, the Agents tab offers to install them. **Install** there or in Settings ▸ Labs installs them on this Mac now and on each remote host as Workroom connects to it. × dismisses the offer. It comes back only if the hooks are removed.

Nightly only. **Install** covers all supported programs at once. It also installs a shared extension for Pi and Oh My Pi with `pi install` and `omp plugin install`. In Workroom terminals, the extension reports what both programs are doing and lets you [answer Oh My Pi approvals](agents-view.md#answer-a-coding-agents-request). Oh My Pi waits for the full batch of tasks before starting any of its subagents. They can still run in parallel.

In other terminals, the extension keeps a reopened transcript open read-only so Workroom can list it under [Running elsewhere](agents-view.md#running-elsewhere). It sends no prompts, tool calls or approvals to Workroom and creates no tracking files.

Workroom installs one plugin with each program's own plugin commands (`claude plugin`, `codex plugin`), which record it in their own config. It never edits your Claude Code or Codex settings files. Codex asks you to review new hooks once: run `/hooks` in Codex and approve Workroom's. Workroom updates rarely change them, so you're seldom asked again; when one does, Codex asks you to review them once more.

Settings ▸ Labs shows, under the Agents switch, whether each program has the hooks on this Mac: **Installed**, **Not installed**, **Not on this Mac** (the program isn't on your `PATH`, or its config folder isn't there) or **Failed**, with why. **Install** is there until you've chosen it, even when none of the programs are on this Mac, so you can install the hooks for programs you run only on remote hosts.

- **Remove** takes the hooks away from this Mac and every host, for every Workroom app (a stable, a Nightly and a Dev app share them). A host that isn't connected loses them the next time Workroom connects to it. It shows while the Agents switch is off too.
- **Turning Agents off** with the hooks installed asks first. It removes this app's hooks from this Mac and every host, and any request waiting for your answer goes back to its terminal. If another Workroom app on this Mac still uses them, the confirmation names it, and they stay installed for it; **Remove** takes them away for every app. Turning Agents on again installs nothing until you ask.

If a program can't be found but its config folder is still there, the hooks may still be installed in that profile. Labs says so under the switch, **Remove** stays, and Workroom tries again the next time it opens.

A host where the hooks couldn't be installed or removed says so under the switch, naming the host; it never stops Workroom connecting to the host, and a removal is tried again at its next connect.

## About

| Setting | What it does |
| --- | --- |
| **Version** | The version you are running. |
| **View release notes** | Opens the releases page on GitHub. |
| **Repository on GitHub** | Opens the Workroom repository. |
| **Check for Updates…** | Checks for a newer version now. |
| **Automatically check for updates** | Lets Workroom check in the background. |
| **Release channel** | **Stable** or **Pre-release**. The Nightly app does not show it, because its channel is fixed. |

See [Updates and release channels](updates-and-channels.md).

### Daemon {nightly}

Workroom's daemon runs your terminals and the app's repository reads in the background. Its row says whether it is running, with **Restart…** beside it. When none is, Workroom starts one as you open a terminal.

**Restart…** restarts it, as **Workroom ▸ Restart Daemon…** does. Use it when terminals, the Changes view or the Agents view are stuck. See [Terminals or repositories are stuck](../help/troubleshooting.md#terminals-or-repositories-are-stuck).

Workroom asks before every restart. While it runs, the Restart row shows its progress, and then how it went, until you click **Done**. From the menu, the same progress and result show in an alert on the window.

The daemon hands your terminals to the new one when it can, so nothing is lost. When it can't, for example because a repository command is still running or the daemon isn't answering, Workroom asks again before ending them. The question says why, and what happens to the terminals open in Workroom: coding agents that resume, terminals that start a new shell, and run commands that stop. Coding agents resume only while [Resume programs after a restart](#resume-programs-after-a-restart) is on. A terminal that had already lost its session opens again after the restart, and a run tab stays stopped. If ending the terminals fails, Workroom still reconnects, and once a daemon answers it opens those terminals again. Terminals on remote hosts are not touched.
