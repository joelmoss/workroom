# Opening: homepage, product-led

## 2. Hero
<!-- Layout: centered -->

**Headline:** "The terminal that gives every task its own worktree."
**Subhead:** "Workroom is a Mac terminal for running several Claude Code and Codex agents at once. Each task gets its own workroom, with its own branch and checkout, on your Mac or a remote machine. Every tab shows which agent is waiting on you, and every terminal is still running when you come back."
**Checklist:**
- ✓ Uses the repo you already have
- ✓ Built on libghostty, and tmux still runs inside it
- ✓ Diffs, commits and pull requests in the same window

**CTA Primary:** `Download for Mac` → /download
**Next to the button:** "Open source (MIT). No account. Notarised, and keeps itself up to date."
**CTA Secondary:** `Read the docs` → /docs

> **Visual:** Claude, a dev server and tests in separate workrooms (file: screenshots/busy-desk-poster.png)

---

## 6. How it works
<!-- Layout: timeline -->

**Headline:** "From a new task to a merged pull request, without leaving the window."

### Step 1: Start a workroom for the task
One step makes a new worktree on a new branch. Your setup script copies `.env` and other gitignored files and installs dependencies, so the workroom is ready to run. It can be on your Mac, or on a boxd or exe.dev machine, a Railway sandbox, your own server over SSH, or a container built from `devcontainer.json`.
> **Visual:** A remote workroom being created, steps ticking off (file: screenshots/setup-steps-remote-create.png)

### Step 2: Put an agent on it
Run Claude Code or Codex in the workroom's terminal, the same as you would anywhere else. Start the next task in another workroom while it works, and put the two side by side.
> **Visual:** Claude Code at work in a remote workroom (file: screenshots/claude-on-remote-exedev.png)

### Step 3: See which one is waiting on you
When an agent stops for an approval, a hand appears on its workroom and its tab. The bell, the menu bar, the Dock and a desktop banner tell you too, even when you're busy in another workroom.
> **Visual:** Claude waiting for approval, a hand on its tab (file: screenshots/agent-waiting-hand.png)

### Step 4: Quit, and pick up where you left off
Terminals keep running when you switch workrooms or quit the app. Reopen it and every terminal is as you left it. After a restart, the Claude Code conversation comes back, and one key starts the dev server again.
> **Visual:** The app reopened, Claude's conversation back in place (file: screenshots/restored-after-relaunch.png)

### Step 5: Review the diff and merge
Read the agent's change as a side-by-side diff. Commit, push, open the pull request, watch its CI checks and merge it from the same window. Then delete the workroom, and its teardown script cleans up.
> **Visual:** Side-by-side diff of the agent's change (file: screenshots/side-by-side-diff.png)

---
