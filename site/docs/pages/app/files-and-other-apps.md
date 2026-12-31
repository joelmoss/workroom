---
title: Files and other apps
description: Open files, folders and images from a terminal, and open Workroom from the command line, Finder and other apps.
---

<!-- stable -->

<kbd>⌘</kbd>-click a file path in a terminal to open the file. The stable release opens it in your editor, and Nightly opens it in a [file tab](#open-file-paths-in-a-file-tab). A <kbd>⌘</kbd>-click on anything else goes to the terminal as an ordinary click.

## Open file paths in your editor

In the stable release, this works on paths that point at a real file, including relative paths and `file:line:column` forms. VS Code, Zed and Xcode open the file at that line.

Choose the editor in **Settings ▸ Terminal ▸ Open file paths in**. It lists **Default App**, which opens the file as Finder would, and whichever of Visual Studio Code, Zed and Xcode you have installed.

### Open file paths in a file tab {nightly}

You can edit and save the file in its tab. A path such as `main.swift:42:7` takes you to line 42, column 7. A path that a program broke over two lines, as Claude Code and Codex do, works too.

| The path is | What opens |
| --- | --- |
| A file in a workroom's folder | A file tab in that workroom, or the tab it is already open in |
| Any other file on the same machine | A file tab in the terminal's own workroom. See [Files outside the workroom](inspector.md#files-outside-the-workroom) |
| A supported image | An [image tab](#view-an-image) |
| An image, audio, video, PDF or font that Workroom can't show, such as one over 8 MB | Its default app |
| Any other file Workroom can't show | Finder, so a click never runs a program, an installer or a script |
| A folder in the workroom's folder | The inspector's **Files**, with the folder selected |
| Any other folder | Finder |
| Nothing that exists | Nothing |

In a terminal on a remote host, the path is read on the host. A file that a tab can't show opens with a message saying so, because no app on this Mac can open it. A folder outside the workroom shows **Not in this workroom**.

### View an image {nightly}

Hold <kbd>⌘</kbd> and click an image in a terminal to open the whole image in a read-only tab, even if you can see only part of it. The tab keeps the image if the terminal scrolls, replaces it or closes.

For an image file such as a PNG, JPEG or WebP, click it in **Files**, <kbd>⌘</kbd>-click its path or run [`workroom open screenshot.png`](../cli/workroom-open.md). Files up to 8 MB work, on this Mac or on a host.

| To do this | Use |
| --- | --- |
| Zoom | Pinch, or <kbd>⌘+</kbd> and <kbd>⌘-</kbd> |
| Pan | Drag, or scroll with two fingers |
| Show one screen pixel per image pixel | <kbd>⌘0</kbd> |
| Fit the pane, without enlarging a small image | <kbd>⇧⌘0</kbd> |
| Switch between the two | Double-click |
| Close the tab, and return to an inline image's terminal | <kbd>⌘W</kbd> |

A checkerboard shows where the image is transparent. The tab keeps its zoom and position when you switch away and back.

## Open a file from the command line {nightly}

[`workroom open`](../cli/workroom-open.md) opens a file or an image from a Workroom terminal, or from anywhere else on your Mac:

```sh
workroom open app/models/user.rb:42
```

The file opens in a tab beside the terminal you ran it in, or as a split with `--split right` or `--split down`. A path that doesn't exist yet opens as a new, empty file, as long as its folder exists. Saving creates the file, and closing it without saving creates nothing.

With `--wait`, the command waits until you close the file's last tab, so Workroom can be your Git editor:

```sh
git config --global core.editor "workroom open --wait"
```

Workroom never sets `$EDITOR` for you.

## Open the whole workroom in an editor

**Room ▸ Reveal in Finder** shows the workroom's folder. You can also click the folder path in a pane's footer to copy it or reveal it.

In the stable release, use **Room ▸ Open in** or the editor button in the title bar. Both need Visual Studio Code, Zed or Xcode installed. In Nightly, both are gone: run `xed .`, `code .` or `zed .` in the workroom's root folder, in a terminal on your Mac.

## Open a terminal from another app {nightly}

Choose Workroom in apps that ask macOS which terminals are installed. Apps with their own list may not show it. Installing Workroom doesn't change your default apps.

When another app opens a folder in Workroom, a new terminal starts there. Its tab opens in the local project or workroom that contains the folder, or as a [standalone terminal](standalone-terminals.md) when none does. A workroom that is still being created can't take one, so finish its setup first.

### Run a program from another app

When another app opens an executable file, Workroom shows its full path and asks before running it.

- **Run** runs the program once on your Mac, in its own folder. Choose it only for files you trust.
- **Edit** opens a script to read without running it.
- **Cancel** does nothing.

A script with hidden formatting characters in its path opens in the editor, without a **Run** option.

The tab keeps the output after the program finishes. If you quit while it is running, Workroom warns you that it will stop, wherever its tab is. Reopening Workroom won't run it again.

If the program prints a relative path, <kbd>⌘</kbd>-click opens it from the folder where the program started, unless the program reports a different one.

## Open text files from Finder {nightly}

Finder lists Workroom under **Open With** for every text file. To open text files in Workroom when you double-click them, or run `open notes.md`, turn on **Settings ▸ Editor ▸ Open text files in Workroom**.

It covers plain text, source code, scripts, JSON, YAML, XML and Markdown. Workroom adds file types for common extensions macOS doesn't know, such as `.toml`, `.tsx`, `.go` and `.rs`. macOS treats `.ts` files as video, so they keep their own app.

The setting names the build it applies to, such as **Open text files in Workroom Nightly**. Turning it off gives each type back to the app it had before, or to TextEdit. If you change some types in Finder's **Get Info**, the setting shows how many Workroom still opens, with **Set for All Text Files** to take the rest back. A development build can't turn it on.

### Where the file opens

- A file in a project's or workroom's folder opens there, in the window showing it, or in a new window.
- Any other file opens in the workroom or terminal selected in the frontmost window. If that is on a remote host, or nothing is selected, the file opens beside a new standalone terminal.
- A file opened while Workroom isn't running opens once your windows are back, or after first-run setup.
- For an executable script, choose **Edit** to open it the same way.

A file that a tab can't show, because it isn't text or is over 8 MB, offers **Open with Default App**. It uses the next app macOS lists for the file, or shows the file in Finder.
