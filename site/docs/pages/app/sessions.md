---
title: Sessions
description: What comes back when you reopen Workroom or restart your Mac, and how to find, attach and stop terminals running with no tab.
---

<!-- stable -->

Workroom's daemon holds each terminal's [session](../learn/terminals-that-keep-running.md#session), so terminals keep running when you quit. A workroom's terminals, standalone terminals, terminal groups and the Quick Terminal all work this way. For run commands, see [Quit with a run going](run-command.md#quit-with-a-run-going).

> [!NOTE]
> Before Workroom 3.0 this was a setting named **Persist sessions**. It is gone, and terminals always survive a quit.

Nightly only. Workroom no longer reconnects to terminals still running under the session helper from Workroom 2.0.0 or earlier. If you still have one open, save your work before updating. Terminals started in Workroom 2.1.0 or later are unaffected.

## When you reopen Workroom

Visible panes reconnect straight away. Hidden tabs reconnect gradually after the window appears. Their commands keep running throughout.

### Images

Programs that use the Kitty graphics protocol, such as `kitten icat`, work in local and remote terminals. An image on screen comes back when you reopen Workroom, when a remote terminal reconnects, and after a background update. It follows the text, so a large image can take a moment on a slow connection. If its top has scrolled off, the part still on screen comes back.

These images don't come back:

- Images in scrollback.
- Images behind a full-screen program.
- Images sent by file path, temp file or shared memory, rather than directly.
- Images over 32 MB once decoded. During an update, a very large image that doesn't compress can be lost too.

## Programs that resume after a restart

After a restart of your Mac, or a crash of the daemon, a terminal can [resume](../learn/terminals-that-keep-running.md#resume) its program, in the folder the program was in. Turn this off with **Resume programs after a restart** in [Settings ▸ Terminal](settings.md#resume-programs-after-a-restart).

Claude Code resumes through a hook Workroom adds to its settings: see [Coding agents](coding-agents.md#carry-on-a-claude-code-conversation-after-a-restart). To make a program of your own resume, see [Make your own program resume after a restart](../guides/make-your-program-resume.md). For a remote workroom, see [Reconnecting](../remote/reconnecting.md#programs-that-resume-after-the-host-restarts).

### What the terminal says

| It says | What happened | At the next restart |
| --- | --- | --- |
| **Resumed** and the program's name, such as **Resumed Claude Code** | The program started | It resumes again while it is running |
| **Couldn't resume** and the program's name | The program couldn't start, or exited with an error within 5 seconds | Workroom has forgotten it |
| That it's a new terminal | The program never got to start. See [When a program doesn't start](#when-a-program-doesnt-start) | It depends on why |

The resumed program runs as a job of the terminal's shell, as if you had typed it: <kbd>⌃Z</kbd> suspends it, and `fg` brings it back. Its command line never goes into your shell's history. When you quit it, you are at a shell prompt in its folder.

### What doesn't resume

- A terminal that was stopped, or whose shell exited, while the daemon kept running. It opens a new shell, and Workroom forgets the program.
- A program whose folder is gone. If the program didn't say which folder it was in, it resumes in the terminal's last folder.
- A program in a shell other than zsh or bash, such as fish, or in macOS's own `/bin/bash`. The terminal says it's a new terminal, and Workroom forgets the program.
- A run tab. It comes back stopped, and <kbd>⌘R</kbd> starts it again.

### When a program doesn't start

The program starts once your shell has run its startup files, however long they take. An early prompt, such as Powerlevel10k's instant prompt, doesn't stop it, and nor does a startup file that asks for a passphrase or a background update of the daemon.

| What your startup files do | What happens |
| --- | --- |
| Skip Workroom's part of the shell's startup | The terminal says it's a new terminal when the prompt shows, and Workroom forgets the program. If Workroom can't see the prompt, it waits 30 seconds |
| End in another program, such as `exec tmux` or `exec fish` | The same, when that program shows its prompt or after 30 seconds |
| Stop the program starting some other way, such as resetting `precmd_functions` | After 45 seconds the terminal says it's a new terminal, but Workroom keeps the program and tries again at each restart. If it starts late, the terminal says **Resumed** |

Closing the tab always forgets the program.

### Hidden tabs

Hidden tabs resume as they reconnect, so their marks in the sidebar come back without you opening each one. A remote workroom's hidden tab that you haven't opened since its host restarted resumes when you open it. Waiting avoids waking a sleeping host or starting a stopped container.

## Who is attached to a terminal

Each tab or split showing a terminal is a client of it, on this Mac or, for a remote workroom, on another one. The terminal takes the size of the client you last typed or clicked in.

Run [`workroom sessions --clients`](../cli/workroom-sessions.md) to list each terminal's clients: the Mac each is on, how long ago it attached, its size, which one the terminal's size follows, and whether it still answers. Scripts can follow them with [`workroom events --type client.attached,client.detached`](../cli/workroom-events.md). See [the client object](../reference/terminal-api.md#the-client-object).

## Detached sessions

A detached session runs in the background with no tab showing it, in any window. When the current workroom has some, a button with a stack icon and a count appears at the right of the pane footer.

Click it to see **Detached terminals**. Each row shows the terminal's title and folder, and three buttons:

- **Active tab** attaches the session to the tab you are in. It is off until that tab has a terminal.
- **New tab** opens the session in a new tab.
- **Stop** ends the session and anything running in it.

**Settings ▸ Terminal ▸ Stop Detached Terminals…** counts the ones no open tab is attached to, then asks before it stops them all.

### In a remote workroom

The list holds the sessions on the workroom's host that no tab shows, on this Mac or another. It leaves out the run command.

Workroom checks every 30 seconds while it is connected, so a session another Mac lets go shows up within half a minute. If that Mac goes to sleep or loses its network, it takes about a minute and a half. When it comes back, its tab carries on with the session, unless you stopped it.

The list is empty while the host is asleep, stopped or out of reach. Checking never wakes or starts the host.

Each account on a host has its own daemon, so another user of the host never sees your sessions. Anyone who can sign in as you can.
