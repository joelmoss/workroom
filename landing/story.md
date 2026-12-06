# Brand story: Workroom

Based on: product.md, features.md, pages/homepage/brief.md and current.md, research/icp.md, research/findings.md, research/data/ (82 public quotes, competitor notes), competitors.md, proof/proof.md. No Workroom user quotes yet: every quote below is from developers in public or from users of other tools, never a testimonial.

## One-liner

> Running several coding agents shouldn't mean babysitting a wall of identical tabs. Workroom puts every task in its own room, with terminals that keep running, so you can hand off the work, walk away, and come back to everything where you left it.

## Character

- **Wants:** several features moving at once, all day, without losing the thread of any of them (ICP: Impact, "this turned 'one feature at a time' into 'three parallel features all day'", developer, dev.to)
- **Motive:** getting more built; feeling calm and in control only justifies it (ICP: Decision, status at a glance is the top reason to switch; "claude is making me way more productive, for sure, but at the same time I feel way more overwhelmed than I've ever been", backend infra dev, HN)
- **Who they become:** the developer who directs several streams of work at once and isn't overwhelmed by them. A teammate: "they've got five things on the go, and none of them are on fire." (grows from "It feels like I have a team of engineers working on a problem" vs "I am working on 10 problems at once", Vibe Kanban user, GitHub; and "way more overwhelmed than I've ever been")
- **The win:**
  - Three features move at once, all day, each in its own lane; nothing steps on anything else. ("three parallel features all day"; "I tried it on a single checkout of the repo. Bad idea.")
  - An agent asks a question, and they answer in seconds, not forty minutes later. ("coming back forty minutes later to find the agent stopped three minutes in")
  - They close the lid and leave; when they come back, every thread is where they left it. ("my agents don't stop working every time I close my laptop")

## Problem

- **Villain:** a setup built for one task at a time: one checkout, a wall of identical tabs ("`zsh`, `zsh 2`, `zsh 3`"), worktrees rigged by hand. (Traced from the top pain: agents wait because nothing shows which one needs you; they collide because they share one checkout; worktrees fail because the environment doesn't come with them; sessions die because they're tied to the laptop. Quote: developer, dev.to, 2026-04-20.)
- **External:** agents sit waiting unnoticed, collide in one checkout, and stall in worktrees with no `.env` or a port already taken (ICP: Pain, 17 of 82 on waiting; 13 of 82 on the environment)
- **Internal:** overwhelmed: more output, but more to hold in their head than ever. "I feel way more overwhelmed than I've ever been." (backend infra dev, HN; one direct quote, see Gaps)
- **Philosophical:** running more agents shouldn't mean more babysitting. (agreed with the student)

## Guide

- **Empathy:** "Four agents, a wall of tabs called zsh, and one of them has been waiting on you for forty minutes."
- **Authority:**
  - Built by a developer who was running several Claude Code agents at once and kept losing track of them and fighting worktrees by hand (proof.md: founder story)
  - Actively shipped: 1,000+ commits in the last 30 days, 3 releases in November (proof.md: claim 7)
  - MIT open source, self-funded, no account (proof.md: claim 2)
  - Shown working: a workroom per task, its diff and PR, a remote workroom, an agent waiting on you (proof.md: claims 1, 3)

## Plan

1. Add the repo you already have. No account, no clone from GitHub.
2. Start a workroom for each task: its own worktree and branch, set up by your own setup script, on your Mac or a remote machine.
3. Run your agents. Workroom shows which one needs you, keeps every terminal running, and lets you review and merge each task when it's done.

(features.md: Projects, Workrooms, Setup and teardown scripts, Remote workrooms, Agent status and alerts, Persistent terminals, Commit, push and pull requests)

**Promises:**

| Objection | Promise | Source |
|---|---|---|
| "it doesn't provide anything that some terminal windows and git worktrees can't offer" | Every task gets its own worktree that sets itself up, its terminals keep running, and you see which agent needs you | proof.md: claims 1, 3, 4, 5 |
| "I find it hard to get myself away from my core tmux setup" | It's a real Ghostty-based terminal; tmux runs inside it | proof.md: claim 6 |
| "Is this project dead?" / "the VC funding aspect scares me" | MIT open source, self-funded, actively shipped | proof.md: claims 2, 7 |
| "it requests Github permissions and clones the repo from Github" | Uses the repo you already have; no account needed (the PR features use `gh`) | icp.md: Objections; proof.md: claim 2 |
| What if it doesn't work for me? | Free, no account, no card; notarised and keeps itself up to date | product.md: Offer |
| "Port 3000/5432/8080 still gets fought over" | none: Workroom doesn't isolate local ports (see Gaps) | findings.md |

## Calls to action

- **Direct:** "Download for Mac" → the download (page brief)
- **Transitional:** "Read the docs" → the docs (page brief, secondary link)

## Failure

- An agent waits on you for half an hour while you're busy in another tab ("Average wait time before I noticed: 34 minutes", tool author, dev.to; competitors.md: Doing nothing)
- Two agents "fix" the same function in opposite ways in one checkout, and you only find out in review (developer, dev.to)
- A new worktree eats the afternoon: no `.env`, `EADDRINUSE :4001`, a reinstall (competitors.md: Doing it themselves)
- You close the lid, and the session and the agent's work die with it (ICP: Pain, 11 of 82)
- You pay for a big plan and use a fraction of it ("I was stuck at 16% on a $200 / month", developer, dev.to)

## Success

- Three features in flight all day, each in its own lane, none stepping on another (ICP: Impact)
- An agent asks for approval and gets it within seconds, because you saw it the moment it stopped (ICP: Pain, waiting)
- You start the next task the moment you think of it, without stashing or tidying up first (ICP: Critical Event, "stash, checkout … swear quietly")
- You pop over to fix something on main, and every agent carries on undisturbed (same quote)
- You close the lid for lunch and come back to every thread where you left it (ICP: Pain, laptop)
- You review and merge each piece of work when it's ready, not all at once at the end of a week (ICP: Impact)
- The day ends with several things shipped instead of several half-finished (ICP: Impact)
- You feel in control of the work, not buried under it (ICP: Internal, inverted)

## Transformation

| | From | To |
|---|---|---|
| **Who they are** | The developer juggling tabs, always a step behind their own agents | The developer directing several streams of work, calmly |
| **Have** | One checkout and a wall of identical tabs | A clean lane for every task |
| **Feel** | Overwhelmed, never sure what's waiting on them | In control, sure nothing is stuck |
| **Average day** | Check every tab, answer late, untangle collisions, redo work | Start tasks as they come, answer in seconds, ship them one by one |
| **How others see them** | "always busy, always behind" | "five things on the go, and none of them are on fire" |

## Segments

| Segment | Trigger | Want | Problem they feel most |
|---|---|---|---|
| Parallel-agent power users | They lose track of which agent is waiting | Several features moving at once without losing the thread | Agents waiting unnoticed; overwhelm |
| Terminal veterans | tmux can't show which agent is working or waiting | Keep their terminal habits and see their agents | A setup that works but is blind to agents |
| Worktree DIYers | Their scripts break, or setup takes longer than the task | Worktrees that set themselves up | "worktrees isolate code, not the environment" |
| Remote and own-machine runners | The laptop closed and the session died | Agents that keep going away from the laptop, in one view | Sessions tied to the laptop |

## Messaging pillars

| Pillar | Feature | Serves | Proof | Answers |
|---|---|---|---|---|
| A clean lane for every task | Workrooms; Setup and teardown scripts | Collisions in one checkout; worktrees without their environment | proof.md: claims 1, 4 | "it doesn't provide anything that some terminal windows and git worktrees can't offer" |
| Know which one needs you | Agent status and alerts | Agents waiting unnoticed | proof.md: claim 3 | "I'd miss requests buried in a background tab" |
| Walk away; it keeps going | Persistent terminals; Remote workrooms; Programs resume after a restart | Sessions dying with the laptop | proof.md: claims 1, 5 (5 is weak: relaunch shown, lid and Wi-Fi not) | "my agents don't stop working every time I close my laptop" |
| Still your terminal, with review built in | Persistent terminals (libghostty); Changes, history and diffs; Commit, push and pull requests | Too heavy vs too bare | proof.md: claims 1, 6 | "I find it hard to get myself away from my core tmux setup" |

## Voice

- **Tone:** plain, calm, developer-to-developer
- **Words to use:** agents (ICP), worktree (ICP), "waiting on you" (public quotes), "lose track" / "keeping track" (public quotes), in parallel (ICP), close the lid (landing page, public quotes), `.env` and ports as concrete examples (public quotes), the names Claude Code and Codex (ICP)
- **Words to avoid:** "IDE", "agent IDE", "ADE", "development environment" (category words that need explaining, and Orca's and the current hero's framing); "100x", "supercharge", "game changer" (unprovable hype); "team of coding agents", "orchestrate" (competitors' phrasing); "magical", "seamless" (Rex's words); "run agents in parallel" as a headline on its own (everyone claims it); "no telemetry" (not true: Sentry crash reports)
- **Headline patterns:**
  1. [The win], not [the villain]: "Several features in flight. Not a wall of zsh tabs."
  2. [Name the moment]: "The agent that's been waiting on you for forty minutes."
  3. [Who they become]: "Five things on the go. None of them on fire."

## Gaps

- Internal problem: one direct quote ("way more overwhelmed"). Add the survey question "How did running several agents feel before?" when the in-app survey exists (lp-research).
- Pillar 3 is weak: closing the lid and changing Wi-Fi aren't shown anywhere; record them (proof.md: Missing).
- No promise answers port clashes between local workrooms; Workroom doesn't isolate ports, so the page must not imply it.
- No testimonials; the founder's own result and background are not given (proof.md).
