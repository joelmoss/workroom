---
title: Splits and windows
description: Lay out terminals and workrooms side by side, pop a pane out into its own window, and move work between windows.
---

Splits let you see several terminals, or several workrooms, at once. Windows let you spread them across screens. This page shows how to split, move focus, even out the layout, pop a pane into its own window, and show or hide Workroom with a hotkey.

## Two kinds of split

- A terminal split puts several of one workroom's tabs side by side or stacked.
- A workroom split puts several workrooms side by side in one window, each with its own tabs.

Workroom keeps your layout across launches.

## Split a terminal

| To do this | Use |
| --- | --- |
| Split right | <kbd>⌘D</kbd> |
| Split down | <kbd>⇧⌘D</kbd> |
| Split left or up | **View ▸ Split Left** and **View ▸ Split Up** |
| Close the pane | <kbd>⌘W</kbd> |

Each pane's title bar has **Split right** and **Split down** buttons. You can also right-click a tab, or the terminal, and choose a split from the menu.

The new pane opens next to the focused one, with a new terminal in it. To take a tab out of a split without closing it, right-click the tab and choose **Remove from Split**. On Nightly, each pane of a split also has a **Remove this pane from the split** button in its title bar. The tab keeps running.

## Move focus between panes

Click a pane to focus it. From the keyboard, use <kbd>⌃⌘←</kbd>, <kbd>⌃⌘→</kbd>, <kbd>⌃⌘↑</kbd> and <kbd>⌃⌘↓</kbd>. At the edge of a split they wrap around to the pane on the far side. In Nightly they also move between workrooms and terminals shown side by side, when the one you are in has no pane of its own that way.

<kbd>⌃Tab</kbd> flips to the pane you used last. See [Terminals and tabs](terminals-and-tabs.md#tabs).

With **Dim unfocused panes** on, Workroom shades every pane except the focused one. It is on by default. Turn it off in **Settings ▸ Appearance**.

## Split workrooms

Open a second workroom beside the one you are in. Any of these work:

- Press <kbd>⌥⌘O</kbd> (**File ▸ Open Workroom (split right)**) and pick an existing workroom.
- Press <kbd>⌥⌘N</kbd> (**File ▸ New Workroom (split right)**) to create one beside the current one.
- Right-click a workroom in the sidebar and choose **Open (split right)**.
- Drag a workroom from the sidebar onto a pane. A band shows where it will land.

To take a workroom out of the split, right-click its title bar and choose **Remove from Split**, or click the **Remove this workroom from the split** button in the title bar. It keeps running. The **Close all tabs in this workroom** button next to it closes its terminals. See [Workrooms](workrooms.md).

## Splits with every tab in one row {nightly}

With [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), the tabs of a split always sit next to each other in the title bar, and so do all the tabs of workrooms shown side by side.

- Drag a tab onto its own workroom's panes to split them. A band shows where it will land.
- Drag a tab onto another workroom's panes to show the two workrooms side by side. The terminal stays in its own workroom.
- Split tabs stay together. Dragging one tab of a terminal split among its own workroom's tabs moves the whole split. Dragged into another workroom or group, or clear of them all, that terminal leaves the split and moves alone. Dragging the only tab of a workroom shown side by side with others moves them all. Their tabs are in the order of their panes, so to change it, move the panes.
- When a split ends, its tabs stay where they are.

## Even out a split

With **Automatically resize splits evenly** on, Workroom evens out the dividers whenever a pane joins or leaves a split, or you drag a pane to a new place in it. A third pane then never lands at a quarter of the width. Only the dividers that run the same way as the pane that joined or left are evened: adding or closing a pane beside another never changes a pane's height, and adding or closing one above or below never changes its width. It is on by default. Turn it off in **Settings ▸ Appearance**.

### Workrooms side by side

When workrooms are side by side, each one gets a share of the width for every terminal it shows across. With one terminal in the left workroom and two side by side in the right, the right workroom takes two thirds, so all three terminals are the same width. Workrooms above and below each other share the height the same way, by terminal rows. The divider between the workrooms moves when you add or close a terminal, and when you switch a workroom between a tab that is split and one that isn't, so the terminals you can see stay the same width, unless that would make a terminal narrower or shorter than the smallest pane size, in which case it stays where it is.

Workroom 3.0 removed the **View ▸ Resize Splits Evenly** and **View ▸ Resize Workroom Splits Evenly** commands that evened a split out by hand.

## Pop a pane out into its own window

Any pane can leave the main window and live in a window of its own. The terminal keeps running. This is useful for a second display or a long-running log.

To pop a pane out:

- Press <kbd>⌃⌘O</kbd> with the pane focused (**Window ▸ Move pane into new window**).
- Click **Move to new window** in the pane's title bar.
- Right-click the tab, or the terminal, and choose **Move to New Window**.
- Drag the pane's title bar, or its tab, out past the edge of the window.

The pane opens in a window named after its terminal, with a pane footer along the bottom. The window holds only that pane, so you can't open a new terminal or split in it. Its right-click menu has no **New Terminal** or splits, and **Close Terminal** there closes this pane.

To put it back, press <kbd>⌃⌘O</kbd> again (**Window ▸ Move back to main window**), click **Move Back** in the window's toolbar, or right-click and choose **Move Back to Main Window**.

> [!WARNING]
> The window's red button and <kbd>⌘W</kbd> close the pane, not only the window, and end its terminal. Workroom asks first if a process is still running. **Move Back** is the way to close the window and keep the terminal.

Workroom restores a popped-out pane to the same place when you relaunch.

### Its place in the main window

A popped-out pane keeps its place in the main window: its tab stays where it was in the tab strip, and in a split its pane stays in the split. That pane says the terminal is open in another window, and offers two buttons:

- **Go to Window** brings the pane's window to the front.
- **Pull Back Here** moves the terminal back into this pane, where it was in the split and the tab strip. Press <kbd>Return</kbd> for it while that pane is focused.

The pane keeps its title bar, with the terminal's name and its close button. Its tab, its title-bar tab and its row in the sidebar's **Open Tabs** view show a pop-out icon before its name, which is dimmed. Clicking that tab shows the pane in the main window and leaves the terminal's window where it is. **Move Back** in the window's toolbar and <kbd>⌃⌘O</kbd> also put the terminal back in its place.

The terminal's window grows out of its pane as it opens, and shrinks back into the pane when the terminal goes back. A pane you drag out of the window opens where you let go. With **Reduce motion** on in System Settings ▸ Accessibility ▸ Display, the window fades in and out instead.

Closing the tab, with its **✕** or <kbd>⌘W</kbd>, closes the terminal and its window, and Workroom asks first if a process is still running. When a workroom moves to another window, its popped-out panes keep their places there. If a popped-out pane's window can't come back after a relaunch, the terminal goes back into its pane.

## Move a workroom to another window

A whole workroom, with all of its terminals, can move to a new window or into another Workroom window.

- Drag a workroom's tab, or its title bar, out of the window. Drop it on another Workroom window to join that window, or anywhere else to open a new one.
- Right-click a workroom and choose **Move to New Window**.
- Use **Room ▸ Move Workroom into New Window**.

A terminal can also move by itself with **Move to New Window** from its tab menu, right-click menu or sidebar row, then **Move Back to Main Window**. A Quick Terminal pane can move into any open workroom with **Move to…**, or by dragging it onto a window (see [Quick Terminal](terminals-and-tabs.md#quick-terminal)). More in [Workrooms](workrooms.md#move-a-workroom-to-another-window).

To open an empty window of your own, choose **Window ▸ New Window**.

## Show or hide Workroom from anywhere

<kbd>⌘§</kbd> hides Workroom when it is in front, and brings it back from any other app. It works system-wide. **Workroom ▸ Show/Hide Workroom** is the same command, and **Settings ▸ Shortcuts** changes its keys or removes it. See [Settings](settings.md#shortcuts).

To cycle through Workroom's windows, the Quick Terminal's too, press <kbd>⌘`</kbd>, or <kbd>⇧⌘`</kbd> to go the other way. **Window ▸ Next Window** and **Previous Window** do the same.
