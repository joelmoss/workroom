# File tab text engine spike (Q20)

Run 2026-12-07/08 on an Apple M5 Pro, macOS 27.2, Xcode 27.2, release build. The spike is meant to choose the text engine for the editable file tab. Pass 5, at the end, is the result to read: CodeEditTextView with colour supplied at draw time is the only engine that comes close to every budget. `how-other-editors-do-it.md` is the survey of other editors that led to pass 5. Its pass/fail rules (`THRESHOLDS.md`) were written before any run. Typing at p99 ≤ 8 ms, scrolling at 120 fps and opening 1 MB in ≤ 50 ms come from Q19. Typing max ≤ 16 ms, jumps ≤ 16 ms and colour ≤ 4 ms are the spike's own reading of Q19; Joel confirmed them on 2026-12-08. Passes 1 and 2 came from earlier builds of the harness and are kept only for the record.

## Method

`harness/` is a standalone SwiftPM executable. It puts one engine in a borderless window placed off screen, beside a line-number gutter, and times each operation on the main thread: the change itself, window layout, display, the Core Animation commit, and any run-loop work already queued. That is the main thread's cost per operation, **not time to glass**. Each run is one process: one engine, one fixture, soft wrap on or off.

`harness/make-fixtures.py` builds the fixtures: 1 MB and 8 MB of the app's own Swift source joined together, 1 MB with a non-ASCII comment (Japanese, Greek, emoji) on every other line, 4 MB on a single line, and parse-error-free Swift for the tree-sitter numbers.

Building the harness needs CodeEditTextView cloned to `../vendor/CodeEditTextView` with its SwiftLint plugin removed, STTextView (2.4.1, commit c7d5193) cloned to `../vendor/STTextView`, and the absolute path in `Package.swift` pointed at your checkout.

Pass 3 (`run3.zsh`, `results-pass3.jsonl`) runs three repeats of each configuration. Each typing series starts with one warm-up keystroke, typed after the cursor has moved. Each series is 150 keystrokes of `let x = 42 // spike⏎`, typed at the start, the middle and the end. A second middle series is typed after 1,500 scroll steps and 21 jumps, which visit much of the document. Jumps use a seeded generator, so every engine jumps to the same places.

Arms:
- **TK2**: `NSTextView(usingTextLayoutManager: true)`. The harness asserts it never fell back to TextKit 1. Colours use rendering attributes.
- **TK1**: `NSTextView` on TextKit 1 with `allowsNonContiguousLayout`, made editable. Colours use temporary attributes. This arm goes beyond what Q20 named; it's here because it's the cheap alternative. (`CodeTextView` today is TextKit 1 with contiguous layout.)
- **CETV**: CodeEditTextView 0.12.1 (MIT, macOS 13+, last commit 2025-07-30). Colours use text-storage attributes, which is the only colour path it has.

## Results (pass 3)

Worst value across 3 runs, gutter on, in ms. Typing and scrolling show p99/max; the other rows show max. Bold means the value misses the budget.

| | TK2 wrap | TK1 wrap | TK1 no wrap | CETV wrap | CETV no wrap |
|---|---|---|---|---|---|
| Typing, 1 MB | **9.1**/9.3 | 3.4/11.3 | 6.5/11.8 | 3.5/4.4 | 3.6/6.3 |
| Typing after scrolling, 1 MB | **40/42.8** | 5.2/5.7 | 4.5/4.6 | 4.7/4.7 | 4.3/4.8 |
| Typing, 1 MB non-ASCII | 8.1/9.9 | 6.3/9.8 | **11.9/13.1** | **8.2/17.3** | **8.7/17.1** |
| Typing after scrolling, non-ASCII | **27.4/29.0** | 4.6/4.7 | **10.3**/11.4 | 6.6/7.3 | 6.8/6.9 |
| Typing, 8 MB | 8.0/10.8 | 3.8/11.5 | **11.2**/12.4 | 4.4/4.9 | 3.3/4.3 |
| Typing after scrolling, 8 MB | **81.7/88.3** | 4.3/5.4 | **13.6/16.3** | 5.3/8.1 | 7.3/8.6 |
| Scroll p99, 1 MB / 8 MB | **36.4 / 14.0** | 4.7 / 4.5 | 7.8 / **17.1** | 6.1 / 6.9 | 6.3 / 8.1 |
| Jump, 1 MB / 8 MB | **17.3 / 36.4** | 3.7 / 15.8 | 3.4 / **43.2** | 7.5 / 12.7 | 7.3 / 13.7 |
| Colour visible range p99 | 1.9 | **4.6–7.4** | **4.7–7.2** | **7.7–19.1** | **7.4–17.8** |
| Open, 1 MB / 8 MB | 38 / 42 | 40 / 45 | 39 / 49 | 33 / 95 | 32 / 95 |
| Select all + delete, 1 MB / 8 MB | 230 / 16 | 4 / 40 | 3 / 41 | 30 / 157 | 30 / 170 |
| 4 MB single line (pass 1) | timed out | 24 s open | timed out | timed out | 2 s per key |

TK2 with soft wrap off was dropped after pass 1: 376 ms per keystroke on 1 MB and 3 s on 8 MB.

Tree-sitter (Q21, off the main thread, with the same engine in every arm): an incremental reparse per keystroke takes p50 0.43 ms on 1 MB and 4.9 ms on 8 MB of valid Swift. On the joined fixture, which has parse errors, it takes 3.9 ms and 15.8 ms. A query over the visible range takes 0.15 ms whatever the size. A full parse takes 75 ms (1 MB) and 550 ms (8 MB). So colour follows a keystroke within one or two frames, and opening an 8 MB file shows plain text for about half a second before colour arrives.

## Verdict on uncoloured text (passes 1–3; read "Pass 4" before relying on it)

**No engine passes every row as it is.**

- **TK2 is out, on structure.** Typing slows down as the document is visited: from about 1.6 ms p50 at first to 33 ms on 1 MB after scrolling, and 82 ms p99 on 8 MB. A `sample` profile, taken both with soft wrap off and with it on after scrolling, shows every edit spending its time in `-[NSTextContentStorage processEditingForTextStorage:…]`. That method runs `updateRangesForTextElement:locationDelta:` on every cached paragraph after the edit, and the cache grows with everything the view has laid out. With soft wrap off, every paragraph is cached from the start, so this is the 376 ms cliff from pass 1. A wide but finite container didn't help (31 ms p50). Its rendering attributes are still the cheapest way to apply colour that the spike measured.
- **TK1 (non-contiguous)** passes with soft wrap on, except for colour (5.5–7.4 ms against 4). With soft wrap off it fails: typing in non-ASCII text runs at 11–13 ms p99, scrolling 8 MB at 17 ms p99, and jumps on 8 MB take 43 ms. Soft wrap is a per-tab toggle (Q18), so both modes have to pass. TK1 has no public seam for fixing its no-wrap layout.
- **CETV** has the fastest typing and passes scrolling and jumps in both wrap modes. It misses in two places:
  1. **Colour (7.4–19 ms).** Text-storage attributes make it lay the lines out again. A colour layer that leaves layout alone would fix it, but that is **unproven**: it means changing how CETV's line renderer draws (colour taken from a separate span map at draw time), which is a fork.
  2. **The first Return typed in non-ASCII text (17 ms).** It happens once per series: in pass 4 the first newline typed at a fresh place took 16–18 ms, and later ones took under 9 ms.
  
  Its upstream has been quiet since July 2025, so in practice we'd own a fork.
- **Very long lines defeat every engine.** A 4 MB single line takes seconds to open or to type into, with soft wrap on or off. Some limit on line length is needed whichever engine wins, and that limit is a product decision.

**Q35 is not tested.** IME composition (Japanese, dead keys), dictation and VoiceOver were not run. TK1 gets all of them from the system. CETV implements `NSTextInputClient` and a 168-line accessibility layer (text ranges, lines, insertion point, visible range), so from the code it is *plausible* and nothing more. The rule is that a person must check it at a real window.

## Pass 4: coloured text changes the picture

Passes 1–3 typed and scrolled through **uncoloured** text, with colour applied once to a single viewport. Pass 4 (`PASS4=1`, `run4.zsh`, `results-pass4.jsonl`) colours text the way a highlighter would. Text is coloured as it comes into view, inside the frame that shows it, and the edited line is recoloured after each keystroke. Typing and scrolling are then measured on top of that. Jumps use 300 seeded targets. TK1 and CETV only, three repeats each.

| Worst of 3, ms (p99/max) | TK1 wrap | TK1 no wrap | CETV wrap | CETV no wrap |
|---|---|---|---|---|
| Typing in the middle, 1 MB | **9.9/13.4** | **12.9/13.1** | 3.6/3.7 | 3.5/4.9 |
| Typing in the middle, non-ASCII | **14.9/19.4** | **14.2/25.1** | 5.7/6.5 | 5.5/5.5 |
| Typing after scrolling, 8 MB | **11.1**/12.8 (first Return **189**) | **14.8/15.3** (first Return **196**) | **10.8**/13.2 | **48.9/70.9** |
| Scroll from the middle, 1 MB | 5.2/**333** | 5.3/**78** | **9.4**/13.6 | **6.7**/9.9 |
| Scroll, 8 MB | 6.6/9.0 | **18.2/22.1** | **9.4**/12.1 | **12.9/24.8** |
| Jump, 1 MB / 8 MB (p99/max) | **6.9/535 / 30.4/36.1** | **7.6/540 / 52.5/56.6** | **11.6/12.3 / 49.5/62.0** | **11.9/14.7 / 57.2/66.6** |
| Recolour the edited line, after scrolling | 4.7/5.2 | 4.1/5.6 | **8.8/11.3** | **12.5/54.4** |

**With colour, neither engine passes, in either wrap mode.** Both slow down as more of the file gets coloured. CETV keeps colour as text-storage attribute runs, and every edit and every attribute change pays for the runs it already has: typing after scrolling 8 MB reaches 49 ms p99, and recolouring a line 54 ms. TK1's temporary attributes produce rare spikes of 300–540 ms on scrolls and jumps, and a 190 ms first Return after scrolling 8 MB.

The lesson for the design is that **colour has to stay out of the text storage and out of any store that grows with what has been coloured**. It has to be supplied at draw time, for the visible lines only, from the tree-sitter results. TK2's rendering attributes are a step in that direction, but TK2 is out for its own reasons. There are two candidates for draw-time colour:

- **TK1, unforked:** the public `NSLayoutManagerDelegate` method `layoutManager(_:shouldUseTemporaryAttributes:forDrawingToScreen:atCharacterIndex:effectiveRange:)` returns colour for a run while it is drawn, without storing it.
- **CETV, forked:** its line renderer takes colour from a side table of spans while it draws, instead of from attributes.

Neither has been measured. Even with draw-time colour, TK1 with soft wrap off still failed scrolling and jumps on 8 MB in pass 3, before any colour was involved.

## Pass 5: colour supplied at draw time

Pass 5 (`run5.zsh`, `results-pass5.jsonl`) repeats pass 4 with colour that is never stored. A side table (`ColourTable` in `main.swift`) holds colour spans per line. Each line's spans are worked out the first time that line is drawn, and the whole table is thrown away after every edit, as Zed does after a reparse. "Recolour the edited line" means: drop that line from the table and ask for it to be drawn again, without touching the text or its layout.

- **TK1**: the layout manager delegate method `layoutManager(_:shouldUseTemporaryAttributes:forDrawingToScreen:atCharacterIndex:effectiveRange:)` returns each run's colour from the table while the run is drawn. It is called even when no temporary attributes exist.
- **CETV**: its public `TextLayoutManagerRenderDelegate` hook supplies our own line view, which draws each line's glyphs with `CTFontDrawGlyphs`, colouring them from the table. For pass 5 the package was unchanged; the long-line pass below patches two bugs in it (`harness/codeedittextview-local.diff`). The shipping version would be a fork.
- **STTextView** (2.4.1, TextKit 2): added because Joel asked about it. It runs pass 4 as it stands, with its own colour path, rendering attributes, applied as text comes into view.

Screenshots taken mid-file showed all three drawing the text correctly, and TK1 and CETV drawing the colours.

Worst value across 3 runs and across the 1 MB, 1 MB non-ASCII and 8 MB files, in ms (p99/max; jump and open show max). Bold means the value misses the budget.

| | Typing | Typing after scrolling | Recolour a line | Scroll p99 | Jump | Open 1 MB / 8 MB |
|---|---|---|---|---|---|---|
| TK1 wrap | **15.3/22.0** | **15.8/19.8** | **12.6/13.2** | **9.2** | **22.9** | 44 / 49 |
| TK1 no wrap | **14.6/21.4** | **16.2/16.4** | **4.1/11.1** | **18.9** | **65.4** | 49 / 58 |
| CETV wrap | **8.1**/14.1 | **8.1**/8.9 | 0.9/1.1 | 7.8 | 15.2 | 41 / 90 |
| CETV no wrap | **9.4**/9.6 | **8.9**/12.0 | 0.8/3.2 | **8.4** | **39.1** | **50.3** / 91 |
| STTextView wrap | **39.6/55.6** | **44.8/48.2** | **13.7/20.6** | **147.6** | **285.7** | 29 / 44 |
| STTextView no wrap | **43.2/49.3** | **46.5/46.6** | **15.8/17.7** | **144.5** | **272.6** | 28 / 46 |

STTextView timed out (300 s) on every 8 MB run, during the jumps, so it has no 8 MB numbers after scrolling.

**Verdict.**

- **CETV with draw-time colour is the engine to build on.** Colour now costs under 1 ms a line, and the pass 4 growth is gone: typing after scrolling 8 MB fell from 49 ms to 5.8 ms p99. On the plain Swift files it meets every budget in both wrap modes. Its remaining misses are all on the non-ASCII file, and all are small: typing at the start at 8.1–9.4 ms p99, scrolling at 8.4 ms, open at 50.3 ms, and one jump of 39 ms (p99 15.5). Those are typesetting costs for Japanese, Greek and emoji. They are ours to fix once we own the code.
- **TK1 is out.** Draw-time colour didn't save it. Typing in the middle of a file runs at 12–15 ms p99 even with the colour cache left in place between keystrokes, so the cost is TK1's own. With soft wrap off it still fails scrolling and jumps on 8 MB.
- **STTextView is out**, for the same reason as TK2 (it is built on it). Jumps take about 280 ms and typing after scrolling about 45 ms.

Still to do before the engine ADR: the long-line cap (Joel decided on 2026-12-08 that a long line opens cut off with a visible marker, as VS Code does), and the person-at-a-window check of IME and VoiceOver (Q35), since CETV implements both itself.

## Q35: input and accessibility in CodeEditTextView (2026-12-08)

Checked in a small test app: CodeEditTextView with draw-time colour beside a plain `NSTextView` as the reference, driven on Joel's screen with his approval.

**Input.**

- **Dead keys work.** ⌥E showed a marked `´` (marked range `{143, 1}`), then E committed `é`, the same as `NSTextView`.
- **Marked text isn't underlined.** That's the spike's draw-time line view, which draws glyphs only. The fork's renderer must draw the marked-text underline that CodeEditTextView's own renderer gets from the attributed string.
- **Press-and-hold accents can't be tested with simulated keys.** Simulated keys don't auto-repeat, so the accent menu never opened in `NSTextView` either. It needs a real key.
- **Japanese input isn't tested.** No Japanese input source is enabled on this Mac.
- **Dictation isn't tested.** It needs a voice.

**Accessibility.** VoiceOver couldn't be driven: it stayed on the harness's pointer overlay ("You are currently on a system dialogue"), and its own keys can't be sent from the shell. So the accessibility interface VoiceOver reads was queried directly and compared with `NSTextView` (`checkapp/axprobe.swift`). Value, role, selected range, line ranges, `AXStringForRange` and setting the selection all work. Five gaps, all in CodeEditTextView's own code:

1. **It posts no accessibility notifications.** A source search finds no `NSAccessibility.post` anywhere, so VoiceOver isn't told when the caret moves or the text changes, and won't speak either. `NSTextView` posts both. This is the biggest gap.
2. **`AXBoundsForRange` returns view coordinates, not screen coordinates.** It returned `(0, 1389)` where `NSTextView` returned a screen point. VoiceOver's cursor outline, zoom and pointer hit-testing would land in the wrong place.
3. **`AXNumberOfCharacters` counts grapheme clusters (`string.count`), not UTF-16 units.** It reported 575 for a 576-unit value, because 🚀 is two units. Every other accessibility range is in UTF-16.
4. **Lines are logical, not visual.** With soft wrap on, `AXLineForIndex` counts paragraphs (12) where `NSTextView` counts wrapped lines (13). So "read line" would read a whole wrapped paragraph.
5. **Missing attributes:** `AXAttributedStringForRange`, `AXStyleRangeForIndex` and `AXTextInputMarkedRange`, which VoiceOver uses to announce input-method composition.

**Verdict for Q35:** CodeEditTextView doesn't pass as it ships. All five gaps are in code the fork will own, and each one has an `NSTextView` behaviour to copy. After they're fixed, a person still has to run VoiceOver, Japanese input, press-and-hold and dictation at a real window, because none of those can be driven from the shell.

## Long lines: where to cut (2026-12-08)

Joel decided that a very long line opens cut off on screen, with a visible marker, as VS Code does. This pass measures where the cut has to be.

**Fixtures.** `harness/make-longline.py` puts one line of N UTF-16 units in the middle of 2,000 ordinary lines. The line is either plain code (`ascii`) or code with a Japanese, Greek and emoji comment every 60 characters (`mixed`). `minified_4mb.js` is one 4 MB line.

**Workload** (`LONGLINE=1` in `main.swift`):

- jump to the line: the first jump is reported apart as "cold", then 9 later jumps;
- 40 keystrokes in the middle of the visible part, after one warm-up keystroke;
- 40 keystrokes at the end of the line;
- recolour the line 20 times;
- scroll along the line: down its wrapped rows, or sideways with wrap off. Each step stays inside the line.

Each case ran three times, and the tables show the worst run. The cut is CETV's render delegate shortening the range it lays out (`ColourRenderDelegate.prepareForDisplay`), and it never splits a surrogate pair.

### What the fork needs whatever the cut

1. **A text storage that doesn't rescan the paragraph.** After every edit, `NSTextStorage` fixes attributes across the whole paragraph (`invalidateAttributesInRange:` → `paragraphRangeForRange:`). That costs 14–17 ms per keystroke in a 4 MB line, cut or not. `LazyTextStorage` in `main.swift` fixes attributes lazily and skips that invalidation, which plain-text code doesn't need. It brings the 4 MB line to 1–4 ms. Japanese, Greek and emoji still draw correctly, because CoreText does its own font fallback.
2. **A CETV bug: with wrap off, the view never grew wider than the window.** In `layoutLine`, `var maxFoundLineWidth = maxFoundLineWidth` hides the `inout` parameter, so the widest line never reaches `maxLineWidth`. Nobody could scroll sideways to the end of a long line. The earlier "sideways scroll costs 10–18 ms" reading came from this bug: the test was scrolling into empty space. Fixed locally (`harness/codeedittextview-local.diff`).
3. **A second CETV cost the fix exposed: re-layout on every keystroke with wrap off.** Typing in the widest line changes the view's width, and `updateFrameIfNeeded` then lays out every visible line again. That cost 13–17 ms a keystroke at 1,000 characters. With wrap off, line layout doesn't depend on the view's width, so the patch changes the width without re-layout.
4. **Draw only the visible part of a row.** With wrap off, a row is as wide as its whole line. The renderer now draws only the glyphs inside the visible rect, so sideways scrolling takes about 2 ms a step.
5. **Colour in chunks.** The side table colours a long line in 4 KB chunks, as Zed does. Each wrapped row starts its span search at its own first character.

### Without a cut (`results-longline-lazy.jsonl`, all five fixes)

With wrap on, every edit lays out the whole line again and redraws all its rows. The cost grows with line length. Typing in the middle passes the typing budget (p99 ≤ 8 ms) up to these lengths:

- **Plain code:** passes to 5,000 (7.0 ms); misses at 7,500 (11.8 ms).
- **Japanese, Greek and emoji:** passes to 2,000 (6.7 ms); misses at 3,000 (13.7 ms).

The p50 tracks the p99 and grows with length. Plain code: 1.9 ms at 1,000, 6.6 ms at 5,000, 12 ms at 10,000. Mixed: 3.2, 14 and 29 ms.

With wrap off, see "Wrap off: the caret-follow scroll" below.

`results-longline-stock.jsonl` holds the same grid on stock CETV and the stock text storage, before fixes 1–4. Its wrap-off rows are invalid: because of bug 2, the view couldn't scroll to the caret, so the typing happened off screen.

### With a cut (`results-cap2.jsonl`, all five fixes)

Fixtures: lines of 100,000 and 1,000,000 characters (plain and mixed), plus the 4 MB file. Values are worst p50 / worst p99 in ms over 3 runs and all fixtures.

| Wrap on | Cut at 1,000 | 1,500 | 2,000 |
|---|---|---|---|
| Typing in the middle of the visible part | 3.6 / 7.6 | 5.5 / 6.5 | 6.2 / 9.1 |
| Typing past the cut (the hidden end of the line) | 3.3 / 4.0 | 5.0 / 7.6 | 5.8 / 13.8 |
| Recolour the line | 0.9 / 1.2 | 1.2 / 1.5 | 1.4 / 8.9 |
| Scroll down its rows (only 2–3 steps fit) | 4.9 / 6.3 | 5.7 / 6.3 | 5.1 / 8.1 |
| Later jumps | 7.8 / 10.2 | 8.7 / 11.7 | 8.2 / 11.5 |

**Wrap on, cut at 1,500:** every budget passes for every script and line length. At 2,000, mixed-script lines miss the typing p99 (9.1–13.8 ms). Plain code passes at 2,000. The "typing past the cut" row counts only if text past the cut can be reached at all. That is one of the open questions below.

**Wrap off: the caret-follow scroll.** At every cut length, typing p50 is 0.8–4.5 ms, but a few keystrokes in 40 take 10–13 ms. A per-keystroke trace (`TRACE=1`) shows why: the caret sits at the right edge, so CETV scrolls the view sideways by one character on every keystroke. Typing inside the first screenful (`MIDOFF=40`), which doesn't scroll, has a max of 2.6 ms. Turning the cull off (`NOCULL=1`) doesn't help. So with wrap off, typing at the right edge misses the p99 budget at every cut length. This is fork work, separate from the cut: when the caret leaves the view, scroll by a large step (VS Code jumps by about a third of the width), not by one character. Sideways scrolling itself takes about 2 ms p50, but a few steps reach 8.8–10.6 ms, above the 8.3 ms budget.

**The 4 MB file.** It opens in 18–28 ms; before the cut it timed out. Typing in its line takes 0.2–3 ms. The pass 5 workload on it (`P5` rows) includes Return, which splits the 4 MB line in two. That one keystroke costs 11–14 ms, within the 16 ms max but above the 8 ms p99.

**Ordinary files on the patched build** (`results-ordinary-patched.jsonl`): the pass 5 workload with the lazy storage, a cut at 1,500, both CETV patches and the cull, three repeats, against `results-pass5.jsonl`.

- **Typing improved.** p50 went from 2.5–3.1 ms to 0.9–1.0 ms. The lazy storage is the main cause.
- **Some numbers got worse.** Jumps in `nonascii_1mb` went from 15.2 to 15–19 ms p99, against the 16 ms budget. Typing after scrolling with wrap off went from 8.9 to 10–13.5 ms p99, in `nonascii_1mb` only. Single wrap-off scroll frames reached 25–40 ms, once in 1,500 steps (before, the worst was 11 ms).
- **These are regressions to chase in the fork.** The likeliest cause is the view widening as a wider line scrolls into view, now that bug 2 is fixed.

**Costs that a cut doesn't fix:**

- The first jump to a long line costs 20–40 ms, once. Later jumps take 6–14 ms.
- Return inside a giant line costs 11–14 ms, as above.
- The caret-follow scroll with wrap off, as above.

**Screenshots** (`DUMP_AT`, `DUMP_DX`, `DUMP_DY`):

- **A cut line, wrap on.** It draws correctly, Japanese, Greek and emoji included.
- **After a sideways scroll, wrap off.** The newly exposed text is drawn, so the cull doesn't leave gaps.
- **Two things to check in the real build:**
  - A caret placed past the cut shows on an empty row under the line.
  - The harness's own gutter numbers the long line's wrapped rows as separate lines. CETV doesn't draw that gutter; ours does.

### Decision for Joel (UI/UX)

1. **How much of a long line people see before the marker.**
   - **1,500 characters** passes every wrap-on budget, for every script. This is the recommendation.
   - **2,000** passes for plain code, but wrapped Japanese, emoji and similar run to 14 ms a keystroke.
   - **Higher (VS Code shows 10,000)** needs a fork change: after an edit, lay out and redraw only the rows that changed, instead of the whole line. Then measure again.
2. **Whether text past the cut can be reached and edited.** For example, the marker could expand the line on request. Otherwise it is shown cut, and read-only past the cut. Recommendation: the marker expands the line when clicked. The cost of that is the uncut numbers above.

With wrap off, typing at the right edge misses at every cut length until the fork scrolls in larger steps. That doesn't change which cut length to pick.
