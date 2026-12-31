---
title: The inspector
description: Review a workroom's history, changes, files and pull request in the right-hand inspector, and commit, push and sync from the app.
---

The inspector is the panel on the right. It reads each workroom's Git repository directly, so you can review commits, diffs, files and the pull request without leaving the app, and commit and sync from the same place.

## Open the inspector

Press <kbd>⌘B</kbd> (**View ▸ Inspector ▸ Show Inspector**) to show or hide it. **View ▸ Inspector** is a submenu, with **Show Inspector** and each pane's item in it. The icon strip at its right edge, the activity bar, switches between panes:

| Pane | Shows | Shortcut |
| --- | --- | --- |
| Details | Where the workroom runs, and its forwarded ports. See [Details and ports](details-and-ports.md) | <kbd>⌥⌘I</kbd> |
| Changes | Three sections: Changes, History and Pull Request | <kbd>⌥⌘C</kbd> |
| Files | The workroom's file tree | <kbd>⌥⌘F</kbd> |

While Agents is on in Settings ▸ Labs, the activity bar starts with the **Agents** button, above a divider and the panes' buttons. It opens the [Agents](agents-view.md) tab, and closes it while it shows.

**View** also has an item for each section of the Changes pane: **Changes**, **History** (<kbd>⌥⌘Y</kbd>) and **Pull Request** (<kbd>⌥⌘P</kbd>). Each opens the inspector at that section. The **Room** menu repeats these pane and section items, without the shortcuts. The sections stack in the Changes pane, and you can collapse them or drag the dividers to resize them.

At the foot of the activity bar is the gear, which opens Settings. Above it are the appearance button, which switches between System, Light and Dark, and the theme button, which opens the theme picker (<kbd>⇧⌘K</kbd>). See [Themes](themes.md). Above those, past a divider, is the **Quick Terminal** button, which slides the Quick Terminal in, or away while it shows (see [Quick Terminal](quick-terminal.md)).

The inspector follows the workroom you are in. In a terminal with no project it follows the terminal's folder instead. See [Terminals and the inspector](#terminals-and-the-inspector).

### Workroom header

The inspector shows the project and workroom name above its panes, led by the icon the sidebar shows for the workroom, or a house for a project's root. The **Workroom actions** menu beside the name has **Move to New Window**, the label items and **Delete Workroom…**. See [Workrooms](workrooms.md).

## Terminals and the inspector

A standalone terminal or a terminal group has no workroom, but its inspector still works. It follows the folder the focused terminal is in. Run `cd` and the inspector moves with it. The Quick Terminal is the exception: it has no inspector.

The folder is the terminal's working directory, as the shell reports it. In a group the focused terminal sets it, so clicking another pane moves the inspector to that pane's folder. When the focused tab is a diff or a file, the inspector keeps the last terminal you used in that group. If you `ssh` to another machine, the inspector stays on the last local folder the terminal was in, because that machine's folders are not on your Mac.

The inspector is on for these terminals as it is for a workroom: <kbd>⌘B</kbd> shows it, and the activity bar is there, including in a window that has only terminals and no projects.

### The folder's repository

Where the folder is inside a Git repository, the inspector shows that repository, whichever folder of it you are in:

- The header shows the repository's folder name, with its branch and the repository root's path, `~`-relative, beneath. It names the root, not the subfolder you are in. It has no **Workroom actions** menu, because a followed folder is not a workroom.
- **Details** shows **Running on** and, under **Folder**, the terminal's own folder. It has none of a workroom's host options or ports.
- **History** lists the repository's commits, as for a workroom.
- **Changes** and **Pull Request** read the repository live, and work as they do for a workroom, so you can [commit](#commit), [push, pull and sync](#push-pull-and-sync), and use the pull request's buttons and menu. It reads the pull request with the GitHub CLI as before. The repository's status updates as files change, and as you `git switch` or commit in the terminal.
- A repository that is also one of your workrooms or projects shows that workroom's own status, and a write goes through it.

Changing folder within the same repository does not reload anything. Moving into another repository switches all of it at once.

### Not a repository

A folder in no Git repository says **Not a git repository** in **Changes**, **History** and **Pull Request**, with the folder beneath. If Git cannot tell which repository the folder is in, because the volume is slow or disconnected or the folder belongs to another user, the message is **Couldn't read the repository**, with a tooltip that says why. Workroom tries again shortly. **Files** still lists the folder either way. With no repository to act on, the branch and sync bar above **Changes** is hidden, and so is the **Commit** button.

### Files follows the folder

**Files** is rooted at the terminal's folder, not the repository's root. A breadcrumb above the list shows the path from the repository root (or from `~` outside a repository) to the folder. Click a segment to browse up to that folder. The inspector keeps showing the terminal's own repository while you browse. The next time the terminal changes folder, **Files** snaps back to it. A long path keeps its first segment, a **…** and its last two.

### It remembers each repository

Workroom remembers where you were in each repository you visit. Go away and come back, and **Files** has the same folders open and the lists are scrolled where you left them. Which pane is open, and which sections are collapsed, do not change when the inspector moves.

## Changes

**Changes** lists the files with uncommitted changes in the workroom, with a count in its header and the lines added in green and removed in red. It is live: it updates as you or a coding agent edit files. When nothing has changed it says **No uncommitted changes**.

- Click a file to open its diff in a preview tab. Click again quickly to keep the tab open.
- Hover a row and click **Open File**, or choose **Open File** from its context menu, to open the working copy.
- In Nightly, <kbd>⌘</kbd>-click opens the working copy in a file tab. In the stable release it opens in your editor, as does **Open File in…**.
- The refresh button in the header reads the status again.

### Read a diff

A diff opens as a tab beside your terminals. The view is **Unified** by default. Switch to **Side by Side** from the diff pane's title bar, or from **Settings ▸ Appearance ▸ Diff view**, which sets the layout for diffs you open afterwards. With **Side by Side** set in Settings, a pane that is too narrow falls back to unified. A diff you switch from its title bar keeps the layout you chose at any width.

In the stable release, right-click a diff tab to switch the view, **Open File**, **Open File in…**, or **Keep Open**.

#### Edit File {nightly}

In Nightly, a diff's **Edit File** button, in its header and in the diff tab's title bar and menu, opens the file itself in a file tab. It replaces **Open File** and **Open File in…** there, in the workroom's changes and in a commit's. The tab opens at the line you selected or clicked in the diff. With none, it opens at the first changed line of the top change in view. A removed line opens where it was removed. In a commit's diff, a line past the end of today's file opens at the file's last line. **Edit File** is off for a deleted file, since there is no file to edit.

## History

**History** is the log of commits on the workroom's branch, newest first. Under each commit's message, its row shows the short commit id, its authors and how long ago it was made. Hover the time for the full date and time. Click a commit to open its changeset in a preview tab: the message, the authors, the changed files, and a diff for each file you select. Click quickly twice to keep the tab open. Branch and tag names show beside the commits they point at, and a commit that is not pushed yet has an orange up-arrow beside it. Hover it, or open the commit, to read **Not pushed**.

The list shows the newest commits first. Use **Load more** at the bottom to go further back.

## Commit

Click the check-mark button in the **Changes** header, or choose **Room ▸ Commit…** (<kbd>⌥⌘↩</kbd>), to open **Commit changes**. It is off when there is nothing to commit.

1. Untick any files you do not want in the commit. A file that appears while the sheet is open arrives ticked. To commit a single file, use **Commit Only This File** on its row.
2. Type a **Summary**. Add a **Description (optional)** if you want one.
3. Click **Commit N files**.

The sheet explains why the button is off, for example when there are unresolved conflicts or no summary. It warns when a file tab has [unsaved changes](file-tabs.md#unsaved-changes) in the workroom (Nightly only). If a file has staged changes that differ from the file on disk, the sheet says so, and the button turns into **Commit anyway**. The commit records the file as it is on disk.

**Amend last commit** changes the message of the last commit to what you typed. It touches nothing else about that commit. The sheet names the commit it would rewrite.

## Push, pull and sync

The bar at the top of the Changes pane has three parts: the current branch, a sync button and a fetch button.

- The branch name is on the left. Right-click it for **Copy Branch Name**.
- The sync button shows the next sensible step for the branch. It reads **Publish branch** for a branch that is not on the remote yet, **Push** when you have commits to push, and **Pull with rebase** when the remote has commits you lack, with counts of how many. With nothing to do it shows when you last fetched. Click it to run that step.
- The fetch button, with the tooltip **Fetch from the remote**, contacts the remote and updates the counts.

The **Room** menu has the same actions.

| Action | Shortcut |
| --- | --- |
| **Fetch** | <kbd>⇧⌥⌘F</kbd> |
| **Push** | <kbd>⇧⌘P</kbd> |
| **Pull with Rebase** | <kbd>⇧⌥⌘P</kbd> |

If you have uncommitted changes when you pull, Workroom asks first. It stashes your changes and puts them back after the rebase.

When a push or pull fails, the sync button turns into a warning. Right-click it and choose **Show Error Details…** to read why. If a lock file is blocking the repository, the same menu has **Copy Lock File Path** and **Reveal Lock File in Finder**. Workroom does not delete the lock file for you, because it cannot tell a running Git from an abandoned lock.

## Pull request

**Pull Request** shows the pull request for the workroom's branch, and its CI checks. It reads them with the GitHub CLI, so it needs `gh` 2.57.0 or newer, signed in. If `gh` is missing, too old or signed out, the section says **GitHub CLI not found**, **GitHub CLI too old** or **GitHub CLI not signed in**, with the fix. Run `gh auth login` to sign in.

When the branch has a pull request:

- The header shows its number as a badge. Click the badge to open it in your browser. The badge turns red when checks are failing.
- A summary row and one row per check show the CI result. Click a check to open it on GitHub.
- A draft pull request has a **Ready for Review** button.
- The merge button merges the pull request into its base branch on GitHub, after you confirm. Its drop-down chooses the method: **Create a merge commit**, **Squash and merge** or **Rebase and merge**. Your choice is remembered.
- The header's **Pull request actions** menu has **Go to Pull Request**, **Ready for Review** or **Convert to Draft**, **Close Pull Request** and **Reopen Pull Request**. **Go to Pull Request**, and **Ready for Review** or **Convert to Draft**, are also in the **Room** menu.

With no pull request the section says **No pull request**. Workroom does not open pull requests itself. Create one with `gh pr create` in a terminal, or on GitHub. See [Review and ship](../guides/review-and-ship.md).

### CI freshness

Workroom reuses a CI result for up to five minutes when the repository and commit are unchanged. Selecting a workroom still reloads its pull request details and individual checks. A different commit gets its own CI result.

To check CI again right away, click the refresh button in the **Changes** header (**Refresh workroom status**).

## Files

**Files** shows the workroom's working tree as a list you can expand.

- Click a file to open it in a preview tab. Click again quickly to keep it open.
- <kbd>⌘</kbd>-click a file to open it in your editor. In Nightly, it opens in a tab that stays open.
- Markdown files open as a rendered preview, with a switch to the source. In Nightly, [Settings ▸ Editor](settings.md#editor) can open them as source instead. A `mermaid` code block is drawn as a diagram in your theme's colours, or shows its source if Workroom can't draw it.

Files are shown with syntax highlighting. Nightly only. Workroom also highlights Makefiles, patterns in `.gitignore` and `.worktreeinclude`, and shell assignments in `.env` and `.env.*` files. Markdown source highlighting covers headings, code, links, bold, italic and list markers, and a fenced code block in the language its fence names, such as ```` ```swift ````.

Nightly also highlights Dockerfiles and Containerfiles, including names such as `Dockerfile.dev` and `api.Dockerfile`. In HTML files, Workroom highlights CSS inside `<style>` tags.

A very large tree is cut off, with a line that says how many more there are.

In Nightly, click an image in **Files** to [view it in a read-only image tab](files-and-other-apps.md#view-an-image). This works on this Mac and on a host.

<!-- anchor: reading-a-file -->
<!-- anchor: files-outside-the-workroom -->
<!-- anchor: editing-a-file -->
<!-- anchor: editing-tools -->
<!-- anchor: indentation -->
<!-- anchor: changes-on-disk -->
<!-- anchor: unsaved-changes -->

Nightly only. [File tabs](file-tabs.md) covers reading, editing and saving a file.

<!-- anchor: go-to-file -->
<!-- anchor: find-in-workroom -->

Nightly only. [Find files and text](find-files-and-text.md) covers opening a file by name with <kbd>⌘P</kbd>, and searching every file with <kbd>⇧⌘F</kbd>.

### Ignored files {nightly}

**Files** also lists the files Git ignores, such as `.env`, so you can open them too. They are shown dimmed, and their tooltip says they are ignored by Git. This works the same for a workroom on a remote host.

An ignored folder, such as `node_modules` or `target`, is one row. Workroom reads what is inside it only when you expand it, one level at a time, so a large ignored folder does not slow the list down. A folder is read again each time you expand it, and while it is open, each time the list refreshes. A spinner shows in place of the arrow while it is read for the first time. An empty ignored folder says **Empty folder**. A folder with more than 20,000 entries says **Too many files to list**.

A symbolic link inside an ignored folder shows with a small arrow on its icon, and its tooltip says where it leads. A link to a file or folder inside the workroom opens like the file or folder it leads to, so the packages pnpm links into `node_modules` can be browsed and opened. A link that leads outside the workroom, or to nothing, shows with a link icon and doesn't open.

### Make, rename and delete files {nightly}

Right-click a row in **Files** for **New File**, **New Folder**, **Rename**, **Duplicate** and **Move to Bin**. Right-click the empty space below the list for **New File** and **New Folder** at the top of the tree. They work the same in every **Files** list: a workroom's, a project's, and a standalone terminal's folder. Each acts on one item at a time.

- **New File** and **New Folder** add a row at the top of the folder you right-clicked, or of the folder the file you right-clicked is in. Type a name and press <kbd>Return</kbd>, or <kbd>Esc</kbd> to cancel. A name with slashes, such as `components/Button.tsx`, makes the folders on the way too. A new file opens in a tab, ready to type in. A new, empty folder shows in the list even though Git doesn't track empty folders.
- **Rename** edits the name in place, with the part before the extension selected. Press <kbd>Return</kbd> to rename, or <kbd>Esc</kbd> to keep the old name. A rename doesn't move an item to another folder, so a name can't contain `/`. When you change the extension, an open tab colours the file for its new language.
- **Duplicate** makes a copy beside the original, named the way Finder names copies: `app copy.rb`, then `app copy 2.rb`. It copies folders too.
- **Move to Bin** moves the item to the macOS Bin, where Finder's **Put Back** restores it. It doesn't ask first. You can also press <kbd>⌘⌫</kbd> when the list has the keyboard.

Nothing is ever replaced. A name that is already taken stays in the row, with the reason under it, so you can choose another. Any other problem, such as a missing permission or an offline host, shows in an alert, and the list then shows what is on disk. The `.git` folder and everything inside it can't be changed from **Files**, so those items are off in its menu. Deleting a folder deletes everything in it, including any Git repository inside it, as `rm -rf` does. On a link to a folder, **New File** and **New Folder** are off, since Workroom doesn't make files through links. **Rename**, **Duplicate**, **Move to Bin** and **Delete…** act on the link itself, never on what it points to.

Open tabs follow the change. A renamed file's tabs show its new name and keep its unsaved changes. A deleted file's tabs close. If a file you delete has unsaved changes, Workroom asks first, with **Discard** and **Cancel**. There is no Save, since the file goes to the Bin as it is on disk.

#### On a remote host

A host has no Bin, so the menu says **Delete…** and the delete is permanent. Workroom asks first: **Delete "name"?**, or **Delete "name" and everything in it?** for a folder, with **Delete** and **Cancel**. The question also lists any files with unsaved changes that the delete would lose. A folder with a mounted folder inside it, such as a container volume, isn't deleted, and an alert says so, so a volume's files are never deleted along with it. If the host is reconnecting, after your Mac wakes or its network changes, Workroom waits for it before making the change. A host whose Workroom is too old to change files has these items off, and their tooltip says to update Workroom on the host.
