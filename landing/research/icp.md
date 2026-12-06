# Ideal Customer Profile: Workroom

Based on: 82 public quotes (Hacker News, GitHub issues, dev.to, one blog; 2025-07 to 2026-11). 36 of them come from users of competing tools (Conductor, Vibe Kanban, Claude Squad, Crystal, cmux, Sculptor; reactions to Rex). About 16 come from people who built their own tool. No Workroom users, survey or analytics yet; Reddit, X and Product Hunt were not reachable. Counts are quotes, and one quote can have several tags.

## Primary ICP

| | |
|---|---|
| **Who** | A developer on a Mac who runs several Claude Code or Codex sessions at once, every day, across one or more repos. |
| **Situation** | Four to ten or more agents, each on its own task, in terminals or tmux, often with worktrees set up by hand or by their own scripts. Some run agents on a home server, a VM or a cloud box. (public quotes) |
| **Main pains** | They don't know which agent needs them, so agents sit waiting (17 of 82). A worktree has the code but not the environment: `.env`, `node_modules`, ports, Docker (13 of 82). Sessions and agents die when the laptop closes (11 of 82). |
| **Trigger moments** | Agents collide in one checkout; they find an agent stopped minutes in, waiting for approval; they have to drop an agent's work to fix main; the laptop closes and the agent dies. (public quotes) |
| **How they decide** | Fast and alone: they try a tool the same day, often after a mention on HN or a podcast, and keep it only if it's polished and doesn't fight their habits. Status at a glance and remote sessions are the most named reasons to switch. (public quotes) |

## Segments

### Parallel-agent power users

- **Who:** developers running 4–10+ agent sessions daily; most of the quotes.
- **Trigger:** they lose track: "which sessions were waiting for me, and which changes I still needed to review".
- **Main pain:** agents waiting unnoticed, and the overwhelm of holding it all in their head.
- **Where they come from:** HN threads, dev.to write-ups, podcasts (public quotes); conversion unknown.

### Terminal veterans

- **Who:** long-time tmux, zellij or Ghostty users who now run agents in their multiplexer.
- **Trigger:** tmux can't show which agent is working or waiting, or put remote sessions in one view.
- **Main pain:** their setup works, but it's blind to agents; switching costs muscle memory.
- **Where they come from:** HN terminal threads (Rex, cmux, Herdr announcements).

### Worktree DIYers

- **Who:** developers who already use worktrees, with their own scripts for `.env`, installs, ports and Docker.
- **Trigger:** the scripts break, or setup and cleanup take more time than the task.
- **Main pain:** "worktrees isolate code, not the environment".
- **Where they come from:** HN Ask threads, dev.to "how I run N agents" posts.

### Remote and own-machine runners

- **Who:** developers who run agents on a home server, a VM or a cloud machine.
- **Trigger:** the laptop closed and the session died, or the job needs more RAM than the laptop has.
- **Main pain:** keeping agents running away from the laptop while still seeing them in one place; not wanting a vendor's cloud.
- **Where they come from:** HN threads; Conductor users who left over this.

## SPICED

### Situation

- They run several Claude Code or Codex sessions at once, often 4–10+, and some "100+ per project" (public quotes).
- They work across several repos and worktrees, in terminals, tmux or zellij (public quotes).
- Some run agents in VMs or on home machines over Tailscale or SSH (public quotes).

### Pain

- Agents wait unnoticed: "Every session was asking me for permission in its own terminal. I'd miss requests buried in a background tab."
- The environment doesn't follow the worktree: "`DATABASE_URL is not defined`. `EADDRINUSE :4001`."
- Sessions die: "your SSH session is dead, your terminal is empty, and Claude Code never finished".
- Worktrees by hand: "an awesome productivity multiplier, but with a terrible UX".
- Overwhelm: "I feel way more overwhelmed than I've ever been."

### Impact

- "this turned 'one feature at a time' into 'three parallel features all day'" (developer, dev.to).
- "They basically took 90% of the friction out of working with and using worktrees." (Conductor user)
- The cost of not having it: "34 minutes" average before noticing a stalled agent, "over 2 hours of dead time" a day (tool author, dev.to).

### Critical Event

- A second agent in the same checkout: "I tried it on a single checkout of the repo. Bad idea."
- An agent stopped and waited: "coming back forty minutes later to find the agent stopped three minutes in".
- Fixing main mid-task: "stash, checkout, find that Claude's session was now confused".
- The laptop closed or the network dropped, and the session died.
- Wanting more from the plan: "I was stuck at 16% on a $200 / month."

### Decision

- **How they decide:** they hear about a tool on HN, from a podcast or from a colleague, try it straight away, and keep or drop it within days or weeks. They decide alone. (public quotes)
- **What they decide on:**
  1. Status at a glance and alerts when an agent needs them.
  2. Remote sessions and their own machines in the same view.
  3. Polish and reliability: no bugs, no lag.
  4. Works with the repo they already have, without fighting their terminal habits.
  5. Open source and local-first; the price matters to some.

## Objections

| Objection | What answers it |
|---|---|
| "it doesn't provide anything that some terminal windows and git worktrees can't offer" | Agent status and alerts on every tab, terminals that survive quitting and sleep, and setup scripts that build each worktree's environment: what terminals and scripts don't do together. |
| "I find it hard to get myself away from my core tmux setup" | It's a real terminal (libghostty) with configurable shortcuts; tmux can still run inside it. Docs: "Coming from tmux or git worktree". |
| "Orca has a lot of UI bugs" / "Is this project dead?" | Native Mac app, a steady release history (v3.2.0), open source under MIT. No user proof of reliability yet. |
| "it requests Github permissions and clones the repo from Github" | Workroom adds the repo you already have; no GitHub account is needed. Only the pull request features use the GitHub CLI (`gh`). (confirmed by the student) |
| "Port 3000/5432/8080 still gets fought over" | **Not answered today**: Workroom doesn't isolate local ports. Container and SSH workrooms get forwarded ports. Don't claim it. |
| "Running full containerized applications … sounds very heavy for a dev laptop" | Local workrooms are plain worktrees; containers and remote machines are optional. |

## Fit signals

| Good fit | Poor fit |
|---|---|
| Runs 3+ coding agents at once | Runs one agent at a time and watches it |
| Lives in the terminal | Wants an editor-first IDE (Workroom has no code editor) |
| Uses git, often worktrees already | Not on git |
| On a Mac with Apple silicon, macOS 15+ | On Windows, or on Linux without a Mac |
| Runs agents on remote or own machines too | Needs a team dashboard or a hosted service |

## In their words

These are the words of developers in public, and of users of competing tools. No Workroom user quotes yet: add an in-app survey to get them.

### Pain

> "I kept forgetting which agent was working on which branch/worktree, which sessions were waiting for me, and which changes I still needed to review" (tool author, HN)

> "worktrees isolate code, not the environment" (HN Ask)

> "I'd miss requests buried in a background tab. I'd switch windows mid-thought just to approve a `git status`." (tool author, dev.to)

> "you open the lid, and your SSH session is dead, your terminal is empty, and Claude Code never finished" (developer, dev.to)

> "I feel way more overwhelmed than I've ever been." (backend infra dev, HN)

### Trigger moments

> "I tried it on a single checkout of the repo. Bad idea." (developer, dev.to)

> "coming back forty minutes later to find the agent stopped three minutes in, waiting for permission to run a command" (notification tool vendor, dev.to)

> "stash, checkout, find that Claude's session was now confused about what branch it was on, lose context, swear quietly" (developer, dev.to)

### What changed

> "this turned 'one feature at a time' into 'three parallel features all day'" (developer, dev.to)

> "They basically took 90% of the friction out of working with and using worktrees." (Conductor user, HN)

### Why they chose a tool (competitor users)

> "visual indication which agent is working and which is waiting for an input. Two: native support for remote herdr sessions - in the same view." (long-time tmux user, HN)

> "it pings me when an agent is done or needs my attention" (Herdr user, HN)

> "a beautiful clean UI, great UX and just an overall smooth experience" (Conductor user, HN)

> "local client server architecture, and open sourcedness" (Paseo user, HN)

## Sources

- landing/research/data/public-quotes.md
- landing/research/findings.md
