---
title: Find files and text
description: Open a file by typing part of its path, and search the text of every file in a workroom.
nightly: true
---

Both searches work on this Mac and on a remote host, with the inspector closed.

## Go to File

Press <kbd>⌘P</kbd>, or choose **Go ▸ Go to File…**, to find a file by typing part of its path. A box opens at the top of the window. It searches the selected workroom or project. For a standalone terminal, a terminal group or the Quick Terminal, it searches the Git repository the terminal's folder is in. It finds the files [**Files**](inspector.md#files) lists, ignored files such as `.env` included, but not what is inside an ignored folder. It lists files only, never folders. Outside a repository the menu item is off, and <kbd>⌘P</kbd> says **Not a git repository**.

Type any letters of the path, in order: `usrctl` finds `app/controllers/users_controller.rb`. A space splits the query, and every part must match. A query with a capital letter matches case exactly. Matches in the file name, at the start of a word and in a run of letters rank higher, and a shorter path wins a tie. Each row shows the file's name, then its folder, dimmed, with the letters that matched picked out. The best 50 show, with a line saying how many more there are. With nothing typed, the box lists the files you opened most recently in that workroom, from **Files**, **Changes**, a terminal or the box itself. It remembers up to 20, and keeps them when you relaunch.

| Key | What it does |
| --- | --- |
| <kbd>↑</kbd> <kbd>↓</kbd>, <kbd>⌃P</kbd> <kbd>⌃N</kbd> | Move the selection. |
| <kbd>Return</kbd> | Opens the file in a file tab that stays open. A file already open in a tab goes to that tab. |
| <kbd>Esc</kbd>, <kbd>⌘P</kbd> | Closes the box. A click outside it closes it too. |

Add a line number to open the file at that line: `routes.rb:42`, or `routes.rb:42:7` for a column too. A Markdown file opened this way shows its source. A line past the end goes to the last line.

**Go to File** and **Files** share one list of the workroom's files, so the box works with the inspector closed and doesn't list the files again when **Files** has them. The first time, it says **Listing files…** while it lists them, and you can type meanwhile. A listing that fails shows why, with **Try Again**. When a remote host isn't answering, the box searches the last listing it had and says so.

## Find in Workroom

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
