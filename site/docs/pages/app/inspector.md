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

At the foot of the activity bar is the gear, which opens Settings. Above it are the appearance button, which switches between System, Light and Dark, and the theme button, which opens the theme picker (<kbd>⇧⌘K</kbd>). See [Themes](settings.md#themes). Above those, past a divider, is the **Quick Terminal** button, which slides the Quick Terminal in, or away while it shows (see [Quick Terminal](terminals-and-tabs.md#quick-terminal)).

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

The sheet explains why the button is off, for example when there are unresolved conflicts or no summary. It warns when a file tab has [unsaved changes](#unsaved-changes) in the workroom (Nightly only). If a file has staged changes that differ from the file on disk, the sheet says so, and the button turns into **Commit anyway**. The commit records the file as it is on disk.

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

**Files** shows the workroom's working tree as a list you can expand. A click on a file opens it in the main pane, in a preview tab. Click again quickly to keep it open. In Nightly, <kbd>⌘</kbd>-click opens a file in a tab that stays open. In the stable release it opens in your editor. Markdown files open as a rendered preview, with a switch to the source. [Settings ▸ Editor](settings.md#editor) can open them as source instead. A `mermaid` code block is drawn as a diagram in the preview. A diagram Workroom cannot draw shows its source instead. A diagram is drawn in your theme's colours, so a theme change recolours it at once. Files are shown with syntax highlighting. Nightly only. Workroom also highlights Makefiles, patterns in `.gitignore` and `.worktreeinclude`, and shell assignments in `.env` and `.env.*` files. Markdown source highlighting covers headings, code, links, bold, italic and list markers, and a fenced code block in the language its fence names, such as ```` ```swift ````.

Nightly also highlights Dockerfiles and Containerfiles, including names such as `Dockerfile.dev` and `api.Dockerfile`. In HTML files, Workroom highlights CSS inside `<style>` tags.

A very large tree is cut off, with a line that says how many more there are.

### Reading a file {nightly}

In Nightly, click an image in **Files** to [view it in a read-only image tab](terminals-and-tabs.md#view-an-image). This works on this Mac and on a host.

A file tab shows the whole file, with line numbers, for any text file up to 8 MB. Syntax highlighting covers the whole file too: it fills in as the lines come into view, so a large file opens at once. A larger file says **Workroom can't show files over 8 MB.**, and an unsupported binary file says **Workroom can't show binary files.** On this Mac the tab offers **Open with Default App**, which opens the file in the app macOS opens it with, and **Reveal in Finder**. **Open with Default App** is off for a program, an app, an installer or a script, since opening it would run it. For a file on a remote host the tab says that no app on this Mac can open it.

#### Files outside the workroom

[`workroom open`](../cli/workroom-open.md) and <kbd>⌘</kbd>-clicking a path can open any file on the terminal's machine, not only the workroom's. Such a file's tab is named after the file, and its tooltip gives the full path. Its title bar shows an **Outside workroom** tag. It is read and saved like any other file. A file inside a `.git` folder opened this way can be edited too, where one opened from **Files** is read-only.

The text is in the font set in [Settings ▸ Editor](settings.md#editor), JetBrains Mono until you choose another. You can select and copy any part of it, and <kbd>⌘F</kbd> finds text in it. Click a line number to select that line, <kbd>Shift</kbd>-click another to select the lines between, or drag over the numbers.

| Command | What it does |
| --- | --- |
| **View ▸ Zoom In** (<kbd>⌘+</kbd>) | Makes this file tab's text a point larger. Each tab keeps its own size. |
| **View ▸ Zoom Out** (<kbd>⌘-</kbd>) | Makes this file tab's text a point smaller. |
| **View ▸ Actual Size** (<kbd>⌘0</kbd>) | Returns this file tab's text to the size in Settings ▸ Editor. |
| **View ▸ Soft Wrap** | Wraps lines longer than the tab is wide, or turns wrapping off so you scroll sideways to them, for this file tab only. Settings ▸ Editor sets what a new tab does. |

These commands act on the focused file tab while it shows text, not a Markdown preview. In a terminal, <kbd>⌘+</kbd>, <kbd>⌘-</kbd> and <kbd>⌘0</kbd> stay the terminal's own. A tab's zoom and wrapping are kept when Workroom restores your layout.

### Editing a file {nightly}

Type in a file tab to change the file, and choose **File ▸ Save** (<kbd>⌘S</kbd>) to save it. This works the same for a workroom on a remote host. Typing in a preview tab keeps the tab open.

Syntax colours update as you type. If you type faster than Workroom can highlight the file, it groups changes and updates the colours after a short pause.

When you save a large file on a remote host, Workroom can send just the changes. The host checks the original file and the complete result before replacing it. For larger edits, or if the host doesn't support this, Workroom sends the whole file. It compresses large transfers when that saves space.

A file you open to work on takes the keyboard, so you can start typing at once. That is a file opened with [Go to File](#go-to-file), a result in [Find in Workroom](#find-in-workroom), a click on a file in **Files** that keeps its tab open, <kbd>Return</kbd> in **Files**, **Open File** in **Changes**, **Edit File** in a diff, or [`workroom open`](../cli/workroom-open.md) from a terminal that has the keyboard. A file that takes a while to load takes the keyboard once its text shows. A single click that only previews a file in **Files** leaves the keyboard in the list, so the arrow keys keep moving through it.

- A tab with unsaved changes shows a dot in place of its file icon. Nightly only. With [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), the dot is at the right of the tab instead.
- The same file open in two tabs, splits or windows is one set of changes: an edit shows in each, and **Edit ▸ Undo** undoes the last edit whichever tab made it. Each view has its own cursor and scroll position. When you switch back to a recently used tab, Workroom can restore your selection and scroll position if the text hasn't changed.
- A save keeps the file's line endings (LF or CRLF), whether it ends in a newline, and its permissions, except the setuid and setgid bits, which a save clears. It replaces the file in one step, so nothing ever reads a half-written file. It does not keep the file's owner, extended attributes or ACLs, and a file with hard links is replaced by a new file. A symbolic link stays a link, and the file it points to is saved.
- Files can save on their own after a pause in typing, when a tab loses the keyboard, or when you switch window or app. See **Auto save** in [Settings ▸ Editor](settings.md#editor).
- Saving never stops you typing. If a save takes a moment, three dots appear beside the file name in the pane’s title bar. If you edit the file and press <kbd>⌘S</kbd> again during a write, Workroom saves the newer changes once that write succeeds. Unless **Auto save** is on, anything you type after the last <kbd>⌘S</kbd> stays unsaved.
- If a save fails, a bar at the top of the tab says why, with **Retry**, and the changes stay unsaved. A workroom whose host is offline says **Couldn't save: host is offline**. Nothing is saved on its own when the host comes back.
- If the file changed on disk since you opened it, Workroom asks before it saves. **Overwrite** replaces it with your changes; **Cancel** keeps editing.
- Closing, quitting or deleting never drops unsaved changes without asking. See [Unsaved changes](#unsaved-changes).
- Workroom keeps a backup of your unsaved changes on this Mac, at most 2 seconds old, so a crash or a force quit doesn't lose them. The next time Workroom opens, each file comes back in a tab with your changes, still unsaved. **Edit ▸ Undo** takes the tab back to the file. If the file changed or was deleted in the meantime, the tab says so, as described in [Changes on disk](#changes-on-disk). A backup goes once you save or discard the changes, or when its workroom no longer exists. A backup of a file on a drive that isn't connected yet waits for a later launch. Backups are kept in Workroom's folder in `~/Library/Application Support`, readable only by you, and Time Machine skips them.
- File tabs follow their files on disk. See [Changes on disk](#changes-on-disk).

A Markdown file's rendered preview can't be edited; switch to the source to edit it. While it has unsaved changes, the preview shows them.

Some files open read-only. A lock in place of the file's icon in the tab's title bar says so, and its tooltip says why:

- you don't have permission to write the file, or its folder;
- the file is inside `.git`;
- the file is a symbolic link to a file outside the workroom;
- the file isn't UTF-8 text, which a bar above the text also says;
- the workroom's host runs a Workroom too old to save files.

Typing in a read-only file beeps, but you can still select and copy its text. Files Git ignores, such as `.env`, can be edited like any other.

#### Editing tools

The **Editor** menu works on the file tab you are typing in. Its items are off in terminals, diffs, a Markdown preview and read-only files, except **Go to Line…**, which also works in a read-only file.

| Item | Keys | What it does |
| --- | --- | --- |
| **Go to Line…** | <kbd>⌘L</kbd> | Opens the [Go to File](#go-to-file) box with `:` typed. Type a line, or `42:7` for a line and column, and press <kbd>Return</kbd>. The line is centred; a line past the end goes to the last line. Typing `:42` in the box after <kbd>⌘P</kbd> does the same, and <kbd>⌘L</kbd> in an open Go to File box switches it to Go to Line. |
| **Toggle Comment** | <kbd>⌘/</kbd> | Comments out the selected lines, or uncomments them when every one is already commented. |
| **Indent** | none | Indents the selected lines one level. |
| **Outdent** | none | Outdents the selected lines one level. |

Indent and Outdent have no shortcut until you give them one in [Settings ▸ Shortcuts](settings.md#shortcuts); <kbd>⌘[</kbd> and <kbd>⌘]</kbd> stay **Back** and **Forward**.

- <kbd>Return</kbd> starts the new line with the indentation of the line before it. If another program changes the file's line endings from LF to CRLF or back, <kbd>Return</kbd> uses the new line endings once the file reloads. Undoing or redoing the reload changes which line ending <kbd>Return</kbd> uses. Undoing or redoing a typing edit or paste keeps it the same.
- <kbd>Tab</kbd> with lines selected indents them, and <kbd>⇧Tab</kbd> outdents them. With nothing selected, <kbd>Tab</kbd> adds spaces to the next indent stop, or one tab when the file indents with tabs, and <kbd>⇧Tab</kbd> outdents the line. <kbd>Tab</kbd> with part of one line selected replaces it.
- **Toggle Comment** puts the comment marker at the indentation of the least indented line, and leaves blank lines alone. If some lines are commented and some not, it comments all of them. CSS, HTML and Markdown have only block comments, so it wraps the selection in one, and pressing it again takes it off. Those comments can't hold another, so it beeps when the lines already have one. JSON has no comments, so it beeps. One **Edit ▸ Undo** undoes it.
- With the cursor next to a bracket, `(`, `[` or `{`, it and the bracket that matches it are shaded. Brackets in strings and comments don't count.

#### Indentation

Each file tab works out how to indent, and how wide to draw a tab, from the first of these that says:

1. the workroom's `.editorconfig` files;
2. [Settings ▸ Editor](settings.md#editor), when it isn't set to **Detect**;
3. the file's own lines, read when it opens: tabs if more of its indented lines start with a tab, otherwise spaces, as wide as its most common step. A file with fewer than 5 indented lines doesn't count;
4. the file's language: tabs for Go and Makefiles, 4 spaces for Python, Swift, Rust and SQL, and 2 spaces for Ruby, JavaScript, TypeScript, JSON, YAML, TOML, HTML, CSS, Markdown and shell scripts. Any other file gets 4 spaces.

Workroom checks for `.editorconfig` files from the file's folder up to the workroom's folder. It ignores rules above the first `root = true` and never reads `~/.editorconfig`. It uses `indent_style`, `indent_size`, `tab_width`, `trim_trailing_whitespace` and `insert_final_newline`. It checks when the file opens and again each time you save it. A file it can't read is skipped.

When `trim_trailing_whitespace` or `insert_final_newline` is on, in `.editorconfig` or in Settings, saving makes the change in the tab too, and one **Edit ▸ Undo** takes it back. If you’ve already edited the text when the rules arrive, Workroom applies them only to the copy it saves.

#### Changes on disk

When another program changes a file you have open, such as a coding agent, a Git command or another editor, its tabs follow it. This works in every workroom and window, whether or not it's selected, and on a remote host.

When you return to a tab, Workroom checks the file again. In Nightly, an up-to-date remote host can confirm that the contents are unchanged without sending the file again. Permission changes still take effect.

- A tab with no unsaved changes takes the new text. Your cursor, selection and scroll position stay where they were, and **Edit ▸ Undo** brings the old text back. If the file is now too large or isn't text, the tab says so.
- A tab with unsaved changes keeps them, and a bar at the top says **Changed on disk**. A warning sign replaces the tab's unsaved dot. Choose one:
  - **Compare** opens a tab showing the file on disk on the left and your unsaved text on the right. It follows both as they change, and closes once you choose Reload or Keep Mine.
  - **Keep Mine** keeps your changes. Your next save replaces the file without asking, unless it changes on disk again.
  - **Reload** takes the file on disk. **Edit ▸ Undo** brings your changes back. Reload is unavailable while saving. If you type while Workroom compares your changes with the file for Reload, it keeps your edits and leaves the choice open.
- If the file changes to exactly what you typed, the tab simply has no unsaved changes.
- If the file is deleted, its tabs keep the text, and a bar says **Deleted on disk** with **Save** and **Close Tab**. Saving creates the file again, as long as its folder is still there; otherwise it says **Couldn't save: its folder no longer exists**. A file that comes back is treated as changed. A file renamed on disk shows as deleted under its old name.
- A file that becomes read-only, or writable again, updates its tab's lock.

The bar shows on every tab of the file, in any split or window, and a choice in one settles it in all. In the [unsaved changes](#unsaved-changes) sheet, these files say **Changed on disk** or **Deleted on disk**. A workroom on a host whose Workroom is too old can't create a deleted file again.

#### Unsaved changes

Workroom asks before anything drops changes you haven't saved: closing a tab, other tabs, all tabs or a window, closing a workroom, quitting, and deleting a workroom or project. It asks last, after any question about running processes, so your changes go only once the close, quit or delete is certain.

- With **Auto save** set to **On Focus Change** in [Settings ▸ Editor](settings.md#editor), closing a tab or window, or a **Delete Project** that keeps the files, saves them instead of asking. It still asks about a file changed or deleted on disk, and about one it couldn't save.
- With one file, it asks **Save**, **Don't Save** or **Cancel**.
- With two or more, one sheet lists them all, each with its path in the workroom: **Save All**, **Discard** or **Cancel**. <kbd>↩</kbd> is **Save All**, <kbd>⎋</kbd> is **Cancel** and <kbd>⌘D</kbd> is **Discard**. When you quit or delete a project, the files are grouped by workroom, and a workroom on a remote host shows its host.
- **Save All** saves the files in order. If a file changed on disk since you opened it, it asks **Overwrite** or **Cancel** for that file. If any file isn't saved, nothing closes: the files that saved stay saved, and the sheet comes back with only the rest, each saying why.
- Closing a workroom with unsaved files asks one sheet in place of the usual **Close ‘name’?**: **Save All & Close**, **Discard & Close** or **Cancel**.
- Quitting asks after the quit confirmation, and **Cancel** stops the quit. An update's relaunch, a logout, a restart and a shutdown don't ask, and don't show the quit confirmation either: your unsaved changes come back from their backups the next time Workroom opens. If a backup couldn't be written, for example because the disk is full, they ask too.
- Deleting a workroom and **Delete Everything to Bin** offer only **Discard** and **Cancel**, since the files go with them. **Cancel** is the default. **Delete Project & N Workrooms** keeps the project's main checkout, so its sheet also has **Save All**, which saves the main checkout's files; the workrooms' files go. A **Delete Project** that keeps the files closes their tabs, so it asks as a close does, with **Save All**. Every delete removes a project's remote workrooms, so their files are only ever discarded.
- If a delete fails, for example when a teardown script fails, the changes you chose to discard are kept. Open the file again to get them back.
- A single click in the Files or Changes list never replaces a preview tab with unsaved changes. The preview becomes a normal tab, and the new preview opens next to it.
- A workroom deleted outside Workroom, with [`workroom delete`](../cli/workroom-delete.md) or when its host goes away, can't ask first. Its file tabs with unsaved changes stay open with your changes.

While a file has unsaved changes, a dot in the accent colour marks it: on its tabs, after the workroom's name on its title-bar tab, and on the workroom's row in the sidebar's **Open** view. A folded project row there shows the dot while any of its workrooms has one. The dot's tooltip says how many files have unsaved changes.

The **Commit changes** sheet warns when the workroom has files with unsaved changes, since a commit records what is on disk. It lists every such file, not only the ones already in the change list, with **Save All**. You can still commit. Once the files save, the warning goes away and the change list shows them, ready to include. A file that didn't save stays listed with the reason.

### Go to File {nightly}

Press <kbd>⌘P</kbd>, or choose **Go ▸ Go to File…**, to find a file by typing part of its path. A box opens at the top of the window. It searches the selected workroom or project. For a standalone terminal, a terminal group or the Quick Terminal, it searches the Git repository the terminal's folder is in. It finds the files **Files** lists, ignored files such as `.env` included, but not what is inside an ignored folder. It lists files only, never folders. Outside a repository the menu item is off, and <kbd>⌘P</kbd> says **Not a git repository**.

Type any letters of the path, in order: `usrctl` finds `app/controllers/users_controller.rb`. A space splits the query, and every part must match. A query with a capital letter matches case exactly. Matches in the file name, at the start of a word and in a run of letters rank higher, and a shorter path wins a tie. Each row shows the file's name, then its folder, dimmed, with the letters that matched picked out. The best 50 show, with a line saying how many more there are. With nothing typed, the box lists the files you opened most recently in that workroom, from **Files**, **Changes**, a terminal or the box itself. It remembers up to 20, and keeps them when you relaunch.

| Key | What it does |
| --- | --- |
| <kbd>↑</kbd> <kbd>↓</kbd>, <kbd>⌃P</kbd> <kbd>⌃N</kbd> | Move the selection. |
| <kbd>Return</kbd> | Opens the file in a file tab that stays open. A file already open in a tab goes to that tab. |
| <kbd>Esc</kbd>, <kbd>⌘P</kbd> | Closes the box. A click outside it closes it too. |

Add a line number to open the file at that line: `routes.rb:42`, or `routes.rb:42:7` for a column too. A Markdown file opened this way shows its source. A line past the end goes to the last line.

**Go to File** and **Files** share one list of the workroom's files, so the box works with the inspector closed and doesn't list the files again when **Files** has them. The first time, it says **Listing files…** while it lists them, and you can type meanwhile. A listing that fails shows why, with **Try Again**. When a remote host isn't answering, the box searches the last listing it had and says so.

### Find in Workroom {nightly}

Press <kbd>⇧⌘F</kbd> or choose **Edit ▸ Find in Workroom…** to search the text of files on disk. It searches the same repository as [Go to File](#go-to-file), on this Mac or on the host that holds the files. Select text on one line in a file tab or terminal to start with that text. Otherwise the box brings back your last query, options, results and selection for that repository.

Type to search. Results appear as Workroom finds them, grouped by file with one row per matching line. As you type more of a word, Workroom narrows the results already on screen while it searches again. Click the arrow beside a file to collapse or expand it.

Drag the bottom-right corner to resize the search box. Workroom remembers the size while the window stays open. When there’s enough room, a preview below the list shows the selected line and up to four lines on either side.

- **Match Case** (<kbd>⌥⌘C</kbd>) distinguishes capitals from lowercase letters. With it off, only A to Z match both cases.
- **Whole Word** (<kbd>⌥⌘W</kbd>) matches `name` but not `username` or `file_name`.
- **Regular Expression** (<kbd>⌥⌘R</kbd>) uses POSIX extended expressions, as in `git grep -E`. Workroom rejects patterns with very large counted repetitions. Extensions outside POSIX can behave differently across hosts.
- In **Filter files**, separate patterns with commas. For example, `*.rb, !vendor` searches Ruby files but skips `vendor` folders. A name without `/` matches at any depth. Use `app/` for the folder at the root or `app/**/*.rb` for Ruby files under it. File patterns always match case.
- Workroom searches tracked files even when their names match an ignore rule. Turn on **Include ignored files** to also search ignored, untracked files such as `.env`. Workroom skips symbolic links, submodules, nested repositories and binary files.

| Key | What it does |
| --- | --- |
| <kbd>↑</kbd> <kbd>↓</kbd>, <kbd>⌃P</kbd> <kbd>⌃N</kbd> | Move between results. |
| <kbd>Return</kbd> or a click | Opens the result in a file tab, selects the match and closes the box. Click a file name to open its first result. |
| <kbd>Tab</kbd>, <kbd>⇧Tab</kbd> | Switch between the query and **Filter files**. |
| <kbd>Esc</kbd>, <kbd>⇧⌘F</kbd> | Close the box. |
| <kbd>⌥⌘G</kbd>, <kbd>⌥⇧⌘G</kbd> | Open the next or previous result without reopening the box. With the box open, move the selection instead. |

The search stops after 5,000 results or one minute. Narrow the query or the file patterns to see fewer results. Outside a repository the box says **Not a git repository**. If the host doesn't support search, it says **The host's Workroom is too old to search its files. Update Workroom on the host.**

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
