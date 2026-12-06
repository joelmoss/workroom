# Prototype: homepage

Based on: brief.md, product.md, features.md, story.md, research/icp.md, proof/proof.md, competitors.md, openings/product.md. No seo-brief.md: the SEO step was skipped (social and content traffic), so the page has no primary keyword. No testimonials or logos yet.

- **Title tag:** Workroom: the terminal with a worktree for every task
- **Meta description:** A Mac terminal for running several Claude Code and Codex agents at once. Every task gets its own worktree and terminals that keep running. Free and MIT.
- **URL:** /

## Page strategy

- **For:** all users: developers on Macs who run coding agents and several tasks at once
- **Want:** several features moving at once, all day, without losing the thread of any of them
- **Main action:** Download the Mac app, button "Download for Mac" → /download; secondary link "Read the docs" → /docs
- **Visitors know:** solution-aware
- **Primary keyword:** none
- **Lead:** product-led

## Page plan

- **Chapters:** 01 Workrooms, Projects, Setup and teardown scripts, Run command → screenshots/setup-steps-remote-create.png; 02 Agent status and alerts, Agent usage meters, Failed-command diagnosis → screenshots/agent-waiting-hand.png; 03 Persistent terminals, Survives sleep and network changes, Programs resume after a restart, Remote workrooms, Port forwarding → screenshots/restored-after-relaunch.png; 04 Splits and windows, Quick Terminal, Themes → TODO (no splits screen yet); 05 Changes, history and diffs, Commit, push and pull requests, Files → screenshots/side-by-side-diff.png
- **Promises:** free with no account (product.md: Offer); your repo as it is (proof.md: claim 2; icp.md: Objections); tmux still works (proof.md: claim 6); MIT and self-funded (proof.md: claim 2); notarised and keeps itself up to date (product.md: Offer; proof.md: claim 8)
- **Left out:** Showcase: no customer output yet. Numbers: only 2 dated numbers in proof.md. Testimonials: no user quotes yet.
- **Added:** 17. Supported agents, after Features; 18. Open source, after Numbers (which is left out, so it follows Supported agents)

---

## 1. Nav

**Body:** 'Workroom' · 'How it works' · 'Pricing' · 'FAQ' · 'Docs' · 'GitHub'

**CTA Primary:** `Download for Mac` → /download

---

## 2. Hero
<!-- Layout: centered -->

**Headline:** "The terminal that gives every task its own worktree."
**Subhead:** "Workroom is a Mac terminal for developers who run several Claude Code and Codex agents at once. Each agent works in its own workroom, with its own branch and checkout, on your Mac or a remote machine. The tabs show you which agent is waiting on you, and every terminal is still running when you come back."
**Checklist:**
- ✓ Uses the repo you already have
- ✓ Built on libghostty, and tmux still runs inside it
- ✓ Diffs, commits and pull requests in the same window

**CTA Primary:** `Download for Mac` → /download
**Next to the button:** "Free and open source. No account. For Macs with Apple silicon, on macOS 15 or later."
**CTA Secondary:** `Read the docs` → /docs

> **Visual:** Claude, a dev server and tests in separate workrooms (file: screenshots/busy-desk-poster.png)

---

## 3. Trust line
<!-- Layout: strip -->

**Body:** "1,000+ commits in the last 30 days · 3 releases in November 2026"

---

## 6. How it works
<!-- Layout: cards -->

**Headline:** "Start a task and merge its pull request without leaving the window."

### Step 1: Start a workroom for the task
You get a new worktree on a new branch in one step. Your setup script installs dependencies and copies `.env` and other gitignored files, so the workroom is ready to run. Put it on your Mac, a boxd or exe.dev machine, a Railway sandbox, your own server over SSH, or a container built from `devcontainer.json`.
> **Visual:** A remote workroom being created, steps ticking off (file: screenshots/setup-steps-remote-create.png)

### Step 2: Put an agent on it
Run Claude Code or Codex in the workroom's terminal, as you would anywhere else. Start the next task in another workroom while it works, and put the two side by side.
> **Visual:** Claude Code at work in a remote workroom (file: screenshots/claude-on-remote-exedev.png)

### Step 3: See which one is waiting on you
When an agent stops for an approval, a hand appears on its workroom and its tab. The menu bar, the Dock and a desktop banner tell you too, while you're busy in another workroom.
> **Visual:** Claude waiting for approval, a hand on its tab (file: screenshots/agent-waiting-hand.png)

### Step 4: Quit, and pick up where you left off
Terminals keep running when you switch workrooms or quit the app. Reopen it and every terminal is as you left it. After a restart, the Claude Code conversation comes back, and one key starts the dev server again.
> **Visual:** The app reopened, Claude's conversation back in place (file: screenshots/restored-after-relaunch.png)

### Step 5: Review the diff and merge
Read the agent's change as a side-by-side diff. Commit, push, open the pull request, watch its CI checks and merge it from the same window. Then delete the workroom, and its teardown script cleans up.
> **Visual:** Side-by-side diff of the agent's change (file: screenshots/side-by-side-diff.png)

---

## 7. Promise strip
<!-- Layout: cards -->

### Free, with no account
You don't sign up or enter a card, and there's no paid tier.

### Your repo, as it is
Add the checkout you already have. Only the pull request features use `gh`.

### tmux still works
It's a real terminal, built on libghostty, and tmux runs inside it.

### MIT and self-funded
No investors, and the source is on GitHub.

### Notarised, and updates itself
macOS opens it without a security warning, and it keeps itself up to date.

---

## 8. Features
<!-- Layout: chapters -->

### 01 · Start the next task without stashing anything
**Feature:** Workrooms
**Subhead:** "Each workroom is a git worktree on its own branch, so two agents never share a checkout. Your setup script makes every new one ready to run, and copies the gitignored files a worktree usually arrives without."
**Points:**
- Projects: add any Git repository you have, or clone one
- Setup and teardown scripts, each step with its own log
- Run command: one key starts your dev server in its own tab, and shows how it ended

> **Visual:** A new workroom's setup steps ticking off (file: screenshots/setup-steps-remote-create.png)

### 02 · The agent that's been waiting on you, found in a second
**Feature:** Agent status and alerts
**Subhead:** "Claude Code and Codex show working, waiting or finished on every tab. When one stops for you, the menu bar, the Dock and a banner say so, so it doesn't sit in a tab called `zsh 2` for forty minutes."
**Points:**
- Agent usage meters: how much of your Claude Code or Codex allowance is left and when it resets, at the foot of the terminal. Several Claude accounts work too.
- Failed-command diagnosis: when a command fails, you get a plain explanation and a fix to insert. Nothing runs until you say so.

> **Visual:** A hand on the tab of the agent waiting for approval (file: screenshots/agent-waiting-hand.png)

### 03 · Close the lid. The work carries on.
**Feature:** Persistent terminals
**Subhead:** "Quit the app or switch workrooms, and every terminal keeps running. Workrooms on another machine keep going while your Mac sleeps, and reconnect by themselves when it wakes or the Wi-Fi changes."
**Points:**
- Remote workrooms on boxd, exe.dev, Railway, your own server over SSH, or a Docker or Apple container
- Programs resume after a restart: Claude Code conversations, and any program that reports how to start again
- Port forwarding: reach a container or SSH workroom's dev server on localhost

> **Visual:** Terminals and Claude's conversation back after a relaunch (file: screenshots/restored-after-relaunch.png)

### 04 · Two projects, six terminals, one window
**Feature:** Splits and windows
**Subhead:** "Put workrooms from different projects side by side, split their terminals right or down, or pop a pane out into its own window. Each workroom keeps its own splits."
**Points:**
- Quick Terminal: a shell one keystroke (⌥§) away from any app
- Themes: 854 of them, in light and dark pairs, and ⇧⌘K lets you try them live

> **Visual:** Two workrooms from different projects, side by side, split <!-- TODO: needs a screen of two workrooms from different projects side by side, each with split terminals -->

### 05 · Review it and merge it where it was written
**Feature:** Commit, push and pull requests
**Subhead:** "Read each agent's change as a side-by-side diff, then commit, push, open the pull request, follow its CI checks and merge, beside the terminal that made it."
**Points:**
- Changes, history and diffs for every workroom, in the inspector
- Files: browse the workroom with syntax highlighting, rendered Markdown and Mermaid; ⌘-click opens a file in your editor

> **Visual:** A side-by-side diff of the agent's change (file: screenshots/side-by-side-diff.png)

**CTA Primary:** `Download for Mac` → /download
**Next to the button:** "Free, no account. Apple silicon, macOS 15 or later."

---

## 17. Supported agents
<!-- Layout: promise strip · cards -->

**Headline:** "Knows Claude Code and Codex. Runs anything else."

### Claude Code
Its tab shows working, waiting or finished, and you get an alert when it needs you. Its usage sits at the foot of the terminal, and its conversation comes back after a restart.
> **Visual:** '$ claude', with the tab states 'Working', 'Waiting' and 'Finished'

### Codex
Its tab shows working, waiting or finished, and you get an alert when it needs you. Its usage sits at the foot of the terminal.
> **Visual:** '$ codex', with the tab states 'Working', 'Waiting' and 'Finished'

### Any other CLI agent
It's a terminal. If it runs in one, it runs here.
> **Visual:** an empty '$' prompt with a cursor

### Agents that drive the terminals
The `workroom` command lets an agent list, read, run commands in and prompt other terminals. One setting installs a skill that teaches Claude Code and Codex how.
> **Visual:** '$ workroom list', next to the Workroom mark

---

## 18. Open source
<!-- Layout: problem · prose -->

**Headline:** "Self-funded and MIT licensed, with three releases in November."
**Body:** "A developer built Workroom after running several Claude Code agents at once, losing track of them and fighting worktrees by hand. The source is on GitHub under the MIT licence. Nobody has invested in it, and you don't need an account. It had 1,000+ commits in the last 30 days. The app sends two things: crash reports to Sentry, and checks for updates. Crash reports can't be turned off yet."

**CTA Secondary:** `See the source on GitHub` → https://github.com/joelmoss/workroom
**Next to the link:** 'github.com/joelmoss/workroom' · 'MIT'

---

## 11. Comparison
<!-- Layout: table -->

**Headline:** "Five things on the go. None of them on fire."
**Subhead:** "Workroom, against one checkout, a row of tabs and your own scripts."

**Row:** A new task
**With Workroom:** A new workroom on its own branch, set up by your script
**Without:** Stash and switch, or a worktree by hand that arrives without `.env` or `node_modules`

**Row:** Two agents at once
**With Workroom:** Each in its own checkout
**Without:** Both in one checkout, editing the same files

**Row:** An agent needs you
**With Workroom:** A hand on its tab, and the menu bar and Dock tell you
**Without:** It waits in a background tab until you happen to look

**Row:** You quit, or close the lid
**With Workroom:** Every terminal keeps running; remote ones while your Mac sleeps
**Without:** The session and the agent's work stop with it

**Row:** Reviewing the work
**With Workroom:** Diff, pull request, CI checks and merge beside the terminal
**Without:** Another app in another window, and you lose your place

---

## 13. Pricing
<!-- Layout: single-card -->

**Headline:** "Free. All of it."

### Workroom
**Price:** Free
- The Mac app, and the `workroom` command-line tool for Mac and Linux
- Every feature on this page: no paid tier, no account, no card
- Open source under the MIT licence
- Remote machines on boxd, exe.dev and Railway are billed by those providers

**CTA Primary:** `Download for Mac` → /download
**Next to the button:** "Apple silicon, macOS 15 or later. Notarised, and keeps itself up to date."
**CTA Secondary:** `Read the docs` → /docs

---

## 14. FAQ
<!-- Layout: accordion -->

**Headline:** "Questions before you download."

### Does each workroom get its own ports?
No, not yet. Workroom doesn't isolate ports between local workrooms, so two dev servers that want the same port will clash. Give each workroom its own port, for example from your setup script. Container and SSH workrooms forward their ports to your Mac.

### Can I keep using tmux?
Yes. Workroom is a real terminal built on libghostty, and tmux runs inside it. The docs have a page for people coming from tmux or git worktree.

### Do I need a GitHub account?
No. Add the repository you already have. Only the pull request and CI features use the GitHub CLI (`gh`).

### What does the app send?
Crash reports to Sentry, and checks for updates. Nothing else. Crash reports can't be turned off yet.

### Which Macs does it run on?
Macs with Apple silicon, on macOS 15 or later.

### Is there a Linux or Windows version?
The app is Mac only. The `workroom` command-line tool runs on Mac and Linux; there is no Windows version.

### Who pays for remote machines?
The provider. Workroom is free; a boxd, exe.dev or Railway machine is billed by that provider, and your own server over SSH costs what it already costs you.

### Is there a code editor?
No. Files open read-only, with syntax highlighting, and ⌘-click opens a file in your own editor. Workroom is built around the terminal and the agents in it.

---

## 15. Final CTA
<!-- Layout: banner -->

**Headline:** "Give the next task its own workroom."

**CTA Primary:** `Download for Mac` → /download
**Next to the button:** "Free and open source. No account."

> **Visual:** Claude, a dev server and tests in separate workrooms (file: screenshots/busy-desk-poster.png)

---

## 16. Footer

**Body:** 'Workroom' · 'Docs' · 'Changelog' · 'GitHub' · 'MIT licence'
