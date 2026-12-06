# Research findings

## Based on

- `data/public-quotes.md`: 82 verbatim public quotes, dated 2025-07 to 2026-11. 23 are from Hacker News threads about parallel agents, worktrees and terminals; 36 are from users of competing tools (Hacker News launch threads and GitHub issues for Conductor, Vibe Kanban, Claude Squad, Crystal, cmux and Sculptor, plus reactions to Rex's announcement); 23 are from dev.to posts, GitHub issues and one personal blog.
- About 16 of the 82 come from people who built a tool for this problem ("tool author", "also promotes own tool"). They describe real situations, but they have a reason to make the pain sound big.
- Not reached: Reddit, X, Product Hunt and Medium all blocked automated reads.
- No Workroom users yet, so there are no survey answers and no product analytics.

## Numbers

No survey or analytics yet. The counts below are counts of quotes, and one quote can have more than one tag.

## Themes

| Theme | SPICED | Count | Strongest quote |
|---|---|---|---|
| Not knowing which agent needs you; agents sit waiting unnoticed | Pain | 17 of 82 | "Average wait time before I noticed: 34 minutes. Over a typical 8-hour day with 4-5 Claude Code sessions, that's over 2 hours of dead time. Not Claude's time - mine." (tool author, dev.to) |
| A worktree has code but not the environment: `.env`, `node_modules`, ports, Docker, databases | Pain | 13 of 82 | "worktrees isolate code, not the environment. Port 3000/5432/8080 still gets fought over." (HN Ask) |
| Sessions and agents die when the laptop closes or the network drops; people want their agents on their own or remote machines | Pain, Decision | 11 of 82 | "my agents don't stop working every time I close my laptop" (HN commenter, 10+ parallel workspaces) |
| Worktrees by hand: terrible UX, manual setup, stale worktrees to clean up | Pain | 9 of 82 | "an awesome productivity multiplier, but with a terrible UX" (tool author, HN) |
| Switching cost: tmux muscle memory, "terminals and worktrees are enough" | Objection | 7 of 82 | "it doesn't provide anything that some terminal windows and git worktrees can't offer. Am I missing something?" (Vibe Kanban user, HN) |
| Agents stomp on each other in one checkout | Critical Event, Pain | 6 of 82 | "I tried it on a single checkout of the repo. Bad idea." (developer, dev.to) |
| Bugs, slowness, a project that might die | Objection | 6 of 82 | "Orca has a lot of UI bugs, buttons that don't work, menus that don't disappear" (HN commenter, back to Herdr) |
| Agent usage limits: work lost mid-task, plan underused | Pain | 4 of 82 | "All four were terminated mid-execution by the monthly spend limit." (GitHub bug report) |
| The laptop can't run that many copies | Pain | 4 of 82 | "I already find my macbook slowing down after 4 concurrent runs, mainly rustc." (HN commenter) |
| Overwhelm from running many at once | Pain | 3 of 82 | "claude is making me way more productive, for sure, but at the same time I feel way more overwhelmed than I've ever been." (backend infra dev, HN) |

### Critical events (what made them look)

- They started a second or third agent in the same checkout, and the agents collided ("Bad idea").
- They had to stop an agent's work to fix something on main: "stash, checkout, find that Claude's session was now confused about what branch it was on, lose context, swear quietly."
- They came back to an agent that had stopped minutes in, waiting for approval.
- They closed the laptop, and the SSH session and the agent died.
- They wanted more out of their plan: "I was stuck at 16% on a $200 / month."

### Decision drivers (why they picked a tool)

- Status at a glance and a ping when an agent needs them. This is the most named reason, and it's why tmux users moved to Herdr: "visual indication which agent is working and which is waiting for an input."
- Remote sessions in the same view, and agents on their own machines, not the vendor's cloud.
- Open source, local, client and server: "I switched to Paseo long ago because of its … local client server architecture, and open sourcedness."
- Polish: "a beautiful clean UI, great UX … I was like 'oh I guess I'm done looking for a harness'."
- Work with the repo they already have checked out, rather than a fresh clone that needs every install again.

## Segments we see

- **Parallel-agent power users** (most quotes): they run 4 to 10+ Claude Code or Codex sessions across repos every day. Trigger: they lose track and agents wait for them. They value status, alerts and quick answers. This is the core of the market and matches the brief.
- **Terminal veterans** (tmux, zellij, Ghostty): they have years of muscle memory and are slow to switch. They move only for something tmux can't do: agent status, remote sessions in one view, persistence. Herdr wins them today.
- **Worktree DIYers**: they already run worktrees with their own scripts for `.env`, ports and Docker. Their objection is "I don't need a tool". What would move them is automatic setup and cleanup.
- **Remote and own-machine runners**: they want agents to keep going when the laptop closes, on a home server, a VM or a cloud box, because of sleep, compute or RAM. Conductor users left over exactly this.

## Surprises and gaps

- **Herdr shows up more than any other tool** (in 7+ quotes) as the tool people switched to, from tmux, VS Code, Conductor and Orca. It isn't in `product.md`. Rex had no user quotes, only reactions to its announcement. This matters for step 3.
- **Conductor joined Meta (2026-11-04)**, and its users are talking about leaving. They name open source, local-first and "my own machines" as reasons. Workroom is all three.
- **Gap: ports are a top concrete pain** (two worktrees, one port), and Workroom does not isolate ports locally today (confirmed by the student, 2026-12-04). Its setup scripts and the copying of gitignored files cover `.env` and installs; container and SSH workrooms get forwarded ports. The page must not claim that local workrooms avoid port clashes.
- Nobody asked for themes or splits. The current homepage spends a big section on themes.
- No Workroom users, Reddit or X in the data. This is a first ICP, to update with in-app survey answers later.
