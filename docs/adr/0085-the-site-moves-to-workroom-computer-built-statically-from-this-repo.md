# The site moves to workroom.computer, built statically from this repo

Decided 2026-11-30 (owner, in the grilling session for the site migration). Status: accepted, not yet built. It supersedes where [the docs site design](../designs/docs-site.md) put the docs: rendered by the Codaset app at `codaset.dev/workroom/docs`.

Until now the site (the landing page at `/workroom`, the docs at `/workroom/docs` and `/workroom/download`) was part of Codaset, a Rails app in another repo. The docs' Markdown lived here, in `docs-site/`, but Codaset rendered it. That needed a cross-repo deploy: a green master push here dispatched Codaset's CI, which fetched `docs-site/` on every deploy. The format contract had two implementations, Codaset's Ruby renderer and this repo's Rust check. Workroom was presented as "Workroom by Codaset".

Workroom is now a product of its own. The site moves to its own domain, workroom.computer, and out of Codaset entirely. It is built here, as static files, and served by Cloudflare Pages.

**How it works**
- **One folder, one contract.** The landing page, the docs (moved from `docs-site/` to `site/docs/`), the templates, CSS, JS and media all live in `site/`, and `site/README.md` is the only format contract.
- **A Rust generator in the `vcs/` workspace.** It renders Markdown with comrak, the engine under Codaset's `commonmarker`, so every heading anchor stays byte-identical. Shipped apps and CLI help deep-link to those anchors. Code is highlighted at build time with syntect, as CSS classes. The same parser runs the contract check that used to live in `docs_site.rs`.
- **Static, including `/download`.** Every page is a function of master plus the Sparkle appcast. `/download` is a redirect written at build time to the newest stable or `pre` build, never a Nightly. A build with nothing to offer fails instead of falling back to a hard-coded version. The site deploys on every green master push, whenever the appcast is republished, and once a day.
- **URLs drop the `/workroom` prefix.** `/` is the landing page, `/docs/...` the docs (with `.md`, `llms.txt`, `search.json`) and `/download` the download. `/llms.txt` is at the root too. The apex domain is canonical, and `www` redirects to it.
- **Old URLs redirect forever.** Shipped apps, CLI help and the Claude Code plugin hard-code `codaset.dev/workroom/...`. Codaset keeps permanent 301s from `codaset.dev/workroom*` and `codaset.app/workroom*`, in one hop each, to the mapped URL. Codaset keeps nothing else of Workroom.
- **One style, Workroom's own.** The site forks the style the landing page and docs already shared (tokens, element styles, self-hosted Inter, light and dark following the OS) into a Workroom design system in `site/DESIGN.md`. No Codaset branding appears anywhere users see Workroom. The footer credits the maker with the Develop with Style wordmark.

**Why not the alternatives**
- **Keep Codaset rendering it on a second domain.** This is the cheapest option, but it keeps the cross-repo deploy, the duplicated contract and Workroom inside another product's codebase.
- **A standalone Rails (or other server) app.** A server to run and keep patched for content that never changes between deploys. The only dynamic piece, `/download`, follows the appcast, which this repo publishes and can rebuild on.
- **An off-the-shelf generator (Astro, Starlight and the like).** Their themes are a redesign. The contract (`{nightly}` markers, `.md` URLs, `nav.yml`, anchor slugs) would need re-implementing as plugins in a JS toolchain this repo doesn't have and contributors may lack. comrak gives the anchors shipped builds depend on for free.
- **GitHub Pages.** It can't set headers (a strict CSP, `text/markdown` for `.md`) or redirects (`/download`, `www`).

**Consequences**
- A change to a feature, its docs and the landing page can land in one PR, and a docs change is live minutes after master goes green, with no second repo involved.
- The Codaset redirects are permanent: removing them breaks every Help-menu link in builds that predate the move.
- The Nightly check reads a page's previous version at the latest stable tag. For tags made before the move, it falls back to the old `docs-site/pages/` path, and "Last updated" follows renames, so the move resets neither.
- Hosting depends on Cloudflare (DNS, Pages, Web Analytics), all on the free plan. Pages is a static upload, so moving to Workers static assets or another static host is a deploy-step change, not a rewrite.
