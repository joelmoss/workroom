---
version: alpha
name: Workroom brand
description: "Calm, plain and developer-to-developer: warm paper or a dark terminal, Inter, and one yellow from the mark that only ever fills."
colors:
  primary: "#ffea00"
  main-action: "#ffea00"
  on-main-action: "#050505"
  ink: "#1a1813"
  muted: "#5b574d"
  label: "#8b8678"
  background: "#f6f5f1"
  background-raised: "#fbfaf6"
  surface: "#ffffff"
  surface-sunk: "#f3f2ec"
  line: "#e9e7df"
  accent: "#cc5a1f"
  link: "#a9481a"
  quiet-button: "#5b574d"
  dark: "#0b0b0e"
  dark-surface: "#111116"
  on-dark: "#ecedf2"
  on-dark-muted: "#a6a8b3"
  dark-accent: "#f08a4b"
typography:
  display:
    fontFamily: Inter
    fontSize: 69px
    fontWeight: 700
    lineHeight: 1.05
    letterSpacing: -0.03em
  h2:
    fontFamily: Inter
    fontSize: 32px
    fontWeight: 650
    lineHeight: 1.15
    letterSpacing: -0.02em
  h3:
    fontFamily: Inter
    fontSize: 22px
    fontWeight: 650
    lineHeight: 1.2
    letterSpacing: -0.015em
  lede:
    fontFamily: Inter
    fontSize: 19px
    fontWeight: 400
    lineHeight: 1.5
  body:
    fontFamily: Inter
    fontSize: 15px
    fontWeight: 400
    lineHeight: 1.55
  label:
    fontFamily: Inter
    fontSize: 12px
    fontWeight: 600
    lineHeight: 1.4
    letterSpacing: 0.06em
  code:
    fontFamily: ui-monospace
    fontSize: 14px
    fontWeight: 400
    lineHeight: 1.5
rounded:
  sm: 6px
  md: 9px
  lg: 15px
  full: 9999px
spacing:
  xs: 4px
  sm: 8px
  md: 16px
  lg: 24px
  xl: 48px
  section: 96px
components:
  button-main:
    backgroundColor: "{colors.main-action}"
    textColor: "{colors.on-main-action}"
    rounded: "{rounded.sm}"
    typography: "{typography.label}"
  button-quiet:
    backgroundColor: "{colors.background}"
    textColor: "{colors.ink}"
    rounded: "{rounded.sm}"
  card:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
  badge:
    backgroundColor: "{colors.main-action}"
    textColor: "{colors.on-main-action}"
    rounded: "{rounded.sm}"
  dark-band:
    backgroundColor: "{colors.dark}"
    textColor: "{colors.on-dark}"
  link:
    textColor: "{colors.link}"
---

# Workroom brand

Source: the live site's style, `site/DESIGN.md` and `site/assets/css/tokens.css` (with `elements.css` and `landing.css`), as workroom.computer renders it on 2026-12-04. The root `DESIGN.md` ("Broadcast Index") is not used, by the student's choice. The logo is `brand/workroom-app-logo.png`, copied from `site/assets/images/`. Confirmed on the hero of `landing/pages/homepage/wireframe.html`, rendered in `landing/brand/hero.html`.

## Overview

Workroom talks to developers who run several coding agents at once and want to feel in control, not buried: "five things on the go, and none of them are on fire". The brand is calm, plain and developer-to-developer. It looks like a tidy desk and a good terminal: warm off-white paper in light mode, a near-black terminal surface in dark mode, one typeface, hairlines rather than boxes, and almost no colour. The one loud thing is Workroom's yellow, taken from the mark, and it only ever fills the thing that matters most (the Download button) or lights a room. When no token applies, choose the quieter option.

## Colors

The page follows the reader's OS into light or dark. The tokens above are the light values; every colour has a dark twin in `site/assets/css/tokens.css` (`light-dark()`), and the dark band always uses the dark values.

- **Workroom yellow** `#ffea00` (primary, main-action): the Download button, the badge, the current place, the lit rooms. Only ever a fill, with `#050505` (on-main-action) on it, or a wash of it behind text. Never yellow text: it does not read on the light page.
- **Ink** `#1a1813` (dark `#ecedf2`): headlines and body text.
- **Muted** `#5b574d` (dark `#a6a8b3`): secondary text, subheads, the line next to the button.
- **Label** `#8b8678` (dark `#74767f`): small uppercase labels only, never sentences.
- **Background** `#f6f5f1` (dark `#0b0b0e`): the page. **Background raised** `#fbfaf6`, **surface** `#ffffff` and **surface sunk** `#f3f2ec` are the raised and sunk panels (dark `#111116` to `#232331`).
- **Line** `#e9e7df`: the opaque fallback of the hairlines. In CSS, hairlines are ink at 6%, 10% and 16% (`--line-1` to `--line-3`), white at the same strengths in dark.
- **Accent** `#cc5a1f` (dark `#f08a4b`): selection, the caret and focus. Not for text in light mode (about 2.3:1).
- **Link** `#a9481a` (dark `#f08a4b`): link text, and the 2px focus ring.
- **Quiet button** `#5b574d` (dark `#c9cad2`): the default, non-main button fill, with the page colour on it.
- **Dark** `#0b0b0e`, **dark surface** `#111116`, **on dark** `#ecedf2`, **on dark muted** `#a6a8b3`: the terminal's surface, used for code, the footer and any dark band, in both page themes.
- Develop with Style's pink is only behind "style" in the footer's wordmark. Nowhere else.

### App windows

A built app window (the `.vis-win` of the page's Visuals kit) shows the real product, so inside it the app's own colours win over the page palette: its "GitHub Dark Default" theme and its status colours. They never leave the window: not on the page, not on a button, not as text outside it.

- **Status:** running and passing `#56d364` (fill `#34c853`), waiting and the hand `#e3b341`, failed and removed `#f47067`. Diff washes: added `#0d3b14`, removed `#4a1c1f`.
- **Chrome:** title bar `#161b1e`, terminal `#0d1117`, pane group `#1f2329` (focused `#222b38`), inspector `#1c1d22`, inspector section `#272a2e`, footer `#1a1f22`, text `#e6edf3`, window controls `#3b3f44`, focus ring `#6f9fe8`, app accent `#58a6ff`.
- **Programs:** Claude Code `#d77757` (spark `#fff4ef`, its lavender `#b1b9f9`, its prompt row `#323538`), Codex `#e9ebee`.
- **Syntax and shell:** keyword `#7fcfd3`, type `#b3d77a`, number `#c792ea`, string `#dcd8a0`, prompt folder `#39c5cf`, branch `#bc8cff`, success `#3fb950`.
- **Avatars:** skin `#e7c4a2`, shirt `#5d6670`, background `#3a3f46`, second avatar `#a34fb9`.

The hand is the app's amber, not Workroom yellow: the page keeps one yellow, on the Download button.

## Typography

One family: **Inter Variable**, self-hosted from `site/assets/fonts/` (OFL), falling back to the system UI font. It is plain and exact, which is the voice. Code and terminal text use the platform's monospace (`ui-monospace`, SF Mono, Menlo).

- **display** (hero headline): bold 700, tight (-0.03em), up to about 69px, and down to about 33px on a phone (`clamp(2.2em, 6.5vw, 4.6em)` of the 15px body).
- **h2** (section headlines): 650, about 22px on phones to 32px.
- **h3** (chapter, step and card titles): 650, 20–22px.
- **lede** (hero subhead, section subheads): 400, 17–19px, in muted.
- **body**: 15px, line height 1.55, measure 65ch.
- **label** (section labels, chapter numbers): 12px, 600, uppercase, letter-spaced, in the label colour.
- **code**: monospace, for commands, file names (`.env`) and the `workroom` command.

Headlines use `text-wrap: balance`.

## Layout

- The content column is 72rem (about 936px at the 13px root) plus gutters of `clamp(1rem, 4vw, 2.5rem)`. Reading text stays inside 40–46rem.
- Sections are `clamp(3.5rem, 8vw, 6.5rem)` apart. Bands of the dark surface run full width.
- Card rows are 2 to 5 columns, with 16–24px gaps; they fall to 2 columns and then 1 on a phone.
- Below 48rem: one column, the lit rooms go, the header drops Docs, GitHub and ⌘K, and Download keeps only its icon.

## Elevation & Depth

Nearly flat. Cards are lifted by a half-pixel outline and a 1px inset highlight (`--shadow-card`), never a soft drop shadow. Only floating things, such as the search dialog and menus, use `--shadow-dropdown`. Buttons have a faint inset shadow. Depth comes from the surface steps (`bg-0` to `bg-4`) and from the dark terminal surface, not from shadows.

## Shapes

Small, even corners: 6px on buttons, inputs and badges; 9px on cards and screenshots; 15px on large panels such as the hero's app window. No pills, except a round status dot. Hairline borders, 1px.

The mark is a 3×3 grid of rooms, yellow on black. The **lit rooms** (a faint field of squares in its proportions, a few lit in a wash of the yellow) are the brand's one decorative pattern: behind the hero, kept off the words, and in the footer.

## Components

- **Main button** (`button-main`): "Download for Mac", the yellow fill, near-black text, 6px corners, with a download icon. The only yellow button on the page.
- **Secondary button** (`button-quiet`): outlined, transparent, ink text, a `line-3` hairline. "Read the docs".
- **Line next to the button:** muted, about 0.9em, one line.
- **Cards:** surface fill, 9px corners, a hairline, `--shadow-card`. Card titles in h3; text in muted.
- **Badges:** small, 6px corners, a yellow fill for "Nightly"; otherwise the sunk surface with ink.
- **Section labels:** label style, uppercase, in the label colour.
- **Icons:** simple single-colour line or solid glyphs in `currentColor`, about 1.1em. No illustrated icons.
- **Images:** real screenshots of the app only, on its own dark terminal theme, with 9–15px corners and a hairline. No stock photos, no illustrations, no mock-ups of other apps.

### Landing page sections

- **Nav:** the shared sticky header: translucent raised background over a hairline; mark and "Workroom"; Docs, search, GitHub, the theme button; Download as a yellow fill.
- **Hero:** centred text on the page background, the lit rooms behind it and masked off the words. Display headline, muted lede, the ✓ checklist in muted, the yellow Download button beside the quiet "Read the docs", the line next to the button below. The app screenshot large underneath, in a 15px-cornered frame.
- **Trust line:** one centred line of muted text between hairlines, no box.
- **How it works:** a timeline, text and screenshot alternating sides; step numbers in label style.
- **Promise strip:** a row of cards on the sunk surface, each a small line icon, a bold title and one muted line.
- **Features:** chapters alternating sides, each with its label (number · feature name), an h3, muted body, ✓ points, and a large screenshot.
- **Supported agents:** cards like the promise strip, on the page background.
- **Open source:** plain prose in the reading column, with a link in the link colour.
- **Comparison:** a table with hairline rows; the Workroom column carries a faint yellow wash behind it, never yellow text.
- **Pricing:** one card, a raised surface, "Free" large, a short list, the yellow button.
- **FAQ:** an accordion of hairline-separated rows, questions in ink at 600, answers in muted.
- **Final CTA:** a full-width band of the dark terminal surface, the lit rooms in it, the yellow button.
- **Footer:** the shared strip of the dark surface.

### CSS starter

```css
@font-face {
  font-family: "Inter Variable";
  font-weight: 100 900;
  font-display: swap;
  src: local("Inter Variable"), url(brand/InterVariable.woff2) format("woff2");
}

:root {
  color-scheme: light dark;

  --font-sans: "Inter Variable", "SF Pro Display", -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, monospace;

  --workroom-yellow: #ffea00;          /* primary, main-action */
  --on-workroom-yellow: #050505;       /* on-main-action */

  --bg-0: light-dark(#f6f5f1, #0b0b0e); /* background */
  --bg-1: light-dark(#fbfaf6, #111116); /* background-raised */
  --bg-2: light-dark(#ffffff, #15151c); /* surface */
  --bg-3: light-dark(#f3f2ec, #1c1c25); /* surface-sunk */
  --bg-4: light-dark(#e9e7df, #232331); /* line (opaque) */

  --line-1: light-dark(rgba(20, 18, 12, 0.06), rgba(255, 255, 255, 0.06));
  --line-2: light-dark(rgba(20, 18, 12, 0.1), rgba(255, 255, 255, 0.1));
  --line-3: light-dark(rgba(20, 18, 12, 0.16), rgba(255, 255, 255, 0.16));

  --text-1: light-dark(#1a1813, #ecedf2); /* ink, on-dark */
  --text-2: light-dark(#5b574d, #a6a8b3); /* muted, on-dark-muted */
  --text-3: light-dark(#8b8678, #74767f); /* label */

  --accent: light-dark(#cc5a1f, #f08a4b);
  --accent-soft: light-dark(rgba(204, 90, 31, 0.12), rgba(240, 138, 75, 0.2));
  --link: light-dark(#a9481a, #f08a4b);
  --accent-button: light-dark(#5b574d, #c9cad2); /* quiet-button */

  --radius: 6px;        /* rounded.sm */
  --radius-md: 9px;     /* rounded.md */
  --radius-lg: 15px;    /* rounded.lg */
  --page-max: 72rem;
  --gutter: clamp(1rem, 4vw, 2.5rem);
  --section: clamp(3.5rem, 8vw, 6.5rem);
  --measure: 65ch;

  --shadow-card: 0 0 0 0.5px rgba(20, 18, 12, 0.04), 0 1px 0 rgba(20, 18, 12, 0.02) inset;
  --shadow-button: 0 1px 0 rgba(0, 0, 0, 0.15) inset, 0 0 0 0.5px rgba(0, 0, 0, 0.06);
}

/* The terminal's surface: dark in either page theme. */
.dark-surface { color-scheme: dark; background: var(--bg-1); color: var(--text-1); }

body { margin: 0; background: var(--bg-0); color: var(--text-1); font: 400 15px/1.55 var(--font-sans); }
h1 { font-size: clamp(2.2em, 6.5vw, 4.6em); font-weight: 700; letter-spacing: -0.03em; line-height: 1.05; text-wrap: balance; }
h2 { font-size: clamp(1.5em, 3vw, 2.1em); font-weight: 650; letter-spacing: -0.02em; line-height: 1.15; text-wrap: balance; }
a { color: var(--link); }
.btn-main { background: var(--workroom-yellow); color: var(--on-workroom-yellow); border-radius: var(--radius); }
.btn-quiet { background: transparent; color: var(--text-1); border: 1px solid var(--line-3); border-radius: var(--radius); }
```

## Do's and Don'ts

- Do keep Workroom's yellow to fills: the Download button, the Nightly badge, the current place, the lit rooms and a wash behind the Workroom column. Always with near-black on it.
- Don't put yellow text or yellow lines on the light page, and don't make a second yellow button.
- Do follow the reader's light or dark setting, and check every section in both.
- Do show the real app, in its dark terminal theme, as the visual. The product is the picture.
- Don't use stock photos, illustrations, gradients, glows, emoji or big drop shadows.
- Don't use accent orange (`#cc5a1f`) for text on the light page; use the link colour.
- Don't use the label colour for sentences, and don't put muted text on the yellow.
- Don't bring in the root `DESIGN.md` ("Broadcast Index") style: no condensed display type, no monospace body, no square neon signal colours.
- Do keep motion small: 0.12–0.15s, ease-out, colour or opacity or a 2px nudge, and none with reduced motion.
- Don't use an app window's colours (see App windows) outside the window.

### Prompt for any agent

> Design this page in Workroom's brand: calm, plain, developer-to-developer, like a tidy desk next to a good terminal. Use one typeface, Inter (700 headlines with tight tracking, 400 body at 15px, small uppercase labels at 600), and the platform monospace for code. The page follows the OS into light (warm off-white `#f6f5f1`, ink `#1a1813`, muted `#5b574d`) or dark (`#0b0b0e`, `#ecedf2`); code, the footer and dark bands always use the dark terminal surface. Separate things with hairlines (ink at 6–16%) and small 6–9px corners, nearly flat. The three rules that matter most: Workroom's yellow `#ffea00` is only ever a fill with `#050505` on it, and the yellow Download button is the one loud thing on the page; the visuals are real screenshots of the app, never illustrations or stock; link text is `#a9481a` (orange `#cc5a1f` is only for selection and focus).
