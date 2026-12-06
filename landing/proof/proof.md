# Proof library: Workroom

Based on: GitHub (joelmoss/workroom: releases, licence, commits), the download-stats branch, stills from the homepage demo video (site/assets/images/workroom-demo.mp4) and its poster, the docs (site/docs/pages), the founder's answer; read 2026-12-04. No users, survey, testimonials or analytics yet. Quotes in research/ are from users of competitors and are never testimonials for Workroom.

## Claims

| # | Claim | Proof | Status |
|---|---|---|---|
| 1 | Terminal first, a worktree for every task, with diffs and PRs, on your Mac or a remote machine | screenshots busy-desk-poster, side-by-side-diff, setup-steps-remote-create, claude-on-remote-exedev; demo video | found |
| 2 | MIT open source, self-funded, no account, so it can't be taken away | MIT LICENSE and public repo; founder (self-funded); no sign-in in the app | found |
| 3 | You see which agent needs you | screenshot agent-waiting-hand; demo video (alert, ⇧⌘M) | found |
| 4 | Every new workroom sets itself up: installs, .env and other gitignored files | screenshot setup-steps-remote-create (Copy local files, Run setup script); docs "Prepare a project" | found |
| 5 | Terminals keep running when you quit, close the lid or change Wi-Fi; agents resume after a restart | screenshot restored-after-relaunch; demo video; docs "Terminals and tabs", "Reconnecting" | weak: the relaunch is shown, but closing the lid or changing Wi-Fi is not |
| 6 | Objection "terminals and worktrees are enough" / "I won't leave tmux" | built on libghostty; tmux runs inside it; docs "Coming from tmux or git worktree" | found |
| 7 | Objection "is this project dead, or buggy?" | numbers 1–2 | found (toned down) |
| 8 | Free, no account, notarised, keeps itself up to date | product.md; live page | found |

Toned down: "stable and reliable" → "actively shipped: 1,000+ commits in the last 30 days, 3 releases in November" (no user proof of stability yet)
Toned down: claim 5 → show the relaunch only; describe lid and Wi-Fi as features from the docs, not as something shown
Cut: download count and GitHub stars (too small next to competitors; would hurt more than help)

## Testimonials

None yet. Workroom has no known users.

## Numbers

| Number | What it counts | Source | Date |
|---|---|---|---|
| 1,000+ | commits to master in the last 30 days (1,042 since 2026-11-04) | git log | 2026-12-04 |
| 3 | stable releases in November 2026 (v3.0.0 11-11, v3.1.0 11-19, v3.2.0 11-28); 9 since 2026-02-09, plus daily Nightly builds | GitHub releases | 2026-12-04 |

Not for the page: ~245 Mac DMG downloads all time (download-stats); 12 GitHub stars (2026-12-04).

## Founder story

- **Why I built it:** "I built Workroom because I was running several Claude Code agents at once and kept losing track of them and fighting worktrees by hand." (founder)
- **My own result:** not given
- **Background:** not given

## Numbers about the problem

- No credible public study found. The research has one practitioner figure, from a tool author: "Average wait time before I noticed: 34 minutes" with 4–5 Claude Code sessions (dev.to, 2026-02-05). Use only as a quote about the problem, never as a statistic.

## Risk reversal

Free and open source (MIT): no account, no payment, no card. Notarised, so it opens without security warnings, and it keeps itself up to date.

## Logos

None. No known users; don't show any.

## Screenshots

| File | What it shows | Claim |
|---|---|---|
| screenshots/busy-desk-poster.png | Claude in one workroom, dev server and tests in another, workroom tabs, inspector with changes, history, PR with CI passing and Merge | 1, 3 |
| screenshots/setup-steps-remote-create.png | Creating a workroom on exe.dev: 10 steps ticking, incl. Copy local files and Run setup script | 1, 4 |
| screenshots/claude-on-remote-exedev.png | Claude Code running in the remote workroom | 1 |
| screenshots/agent-waiting-hand.png | Claude waiting for an edit approval; the hand on the workroom and terminal tabs | 3 |
| screenshots/side-by-side-diff.png | Side-by-side diff of the agent's change | 1 |
| screenshots/restored-after-relaunch.png | After a relaunch: the Claude conversation back, dev server restarting with one key | 5 |

All are stills from the homepage demo video (demo repo acme-app, demo data), so they're already public. Every still shows a "codaset" tab, and setup-steps-remote-create.png also shows the codaset and emoji projects in the sidebar; these projects are not private. agent-waiting-hand.png shows a stray "No repository" warning in the inspector.

## Missing

- Testimonials: none. Add a one-time, skippable in-app prompt at a real moment (e.g. the third workroom created) asking "What were you doing before?", "What changed?" and "Can we quote you?"; save praise that arrives by email or DM and ask before using it.
- A remote workroom split beside a local one (claim 1): the video only cuts between them. Record with the demo setup in docs/archive/v3-screencast.md.
- Closing the lid or changing Wi-Fi and reconnecting (claim 5): not shown anywhere.
- Founder: your own result since using it, and checkable background facts.
- A plain statement of what the app sends (Sentry crash reports, Sparkle update checks) for the trust line (claim 2).
