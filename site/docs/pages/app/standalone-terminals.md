---
title: Standalone terminals and groups
description: Open terminals that belong to no project, keep several together in a terminal group, and move a terminal anywhere else.
---

<!-- stable -->

You can use Workroom for terminals alone, with no project at all. A window with no projects shows the sidebar's [**Open Tabs** view](projects.md#the-open-tabs-view), which lists these terminals.

## Terminals with no project

A **standalone terminal** belongs to no project and no group. It has its own tab in the title bar and its own row in the **Open Tabs** view.

To open one:

- Press <kbd>⌥⌘T</kbd> from anywhere.
- Press <kbd>⌘T</kbd> when a project's row, a standalone terminal or nothing is selected.
- Choose **New Terminal** from the **+** at the top of the **Open Tabs** view.

It starts in the folder set in **Settings ▸ Terminal ▸ New terminals open in**, and comes back after a quit or a crash. It has no run command. Its inspector follows the folder the terminal is in: see [Terminals and the inspector](inspector.md#terminals-and-the-inspector).

A standalone terminal or a group is listed only while it has a tab in the window. Select one that another window holds, and that window comes forward. Closing a window closes its standalone terminals, and asks first when it has any.

Right-click its row for **Rename…**, **Move to…**, **Pop Out** and **Close**. Its tab in the title bar has **Rename…**, **Move to New Window** and **Close**, and in Nightly, with [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), **Move to…** too. **Rename…** edits the name on the row, or asks in a sheet while the sidebar is hidden or shows **Projects**.

### Where you go when one closes

When you close the terminal you're in and its row goes too, you go back to the last place you selected in the window that still has a terminal open, a workroom included. If there isn't one, the nearest row above it in the **Open Tabs** view is selected, else the nearest below. Closing a terminal in a group that has others left moves you to the tab beside it.

In Nightly, with [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), you go to the tab you used last in the window instead. If the closed terminal was in a split or side by side with something else, you stay in the split.

## Terminal groups

A **terminal group** keeps several terminals with no project together. A window uses it as it does a workroom: it has one tab in the title bar with its own tab strip underneath, and <kbd>⌘T</kbd>, <kbd>⌘W</kbd>, splits and <kbd>⌘1</kbd> to <kbd>⌘9</kbd> work inside it. The header above its terminals shows its name. In Nightly, the header shows only while the group is side by side with another. Each window keeps its own terminals in a group. Its inspector follows the focused terminal's folder.

Its row in the **Open Tabs** view lists its terminals. Click the arrow that replaces the row's icon on hover, or right-click and choose **Collapse** or **Expand**, to fold them. VoiceOver offers both as actions. Selecting the group unfolds it. Drag rows to reorder them.

### Named and unnamed groups

| | Unnamed | Named |
| --- | --- | --- |
| How you make one | Split a standalone terminal with <kbd>⌘D</kbd> or <kbd>⇧⌘D</kbd>, or clear a group's name | Choose **New Terminal Group…** from the **+** in the **Open Tabs** view or in **Move to…**, or drag terminals together |
| What it's called | **Group 1**, **Group 2** and so on, for as long as it lasts | The name you give it. Workroom asks first, and **Cancel** leaves the terminals as they were |
| When it goes | When one terminal is left, which becomes standalone | When no terminal is left |

In Nightly, splitting a standalone terminal makes no group. The new terminal is a standalone one, shown beside the first.

The counts include every window. Closing a terminal, moving it out of the group or closing the window that holds it can each leave a group empty. Workroom doesn't ask before a group goes. In Nightly, a file or diff still open in a group keeps it until you close that too. Quitting keeps every group.

### A group's menu

Right-click a group's row, or its tab in the title bar:

- **New Terminal in** and the group's name.
- **Rename…** changes the name. Clearing it makes the group unnamed.
- **Set Starting Folder…** picks where its terminals start, in place of **New terminals open in**.
- **Delete** removes the group and keeps its terminals open, each as a standalone terminal. It asks first when there are any.

A group's name belongs to the app. Other Macs and scripts don't see it.

The [Quick Terminal](quick-terminal.md) is a built-in group. It is never deleted.

## Move a terminal

A terminal keeps running when it moves, with its scrollback.

Choose **Move to…** from its tab, its row, or the right-click menu inside it, or click the move button in its pane's title bar. In the stable release, a standalone terminal's tab doesn't have **Move to…**, so use its row. It lists **Standalone Terminal**, **Quick Terminal**, your groups, **New Terminal Group…**, and every workroom open in a window, written *project / workroom*. A checkmark shows where the terminal is now.

A terminal on a remote host can't become standalone or join a group, and nothing can move into a remote workroom, because the shell runs where it started.

### Move by dragging

You can drag:

- a terminal, by its tab, its pane's title bar or its row in the sidebar
- a standalone terminal, by its row or its tab in the title bar
- a whole terminal group, by its row, its tab in the title bar or the title bar above its panes

Dragging a workroom's row or tab reorders workrooms, splits the window or moves the workroom to another window.

| Drop it on | What happens |
| --- | --- |
| A group, a workroom or the Quick Terminal: its row, its title-bar tab or its title bar | It joins at the end |
| A standalone terminal: its row or its tab | Workroom asks you to name a new group of the two. A group you dropped takes the terminal in and keeps its name |
| A terminal's tab | It joins that terminal's group or workroom, before or after it by which half of the tab you're over |
| A terminal's row | It joins that terminal's group or workroom, above it |
| The **Open Tabs** tab at the top of the sidebar | A terminal from a group or workroom becomes standalone |
| The empty space in the title bar | A terminal from a group or workroom becomes standalone, with its tab where you let go |
| A gap between rows in the **Open Tabs** view | A terminal from a group or workroom becomes standalone there |

A group or a standalone terminal dropped in the title bar's empty space, or between rows, only changes its place.

Nightly only. With [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row), the title bar takes drops differently. See [Move a terminal in one row](#move-a-terminal-in-one-row).

The place it will go is highlighted, with a line or a gap where it will land. Letting go anywhere without a highlight does nothing. Dragging a tab along its own strip still reorders it, and dragging it onto a pane's edge still splits the pane.

To drop on a workroom's row in the project tree, rest the drag on the **Projects** tab for a moment and the sidebar switches. Rest it on **Open Tabs** to get back. A drag that starts on a terminal's row in the project tree doesn't switch.

### Drag in the Open Tabs view

Rows slide apart to show where a terminal will land. A tab or a pane's title bar dragged over the list moves its own row there, by the same rules.

- **Over the middle of a row,** it joins that row's group or workroom. On a standalone terminal's row, the two become a new group.
- **Near a row's top or bottom edge,** the gap opens above or below the row. Above the first row and below the last work too.
- **Among a group's or workroom's terminals,** it joins in that place, after the last one included.
- **On a group's own row,** the middle joins at the end, the lower edge opens the gap above its first terminal, and the top edge puts the gap above the group.
- **Just under a group's last terminal,** the gap is the group's until you reach the next row's top edge.
- **Over its own group's or workroom's rows,** it reorders them. The top half of the group's or workroom's own row puts the gap above it.
- **A folded group's row** takes a drop anywhere below its top edge. A terminal's row that can become standalone joins only over the middle.
- **A tab whose group or workroom is folded** opens its gap under that row.

### Drag into the Quick Terminal

While its panel is showing, drag a terminal or a group from any window over one of its tabs. It joins in that place. The panel stays up while you drag, and slides away when you let go anywhere else.

### Move a terminal in one row {nightly}

With [every tab in one row](terminals-and-tabs.md#every-tab-in-one-row):

- Dragging a tab along the title bar changes only its place there. It never joins the tab you drop it on, and never leaves its workroom or group.
- A pane dragged by its title bar into the window's title bar does the same with its tab. So does a terminal's row in the sidebar.
- To move a terminal to another workroom or group, choose **Move to…**, or drag its tab onto that workroom's or group's row in the sidebar.
- To make a terminal standalone, choose **Move to…**, or drag its tab onto the **Open Tabs** tab at the top of the sidebar.
- A file's tab and a run command's tab stay in their workroom.
- A group has a title bar to drag only while it is side by side with another. It can't be dropped in the window's title bar.
