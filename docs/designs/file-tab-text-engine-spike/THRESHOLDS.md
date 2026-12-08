# Text engine spike: pass/fail, fixed before any run (2026-12-07)

Confirmed by the owner on 2026-12-08, as the budgets the text engine is held to (ADR 0087, #892).

One change for the engine's own bench (`make app-bench-text-engine`), decided by the owner on
2026-12-08: the Core Animation commit is reported but not counted. The bench draws the views
before the commit, so the commit holds only the hand-off to the window server. Now and then that
hand-off stalls for 10–28 ms while the engine's work for the frame takes under 1 ms, and counting
it failed the typing max at random.

Measured: main-thread time per operation = the mutation + window layout + display + CA flush +
draining already-queued run-loop work. Offscreen borderless window, release build, Apple M5 Pro.
This is main-thread cost, not time-to-glass.

An engine PASSES only if every row passes on every fixture (1 MB, 8 MB, 4 MB single line,
1 MB non-ASCII), gutter on, soft wrap on and off.

| Operation | Pass |
|---|---|
| Keystroke (typing at start, middle, end) | p99 ≤ 8 ms and max ≤ 16 ms |
| Scroll step (⅓ viewport) | p99 ≤ 8.3 ms |
| Jump to any line (random far jumps, last line) | max ≤ 16 ms |
| Open to first paint, 1 MB | ≤ 50 ms |
| Open to first paint, 8 MB | reported (no Q19 number); flag > 200 ms |
| Apply highlight colours to the visible range | p99 ≤ 4 ms (half the keystroke budget) |
| Paste 100 KB, select-all + delete, undo | reported; flag > 100 ms |

Q35 (accessibility + input) is pass/fail and is NOT decided from code: it needs a person at a real
window (IME composition incl. Japanese and dead keys, dictation, VoiceOver reading and moving by
line/word/char). Reading the source only marks an engine "plausible".

Engine-independent (tree-sitter, Q21): incremental reparse per keystroke on 8 MB p99 and the
visible-range query time, reported; off main, but they bound time-to-colour.
