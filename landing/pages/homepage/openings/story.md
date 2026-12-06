# Opening: homepage, story-led

## 2. Hero
<!-- Layout: split -->

**Headline:** "Five things on the go. None of them on fire."
**Subhead:** "Workroom is a terminal for running Claude Code and Codex on several tasks at once, without losing track of any of them."
**Checklist:**
- ✓ Every task gets its own worktree, set up by your own script
- ✓ Each tab shows which agent is working and which is waiting on you
- ✓ Terminals keep running after you quit, on your Mac or a remote machine

**CTA Primary:** `Download for Mac` → /download
**Next to the button:** "Free and open source. No account. Apple silicon, macOS 15 or later."
**CTA Secondary:** `Read the docs` → /docs

> **Visual:** Claude in one workroom, dev server in another, PR passing (file: screenshots/busy-desk-poster.png)

---

## 4. Problem
<!-- Layout: cards -->

**Headline:** "Four agents, a row of tabs called zsh, and one of them has been waiting on you for forty minutes."

### Waiting on you, in a tab you can't see
Every session asks for permission in its own terminal. You switch windows mid-thought to approve a `git status`, and miss the one asking in a background tab.

> **Visual:** A background tab with an unanswered permission prompt
<!-- TODO: needs screen: a row of identical zsh tabs, one with a permission prompt nobody has answered -->

### One checkout for everything
Two agents change the same function in opposite ways, and you find out in review. A quick fix on main means stash, checkout, and an agent that no longer knows which branch it's on.

> **Visual:** Terminal showing `git stash` mid-task
<!-- TODO: needs screen: a terminal mid-task running `git stash` and `git checkout main` -->

### A worktree is only half a setup
The code is there. The `.env` isn't, `node_modules` isn't, and the first run ends in `DATABASE_URL is not defined`.

> **Visual:** Fresh worktree, first run fails: `DATABASE_URL is not defined`
<!-- TODO: needs screen: a fresh worktree's first run failing with `DATABASE_URL is not defined` -->

<!-- Left out on purpose: a card for the closed lid (11 of 82 in icp.md). Solution-aware visitors get a short Problem, and proof.md claim 5 shows only the relaunch. -->

---
