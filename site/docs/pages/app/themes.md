---
title: Themes
description: Choose light and dark themes, star favourites and add your own Ghostty theme files.
---

<!-- stable -->

Choose themes in **Settings ▸ Themes**, or with the smaller picker on <kbd>⇧⌘K</kbd>.

## Choose a theme

The **Appearance** switch, at the top of the pane and in [Settings ▸ Appearance](settings.md#appearance), decides which of your two themes is on screen: the light theme while the appearance is Light, the dark theme while it is Dark. Terminals change with it. The pane shows the switch beside the name of your theme family, or **Custom** when your two themes come from different families.

Under it, two small Workroom windows show your light theme and your dark theme as the app would look, with the name of each. The one on screen says **On screen**. Click a window to browse themes for that side.

Below the windows, choose what to browse, and search by name:

- **Family** lists the theme families, each as its dark theme beside its light one. Choosing one sets both your light theme and your dark theme.
- **Light** lists only light themes. Choosing one changes only your light theme.
- **Dark** lists only dark themes. Choosing one changes only your dark theme.

Each theme shows a few lines of terminal output in its own colours. Your current choice is outlined and ticked. While browsing the other appearance, such as **Light** while the appearance is Dark, a note says **Applies when the appearance is Light**: your choice is saved, and the screen keeps its theme until the appearance changes.

<kbd>⇧⌘K</kbd> (**View ▸ Theme…**) opens a smaller theme picker from the theme button in the activity bar, with the same **Family**, **Light** and **Dark** tabs over a search field. It opens on the tab for the appearance that is showing. <kbd>↑</kbd> and <kbd>↓</kbd> apply the theme as you move, and <kbd>Return</kbd> or <kbd>Esc</kbd> closes it.

The theme button, and the appearance button that switches between System, Light and Dark, sit in the activity bar at the window's right edge, just above the gear. <kbd>⇧⌘K</kbd> opens the picker from there, to the left of the bar, in every window.

Your own Ghostty theme files in `~/.config/ghostty/themes` are listed too, each with a **Yours** label. Workroom puts each file with the light or dark themes by its background colour. A file with the same name as a bundled theme replaces it. A file Workroom can't read is not listed.

A family is hidden from **Family** while one of its two themes isn't on its own side, for example when a dark file of yours replaces its light theme. You can still choose its other theme on its own.

If your light theme is missing, or is now a dark theme, Workroom shows **Workroom Light** in its place. If your dark theme is missing, or is now a light theme, it shows **Workroom**. The window for that side says so beside the theme's name. Your choice is kept, so the theme comes back when its file does.

## Favourite themes

Star the themes and families you come back to. Each theme and family has a star at the end of its name: it shows while you point at the theme, and stays filled on a favourite. Click it, or choose **Add to Favourites** from the theme's right-click menu, to star or unstar a theme without choosing it. <kbd>⌘D</kbd> stars or unstars the theme you're on: the highlighted one in the <kbd>⇧⌘K</kbd> picker, or your current choice in the Themes pane. A theme is starred by its name, on whichever side it's on, and a family is starred apart from its themes.

The star at the end of the search field, or <kbd>⌘F</kbd>, lists only your favourites, on whichever of **Family**, **Light** or **Dark** you're browsing, and together with the search. The Themes pane and the <kbd>⇧⌘K</kbd> picker share it, and it stays on until you turn it off. A theme you unstar while only favourites are listed stays in the list until you change tab or search, so you can star it again. With no favourites on a tab, the list says so and offers **Show All Themes**.

A favourite whose theme file goes missing keeps its star, and is listed again when the file comes back.
