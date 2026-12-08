# File tabs edit on our own fork of CodeEditTextView, with syntax colour applied at draw time

Decided 2026-12-08 (owner). Status: accepted.

A file tab that edits (ADR 0086) needs a text engine that stays fast on the files people actually open: 1–8 MB sources, non-ASCII text, minified files that are one long line, wrap on or off. The spike (`docs/designs/file-tab-text-engine-spike/`) measured TextKit 1, TextKit 2, CodeEditTextView and STTextView against fixed budgets. The budgets are in its `THRESHOLDS.md`: typing p99 ≤ 8 ms and max ≤ 16 ms, recolour ≤ 4 ms, jump ≤ 16 ms, scroll p99 ≤ 8.3 ms, all with wrap on and with wrap off. Every engine slowed down once syntax colour was stored as attributes in the text storage. The fast editors (Zed, VS Code) keep colour out of the text. So file tabs edit on a local Swift package forked from CodeEditTextView, and syntax colour never enters the text storage.

- **The engine is ours.** CodeEditTextView's source (MIT) is vendored into a local package under `macapp/Packages/`. A `VENDOR.md` names the upstream commit it came from. We change it freely and don't track upstream. Third-party notices cover it (`make notices`).
- **Colour is looked up when a line is drawn.** The `SyntaxHighlighting` package fills a side table of spans per line, which every edit clears for the lines it touches. A long line is coloured in 4 KB chunks. Each line fragment draws its glyphs with CoreText, taking colour from the table, and draws only the glyphs inside the visible rect. Recolouring a line means redrawing it: it never touches the text storage, undo or layout.
- **The text storage doesn't rescan paragraphs.** An `NSTextStorage` subclass fixes attributes lazily and skips paragraph-wide invalidation, which plain-text code doesn't need. With the stock storage, a 4 MB line costs 14–17 ms per keystroke.
- **Long lines are cut at 1,500 UTF-16 units, with a marker.** Clicking the marker expands that line in full. The cut never splits a surrogate pair. At 1,500, every wrap-on budget passes for any script. An expanded line has the uncut costs, which grow with its length.
- **Fork work the spike found, all required:**
  - Fix the `maxFoundLineWidth` shadowing bug. With wrap off, it stopped the view ever growing wider than the window.
  - With wrap off, don't re-layout when the width changes.
  - Scroll sideways in large steps when the caret leaves the view. Following it one character per keystroke costs 10–13 ms.
  - Make the first jump to a long line cheap. It costs 20–40 ms once.
  - Make Return inside a giant line cheap. It costs 11–14 ms.
  - Fix the regressions on ordinary files listed in the spike README.
  - Fix the accessibility gaps found for Q35. It posts no notifications, gives `AXBoundsForRange` in view coordinates, counts characters as graphemes not UTF-16, uses logical rather than visual lines, and lacks `AXAttributedStringForRange`, `AXStyleRangeForIndex` and `AXTextInputMarkedRange`.
  - Underline marked text.

  A person checks VoiceOver, press-and-hold, dictation and the Japanese input method at a real window before it ships.

Rejected: TextKit 2. Every edit updates every paragraph it has cached, and the cache grows with what the view has laid out. Typing reached 33 ms after scrolling a 1 MB file, and 376 ms per keystroke with wrap off. Rejected: TextKit 1 with draw-time colour (temporary attributes from the layout manager delegate). Typing reached 15 ms p99 and 22 ms max, and jumps reached 23 ms with wrap on and 65 ms with it off. Rejected: STTextView. It is built on TextKit 2. Jumps took about 280 ms and typing after scrolling about 45 ms. Rejected: CodeEditSourceEditor's highlighter as-is. It writes colour into the text storage with `setAttributes`, the pattern that slowed every engine. Rejected: using CodeEditTextView as a package dependency. The fixes above change its internals, so a fork we own is the honest form.
