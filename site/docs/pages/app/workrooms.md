---
title: Workrooms
description: Create, open, switch between, label, move and delete workrooms in the Workroom app.
---

A workroom is a branch of your project with its own working copy and its own terminals. On your Mac it is a Git worktree. This page covers everything you do with workrooms in the app, from creating one to deleting it.

## Create a workroom

Each workroom gets a generated name such as `swift-meadow`, and a branch called `workroom/swift-meadow`. New workrooms start from `origin`'s default branch unless you set a [base branch](projects.md#base-branch). Workrooms live under `~/workrooms` by default.

You can start a create in three ways:

- Click the **+** on a project's row in the sidebar.
- Right-click a project and choose **New Workroom**.
- Press <kbd>⌘N</kbd> (**File ▸ New Workroom…**) and pick a project.

The picker for <kbd>⌘N</kbd> has a **Filter projects** field. Type to narrow the list, use <kbd>↑</kbd> and <kbd>↓</kbd> to move, and press <kbd>Return</kbd> to pick. Press <kbd>⌥Return</kbd> to open the new workroom beside the current one as a split. <kbd>⌥⌘N</kbd> (**File ▸ New Workroom (split right)**) opens the picker already in split mode.

The workroom opens with a terminal in its directory when the create finishes. If the project has a [run command](projects.md#run-command) set to run automatically, it starts then.

### Choose where it runs

After you pick a project, Workroom asks where the workroom goes: **This Mac**, a local container, a remote provider, or an SSH host. The sidebar **+** and **New Workroom** menus offer the same choices. Press <kbd>←</kbd> or click the back arrow to return to the project list.

Anything other than **This Mac** is a remote workroom. See [Remote workrooms](../remote/overview.md).

### Watch the steps

A new workroom opens a creation pane at once, with a checklist of the steps. For a workroom on your Mac they are:

1. **Fetch base branch**
2. **Create worktree**
3. **Copy your changes**, only when you chose to include them (see [Include work you haven't pushed](#include-work-you-havent-pushed))
4. **Copy local files**, which copies the files listed in your project's `.worktreeinclude`
5. **Run setup script**, which runs your project's `scripts/workroom_setup`

The last two rows appear only when your project has a `.worktreeinclude` or a setup script.

Each row shows how long its step took. Click a row, or press <kbd>Space</kbd> on it, to open its log. <kbd>↑</kbd> and <kbd>↓</kbd> move between rows, <kbd>→</kbd> opens a log and <kbd>←</kbd> closes it. To copy from an open log, drag across its lines, or click in it and press <kbd>⌘A</kbd> for the whole log. A row says **Waiting for you** while it needs an answer from you.

When every step is done, click **Done** or press <kbd>Return</kbd> to open the terminal. **Close automatically when done** is at the bottom left of the pane from the start, so you can turn it on while the workroom is made. When it is on, the pane closes itself a moment after the workroom is ready. The same switch is in **Settings ▸ General** as **Close the checklist automatically when done**.

If a step fails, the pane shows the reason under that step's row, with two buttons below it:

| Failure | Buttons |
| --- | --- |
| The create failed before a workroom existed | **Try Again**, **Close** |
| The setup script failed | **Open Anyway**, **Delete Workroom…** |
| The setup script is new or changed and needs your approval | **Review Script…**, **Cancel Creation** |
| You have work the new workroom would leave out | **Choose…**, **Cancel Creation** |

**Open Anyway** opens the workroom's terminal even though setup failed. The run command does not start automatically.

When the setup script needs your approval, a sheet shows it, with **Continue Without Script…**, **Cancel Creation** and **Approve**. For a workroom on your Mac, it asks before anything is created. Continue Without Script asks first, then creates the workroom without running the script, and leaves it unapproved. **Review Script…** in the pane opens the sheet again. See [Prepare a project](../guides/prepare-a-project.md) for setup scripts and the approval step.

A remote workroom asks later, once its host is ready and the script is about to run there. Its sheet offers **Not Now** in place of **Cancel Creation**, which leaves the create waiting. **Cancel Creation** in the pane deletes the workroom and its host. See [Setup and teardown scripts](../remote/overview.md#setup-and-teardown-scripts).

### Include work you haven't pushed

New workrooms start from what you've pushed, so they don't have commits you haven't pushed yet, or changes you haven't committed. When you have either on the base branch, Workroom asks before it creates anything, and offers only what applies:

- **Include My Commits and Changes** starts from your commits and copies your changes in, new files included. Your changes stay in your project too.
- **Include My Commits** (or **Include My Commits Only**) starts from your commits, without the changes.
- **Include My Changes** copies your changes in, when you have changes but no unpushed commits.
- **Leave It Out** starts from what you've pushed, as before.

If you haven't pulled the latest changes, including your work starts from your older copy, without what others have pushed since, and Workroom says so in the question. Pull first if you want both.

**Cancel Creation** stops the create. **Choose…** in the pane asks again. Files your `.gitignore` lists are never copied this way; list them in `.worktreeinclude` instead (see [Prepare a project](../guides/prepare-a-project.md)). A new folder that is a git repository of its own isn't copied either; the **Copy your changes** step says which. Changes on a different branch don't count. When Workroom can't reach `origin`, it doesn't ask.

A remote workroom can only start from what you've pushed. It is created without your other work, and a notice says what it left out.

From the command line, [`workroom create`](../cli/workroom-create.md) asks the same question in a terminal, or takes `--start local-with-changes`, `local` or `origin`. See [workroom create](../cli/workroom-create.md).

## Open a workroom

Click a workroom in the sidebar to open it. Workroom shows its terminals, and your other workrooms keep running in the background.

To open one by name, press <kbd>⌘O</kbd> (**File ▸ Open Workroom…**). Type in **Filter workrooms**, pick a row and press <kbd>Return</kbd>. Rows are grouped by project, and each project's root comes first. Press <kbd>⌥Return</kbd>, or use <kbd>⌥⌘O</kbd> (**File ▸ Open Workroom (split right)**), to open it as a split instead. See [Splits and windows](splits-and-windows.md).

You can also right-click a workroom in the sidebar and choose **Open (split right)**.

## Switch between workrooms

| To do this | Use |
| --- | --- |
| Switch to the 1st to 9th workroom <!-- stable --> | <kbd>⌥⌘1</kbd> to <kbd>⌥⌘9</kbd> |
| Step through open workrooms <!-- stable --> | <kbd>⇧⌥⌘→</kbd> and <kbd>⇧⌥⌘←</kbd> (**Go ▸ Next Workroom** and **Previous Workroom**, called **Next Workroom Tab** and **Previous Workroom Tab** in the stable release) |
| Flip to the workroom you used last | <kbd>⌥Tab</kbd> (**Go ▸ Last-Used Workroom**) |
| Go back and forward through where you have been | <kbd>⌘[</kbd> and <kbd>⌘]</kbd> |
| Jump to a terminal that needs you | <kbd>⇧⌘M</kbd> (see [Notifications](notifications.md)) |

Open workrooms also appear as tabs in a bar across the top of the window. Drag a tab to reorder it. Nightly only. A new install shows [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row) there instead, each naming its workroom.

### The workroom switcher

Hold <kbd>⌥</kbd> and press <kbd>Tab</kbd>. A quick tap flips to the workroom you were in before. If you keep the key held, or press <kbd>Tab</kbd> again, a rail of cards appears, ordered by how recently you used each workroom. Press <kbd>Tab</kbd> or the arrow keys to move along the rail, and release <kbd>⌥</kbd> to switch. You can also click a card. <kbd>Esc</kbd> cancels.

The switcher steps through workrooms in every window. <kbd>⌃Tab</kbd> does the same for the panes of the current workroom. Nightly only. With [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), it does so for every pane in the window.

## Label a workroom

A label is a name that shows in place of the workroom's own name. The workroom and its branch keep their names.

1. Right-click the workroom, in the sidebar or on its tab, and choose **Set Label…**. The **Room** menu has it too.
2. Type the label and click **Save**.

Choose **Edit Label…** to change it, or **Remove Label** to go back to the real name. A label cannot match the name or label another workroom in the same project already shows.

## Close a workroom

Right-click a workroom's tab and choose **Close** to close all of its terminals and take it out of the tab bar. You can also hover over the tab and click the **✕** that shows at its end. The workroom itself and its files stay, and you can open it again. Workroom asks you to confirm.

## Move a workroom to another window

You can give a workroom a window of its own, or move it into another Workroom window. Its terminals keep running.

- Drag its tab, or its title bar, out of the window. It opens in a new window at the drop point.
- Drop it on another Workroom window to join that window. It lands at the slot under your cursor on that window's tab bar, or at the end.
- Right-click the workroom, in the sidebar or on its tab, and choose **Move to New Window**.
- Use **Room ▸ Move Workroom into New Window** for the selected workroom.

**Move to New Window** and **Room ▸ Move Workroom into New Window** are off for a window's only workroom, which already has a window of its own. A workroom cannot move while it is still being created.

Nightly only. You can drag a window's only workroom into another Workroom window. The window it left stays open, empty, so you can open something else in it or close it. Dropping it anywhere else leaves it where it is.

## Delete a workroom

Deleting removes the workroom's directory. For a workroom on your Mac, Workroom keeps the `workroom/<name>` branch in your repository.

1. Hover the workroom in the sidebar and click the trash button, right-click it and choose **Delete Workroom…**, or choose **Room ▸ Delete Workroom…**.
2. Confirm in the **Delete 'name'?** dialog.

The row leaves the sidebar at once. Workroom runs your project's `scripts/workroom_teardown` script in the background, then removes the directory. You cannot delete a workroom while its setup is still running.

Only you can delete a workroom or a project. Run by a coding agent such as Claude Code or Codex, [`workroom delete`](../cli/workroom-delete.md) and `workroom delete-project` delete nothing and tell the agent to ask you to delete it here or in your own terminal. [`workroom delete --pretend`](../cli/workroom-delete.md) and `workroom delete-project --pretend`, which only show what a delete would remove, still run. This stops a confused agent, not a determined one. See [What a coding agent leaves to you](../guides/drive-terminals-from-agents-and-scripts.md#what-a-coding-agent-leaves-to-you).

### When the teardown fails

If the teardown script fails or can't start, the delete stops. The workroom comes back in the sidebar with its folder and branch, but its terminals were closed before the script ran, so open new ones if you keep it. A sheet titled **Teardown of ‘name’ failed** shows why, with the script's output. Fix the script and delete again. If the script has not been approved on this Mac, the sheet is titled **Approve the teardown script?** instead, says which workroom and project it's for, and shows the script.

### Delete Anyway

The sheet has a **Delete Anyway** button that deletes the workroom without running the teardown script. If the script has not been approved on this Mac, the sheet shows it with an **Approve** button, which runs it and deletes the workroom. See [Prepare a project](../guides/prepare-a-project.md).

> [!NOTE]
> Deleting a boxd, exe.dev, Railway or container workroom destroys its host and everything on it, including changes and commits that are not pushed. Deleting an SSH workroom removes only its marked folder and sessions; the server stays. See [Delete an SSH workroom](../remote/ssh.md#delete-a-workroom).
