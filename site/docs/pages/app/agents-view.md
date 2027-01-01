---
title: Agents
description: See coding agents in every window and on every host, answer requests, send replies and resume past conversations.
---

While **Agents** is on in [Settings ▸ Labs](settings.md#labs), Workroom lists every coding agent it can see in one place: what each one is working on, where it runs, what it's doing right now, and anything it needs from you. [Workroom's hooks](settings.md#agent-hooks) tell it more of what Claude Code and Codex are doing, and let you answer their requests from Workroom.

Nightly only. The same [Install](settings.md#agent-hooks) adds an extension for Pi and Oh My Pi. It shows each agent's last prompt, current tool and subagents. You can also answer Oh My Pi approvals in Workroom.

## The Agents view

While **Agents** is on in [Settings ▸ Labs](settings.md#labs), the [sidebar's bar](projects.md#open-tabs-and-projects) has a third tab after **Projects**: the sparkles-on-stacked-cards icon is the **Agents** view, which lists every coding agent in every window and on every host. Choosing it changes only the sidebar. Its dot means a coding agent is waiting for you. **View ▸ Sidebar ▸ Agents** (<kbd>⌃⌘A</kbd>) shows it too.

Its first row, **Overview**, goes to the window's **Agents** tab, and stays highlighted while that tab is the one you're on. **Go ▸ Agents** (<kbd>⇧⌘A</kbd>) does the same from anywhere, and so does the **Agents** button at the top of the [activity bar](inspector.md#open-the-inspector) at the window's right edge. None of them changes the sidebar's view. When the Agents tab is already the one you're on, they do nothing.

### The agent card and the peek {nightly}

Rest the pointer on a row in the Agents view to open its **agent card** beside the sidebar. Move the pointer into the card to read it or answer a request. The card stays open until you move off both the row and the card. Move to another row to see its card right away.

A card that needs you shows the whole request and its answers (**Allow**, **Always Allow**, **Deny**, or a question's options). A working agent's card shows its to-do progress, its subagents and the last lines of its screen; a finished one, its final message, what it changed and its pull request, with **Open PR**; an idle one, its background shells; a failed one, its error. Every card ends with your last prompt and where the agent runs. On a host whose link is down the card says **May be out of date**, and its screen is marked **Not live**.

Click the card or its row to go to the terminal. Answering a request in the card leaves it open without switching terminals. Press <kbd>Esc</kbd> or scroll the list to close it.

Hold <kbd>⌥</kbd> to grow the card into the **peek**: the agent's whole screen as it is now, read about once a second, without going to its terminal. Let go and it shrinks back. Click **More of the screen** at the foot of the card for the same. **View ▸ Sidebar ▸ Agents** (<kbd>⌃⌘A</kbd>) gives the Agents view's list the keyboard; a click on the bar's **Agents** tab leaves it where it is. While the list has the keyboard, <kbd>↑</kbd> and <kbd>↓</kbd> choose a row and open its card, <kbd>Space</kbd> switches the peek on and off, and <kbd>↩</kbd> goes to the chosen row's terminal. With VoiceOver, a row's actions offer the card's answers, **Open PR** and **Read Screen**, which reads the last lines of its screen.

## Where the Agents tab goes

The Agents tab is a tab like any other, and a window has at most one. When the window has none, <kbd>⇧⌘A</kbd> opens one as a tab of its own in the title bar, like a [standalone terminal](standalone-terminals.md#terminals-with-no-project), listed in the sidebar's **Open Tabs** view. When it has one, <kbd>⇧⌘A</kbd> goes to it wherever it is, and brings its window forward when it is in a window of its own.

You can put it anywhere a terminal goes:

- Drag it along a tab strip, or beside another pane to show the two side by side.
- Drag it onto another workroom on this Mac, a terminal group, or the title bar, or use **Move to…** in its tab's menu. A [remote workroom](../remote/overview.md) keeps its tabs on its host, so the Agents tab can't move into one, as a terminal on this Mac can't.
- In Nightly, with [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), dragging it along the title bar changes only its place there. To take it out of a workroom or group, use **Move to…**, or drag it onto the **Open Tabs** tab at the top of the sidebar.
- Drag it out of the window, or use **Move to New Window**, to give it a window of its own.
- Move it into the [Quick Terminal](quick-terminal.md), to see your agents from any app.

Moving it into a window that already has an Agents tab closes that window's own, since both show the same list. On its own in the title bar, it groups as a standalone terminal does: <kbd>⌘D</kbd> puts a new terminal beside it in a new group, and dropping a terminal onto it asks for the group's name. In Nightly, <kbd>⌘D</kbd> makes no group: it opens a standalone terminal beside it. With [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), only its row in **Open Tabs** takes a terminal. It runs nothing, so closing it, or a window that holds it, never asks first. With **Show tabs in the title bar** off in [Settings](settings.md), reach it from its row in **Open Tabs**, from **Overview**, or with <kbd>⇧⌘A</kbd>.

Its tab shows how many coding agents need you, in the waiting colour, so you see it from another tab or workroom. It keeps its grouping, its folded groups and where it is scrolled wherever you move it, and comes back where it was when you relaunch. **Go ▸ Back** and **Forward** step to it as they step to any tab.

Turn **Agents** off and all of it goes, in every window at once: a window on the Agents view switches to **Open Tabs**, and every Agents tab closes.

## The Agents tab

The tab's header shows how many coding agents need you, have failed, are working and have finished, then **By status** and **By project**, which group the rows, and the filter.

- **By status** lists **Needs you**, **Failed**, **Working**, **Finished**, **Idle** and **Ended**, then [Running elsewhere](#running-elsewhere). The agent that has waited longest comes first in Needs you; in every other group the most recent change comes first.
- **By project** lists a group per project, by name, with agents in no project after them, then the same **Ended** and **Running elsewhere** as By status, folded and counted the same way. An ended conversation is listed in Ended, not under its project.

A row says what its agent is doing right now when that adds to its group's name: the tool it runs, its message, or what it waits for. Between two tools, a working agent's row keeps the last tool it ran, dimmed; VoiceOver and the Agents panel's list say **Last ran** before it. Under a project heading, or while the pointer holds a row under its previous status, a row with nothing more to say says **Working**, **Finished its turn** or **The program reported an error**. Nightly only.

A Claude Code turn that ends with a background subagent still running stays in **Working** until the subagent ends: it wakes Claude Code with a turn of its own. Background shells don't, since a dev server or a watcher may never end, so an agent that left only shells running is **Finished**, then **Idle**, and its row names them on a line of its own: "2 shells running: npm run dev, Watch PR 847's checks".

Ended and Running elsewhere start folded. Click a group's heading to fold or open it. **Clear All** in Finished marks every finished agent as seen, and they move to Idle. The tab keeps its grouping and which groups are folded.

While the pointer is over the list, its rows hold still, so a row never moves out from under a click. They take their new order when the pointer leaves.

| Key | What it does |
| --- | --- |
| <kbd>↑</kbd> <kbd>↓</kbd> | Select a row, in the groups that are open. |
| <kbd>↩</kbd> | Go to the selected row's terminal. On an ended session whose terminal has closed, resume it. |
| <kbd>1</kbd> <kbd>2</kbd> <kbd>3</kbd> | Answer the selected row's request. |
| <kbd>Tab</kbd> | Open the selected row's reply field. |
| Typing | Filter the rows. <kbd>↓</kbd> goes back to the list, <kbd>↩</kbd> opens the first match and <kbd>Esc</kbd> clears the filter. |

The filter looks in titles, projects, workrooms, terminals, programs, messages, background shells and prompts.

## The Agents panel

Press <kbd>⌥⌘A</kbd> from any app to bring up the **Agents** panel over it, near the top of the screen your pointer is on. **Go ▸ Agents Panel** opens it too, and so does **Show All Agents…** at the foot of **Waiting for you** in the menu bar's list.

The filter at the top takes your typing at once, and shows how many coding agents need you, are working, have finished and have failed. On the left are the coding agents, grouped by status, the one that has waited longest first. On the right is the one you've chosen: what it's working on, where it is, what it's doing right now, and its terminal's screen, read about once a second while it's chosen. Under the screen are its answers, if it's waiting for one, and **Go to Terminal**.

| Key | What it does |
| --- | --- |
| <kbd>↑</kbd> <kbd>↓</kbd> | Choose a coding agent. |
| <kbd>↩</kbd> | Bring Workroom forward to its terminal. A session no tab shows opens in a new tab. |
| <kbd>1</kbd> <kbd>2</kbd> <kbd>3</kbd> | Answer it, with its first, second or third answer. Once you type in the filter, digits type there instead, until you choose again with <kbd>↑</kbd> or <kbd>↓</kbd>. |
| <kbd>Esc</kbd> | Close the panel and go back to the app you were in. |

Clicking another window closes it too. Change or remove <kbd>⌥⌘A</kbd> in [Settings ▸ Shortcuts](settings.md#shortcuts). With **Agents** off in Labs, the panel and its shortcut are gone.

## Answer a coding agent's request

With [Workroom's hooks](settings.md#agent-hooks) installed, you can answer a permission request or question from Claude Code or Codex without switching to its terminal:

- **The Agents tab**: the waiting row's buttons, or <kbd>1</kbd> <kbd>2</kbd> <kbd>3</kbd> on the selected row.
- **The Agents panel**: the buttons under the chosen agent's screen, or <kbd>1</kbd> <kbd>2</kbd> <kbd>3</kbd>.
- **The notification**: the "needs you" banner offers **Allow** and **Deny**, or a question's options when it has three or fewer. A question with more offers only the banner's click, which opens its terminal. Answering from the notification doesn't bring Workroom forward.

A permission offers **Allow** and **Deny**. When available, **Always Allow** (or **Allow All Edits** for an edit) lasts for the rest of the session only and is never written to your settings. When it covers more than this one request, such as every `git commit` command, the rule shows beside the button ("covers Bash(git commit:*)") and in its tooltip. The notification never offers Always Allow because there's no room to show what it covers. A question offers its options.

The row and the panel show the request on one line. Click **Show the whole request** beside it to see the command, an edit's old and new text, or a patch. You can select and copy it. Workroom shows the first 16 KB of a very long request and says when it has cut one.

Nightly only. For Oh My Pi, **Show the whole request** shows the text of its approval dialog. **Always Allow** appears only when that dialog lets you approve the tool for the session, for example "covers bash for this session". Use the terminal to remember a file or folder, answer a provider's safety check or approve a call in a restricted folder. Pi has no permission prompts of its own.

A request waits in Workroom only while a Workroom app with **Agents** on in Labs is connected to the agent's host. With none, such as when only an app with Agents off has the terminal open, the agent's own prompt asks at once.

Nightly only. Codex shows its permission prompt when its terminal has keyboard focus. Claude Code does the same when it asks to subscribe to MCP events. You can answer other Claude Code requests in either place.

If the terminal is in the background, you can answer in Workroom. Once the agent shows one of these prompts in the terminal, Workroom removes the answer buttons on every Mac. Switching away doesn't bring them back. Requests from `codex exec` or an agent running inside another agent stay in Workroom.

The first answer wins, from any window, the notification or another Mac, and every other surface's buttons go away as it lands. Answering in the terminal instead takes them away too. A question with several parts, or several choices, is answered in its terminal: Workroom offers no answers for it, only the way there (click its row in the Agents tab, or **Go to Terminal** in the panel). A host running an older Workroom can't take answers, so its agents offer only the way to their terminal until it's updated.

In the Agents tab, clicking a row, or pressing <kbd>↩</kbd> on the selected one, goes to its terminal; right-click it for **Go to Terminal** too. A row carries no button for it.

## Reply in your own words

In the Agents tab, press <kbd>Tab</kbd> on the selected row, or click the reply button that shows at the end of a row's first line as you point at it (or **Reply…** when you right-click it), and a reply field opens under the row. The panel has one under the chosen agent's screen. Type, then press <kbd>↩</kbd>: Workroom types your words into the agent's terminal and presses Return, as [`workroom send --enter`](../cli/workroom-send.md) does. It works with no tab open, and for an agent on a connected host. Replying doesn't bring the terminal forward or clear its mark; the row updates as the agent picks up your reply.

While the agent waits on a request, its buttons are how to answer it: the tab's row offers no reply, and the panel's field is off and says **Answer the request first**. Keys you type in a reply stay in it, so a digit never answers a request. <kbd>Esc</kbd> closes the tab's reply field and hands the keys back to the list, or in the panel, to its filter.

## Ended and past conversations

When a conversation ends, or its terminal closes, it moves to **Ended**, folded at the foot of the Agents tab and the Agents view with how many it holds. A conversation whose terminal has closed stays there, even after you relaunch Workroom, until you delete its workroom or clear it: right-click it for **Clear**, or click **Clear All** in the Ended heading. Clicking one in the Agents view opens the Agents tab, since its terminal has gone.

**Resume** opens a new terminal in the conversation's workroom and runs the program's own resume command in the folder the conversation last ran in. For Claude Code that's `claude --resume <id>`, and for Codex it's `codex resume <id>`. A conversation recorded in another Claude profile or Codex home resumes in that one (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`). One from the default profile resumes with the variable unset, so a shell that exports one for another profile doesn't resume the wrong one.

Nightly only. **Ended** also lists past Pi and Oh My Pi conversations. **Resume** runs `pi --session <id>` or `omp --session <id>` with the original agent folder (`PI_CODING_AGENT_DIR` for a custom folder). If both programs use the same folder, Workroom uses the saved session and its folder name to tell them apart. If neither identifies the program, Workroom uses Pi unless only Oh My Pi has that profile. An unsaved conversation has no resume command.

A conversation on this Mac from a folder that no open project or workroom covers resumes in a new [standalone terminal](standalone-terminals.md#terminals-with-no-project) in that folder, selected in the current window, and it comes back after a quit as any standalone terminal does. For a conversation on a host, the terminal and the command are on that host; if the host can't be reached yet (offline, or still waking), the terminal resumes it once it connects. A host's conversation needs a workroom open for its folder, since standalone terminals are this Mac's only: without one, Resume is off and its tooltip says so. Resume is off too, saying why, when the conversation's folder on this Mac is gone; **Copy Resume Command** still copies the command.

While a conversation is resuming, its Resume is off in every window, so it runs once. When Workroom hears nothing of the resumed conversation within 30 seconds (as without the agent hooks), Resume stays off until the Agents tab next looks and finds whether it is running. Resume works whatever **Resume programs after a restart** says, and needs zsh or bash as the terminal's shell, as that setting does.

An Ended row's right-hand column says when it was last active: **just now**, **5m ago** or **3h ago** while it is recent, then **Yesterday**, the weekday within the last week, then the date (**26 Nov**, with the year when it isn't this one). Point at a row, or select an ended session with the arrow keys, and **Resume** takes that place; the time comes back as you move on. On a selected ended session whose terminal has closed, <kbd>↩</kbd> resumes it. When Resume is off it still shows there, dimmed, and its tooltip says why. Right-click for **Resume**, **Copy Resume Command** (a line that goes to the folder and runs the command, each word quoted for the shell) and **Copy Session ID**.

In the Agents tab, grouped either way, Ended also lists past conversations from the programs' own transcripts on this Mac and every connected host, including ones Workroom never saw. Each row shows its title or first prompt, its folder, its workroom, branch, model and message count when available, and when it was last updated, newest first, with **Resume** in that place while you point at it. Right-click for **Resume**, **Copy Resume Command** and **Copy Session ID**. The filter looks in titles, folders, branches and first prompts. **Show More** lists older ones. The list keeps itself up to date: Workroom looks again quietly every 30 seconds while the tab is open. While a host is still reading its transcripts (a long history, or a slow network disk), the list says **Looking…** and fills in as more are found, checking again every few seconds. A conversation already listed above isn't listed twice. A host running an older Workroom lists none. Transcript text is shown as plain text.

## Running elsewhere

A past conversation that is still running can't be resumed again. One running in a Workroom terminal is that terminal's own row. One running in a terminal outside Workroom (another terminal app, or an ssh session on the host) is listed in **Running elsewhere**, the last group in the Agents tab, folded with how many it holds. Click its heading to open it. Each row shows what a past row in Ended does, with when the conversation was last active, but no **Resume**, since resuming it would run it twice: resume it in the terminal it is running in. Right-click offers **Copy Session ID**, but no **Copy Resume Command**. An ended session Workroom keeps whose conversation is running again outside Workroom moves from Ended to Running elsewhere too. A past conversation or a kept session running again in a Workroom terminal leaves Ended once that terminal's own row lists it. Until then (without the agent hooks, a terminal has no row until its agent first reports what it is doing), it stays in Ended with **Resume** off, and its tooltip says it is running again in a Workroom terminal. An ended conversation whose terminal is still open stays in Ended, with **Resume** off while the conversation runs in another terminal. The Agents view in the sidebar leaves out the same rows as the tab, as of the tab's last look.

Running elsewhere uses Ended's filter, and is only in the Agents tab, last whether it is grouped **By status** or **By project**. The tab keeps what its last look found while you're away from it. While the tab is open, and when you come back to it after more than 30 seconds, Workroom looks again quietly, so a conversation that has ended since moves to Ended on its own. A host running an older Workroom doesn't say which conversations are running, so its conversations are all listed in Ended.

Nightly only. Inside Workroom, Pi and Oh My Pi can tell the terminal which conversation to resume. In other terminals, the [extension](settings.md#agent-hooks) keeps a reopened transcript open read-only so Workroom can recognize it on the next scan, even before you send a message.

Without the extension, a reopened conversation can still appear in **Ended** until Pi or Oh My Pi writes to it. Oh My Pi marks a conversation on its first write. For Pi, Workroom checks launch arguments and transcripts updated since Pi started in the same folder. If several conversations match, Workroom leaves **Resume** off for all of them.
