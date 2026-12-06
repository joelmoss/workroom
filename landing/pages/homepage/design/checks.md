# Final checks: homepage

Checked 2026-12-06: four checkers (Opus, high) on design.html: Search (technical only, no seo-brief.md), AI answers, Speed, Sharing with links and the last read.

| # | Area | Where | Problem | Fix | Kind | Status |
|---|---|---|---|---|---|---|
| 1 | Speed | Hero words | The headline and lede start hidden and fade in only after the whole 294 KB page and its last script load. On a phone the main text shows at 4.2 s; without the wait it shows at 2.1 s | Start the hero's load effect on the first paint with a CSS animation that doesn't wait for the script; the scroll effects lower down stay as they are | code | done |
| 2 | Sharing | `<head>` | No share tags (og:title, og:description, og:url, og:image, twitter:card), so a link posted on X, Hacker News or Reddit shows no picture and no summary; that's where this page's visitors come from | Add the share tags, with the title and meta description of the page | code | done |
| 3 | Sharing | Share image | The page has no share image of its own; the old site image makes another promise ("Many coding tasks, side by side") | A new 1200×630 share image with lp-share-image, from the H1 and a product screen | image | done (version A, og-homepage.jpg) |
| 4 | Search | `<head>` | No canonical tag, so Google can't tell which URL is the main one | `<link rel="canonical" href="https://workroom.computer/">` | code | done |
| 5 | AI answers | `<head>` | No structured data: nothing tells AI assistants and Google that Workroom is a free Mac app, or what the FAQ answers are | JSON-LD: Organization, SoftwareApplication (free, macOS 15+, Apple silicon, MIT) and FAQPage with the answers word for word; no ratings or reviews | code | done |
| 6 | AI answers | Hero lede | No sentence near the top says "Workroom is…"; the name is only in the logo and the FAQ, so an assistant asked "What is Workroom?" has to piece it together | Options, see below | words | done |
| 7 | AI answers | FAQ 05 | The first sentence answers only "Which Macs?"; the Linux and Windows answer comes later, so an assistant quoting the first sentence misses it | Two questions: "Which Macs does it run on?" and "Is there a Linux or Windows version?", same words | words | done |
| 8 | Search | Features | The five chapter headlines are H3, so Google and screen readers file them under How it works | Make them H2; they look the same | code | done |
| 9 | Speed | Font | The Inter file is 352 KB, more than half the page, with alphabets the page never uses | A Latin-only copy of 71 KB, same weights; the page looks the same | code | done |
| 10 | Sharing | `<head>` | No favicon or iPhone home-screen icon | Link the Workroom app logo the live site already uses | code | done |
| 11 | Last read | Pricing H2 | "Free. All of it." is the fourth headline with the two-short-sentences shape | Options, see below | words | done (kept as it is) |

## Lede options (row 6)

1. Keep the lede as it is.
2. **Recommended:** start it with one sentence that names Workroom: "Workroom is a Mac terminal for developers who run several Claude Code and Codex agents at once. Each agent works in its own workroom, with its own branch and checkout, on your Mac or a remote machine. The tabs show you which agent is waiting on you, and every terminal is still running when you come back."

## Pricing H2 options (row 11)

1. **Recommended:** keep "Free. All of it." It's short and the card under it says the rest.
2. "Every feature is free, with no account and no card."

## Checked, no problem

- One H1, 3 lines or fewer at every width from 320 to 1440; it says what the product is.
- Title (53 characters) and meta description (152) are in range and match the H1 and prototype.md.
- `lang="en"`, no noindex, headings skip no levels, link text says where each link goes.
- Alt text: the 6 logo images are decorative with empty alt; the 12 app windows have labels saying what they show.
- FAQ answers 1 to 4, 6 and 7 start with the answer. The facts are text, and they match product.md everywhere.
- Images: only the 2 KB logo loads; no layout shift; nothing blocks the first paint; no third-party scripts.
- Links: every Download button goes to /download, Read the docs to /docs, the tmux guide and MIT licence exist; no `#` links.
- Offer matches product.md and brief.md; no typos; UK spelling throughout; numbers match proof.md and features.md; no leftovers or TODOs.
- Comparison H2 "Five things on the go. None of them on fire.": the student asked to keep this line (step 7), so it stays.
- Notes for going live (not rows): the page loads its logo and font from `../../brand/`, which only works inside `landing/`; on the live site they're under `/assets/`. Check that the host serves gzip or brotli and long cache headers. The five `.webp` files in `images/` and `brand/workroom-app.png` are unused and don't load.
- Page weight: 0.65 MB now (HTML 0.29, font 0.35). After row 9: about 0.36 MB, and about 0.13 MB with gzip on the live host.
