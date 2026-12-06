# Polish: homepage

Reviewed 2026-12-05: one reviewer per section (Opus, high), plus the page pass (flow, gray areas) on full-1440 and top-1280 with reduced motion.

| # | Group | Where | Problem | Fix | Status |
|---|---|---|---|---|---|
| 1 | Consistency | Hero, Trust line | Its two hairlines are 1152px wide under a 1024px window, so they stick out 64px each side | Cap `#trust-line` at the window's width (64rem + gutters) | done |
| 2 | Life | Hero, Trust line | The two numbers look like the words around them; the strip reads as a footnote | Numbers `1,000+` and `3` in ink at 600 weight (wrap in `<b>`, no word change) | done |
| 3 | Details | Hero, Trust line, phone | The dot hangs at the end of line 1 on a phone | Dot in its own span, hidden under 48rem; two centred lines | done |
| 4 | Details | Check lists: hero, Features points, Pricing list | A word alone on the last line ("window", "ended", "localhost"; Pricing's "and Linux", "those providers") | `text-wrap: pretty` on `.checks li` in Base; `balance` on the Pricing list items | done |
| 5 | Consistency | How it works, Step 5 | Its text starts 16px right of Steps 1 to 4 above it | Step 5 body padding to 24px sides, as the other cards | done |
| 6 | Life | Promise strip, the five icon tiles | The only icon squares on the page with no brand colour; reads as a stock component | Tiles take the lit-rooms yellow wash (18%); border, size and ink glyph stay. Changes the "sunk square" of pick 7 | done |
| 7 | Details | Supported agents, second row | The `$ workroom list` chip pushes its title and text 1.4–2.9px below the left one | Chip `margin-block: -1.5px` so both rows share a baseline | done |
| 8 | Consistency | Open source, the letter | Three ragged right edges (headline, text, foot line) and body lines of 80+ characters | One 36rem column for all of it (lines about 73 characters); the first sentence becomes 3 balanced lines | done |
| 9 | Details | Open source, foot | The repo chip is 19px tall beside the 22px MIT badge | Repo chip line-height 16px (22px total) | done |
| 10 | Details | Comparison, Without column | Three answers end on a stray word ("files", "with it", `node_modules`) | `text-wrap: pretty` plus no-break spaces (no word change) | done |
| 11 | Consistency | Pricing card, dark mode | The card is darker than its band, so the one card to act on looks sunk | Lift the card one step in dark (`--bg-4`), as Promise strip and Supported agents do | done |
| 12 | Type | Pricing, "Free" | At 86px it is the largest type on the page, bigger than the hero headline, and makes the H2 above look like a caption | 69px at 1440 (the hero H1 size), tracking -0.04em | done |
| 13 | Life | FAQ, the open row | Open and closed toggles are the same gray square; the band has no brand colour | The open row's toggle filled yellow ("the current place"); closed stay gray | done |
| 14 | Consistency | FAQ answers | Answer lines run 80–85 characters, the widest on the page | Cap the answer column at about 69 characters | done |
| 15 | Details | Final CTA, lit rooms | The rooms are cut by the window's title bar and miss its left edge by 8px; the window looks dropped on the pattern | One centred row of rooms above the window, a column on the window's left edge (phone unchanged) | done |
| 16 | Details | Visuals block comment | The comment says Final CTA sets its own dark edge; it no longer does (not visible) | Correct the comment | done |

## Checked, no fix

- Flow: how-it-works and promise-strip (grid), open-source and comparison (center), comparison and pricing (center): the student kept these pairs on purpose (step 10).
- Image: the Workroom logo in comparison, open-source, pricing and supported-agents: the brand mark, used on purpose.
- Background rhythm: bg-0, bg-1, bg-3, bg-0, bg-3, bg-1, bg-0, bg-3, bg-1, dark. No neighbours share a background; the Final CTA is the only dark band before the footer.
- The fold: at 1440×900 and 1280×720 the headline, the button and the line under it are visible; the window starts just below 720.
- CTA rhythm: every main button is "Download for Mac" in the same yellow style.
- Density: the light Promise strip sits between How it works and the long Features run.
- Gray areas: each screen height has brand colour (yellow checks, buttons, lit rooms, the app windows' status colours).
- Final CTA H2 is 46.5px against 31.5px elsewhere: the closing line on purpose, answering the hero.
- Features line length (75–81 characters): inside the brand's 65ch measure; a cap makes new short last lines.
- Features: finished. How it works: nearly finished (row 5). Supported agents: finished (row 7). Comparison: finished (row 10). Hero and Nav: finished (rows 1–4). Final CTA and Footer: nearly finished (row 15).
- How it works card text lengths (Step 1 five lines, Step 2 three): two lines apart, so the words stay.
- Supported agents card text (3 against 2 lines): the third line is a fact Codex lacks; the cards end level.
- Promise strip card 5 title on two lines: a two-line difference with card 4; words stay.
- The app icon's black tile almost disappears on dark bands; the yellow squares still read as the mark.
- Landingfolio MCP not connected: the reviewers skipped the compare step.
