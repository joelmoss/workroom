# Current page: homepage

- **URL:** https://workroom.computer
- **Captured:** 2026-12-03
- **Title tag:** Workroom — open source development environment and terminal multiplexer
- **Meta description:** Workroom is an open source development environment and terminal multiplexer for the modern software builder. Fast, native, feature-rich, and persistent - it's designed to be the beating heart of all the software you create. Free and open source.

Source: the live HTML, checked against `vcs/crates/wr-site/templates/landing.html` (last changed in bb5ac4082, 2026-12-01). The text is the same; the template's `{{ version }}` renders as "3.2.0" and `{{ release_kind }}` as "release". The header and footer come from `base.html` and its partials.

## Nav

Workroom (logo, home), Docs, Search the docs (⌘K), GitHub (icon), Theme: Auto (icon), Download

## 1. Hero

It’s your IDE
Integrated Development Environment

(The acronym and its descriptor rotate once, then settle on the last line: IDE / Integrated, ADE / Agent, TDE / Terminal, EDE / Everything. Screen readers get: "It’s your IDE, Integrated Development Environment; your ADE, Agent Development Environment; your TDE, Terminal Development Environment; your EDE, Everything Development Environment". With reduced motion, the page shows "It’s your EDE, Everything Development Environment" straight away.)

Workroom is an open source development environment and terminal multiplexer for the modern software builder. Fast, native, feature-rich, and persistent - it's designed to be the beating heart of all the software you create.

- **CTA:** "Download for Mac" → /download
- **CTA:** "Read the docs" → /docs

For Macs with Apple silicon, on macOS 15 or later. Version 3.2.0. Free and open source. ("open source" links to https://github.com/joelmoss/workroom)

- **Visual:** An autoplaying, looping, muted product video with a pause button. Its description: "Workroom on macOS: workrooms side by side with Claude Code and a dev server, a new workroom created on a cloud machine, an alert when an agent needs you, a side-by-side diff with pull-request checks and merge options, and the dev server back with one key after a relaunch."

## 2. Definition

A *workroom* is your own copy of a project for one task, with its own terminals that keep running when you close the app. Open as many as you like, side by side.

## 3. Features: built around the terminal

The terminal has always been where software gets built, and with coding agents it matters more than ever.
So Workroom is built around it.

### Your terminals keep running, wherever they are

Quit Workroom and everything carries on: your dev server, your tests, your agent mid-conversation. Open it again and every terminal is just as you left it. On another machine, they keep going even while your Mac is asleep.

- **Quit and come back:** Every terminal picks up where it left off.
- **Close the lid:** Work on another machine carries on, and reconnects by itself when you are back.
- **Change Wi-Fi:** Your terminals stay connected, or reconnect straight away.
- **Switch Macs:** Leave something running on another machine, and pick it up from a different Mac.

- **Visual:** A diagram. "Workroom on your Mac / Your windows, tabs and splits" connects to four machines, each running a "helper": "This Mac / Right here" (claude, bin/dev), "A container / Also on this Mac" (codex), "A cloud machine / Spun up for you" (claude, npm run dev), "Your own server / One you already use" (bin/test). Caption: "Workroom on your Mac connects to a small helper on each machine your work runs on: this Mac, a container, a cloud machine or your own server. Each helper keeps the terminals there running."

### Hundreds of themes, a keystroke away

Choose from hundreds of themes, or bring your own, and pair a light one with a dark one to follow your Mac's appearance. (Visually hidden; screen readers only.)

Press ⌘⇧K from anywhere to try them live with ↑ and ↓, and star your favourites to see just those.

- **Visual:** A field of theme colour swatches around a mock of Workroom's Settings, Themes pane: "the Catppuccin family's light and dark themes side by side, the dark one on screen, over a grid of themes, each in its own colours, Catppuccin Mocha chosen and two favourites starred." A large count reads "854 Themes".

### A fresh copy for every task

Each workroom is its own copy of your project, so starting something new never means stashing, switching branches or tidying up first.

- **Visual:** An animated sidebar mock of the project "acme-app": "Your checkout" on main, then the workrooms session-login, rate-limiting and fix-flaky-test, each on its own branch (workroom/session-login, …), then add-dark-mode (workroom/add-dark-mode) being added, and a "New workroom" row.

### Split anything

Splitsville! Splittastic! Splitoon!

Put workrooms side by side, even from different projects, and split their terminals right or down. Each one keeps its own splits.

- **Visual:** An animated window with two workrooms side by side from different projects. "acme-app" splits its terminal right, then down (% claude, % rspec, % bin/dev); "docs-site" splits down, then right, and right again (% codex, % vitest, % vite, % git log).

## 4. Features: made for working with agents

Made for working with agents

### When a command fails, it tells you why

You get a plain explanation and a fix to try. Nothing runs until you say so, risky commands are flagged, and anything that looks like a password stays out of the agent's sight.

- **Visual:** A failed-command mock: "✕ exit 1 · bundle exec rspec", the diagnosis "Gemfile.lock moved but the gem was never installed in this workroom.", the fix "→ bundle install", and the buttons [ Insert ] [ Investigate ].

### See how much agent time you have left

What is left of your agent allowance, and when it resets, sits at the foot of the terminal, so you find out you're running low while you can still plan around it.

- **Visual:** A usage meter mock above the terminal footer: "Session 94 % used, Resets in 33m, 5% in deficit · May run out before reset"; "Weekly 26 % used, Resets in 4d 6h, 13% in reserve · Lasts until reset"; footer line "Claude · 5h 94% (+5%) · wk 26%".

## 5. Features: Also in the box

Also in the box

### Review and ship

- **See what changed:** Browse the changes and the history, and compare versions side by side.
- **Pull requests and checks:** Open, review and merge them, and keep an eye on their checks.

### Keep up with your agents

- **Know when an agent needs you:** Claude Code and Codex show what they are doing on every tab, and let you know when one is waiting.
- **Notifications you can act on:** Unread counts on the tab, the project, the Dock and the menu bar.

### Run the project

- **One key to run your project:** Start your dev server in its own tab, and see how it ended.
- **New workrooms set themselves up:** Your install steps run on their own, each with its own log.

## 6. Final CTA

Make room for the next task.

Free and open source. Version 3.2.0 is the latest release, for Macs with Apple silicon on macOS 15 or later.

Open the download and drag Workroom into your Applications folder. It opens without any security warnings and keeps itself up to date. On a different computer? The workroom command-line tool works on Mac and Linux. ("workroom command-line tool" links to /docs/get-started/install)

- **CTA:** "Download for Mac" → /download
- **CTA:** "Read the docs" → /docs

## Footer

Workroom (logo, home), Docs, Changelog, GitHub, MIT licence, developed { with: style ; } (links to https://developwithstyle.com)
