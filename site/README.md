# site

Everything the Workroom website serves at `workroom.computer`: the landing page, the docs, the
download redirect and the styling and scripts they share. `vcs/crates/wr-site` builds it into static
files, which Cloudflare Pages serves. The plan and every decision behind it are in
[`docs/designs/docs-site.md`](../docs/designs/docs-site.md) and ADR 0085.

This file is the one format contract for the site: the layout below, the landing page, and the docs'
rules. The generator renders the pages and checks them, both from what it says. If you change a rule
here, change the generator.

## Layout of the site

```
site/
  README.md        this contract
  DESIGN.md        the visual style: tokens, fonts, the elements, light and dark
  docs/            the docs: nav.yml, pages/ and images/ (see "The docs" below)
  assets/
    css/           tokens.css, elements.css, site.css (every page), docs.css, landing.css
    js/            browser scripts every page loads (site.js, theme.js, nav.js, copy-page.js, ...),
                   and landing/, the landing page's
    docs-page.js, docs-search*.js   the docs' own scripts
    fonts/, images/, vendor/        self-hosted Inter, logos and scene art, the search library
  images/          the social-card images (every page's, and the landing page's own)
  js-tests/        tests for the browser scripts (`make site-js-test`, needs node)
```

The templates and partials are not in this folder: they are
`vcs/crates/wr-site/templates/`. `base.html` is every page's frame, `layout.html` is the docs' frame
(base plus the sidebar), `docs_home.html` and `docs_page.html` fill it, `landing.html` is the landing
page, `not_found.html` is the 404 page, and `partials/` holds the header, footer, sidebar, search
dialog and social tags. Colours, fonts and shadows are design tokens in `assets/css/tokens.css`;
`DESIGN.md` says how pages use them. A new page starts from them rather than inventing a second look.

Scripts are files, never inline: the site's CSP refuses inline script. Files under `assets/`
and `images/` are copied as they are, with the names the pages reference.

## The landing page

`/` is `templates/landing.html`, styled by `assets/css/landing.css`, with its scripts in
`assets/js/landing/`. It was designed in `landing/pages/homepage/design.html`. Its app windows are
built in HTML; each one's markup is its finished state, and the script loaded right after it
rewinds it before the first paint and plays it once when it comes into view (the kit,
`kit.js`, loads in the head). The themes interlude's swatches and Settings window are SVGs in
`templates/landing/`, which the template includes. Its copy is in the template, not in Markdown,
and its header adds links to its sections. It follows the OS into light or dark like
every other page. `/download` is not a page: the build writes it as a redirect to the newest stable
or `pre` build in the release appcast, and a build with nothing to offer fails.

## Hosting and redirects

Cloudflare Pages serves the build. Redirects the site owns are written into the build's
`_redirects`, which can match a path but not a host. So `www.workroom.computer` redirecting to
`workroom.computer` is not there: it is a Redirect Rule on the Cloudflare zone, and the apex is
canonical. Old `codaset.dev/workroom...` addresses are redirected by Codaset, not here.

## The docs

The docs are `site/docs/`, served at `/docs`.

## Preview and check

- `make site-preview` builds the site from this checkout and serves it at
  `http://127.0.0.1:4000/docs`. It rebuilds when you save a file under `site/`; refresh the page to
  see the edit. `SITE_PORT=` picks another port. It needs only Rust.
- `make docs-check` runs the checks below. CI runs them too.
- `make docs-cli` regenerates the CLI reference after you change a command or flag.
- `make docs-urls` adds new pages and headings to `docs/urls.txt`. Run it after you add or rename one.

## Docs layout

```
site/docs/
  nav.yml          the sidebar: groups, page order, sidebar titles
  urls.txt         every URL the docs have published (see "Published URLs")
  redirects.yml    where each page that is gone went; absent while there are none
  pages/           one Markdown file per page
    index.md       the docs home, at /docs
  images/          images the pages use
```

`index.md` holds only the home page's introduction. The site's home layout adds the search box, the
cards (Install, Your first workroom, Guides) and the list of every section, taken from `nav.yml`.

A page's URL is its path under `pages/` without `.md`. For example,
`pages/guides/review-and-ship.md` is served at `/docs/guides/review-and-ship`, and `pages/index.md`
is served at `/docs`. Adding `.md` to any URL returns the page's raw Markdown.

Files and folders whose names start with `.` are ignored. Other file and folder names use lowercase
letters, digits and hyphens only. Every page apart from `index.md` sits
exactly one folder deep.

## nav.yml

`nav.yml` is a list of groups. Each group has a `title` and a list of `pages`. Each page entry has a
`title`, which is the text shown in the sidebar, and a `page`, which is the page's path under `pages/`
without `.md`.

```yaml
- title: Get started
  pages:
    - title: Install
      page: get-started/install
```

The sidebar, the page order, and Previous/Next all follow `nav.yml`. Every page except `index.md` appears in
it exactly once.

## Front matter

Every page starts with YAML front matter, and it can have only these keys:

| Key           | Required | Meaning                                                                  |
| ------------- | -------- | ------------------------------------------------------------------------ |
| `title`       | yes      | The page's `<h1>` and `<title>`. Don't repeat it as a `#` heading.       |
| `description` | yes      | One sentence, used for the meta description, `llms.txt` and search.      |
| `nightly`     | no       | `true` marks the whole page as Nightly only, and shows a Nightly badge.  |

## Markdown

Pages use GitHub-flavoured Markdown (tables, task lists, strikethrough, autolinks), with these rules.

- Headings use `##` to `####`, written ATX-style (`## Heading`). Setext (underlined) headings are not used.
- A heading that ends in ` {nightly}` marks that section as Nightly only. The renderer removes the marker
  and shows a badge in its place.
- Anything added since the latest stable release ships only in Nightly until the next one, so its docs say
  so. `make docs-check` fails on a page, heading or table row that is new since the latest stable tag and
  unmarked: mark the page `nightly: true`, end the heading with ` {nightly}`, or start the row's
  description with `Nightly only.` A section inside a marked one needs no marker of its own. When an
  addition describes stable behaviour (a fix to how a shipped feature is documented), put
  `<!-- stable -->` on its own line before the heading (or before a page's first heading, for the whole
  page), or inside the table row. Prose isn't checked: write `Nightly only.` in it yourself.
- Alerts are written as `> [!NOTE]`, `> [!TIP]`, `> [!IMPORTANT]`, `> [!WARNING]` or `> [!CAUTION]`.
- An aside, a block the reader opens, goes between two lines of their own: `<!-- aside: Its title -->`
  and `<!-- /aside -->`. Use one for depth a first-time reader can skip. It holds no heading and no
  other aside, so a link never lands on hidden text: put the section's heading above it.
- `<kbd>` is the only raw HTML allowed, used for keys. A combination is one `<kbd>`: `<kbd>⌘D</kbd>`, `<kbd>⌃Tab</kbd>`. HTML comments are allowed
  and never shown.
- Code blocks are fenced with three backticks and name their language, for example `sh`, `json` or `text`.
- Links to other pages are relative paths to their `.md` files, with an optional anchor:
  `[Review and ship](../guides/review-and-ship.md#open-a-pull-request)`. The renderer rewrites them to page
  URLs. They work when you browse the folder on GitHub as well.
- Images are relative paths into `images/`: `![The sidebar](../../images/sidebar.png)`. When
  `sidebar.dark.png` exists next to `sidebar.png`, the renderer uses it in dark mode. Every image needs alt
  text. Images are `.png`, `.jpg`, `.jpeg`, `.gif` or `.webp` files, never symlinks.
- Reference-style links (`[text][ref]`) are not used.

## Heading anchors

Every `##` to `####` heading gets an `id`, which is its anchor. The id is derived like this:

1. Take the heading's text without its Markdown. Code spans keep their text, links keep their link text, and
   emphasis and `<kbd>` tags are dropped. Remove a trailing ` {nightly}` marker.
2. Lowercase it.
3. Remove every character that is not a letter, mark, number, connector punctuation (such as `_`), space or
   hyphen.
4. Replace each space with `-`.
5. If an earlier heading on the page already has this id, append `-1`, then `-2`, and so on.

This is the algorithm commonmarker's `header_ids` option uses, so the site can rely on it.

Links to an anchor outlive its heading, so keep the old anchor when you rename, move or merge one. Put
`<!-- anchor: old-anchor -->` on its own line above the heading that took its place, and above that
heading's `<!-- stable -->` line if it has one. The page then answers to both. `make docs-check` fails on
one that is written any other way, or that repeats an anchor the page already has. Links within the docs
use the heading's own anchor, never an old one.

## Checked against the code

Tests in `vcs/crates/workroomd/src/commands/docs/written.rs`, which `make docs-check` runs, hold the
pages written by hand to the code:

- **A command in code links to its page**, every time: ``[`workroom send`](../cli/workroom-send.md)``.
  Not in a heading, on a Reference page, or for `workroom` alone. Keep the command on one line.
- **A command line is one the CLI reads:** the command exists and takes the flags it is given.
- **An example is valid in its language.** An `sh` block parses and a `json` block is JSON. Mark output,
  a layout or anything else that is no code as `text`.
- **`reference/config-json.md` lists every key** Workroom keeps in `config.json`, and
  **`reference/environment-variables.md` every variable** it or `install.sh` reads. One nobody is meant
  to set goes in the test's own list, with the reason.

## Published URLs

Every URL the docs have published keeps working. `urls.txt` lists them, each page and each heading's
anchor, and only grows. `make docs-check` fails when a page or heading isn't on it, and when a URL on it
leads nowhere:

- **A page you moved or removed** needs a redirect in `redirects.yml`, by page name:

  ```yaml
  - from: app/old-page
    to: app/new-page
  ```

  A link's anchor carries over to the new page, so the old page's headings need old-anchor lines there.
  Or give `to` an anchor (`app/new-page#a-heading`), and every link to the old page lands on it.
- **A heading you renamed, moved or removed** needs an old-anchor line on its page (see "Heading
  anchors"). A server never sees an anchor, so it can't redirect one. One with nothing in its place goes
  at the top of the page. On a page `make docs-cli` writes, have its generator write the line
  (`vcs/crates/workroomd/src/commands/docs.rs` and `docs/`), never the text `workroom help agents` prints.

A redirect's `to` is always a page that exists: when that page moves too, point both at the new one. Take
a line out of `urls.txt` by hand only when it never reached `master`, such as a heading you renamed again
in the same branch.

## Keyboard shortcuts

`pages/reference/keyboard-shortcuts.md` has a `##` heading per group Settings ▸ Keyboard Shortcuts
shows, and one table row per default shortcut, written exactly `| <label> | <kbd><keys></kbd> |`, with no
padding. `macapp/WorkroomAppTests/KeyboardShortcutsDocsTests.swift` fails when a default in the app's
shortcut catalog (`ShortcutAction`) has no matching row, or a row matches no default.

## CLI reference

The pages under `pages/cli/` are generated from the CLI's commands. Don't edit them by hand; run
`make docs-cli` instead. There is one page per public command, named after its command path, so
`workroom create` is `cli/workroom-create.md`, beside `cli/workroom.md` for the CLI itself and
`cli/workroom-help-agents.md` for `workroom help agents`. `nav.yml` lists each one in the CLI group.

The `workroom` binary generates them from its commands table, the one `--help` and shell completion
read (`vcs/crates/workroomd/src/commands/docs.rs`), and its test fails when they are stale. Every page
carries the generator's comment under the front matter. The generator writes, checks and removes only
pages that carry it; any other page in `pages/cli/` fails the test. `make docs-check` runs the test.

## Generated Reference pages

`make docs-cli` writes these too, from the same binary (`vcs/crates/workroomd/src/commands/docs/`), and
the same test fails when they are stale:

- `pages/reference/terminal-api.md`, from the terminal API's methods and schemas, the ones
  `workroom api describe` shows.
- `pages/reference/internal-apis.md`, from the daemon's services, frames and subcommands and the CLI's
  hidden commands. A test fails when the daemon dispatches a request the page doesn't describe.
- The error kinds in `pages/reference/json-output.md`, from the kind registry. That page is written by
  hand around them: each table sits between a pair of `<!-- … -->` markers, and only what is between
  them is rewritten.

Like the CLI pages, the two whole pages carry the generator's comment, and the generator never
overwrites a page there that doesn't.

## Search, `.md` and `llms.txt`

The site's build generates these from the pages, so nothing in this folder needs to change for them.

- The search index holds every page's title, description, headings and body text.
- `/docs/llms.txt` lists every page in `nav.yml` order, as a Markdown link followed by its
  `description`.
