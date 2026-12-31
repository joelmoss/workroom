---
title: Quick Terminal
description: Slide a terminal in over any app with one shortcut, place it where you like, and move terminals in and out of it.
---

<!-- stable -->

The Quick Terminal is a panel of shells that slides in over the app you're using. It belongs to no workroom. It is a built-in [terminal group](standalone-terminals.md#terminal-groups) that can't be deleted or renamed.

## Show and hide it

Press <kbd>⌥§</kbd> from any app to slide it in, and again to slide it away. Change or remove the shortcut in [**Settings ▸ Shortcuts**](settings.md#shortcuts).

These open it too, and close it while it shows:

- the Quick Terminal button in the activity bar at the window's right edge
- **File ▸ Quick Terminal**

You can also choose **Quick Terminal** from the **+** menu at the top of the sidebar's **Open Tabs** view.

It slides away when you click another window or switch apps, and when you hide Workroom with <kbd>⌘H</kbd>. <kbd>Esc</kbd> goes to the terminal. Hiding the panel keeps its shells and their scrollback.

With **Slide away when it loses focus** off, it stays up when you click elsewhere. If it is behind another window, the shortcut brings it forward first, and slides it away when you press it again.

The rest of Workroom stays where it was. The panel opens on the current Space, over a full-screen app too, and while Workroom is hidden.

## Place it

It appears on the screen your pointer is on, against the top edge.

- Drag the empty part of its tab bar, or a footer, to slide it along the edge or move it to another edge.
- Drag its sides to resize it.

It keeps its size and place, even after you close it. [**Settings ▸ Terminal ▸ Quick Terminal**](settings.md#quick-terminal) also sets the edge, whether it slides away, and its starting folder.

## Tabs and panes

They work as a workroom's do, with the shortcuts you set for workrooms: <kbd>⌘T</kbd>, <kbd>⌘1</kbd> to <kbd>⌘9</kbd>, <kbd>⌘D</kbd>, <kbd>⇧⌘D</kbd>, and <kbd>⌃⌘</kbd> with an arrow key. See [Splits and windows](splits-and-windows.md). It has no inspector.

New shells start in its starting folder, or in [**New terminals open in**](settings.md#terminals-with-no-project) when it has none. A new folder applies from the next new shell.

<kbd>⌘W</kbd> closes the focused pane and ends its shell, asking first as a workroom does. A pane whose shell exits stays open until you close it. Closing the last tab hides the panel, and you get a new shell the next time you open it.

Its shells are kept when you quit, and come back when you open Workroom again. A crash of the app doesn't end them. See [Sessions](sessions.md).

## Move terminals in and out

**Move to…** works on its terminals as on any other, and lists the Quick Terminal as a place to move to. With more than one window open, the workrooms are listed under each window.

To drag one out, drag its tab or title bar out of the panel and drop it on a window. It joins the workroom whose tab or pane you drop it on, or the window's selected workroom anywhere else. A workroom on a remote host can't take one. See [Move a terminal](standalone-terminals.md#move-a-terminal) for dragging one in.

**Move to New Window** pops a pane out into a window of its own, and **Move Back to Main Window** returns it.

## Notifications

Its terminals notify you as a workroom's do, listed as "Quick Terminal". Opening a notification slides the panel in on that pane. While the panel is in front, toasts show in it. Closing a terminal removes its notifications. See [Notifications](notifications.md).
