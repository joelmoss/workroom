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
  the `TextLine`, in offsets from the line's start and in 4 KB chunks for long lines. An edit
  leaves the colour before it in place and moves the colour after it with its text, across lines
  it splits or joins (Return, Backspace at a line's start), so only what it put is plain until a
  highlighter colours it again: a line doesn't flash plain while the text is parsed again (ADR
  0087, amended 2026-12-14). `GlyphDrawing` draws each fragment's glyphs with Core Text, takes
  colour from the table, and skips glyphs outside the visible rect. Colour emoji draw as runs,
  where Core Text puts them. Colour never enters the text storage.
- A highlighter colours only what is near the view (#895). `ColourTable.uncolouredRanges(in:)`
  says which lines, or chunks of a long line, in a range have no colour yet, as `setColours`
  grows them; `extent(of:)` is the range `setColours` grows a range to, for colouring it again in
  place; `colour(at:)` reads the colour at an offset. `invalidateColours(keeping:)` advances a
  generation and stamps only the chunks to keep while a new parse is queried. Every other chunk
  reads as plain to drawing, editing and accessibility, without walking the file. New colour
  replaces the chunk's old spans, so a chunk never holds more than one generation.
  The layout manager tells its delegate when
  it has laid lines out (`layoutManagerDidLayOutLines`), in a frame or between frames, and the
  view posts `TextView.linesDidLayOutNotification`, so a highlighter and a line-number gutter
  follow what is in view.
- `TextView.setFont(_:textColor:)` draws the whole text in a new font: upstream's `font` changes
  only typed text, and a line not laid out kept the old font's estimated height. It estimates
  every line again and keeps the text at the top of the view in place. Setting `font` forgets
  the estimated line height too, so a text set after it is estimated at the new font's.
- `TextLayoutManager.reset()` takes the fragment views off screen as well as out of the reuse
  queue. Upstream only emptied the queue, so after a new font or text the old rows stayed drawn
  under the new ones.
- `TextLayoutManager.prepareLine(containingOffset:)` (ours) breaks one line into rows at the
  current font without laying out its views. `setFont` calls it for the line at the view's top,
  so a zoom partway through a wrapped line keeps that row at the top, not the line's first row.
- Read-only text selects as a read-only `NSTextView` does: a click places the selection,
  Shift-click extends it, and the arrows, Home, End and page keys move or extend it
  (`handleSingleClick`, `keyDown`). Upstream returned early when not editable. Editing stays
  refused by `replaceCharacters`. The caret is drawn as in editable text: it shows where the
  selection is, and its move is what draws the view again after a plain click.
- An inactive emphasis (find's other matches) is a box under the text, with no copy of the text
  over it (`createEmphasisLayer`). Upstream drew the box over the text and the text again over
  it, black or white by the system appearance: doubled, bold in a light theme, and unreadable in
  a dark theme the app chose itself.
- An active emphasis (find's current match) draws its copy of the text a row at a time, each
  where the engine laid that row out (`layOutTextRows`, from the layout manager's `rowsFor`).
  Upstream drew the whole range in one layer at the box's bounds, so a match that wrapped showed
  its text on one line across both rows, over the text it should have shown.
- `selectLines(anchor:active:)` selects whole lines, but for the last one's line break, with
  the end at the active line the one Shift-arrows move: a gutter's selection. Upstream has none.
- The arrows move a selection as `NSTextView`'s do, measured on one with the same text, mouse
  events and keys (`SelectionModelTests`). A selection made with the mouse has no anchor, so
  the first Shift-arrow moves the end it points to, and that end keeps its own column
  (`updateSelectionPivot`); upstream moved it in the start's column. A Left or Right leaves a
  caret with no anchor and its own column; upstream kept the selection's, so Shift-Left after
  Right gave a negative length. Down from a selection goes below its last character at its
  start's column, Up above its start (`moveSelection`, `findSelectionStartLocation`); upstream
  went a line too far after a line selected with its break, in the column of the end the keys
  last moved. A move to either end of the text leaves the caret's column (`updateSelectionXPos`);
  upstream kept the one from before.
- A drag selects from where the button went down (`mouseDown` sets `mouseDragAnchor`, but for
  a Shift press). Upstream anchored it at the first drag event, so a drag that moved a
  character before that event left the first one out, and one with a single drag event
  selected nothing.
- Read-only text also answers the Control-key moves the system binds (Control-N, P, F, B, A,
  E and the like): `keyDown` interprets a key with Control, and `doCommand` runs only a move or
  scroll, sending any other command's key on up the chain as before. `moveForward` and
  `moveBackward` (with their Shift forms) are new: upstream didn't answer Control-F or
  Control-B at all.
- Text always has a caret, as `NSTextView`'s does: a new view's is at the top, and
  `setTextStorage` puts it there when none of the old selection fits the new text. Upstream
  started with none and dropped one that didn't fit, so the arrows did nothing until a click.
- A selection change posts `.selectedTextChanged` for the text view, as `NSTextView` does, so a
  screen reader hears the caret move (`postSelectionChanged`). Upstream posted no
  accessibility notification at all.
- Accessibility answers as `NSTextView` does, and `AccessibilityParityTests` compare the two
  (#894):
  - Lines are rows on screen, counted in UTF-16 units. `AccessibilityRows` keeps the count of rows
    before each line, cut back from an edited line and dropped when the width, break strategy or
    line height changes. A line laid out at the width uses its fragments; a short ASCII line
    narrower than the width at the font's widest glyph is one row; a long line breaks with
    `LongLineRows.rowLengths` (new) only as far as asked, keeping its rows up to an edit in it; and
    any other line breaks with `RowBreaker` alone, which breaks where the typesetter does.
    Upstream answered lines as text lines, and from estimates.
  - Frames are in screen coordinates (upstream gave the view's), and an empty range's is the
    caret's. They are the new `unionRect()` of the rows, which takes every rect's edges;
    `boundingRect()`, which takes the right edge from the lowest rect, stays as upstream has it for
    scrolling a selection into view. `rowsFor(range:in:)` clips the range to the line, so a range
    over several lines keeps the rows after the first.
  - A point finds the character whose glyph is under it, either half, and none past a row or a
    line's end. Upstream gave the caret's nearest boundary.
  - The attributed string carries the AX keys another process can read: font, the syntax colour
    from the `ColourTable` (or the text colour) and a composition's underlines. AppKit's keys made
    `AXAttributedStringForRange` fail outside the app. The style range is the colour run, found by
    stepping across lines in the tree and kept until the colour or text changes.
    `TextLineStorage.position(before:)` is new for it: the in-order predecessor, as
    `position(after:)` is the successor.
  - `AXTextInputMarkedRange` (the legacy attribute API, as `NSTextView`), no label of its own (the
    app sets it), a value set only when editable and undoable, and the insertion point's line
    `NSNotFound` for a selection.
  - Notifications: `.valueChanged` once an edit and when the text is replaced, `.layoutChanged`
    when the rows move (`takeRowsChanged`, from `layout()`). The edit's comes through a new
    `TextLayoutManagerDelegate.layoutManagerDidEditText()`, empty by default, which the layout
    manager calls after each character edit.
- Marked text keeps the input method's clauses: `setMarkedText` keeps each run's underline style
  and colour (`MarkedTextManager.setClauses`), and they are drawn at draw time, never stored.
  `MarkedRanges` holds `runs` (a range and its attributes each) where upstream held `ranges` and
  one set of attributes; `TextLine` and `Typesetter` apply each run's. A composition without
  clauses gets one underline in the text colour, as before. The selection inside the composition
  is the input method's, not its end, for a screen reader, but draws no fill there: the clause
  being converted shows by its thick underline, as in `NSTextView`. An empty composition ends it.
- Page Up, Page Down, Home and End without Shift scroll and leave the selection, as in
  `NSTextView` (`scrollPageUp`, `scrollPageDown`, `scrollToBeginningOfDocument`,
  `scrollToEndOfDocument`). Upstream had none of them, and nothing else on the responder chain
  answers them, so Home and End did nothing, nor did any of the four in read-only text.
- `LazyTextStorage`, the view's own storage, fixes attributes lazily and skips the
  paragraph-wide invalidation `NSTextStorage` runs after every edit. It also answers `length`
  and `attributedSubstring(from:)` from its own text: `NSAttributedString`'s read `string`,
  which copies the whole text, and the engine calls them per line.
- `NSTextStorage.text` gives the storage's own `NSString`. The engine reads the text per line
  and per row through it, not `string as NSString`: a Debug build copies the whole text for that
  round trip on each read, which made it take 40 s to open a 1 MB file. (Keeping `string` until
  the next edit instead made every keystroke copy it, 21 ms in an 8 MB file in release.)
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
- The typesetter copies the line's text run by run as it typesets, never the whole line at once.
- Each wrapped fragment's CTLine holds only that fragment's text. Upstream built it from the
  fragment's start to the break's offset in the line, so it ran on past the fragment's end, and
  typesetting a long wrapped line grew with the square of its length.
- With wrap off, a caret leaving the view sideways scrolls it a third of its width. After an edit,
  the edited lines are laid out before the caret is checked against the view: until then the
  caret sat at the line's start, so typing past the right edge didn't scroll.
- No line is cut, however long (#893). A line over 4,096 UTF-16 units (`LongLineRows.threshold`)
  is laid out a row at a time, as Zed and VS Code lay out long lines, and only near the view:
  - `LongLineRows` keeps its rows in the line's fragment tree, with estimates standing for rows
    not broken yet. `RowBreaker` breaks them about eight rows of text at a time (512 to 65,536
    units), from a row's start, exactly where
    breaking the whole line would. Rows from the line's start to the frontier are exact. After a
    jump far past the frontier, rows are broken from where it landed (an island); between frames
    the frontier moves on in 4 ms steps until the rows in view are the whole line's
    (`TextLayoutManager+LongLines`). The view stays on the text at its top as estimates above it
    are corrected, and across a width change.
  - A row is typeset when it is looked at, with 32 characters of text on each side and the line's
    base direction, so a right-to-left row draws as it would in the whole line.
  - An edit keeps the rows outside it, and breaking again skips the rows an edit kept. Return
    keeps the first part's rows and hands those after it to the new line. With wrap on, a line
    stays laid out a row at a time down to a quarter of the threshold, so Return in it keeps its
    rows rather than typesetting both halves anew. An edit that changes the line's base direction
    (its first strong letter) lays it out again. Its kept rows keep the colour they were drawn in:
    an edit leaves the colour before it in place and moves the colour after it with its text (to
    the new line, on Return), so typing draws none of them again until a highlighter changes it.
  - Everything that read a line's fragments reads them through `TextLine.fragment(atOffset:in:)`
    and its kin, which break and typeset what they return. Selection fills, drag images and
    `rectsFor(range:)` read a long line's rows only near the view, breaking only those in it, so
    an emphasis on a long line covers only that part of it until the view draws again.
    Accessibility frames text elsewhere in the line by its estimated rows.
  - With wrap off a long line wraps all the same, at the width of 512 zeros (owner,
    2026-12-09): as one row it would be typeset whole, and millions of points wide. Wider rows
    made Japanese and mixed text several times slower to type in: every row below the caret
    re-wraps.
  - A frame breaks and typesets only the rows in view. Rows in the layout padding are shown only
    once they are laid out. Between frames, in 4 ms steps on the run loop's common modes (so they
    run during a scroll), the layout manager lays out ahead 900 points past the padding in 120-point
    bands, settles the long lines in view, then draws ahead the tiles a sideways scroll may show.
    Breaking from the frontier stops at an island, which settling breaks again a few rows at a
    time. An island is never started a fraction of a point above a row's end.
  - The last 48 typesetters that broke rows are kept, so typesetting a row to draw it needn't
    typeset its text again.
- Rows draw into images of their own, which sublayers show, rather than by AppKit into the view's
  layer: AppKit draws a layer-backed view again whenever it moves, and an edit or settling moves
  every row below it. An image is drawn again only when the row, its look or the part of it in
  view changes, and views sit on whole pixels, so moving one never blurs it. A row wider than the
  scroll view (wrap off) is drawn in 256-point tiles, only those in view in a frame.
- Setting colour that is already there redraws nothing, and a colour change redraws only the part
  of a 4 KB chunk that changed. `GlyphDrawing` skips a run wholly outside the clip before copying
  its glyphs.
- The word break strategy's step back to a space checks each character against shared sets;
  upstream built a `CharacterSet` per character, up to 100 per row.
- A point in a fragment finds its offset from the fragment's CTLine's own string start, and a drag
  image clears unselected text by the fragment's offsets, not the line's: upstream's cleared all of
  a wrapped line's later rows.
- `rectsFor(range:)` measures a range in a row from the row's start too: upstream passed the
  line's offsets, so a range on a wrapped line's later row had no rect, and find drew nothing
  there (#895).
- A selection that holds a text's last line break fills that line to the right edge, as
  NSTextView's does: upstream stopped it at the text's end, on the empty line below, so the line
  had no fill and ⇧⌘↓ seemed to leave it out (#895).
- The caret has a shape (`TextSelectionManager.caretShape`: bar, block, underline or hollow
  block), as wide as the character it is on for all but the bar, and a block draws that character
  in `caretTextColor`. It is as tall as the text, centred in a taller row as the text is, and
  clipped to a shorter one; upstream made it the row's height. Its selection's `boundingRect`
  stays the row's, so scrolling to the caret shows the whole row. `caretBlinks` off keeps it
  shown: upstream's only way to stop the blink hid it (#895). `CaretMetrics` (public) holds its
  measures and blink interval, which the engine draws with, so a view that draws the caret
  without a text view, as Settings ▸ Editor's preview does, matches it (#895).
- A view that takes focus back shows its caret again: upstream kept the caret view
  `resignFirstResponder` took out, never added it back, and showed no caret until the selection
  moved (#895).
- `visibleRect` is what the scroll view shows, its top content inset included: the text scrolls
  through that space. Upstream counted it out, as under a toolbar, so the row at the top of a
  scrolled view had no selection fill or current-line highlight (#895).
- Setting `lineHeight` lays every line out again, as `setFont(_:textColor:)` does, and keeps the
  top line in view: upstream left lines out of view at the old height until they were drawn
  (#895).
- One buffer can show in several views, each with its own storage, font and zoom (#896).
  `applyMirroredEdit(in:with:)` applies an edit made in another view: it registers no undo,
  calls no delegate method and works in read-only text, and it posts `textDidChangeNotification`.
  The view's selections stay on their text: one before the edit stays, one after it moves by the
  length change and keeps its length, and one the edit overlaps becomes a caret after the new
  text. `didReplaceCharacters`, the editing view's, collapses every selection and moves later
  ones by the new text's length alone. An edit above the view keeps the text at its top in place.
- The views of one buffer share one undo history (#896). `shareUndoManager(_:)` gives a view a
  `CEUndoManager` without clearing it. `undo:` and `redo:` (⌘Z and ⇧⌘Z, from the Edit menu up the
  responder chain) point the manager at the view they reach before replaying through it, so the
  replay calls that view's delegate and its selection moves. `replaceCharacters` points it at the
  editing view before registering the edit. `setTextView` is public, and an edit from a different
  view than the last starts a new undo group. `detach(_:)` forgets a parked view so a later
  edit cannot join the last group through a reused editor. `setText(_:clearingUndo:)` and
  `setTextStorage(_:clearingUndo:)` can keep the history: upstream always cleared it.
- `lineEnding` reads and sets the line ending Return types. `refreshLineEnding()` samples the
  last two units of the first lines on open and disk reload. `registerBufferMutation` marks
  reloads in the shared history so only undoing or redoing a reload samples the lines again.
- Read-only text beeps for an edit, as `NSTextView` does, and changes nothing (#896). A key in
  read-only text is interpreted as a key binding: a move runs, a command that edits (typing,
  Return, Tab, Delete) beeps, and any other command's key goes on up the responder chain as
  before (Escape). Paste, cut and the delete commands beep before they touch the pasteboard, the
  kill ring or the selection. Read-only text has no input context, so an input method doesn't
  start a composition there. Upstream refused these edits silently, or sent the key on up the
  chain.
- A code editor's commands (#900, `TextView+Editing`, `LineEditing`). Return keeps the
  indentation before the caret on its line. Tab with a selection over lines indents them, and
  otherwise inserts a tab or spaces up to the next indent stop. Shift-Tab (`insertBacktab`)
  outdents. `indentLines`, `outdentLines` and `toggleComment` act on the selected lines, in
  `indentation` and `commentStyle`. Each is one replacement of the text it spans, so one undo
  step and one mirrored edit, and the selections stay on their text. Upstream's Tab always
  inserted `\t`, Return no indentation, and it had no Shift-Tab.
- `indentation.tabWidth` draws tabs that many spaces of the font wide, through a paragraph style
  in the typing attributes that `setFont` keeps up to date. Until `indentation` is set, Core
  Text's own stops apply.
- `BracketMatching` finds the bracket that matches the one beside the caret, skipping strings and
  comments, and `EmphasisStyle.tint` draws a plain box under the text for it (#900).
