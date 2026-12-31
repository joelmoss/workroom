---
title: File tabs
description: Read, edit and save files in Workroom's file tabs, with indentation, changes on disk and unsaved changes explained.
nightly: true
---

A file tab opens a file beside your terminals, to read or edit. Open one from [**Files**](inspector.md#files) or [**Changes**](inspector.md#changes), with [Go to File](find-files-and-text.md#go-to-file), or by [<kbd>⌘</kbd>-clicking a path in a terminal](files-and-other-apps.md#open-file-paths-in-a-file-tab). [Settings ▸ Editor](settings.md#editor) sets the font, wrapping, indentation and saving.

## Reading a file

A file tab shows the whole file, with line numbers, for any text file up to 8 MB. Syntax highlighting covers the whole file too: it fills in as the lines come into view, so a large file opens at once. A larger file says **Workroom can't show files over 8 MB.**, and an unsupported binary file says **Workroom can't show binary files.** On this Mac the tab offers **Open with Default App**, which opens the file in the app macOS opens it with, and **Reveal in Finder**. **Open with Default App** is off for a program, an app, an installer or a script, since opening it would run it. For a file on a remote host the tab says that no app on this Mac can open it.

The text is in the font set in [Settings ▸ Editor](settings.md#editor), JetBrains Mono until you choose another. You can select and copy any part of it, and <kbd>⌘F</kbd> finds text in it. Click a line number to select that line, <kbd>Shift</kbd>-click another to select the lines between, or drag over the numbers.

| Command | What it does |
| --- | --- |
| **View ▸ Zoom In** (<kbd>⌘+</kbd>) | Makes this file tab's text a point larger. Each tab keeps its own size. |
| **View ▸ Zoom Out** (<kbd>⌘-</kbd>) | Makes this file tab's text a point smaller. |
| **View ▸ Actual Size** (<kbd>⌘0</kbd>) | Returns this file tab's text to the size in Settings ▸ Editor. |
| **View ▸ Soft Wrap** | Wraps lines longer than the tab is wide, or turns wrapping off so you scroll sideways to them, for this file tab only. Settings ▸ Editor sets what a new tab does. |

These commands act on the focused file tab while it shows text, not a Markdown preview. In a terminal, <kbd>⌘+</kbd>, <kbd>⌘-</kbd> and <kbd>⌘0</kbd> stay the terminal's own. A tab's zoom and wrapping are kept when Workroom restores your layout.

### Files outside the workroom

[`workroom open`](../cli/workroom-open.md) and <kbd>⌘</kbd>-clicking a path can open any file on the terminal's machine, not only the workroom's. Such a file's tab is named after the file, and its tooltip gives the full path. Its title bar shows an **Outside workroom** tag. It is read and saved like any other file. A file inside a `.git` folder opened this way can be edited too, where one opened from **Files** is read-only.

## Editing a file

Type in a file tab to change the file, and choose **File ▸ Save** (<kbd>⌘S</kbd>) to save it. This works the same for a workroom on a remote host. Typing in a preview tab keeps the tab open.

Syntax colours update as you type. If you type faster than Workroom can highlight the file, it groups changes and updates the colours after a short pause.

When you save a large file on a remote host, Workroom can send just the changes. The host checks the original file and the complete result before replacing it. For larger edits, or if the host doesn't support this, Workroom sends the whole file. It compresses large transfers when that saves space.

A file you open to work on takes the keyboard, so you can start typing at once. That is a file opened with [Go to File](find-files-and-text.md#go-to-file), a result in [Find in Workroom](find-files-and-text.md#find-in-workroom), a click on a file in **Files** that keeps its tab open, <kbd>Return</kbd> in **Files**, **Open File** in **Changes**, **Edit File** in a diff, or [`workroom open`](../cli/workroom-open.md) from a terminal that has the keyboard. A file that takes a while to load takes the keyboard once its text shows. A single click that only previews a file in **Files** leaves the keyboard in the list, so the arrow keys keep moving through it.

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

### Editing tools

The **Editor** menu works on the file tab you are typing in. Its items are off in terminals, diffs, a Markdown preview and read-only files, except **Go to Line…**, which also works in a read-only file.

| Item | Keys | What it does |
| --- | --- | --- |
| **Go to Line…** | <kbd>⌘L</kbd> | Opens the [Go to File](find-files-and-text.md#go-to-file) box with `:` typed. Type a line, or `42:7` for a line and column, and press <kbd>Return</kbd>. The line is centred; a line past the end goes to the last line. Typing `:42` in the box after <kbd>⌘P</kbd> does the same, and <kbd>⌘L</kbd> in an open Go to File box switches it to Go to Line. |
| **Toggle Comment** | <kbd>⌘/</kbd> | Comments out the selected lines, or uncomments them when every one is already commented. |
| **Indent** | none | Indents the selected lines one level. |
| **Outdent** | none | Outdents the selected lines one level. |

Indent and Outdent have no shortcut until you give them one in [Settings ▸ Shortcuts](settings.md#shortcuts); <kbd>⌘[</kbd> and <kbd>⌘]</kbd> stay **Back** and **Forward**.

- <kbd>Return</kbd> starts the new line with the indentation of the line before it. If another program changes the file's line endings from LF to CRLF or back, <kbd>Return</kbd> uses the new line endings once the file reloads. Undoing or redoing the reload changes which line ending <kbd>Return</kbd> uses. Undoing or redoing a typing edit or paste keeps it the same.
- <kbd>Tab</kbd> with lines selected indents them, and <kbd>⇧Tab</kbd> outdents them. With nothing selected, <kbd>Tab</kbd> adds spaces to the next indent stop, or one tab when the file indents with tabs, and <kbd>⇧Tab</kbd> outdents the line. <kbd>Tab</kbd> with part of one line selected replaces it.
- **Toggle Comment** puts the comment marker at the indentation of the least indented line, and leaves blank lines alone. If some lines are commented and some not, it comments all of them. CSS, HTML and Markdown have only block comments, so it wraps the selection in one, and pressing it again takes it off. Those comments can't hold another, so it beeps when the lines already have one. JSON has no comments, so it beeps. One **Edit ▸ Undo** undoes it.
- With the cursor next to a bracket, `(`, `[` or `{`, it and the bracket that matches it are shaded. Brackets in strings and comments don't count.

### Indentation

Each file tab works out how to indent, and how wide to draw a tab, from the first of these that says:

1. the workroom's `.editorconfig` files;
2. [Settings ▸ Editor](settings.md#editor), when it isn't set to **Detect**;
3. the file's own lines, read when it opens: tabs if more of its indented lines start with a tab, otherwise spaces, as wide as its most common step. A file with fewer than 5 indented lines doesn't count;
4. the file's language: tabs for Go and Makefiles, 4 spaces for Python, Swift, Rust and SQL, and 2 spaces for Ruby, JavaScript, TypeScript, JSON, YAML, TOML, HTML, CSS, Markdown and shell scripts. Any other file gets 4 spaces.

Workroom checks for `.editorconfig` files from the file's folder up to the workroom's folder. It ignores rules above the first `root = true` and never reads `~/.editorconfig`. It uses `indent_style`, `indent_size`, `tab_width`, `trim_trailing_whitespace` and `insert_final_newline`. It checks when the file opens and again each time you save it. A file it can't read is skipped.

When `trim_trailing_whitespace` or `insert_final_newline` is on, in `.editorconfig` or in Settings, saving makes the change in the tab too, and one **Edit ▸ Undo** takes it back. If you’ve already edited the text when the rules arrive, Workroom applies them only to the copy it saves.

### Changes on disk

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

### Unsaved changes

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
