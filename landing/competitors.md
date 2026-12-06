# Competitor brief: Workroom

Based on: the homepages, pricing, docs and GitHub repos of Herdr, Conductor, Rex, cmux and Orca, read 2026-12-04; about 75 user quotes from Hacker News and GitHub issues (2025-07 to 2026-12), plus the 82 public quotes from step 2. No G2 or Capterra listings; Product Hunt, Reddit and X were not reachable. Full notes: research/data/competitor-reviews.md.

## The alternatives

| Alternative | Type | What customers say about it |
|---|---|---|
| Herdr | Tool (terminal workspace) | Loved for agent status and remote sessions in one sidebar; feared for its VC funding. |
| Orca | Tool (agent IDE) | Does everything; "cluttered", "buggy", "a total slopshow with way too many features". |
| Conductor | Tool (agent app, Meta) | The cleanest worktree UX; closed, pricey, and it nearly shut down. |
| Rex | Tool (terminal) | Polished, multi-device, from the Ghostty team; closed source, "a prettier version of Ghostty" locally. |
| cmux | Tool (terminal) | Good notifications; RAM, performance and bugs; pushes paid cloud VMs. |
| Doing it themselves | tmux or zellij, git worktrees by hand, their own scripts for .env, installs, ports, Docker | "it doesn't provide anything that some terminal windows and git worktrees can't offer" |
| Doing nothing | One agent at a time, or several in one checkout | "I tried it on a single checkout of the repo. Bad idea." |

## Herdr

Based on: herdr.dev, herdr.dev/tui, GitHub (herdrdev), 4 HN threads, read 2026-12-04; 20 quotes.

- **Promise:** "No two Herdrs look alike." / "Herdr is an app for running coding agents that you shape by asking." Aimed at developers who already run several agents. Main claim: difference (you change the app by asking your agent) plus category. TUI page: "Run them anywhere. Leave them running."
- **Offer:** free; app, herdr-core and TUI are open source (Apache 2.0). No paid plan shown. Mac (Apple silicon), Linux, Windows, iPhone, iPad, Android. Catches: VC-backed (joined Y Combinator, 2026-08); auto-update can't be turned off; a reboot stops agents.
- **Proof:** "49,770 github stars", "2,163,682 installs to date" (TUI page); community counts on the app page ("576 mods"). No logos or testimonials.
- **Customers love:** which agent is working or waiting, at a glance (4 quotes); remote machines in the same view (3).
- **Customers hate:** VC funding and what comes next (4); calls home and auto-update (2); agents not resumed after a reboot (1).
- **Why they switch away:** back to tmux for muscle memory and shortcuts (3); bugs (1).
- **Their real strength:** agent status across many agents and machines, in one sidebar, from a terminal people already trust over tmux.

> "I switched to herdr this year after a decade of using tmux, and I haven't looked back since." (long-time tmux user, HN, 2026-10-30)

> "the VC funding aspect scares me. I don't want to invest a bunch of time in a tool that's going to treat me as a product." (zellij user, HN, 2026-10-30)

## Orca

Based on: orca.dev, orca.dev/enterprise, GitHub (stablyai/orca), HN, read 2026-12-04; 17 quotes.

- **Promise:** "Ship 100x with the agent IDE" / "Run Claude Code, Codex, and any other coding agent in parallel, each in its own worktree." Aimed at developers running many agents. Main claim: outcome ("100x", unproven) over a category ("agent IDE").
- **Offer:** free and open source (MIT); no pricing page; Enterprise "Get in touch". Mac, Windows, Linux, iOS, Android. Bring your own agent subscriptions.
- **Proof:** "156.3k" GitHub stars in the nav; "Backed by" and "Used by engineers at" logo strips.
- **Customers love:** worktree and PR flow (3); remote machines and mobile (3).
- **Customers hate:** cluttered, too many features (3); UI bugs (2); a slow, weak editor (2); "Anything you do, even quick edits starts with a worktree" (1).
- **Why they switch away:** bugs and editor speed, back to Herdr (2).
- **Their real strength:** breadth: worktree per agent, review and PRs, remote hosts, mobile, a CLI for agents, all free and MIT.

> "Orca has a lot of UI bugs, buttons that don't work, menus that don't disappear, etc.." (developer back on Herdr, HN, 2026-11-04)

> "I found orca way to cluttered and overkill." (developer, HN, 2026-10-19)

## Conductor

Based on: conductor.build (home, announcement, changelog, docs, terms), HN, read 2026-12-04; 13 earlier quotes + 6 new.

- **Promise:** "Run a team of coding agents in the cloud." Aimed at developers and teams using agents. Main claim: category plus a difference (cloud).
- **Offer:** Pro, Teams and Enterprise plans exist; prices not shown; free plan or trial not shown. Mac and iOS only. Catches: closed source; needs GitHub authentication (`gh`) and agent keys; usage-based cloud pricing "in the future"; Meta-owned.
- **Proof:** "Trusted by 100k+ builders"; one testimonial; SOC 2 Type II; Meta.
- **Customers love:** "took 90% of the friction out of working with and using worktrees" (2); clean UI (2).
- **Customers hate:** the shutdown scare and closed source (4); "stale, pricey … moving toward enterprise" (1).
- **Why they switch away:** their own machines and mobile (3, to Orca, Herdr, T3 Code); open source (1, to Paseo).
- **Their real strength:** the smoothest worktree-per-task experience, with review and PRs, in a polished app.
- **Note:** Meta announced a wind-down on 2026-11-04 and reversed it on 2026-11-13 ("Conductor isn't shutting down. It's back").

> "Literally just went to go "all in" on conductor yesterday … And today we're doing a refund + moving the org to t3.codes instead." (org buyer, HN, 2026-11-04)

> "They basically took 90% of the friction out of working with and using worktrees." (user, HN, 2026-11-04)

## Rex

Based on: superlogical.com/rex, /rex/download, /rex/docs, /vision, the GA post (2026-12-03), HN, read 2026-12-04; 9 user quotes + 3 reactions.

- **Promise:** "Meet Rex." / "Rex is a new terminal built for seamless connectivity between devices, flexibility in your workflow, and speed." Aimed at developers across several machines. Main claim: category plus outcome ("Make any machine in the world feel like localhost").
- **Offer:** "Rex is free and always will be. You don't need an account. You can self-host it." Closed source (per HN; not stated on the site). Mac, iPhone, iPad; Windows in alpha; Linux client and Android "Coming soon". No telemetry.
- **Proof:** the team ("the team behind Ghostty"; HashiCorp, Heroku, Vercel) and named investors; "a daily driver for tens of thousands of people" (GA post).
- **Customers love:** sessions that follow you across devices, the iOS app (4); speed and polish (3).
- **Customers hate:** unclear what it is; "a prettier version of Ghostty" (1); closed source (2 reactions).
- **Why they switch away:** to Herdr, for open source and customising (2).
- **Their real strength:** polish and the Ghostty team's credibility; persistent sessions on any device.
- **Does not have:** worktrees, Git UI, diffs, PRs, file browser.

> "I run agents across 3 to 4 machines and just want a single dashboard to monitor them all." (closed-beta user, HN, 2026-12-03)

> "It's been life altering for me … it's nice to have a consistent view on all my desktops." (user of about 5 systems, HN, 2026-11-27)

## cmux

Based on: cmux.com, cmux.com/pricing, GitHub (manaflow-ai/cmux), HN, read 2026-12-04; 15 quotes.

- **Promise:** "The terminal built for multitasking, organization, and programmability." / "Free and open source native macOS terminal built on Ghostty." Aimed at terminal users running agents. Main claim: category plus a difference (free, open source, notification rings).
- **Offer:** Free ($0/mo); Plus $15/mo, Pro $50/mo, Max $200/mo (cloud VMs); Team $60/user/mo; Enterprise custom. GPL. macOS only.
- **Proof:** 25+ testimonials from well-known developers, led by the creator of Ghostty; 29k GitHub stars (repo only).
- **Customers love:** projects and terminals in one sidebar (3); notifications (2).
- **Customers hate:** RAM, performance and bugs (4); account and cloud upsell (1).
- **Why they switch away:** reliability, back to Ghostty (2); to Rex or Orca (2).
- **Their real strength:** a light native terminal with agent notifications and a sidebar of projects.
- **Does not have:** worktree management, diff or review UI; no tmux-style attach/detach.

> "I switched to https://github.com/manaflow-ai/cmux for a while, but had to switch back to Ghostty due to its unreliability, high memory and CPU usage and a bunch of bugs." (developer, HN, 2026-03-17)

> "I started using cmux a month ago and it had made my life a lot easier. Finally I have a pane with all my projects open all the time" (developer, HN, 2026-05-21)

## Doing it themselves

- **What they do:** tmux or zellij for sessions; git worktrees by hand or by script; scripts that copy .env and node_modules, set ports and Docker project names; alert popups set up in tmux. (public quotes)
- **What it costs:** "Having gone down the worktree rabbit hole for a month or so"; homemade tools ("about 15K lines of rust"); still port clashes ("EADDRINUSE :4001"); stale worktrees to clean up. (public quotes)
- **Why they stick with it:** muscle memory ("I will hold onto tmux forever"), their setup already works, and "it doesn't provide anything that some terminal windows and git worktrees can't offer". Tools that feel bloated or buggy send them back.

## Doing nothing

- **What it costs:** agents wait unnoticed ("34 minutes" average before noticing; "over 2 hours of dead time" a day, from a tool author); agents collide in one checkout; work redone ("$47 of token spend"); a plan underused ("16% on a $200 / month"). (public quotes)
- **Why they don't change:** "these tools are a dime-a-dozen now", "they all look basically identical"; the fear of picking a tool that dies or changes ("Is this project dead?").

## What everyone already claims

- Run several coding agents in parallel (Herdr, Orca, Conductor, cmux, Rex)
- See which agent needs you, with notifications (Herdr, Orca, Conductor, cmux, Rex)
- Free (Herdr, Orca, Rex, cmux's free tier)
- Keeps running when you close the app or the laptop (Herdr, Rex, Orca)
- Works with any agent: Claude Code, Codex and others (all five)

## Gaps

| Gap | Evidence | Does the product close it? |
|---|---|---|
| A tool they can trust to stay: open source, not VC-backed, not phoning home | Rex, Conductor, Herdr, cmux (4); about 10 quotes | Yes: MIT, self-funded with no VC, no account. Sends only Sentry crash reports and Sparkle update checks; crash reports can't be turned off today (confirmed by the student). Do not claim "no telemetry". |
| The middle between too heavy and too bare: a terminal first, with worktrees and review built in | Orca and cmux "cluttered", "bloated", "heavy"; Rex a "prettier Ghostty" without worktrees or Git (4); about 6 quotes | Yes: terminal-centred, a worktree per task, changes, history, diffs and PRs, local or remote; no editor (confirmed by the student) |
| Stable and fast | cmux, Orca, Herdr (3); about 8 quotes | Open: native Swift app, but no user proof yet. Not a claim. |
| Agents resumed after a reboot | Herdr only (1); thin | Workroom resumes Claude Code conversations and programs that report how to restart (OSC 7577). Rex also claims it. A supporting point, not a gap. |
| Local port isolation between worktrees | Not a competitor gap; a top pain in the ICP (13 of 82) | No (findings.md). Do not claim it. |

## The sentence

> Better than agent IDEs like Orca and Conductor because Workroom is a terminal first, with no editor or chat UI in the way, and better than terminals like Rex and Herdr because every task gets its own worktree, with diffs and PRs, on your Mac or a remote machine.

Sameness test: passed. No competitor's site claims both halves (Herdr's worktree dialog and Changes panel are in its app but not on its site). It gives something up: there's no editor.

Proof needed: a demo or screenshots of a terminal-first window with a workroom per task, its diff and PR in the inspector, and a remote workroom beside a local one; the release history, to show it isn't bare.

### Trust line

> Better than VC-backed and closed tools because Workroom is MIT open source, self-funded, and needs no account, so it can't be taken away.

Sameness test: test 1 passes on "self-funded" (Herdr is also open source with no account, but VC-backed); test 4 is weak, because every buyer wants this. Use it as a supporting line, not the headline. Do not say "no telemetry": it sends Sentry crash reports, which can't be turned off today, and Sparkle update checks.

Proof needed: the MIT licence and public repo; the release history; a plain statement of what the app sends.

## Sources

- https://herdr.dev, https://herdr.dev/tui, https://github.com/herdrdev/herdr (2026-12-04)
- https://orca.dev, https://orca.dev/enterprise, https://github.com/stablyai/orca (2026-12-04)
- https://conductor.build, /announcement, /changelog, /docs, /docs/cloud/faq (2026-12-04)
- https://www.superlogical.com/rex, /rex/download, /rex/docs, /vision, /updates/rex-available-to-everyone (2026-12-04)
- https://cmux.com, https://cmux.com/pricing, https://github.com/manaflow-ai/cmux (2026-12-04)
- Hacker News threads and items listed in research/data/competitor-reviews.md
- research/data/public-quotes.md, research/icp.md, research/findings.md
