# TextEngine: our fork of CodeEditTextView

This package began as a copy of CodeEditTextView (MIT, `LICENSE`). It is ours now (ADR 0087): we
change it freely and don't track upstream, so there is no refresh script and no checksum. Upstream
has been quiet since July 2025.

- Upstream: https://github.com/CodeEditApp/CodeEditTextView
- Version: `0.12.1`
- Commit: `d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec`

The first commit that adds this package holds upstream's `Sources` and `Tests` unmodified, with
the folders renamed, so `git log -p` on this directory shows every change we made.

## What we changed

- Upstream's SwiftLint plugin is dropped; `make app-format` and `make app-lint` cover the code.
- The modules are renamed `TextEngine` and `TextEngineObjC`, and upstream's `CodeEditTextView`
  SwiftUI stub, kept only to point at CodeEditSourceEditor, is gone.
- No dependencies. Upstream used TextStory for `TextMutation` and a few `NSTextStorage` helpers,
  Rearrange (through TextStory) for some `NSRange` and `IndexSet` helpers, and swift-collections
  for one `Deque`. `Extensions/TextMutation.swift` has our own versions, and the view reuse queue
  is an array.
- Syntax colour is applied at draw time (ADR 0087). `ColourTable` keeps colour spans per line, on
  the `TextLine`, in offsets from the line's start and in 4 KB chunks for long lines; every edit
  clears the lines it touches. `GlyphDrawing` draws each fragment's glyphs with Core Text, takes
  colour from the table, and skips glyphs outside the visible rect. Colour emoji draw as runs,
  where Core Text puts them. Colour never enters the text storage.
- `LazyTextStorage`, the view's own storage, fixes attributes lazily and skips the
  paragraph-wide invalidation `NSTextStorage` runs after every edit.
- With wrap off: the view grows to the widest line laid out (a shadowed `maxFoundLineWidth` kept it
  as wide as the window) and narrows again when that line is shortened or deleted (upstream only
  ever grew it): `LineWidths` counts the lines at each width. A wider document no longer lays out
  the lines on screen again.
- Changing the layout manager's render delegate drops the fragment views made for the old one.
- Views exist only for the lines in view. A view not yet in a window has an empty visible rect,
  where AppKit's would be its whole bounds and every line of the file would be laid out, leaving
  thousands of hidden subviews. Layout adds a fragment view only when it isn't already a subview:
  AppKit's work for adding one grows with the subview count. Together these took typing in an
  8 MB file from 85 ms a keystroke to under 1 ms.
- Edits replace the lines they touch with the lines the edited text has there, as a fresh build
  would find them, and leave every other line's `TextLine` (and its layout and colour) alone.
  Upstream split and merged lines piece by piece, which joined a lone `\r` to the text after it
  and dropped the colour of the line after a replaced line break. An edit across many lines builds
  the tree again in one pass: deleting all of an 8 MB file took 256 ms and takes 22 ms, pasting
  it back 410 ms and 58 ms. The line iterators step node to node, not from the root each line.
- A replace inside an outer editing group (undo and redo open one) doesn't scroll to the caret:
  the lines aren't updated until the group ends, and laying them out read past the text and
  crashed. Undo and redo scroll after their group.
