# Design

The site at workroom.computer (the landing page and the docs) has one visual style, and every page
uses it. New pages start from what is here; they don't invent a second look. It follows the reader's
OS into light or dark, and the header's theme button can force either.

The style's sources:

- `assets/css/tokens.css`: every colour, font and shadow.
- `assets/css/elements.css`: classless element styles.
- `assets/css/site.css`: what every page shares. That's the header, the footer, the theme button,
  the lit rooms, the dark surface and the search dialog the header opens.
- `assets/css/docs.css`: the docs.
- `assets/css/landing.css` and `assets/js/landing/`: the landing page at `/`, and its visuals.
- `assets/js/theme.js`: the light/dark choice.

The generator's templates are in `vcs/crates/wr-site/templates/`. `base.html` is every page's frame,
`layout.html` is the docs' frame, and `landing.html` is the landing page. The header and footer are `partials/header.html` and
`partials/footer.html`.

## Rules

- **Colour comes only from tokens.** Hex and rgb literals live in `tokens.css` and nowhere else.
  There are four exceptions: the two `theme-color` metas in `base.html`, because the browser reads
  them before any CSS; the vendored SVG icons; the landing page's theme swatches and Settings
  window (`templates/landing/*.svg`), which show real terminal themes in their own colours; and
  the landing page's app windows (`--app-*` in `landing.css`), which wear the app's GitHub Dark
  Default theme in either page theme.
  - Every colour is defined with `light-dark()`, so `color-scheme` picks the value. `:root` is
    `light dark`, and `data-theme="light|dark"` on `<html>` forces one.
  - Surfaces run from `--bg-0` (the page) to `--bg-4`. Hairlines run from `--line-1` to `--line-3`.
  - Text runs from `--text-1` (primary) to `--text-4`. Secondary text is `--text-2`. `--text-3` is
    only for small uppercase labels, and `--text-4` only for marks that aren't text.
  - `--link` is for link text. It's a darker orange than `--accent`, which reads at only about
    2.3:1 on the light page. `--accent` is for selection and the caret.
  - **Roles**: `--note`, `--tip`, `--important`, `--warning`, `--danger` and `--info` are the
    docs' alerts. The `--code-*` tokens colour code, and they alias the roles.
  - **Workroom's yellow** (`--workroom-yellow`) comes from the mark. It's only ever a fill, with
    `--on-workroom-yellow` on it, or a wash of it behind text: the Download button, the Nightly
    badge, the current page's and section's bar, and the lit rooms. Never use yellow text, because
    it doesn't read on the light page.
  - **Develop with Style's pink** (`--dws-pink`) is only behind "style" in the footer's wordmark,
    with `--on-dws-pink` on it.
- **Type** is Inter Variable (`--font-sans`), self-hosted from `assets/fonts/` under the OFL
  (`assets/fonts/LICENSE.txt`). Code uses `--font-mono`, the platform's monospace.
  - The root is 13px (81.25%), so rem sizes are the chrome's sizes. Reading text is 1.15rem (about
    15px): `.docs-content` sets it, and sizes inside it are in em. The landing page sets 15px on
    its `main`, so the shared header and footer keep their sizes; it was designed on a 16px root,
    so its stylesheet is in px, and inside its `main` it undoes `elements.css`.
- **Shape**: `--radius` (6px), `--space` (1rem) and `--measure` (65ch). Shadows are
  `--shadow-card`, `--shadow-dropdown` and `--shadow-button`. Each resolves per theme.
- **Elements are classless.** `elements.css` styles plain HTML by element selector. A variation is
  an attribute, never a utility class:
  - `a[data-variant-button]` is a link drawn as a button.
  - `[data-variant="quiet"]` is an outlined secondary button.
  - `button[data-as="link"]` is a button that reads as a link, such as the docs' "Copy page".
  - `<dialog>` is a native modal, opened with `showModal()`.
  - Controls are at least 44px tall on touch screens.
- **No inline style or script, anywhere.** The site's CSP refuses both. A variation is an attribute
  or a class, and every script is a file under `assets/`:
  - `theme.js` is loaded blocking in `<head>`, before the stylesheets.
  - `nav.js` is loaded blocking straight after the docs sidebar, so collapsed groups never flash
    open.
  - `site.js` and the docs' scripts are deferred modules.
- **Motion** is small state changes: 0.12 to 0.15s and ease-out, on colour, opacity or a 2px
  nudge. With `prefers-reduced-motion: reduce`, every transition and smooth scroll is off.
- **Browser surfaces** carry the palette: selection is `--accent-soft`, and the caret and
  `accent-color` are `--accent`. Scrollbars are `--line-3` on transparent. The focus ring is 2px of
  `--link`, offset 2px. In the sidebar it's inset, so it doesn't cover the next row.

## Light, dark and the theme button

- With no choice stored, the site follows the OS. The header's button cycles Auto, Light and Dark,
  and CSS shows the icon for the current choice. `theme.js` stores the choice in `localStorage`
  (`theme`) and sets `data-theme` on `<html>` before the first paint. A choice made in another tab
  applies to this one too.
- A forced theme also points both `theme-color` metas at its own colour, so the browser's chrome
  matches.
- An image with a `.dark` twin renders as a `light-only` and `dark-only` pair, and `site.css` shows
  the right one.

## Workroom's touches

These are what make the docs read as the same product as the landing page.

- **The dark surface.** This is the terminal's surface. It sets `color-scheme: dark`, so every
  token inside it resolves to its dark value in either page theme, with no new colours. It sets its
  text colour again, because an inherited colour resolves where it's set.
  - On the dark page it's lifted from the page (`--bg-1` mixed with `--bg-3`) and gets a firmer
    edge (`--line-3`).
  - Code blocks (`.prose pre`) and the footer always use it. The landing page's terminal band uses
    it through `.dark-surface`.
  - Inline code keeps the page's scheme.
- **Syntax colours** come from the `--code-*` tokens. The generator emits syntect's scope atoms as
  `hl-` classes, nested as the scopes are (`span.hl-comment`, `span.hl-string`), with no colours of
  its own. Code is always on the dark surface, so the dark values are the ones a reader sees.
- **Lit rooms** (`.lit-rooms`): a faint field of squares in the proportions of the 3x3 mark, a few
  of them lit in a wash of the yellow, like workrooms in use.
  - The field is two masked layers. The outlines use `--line-2`, and the lit rooms use the yellow,
    paler on the light page. The mask shapes are `assets/images/lit-rooms*.svg`.
  - A page keeps the field off its words with `--rooms-across` and `--rooms-down`.
  - It's off below 48rem, where the margins are too narrow.
  - It appears behind the docs home's introduction (off to the right), in the footer's right half,
    and behind the landing page's hero (masked off its centred text).
- **Asides** (`.aside`): a `<details>` in the text, closed until the reader opens it, for depth a
  first-time reader can skip. Its title is never a heading: some screen readers drop a heading inside
  `<summary>`, so the section's heading stays above it.
- **The current place is a lit room.** The sidebar's current page and On this page's current
  section carry a yellow bar.

## The header and footer

- **Header** (`partials/header.html`), on every page. It's sticky, a translucent `--bg-1` over a
  hairline, with these parts in order:
  - the docs' menu button (phones, and only when the page has a sidebar);
  - the mark and the "Workroom" wordmark, linking to `/`;
  - Docs;
  - search (⌘K);
  - GitHub;
  - the theme button;
  - Download, a wash of the yellow.

  Below 48rem it drops Docs, GitHub and ⌘K, and Download becomes its icon alone. Below 23rem the
  wordmark goes too, and the mark stays. The header reads only `frame.nav`, so a page with no
  sidebar passes an empty nav.
- **Footer** (`partials/footer.html`), on every page. It's a strip of the dark surface, with the
  lit rooms in its right half. It holds the mark and wordmark; Docs, Changelog, GitHub and the MIT
  licence; and Develop with Style's wordmark, `developed { with: style; }`, in bold mono with "style"
  on its pink. There's no other credit. It reads no variables.

## Logo

- `assets/images/workroom-app-logo.png` is the square mark, yellow on black at 512×512. It's used in
  the header and footer, and as the favicon and touch icon.
