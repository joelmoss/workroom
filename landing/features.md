# Features: Workroom

Based on: the user docs in `site/docs/pages/` (app, guides, remote, CLI and reference pages), the landing page template `vcs/crates/wr-site/templates/landing.html`, `PRODUCT.md`, and the student's review. Beta = Nightly-only. The app's code was not read row by row; the docs are kept in step with it.

| Feature | What it does | Plan | Status | Source |
|---|---|---|---|---|
| Projects | Add a Git repository, or clone one, and it is listed in the sidebar with its own settings (run command, base branch for new workrooms). | all | live | site/docs/pages/app/projects.md |
| Workrooms | Each task gets its own copy of the project on its own branch (a Git worktree), made in one step, so new work never means stashing or switching branches. | all | live | site/docs/pages/app/workrooms.md |
| Remote workrooms | Run a workroom on a boxd or exe.dev machine, a Railway sandbox, your own Linux server over SSH, or a Docker or Apple container built from `devcontainer.json`, and work in it as if it were local. | all | live | site/docs/pages/remote/overview.md |
| Persistent terminals | Terminals keep running when you switch workrooms or quit the app; reopen it and every terminal is as you left it. | all | live | site/docs/pages/app/terminals-and-tabs.md |
| Survives sleep and network changes | Terminals on a remote machine keep running while your Mac sleeps and reconnect by themselves after a wake or a Wi-Fi change; you can pick them up from a different Mac. | all | live | site/docs/pages/remote/reconnecting.md, landing.html |
| Programs resume after a restart | Claude Code conversations, and any program that reports how to restart (OSC 7577), come back after your Mac or the host restarts. | all | live | site/docs/pages/guides/make-your-program-resume.md |
| Splits and windows | Split terminals right or down, put workrooms (even from different projects) side by side, and pop a pane out into its own window. | all | live | site/docs/pages/app/splits-and-windows.md |
| Agent status and alerts | Claude Code and Codex show working, waiting or finished on each tab; the bell, menu bar, Dock and desktop banners show which one needs you. | all | live | site/docs/pages/app/notifications.md |
| Agents view | One list of every coding agent in every window and on every host; answer its requests, reply to it and resume its past conversations. | all | beta | site/docs/pages/app/agents-view.md |
| Failed-command diagnosis | When a command fails, an agent explains why and suggests a fix to insert; nothing runs until you say so, risky commands are flagged and secrets stay hidden from the agent. | all | live | site/docs/pages/app/coding-agents.md, landing.html |
| Agent usage meters | What is left of your Claude Code or Codex allowance, and when it resets, sits in the terminal footer; several Claude accounts are supported. | all | live | site/docs/pages/app/coding-agents.md |
| Agents drive terminals | The `workroom` command and terminal API let agents and scripts list, read, run commands in, wait on and prompt other terminals; one setting installs a skill that teaches Claude Code and Codex to use it. | all | live | site/docs/pages/guides/drive-terminals-from-agents-and-scripts.md |
| Setup and teardown scripts | New workrooms install their dependencies and copy gitignored files by themselves, each step with its own log; a teardown script cleans up on delete. | all | live | site/docs/pages/guides/prepare-a-project.md |
| Run command | One key starts your dev server in its own tab and shows how it ended. | all | live | site/docs/pages/app/terminals-and-tabs.md |
| Changes, history and diffs | Browse a workroom's changes and commit history, and read diffs, in the inspector. | all | live | site/docs/pages/app/inspector.md |
| Commit, push and pull requests | Commit, push and sync, open and merge pull requests, and follow their CI checks without leaving the app. | all | live | site/docs/pages/guides/review-and-ship.md |
| Files | Browse the workroom's files and preview them read-only with syntax highlighting, rendered Markdown and Mermaid diagrams; ⌘-click opens a file in your editor. | all | live | site/docs/pages/app/inspector.md |
| Port forwarding | Reach a container or SSH workroom's dev server on localhost from your Mac's browser, and publish ports on boxd and exe.dev. | all | live | site/docs/pages/remote/port-forwarding.md |
| Themes | Hundreds of themes (854 shipped), or your own, paired light and dark to follow your Mac; try them live with ⇧⌘K. | all | live | site/docs/pages/app/settings.md, landing.html |
| Quick Terminal | A shell one keystroke (⌥§) away from any app. | all | live | site/docs/pages/app/terminals-and-tabs.md |
| Voice mode | Gives Claude Code's and Codex's voice input access to the microphone. | all | live | site/docs/pages/app/coding-agents.md |
| Standalone CLI | The `workroom` command creates, lists and deletes workrooms from any shell, on Mac and Linux. | all | live | site/docs/pages/get-started/install.md, site/docs/pages/cli/workroom.md |

## Integrations

- Claude Code: status on tabs, alerts, usage meters, conversation resume, the Workroom skill (site/docs/pages/app/coding-agents.md)
- Codex: status on tabs, alerts, usage meters, the Workroom skill (site/docs/pages/app/coding-agents.md)
- GitHub, via the `gh` CLI: pull requests and CI checks (site/docs/pages/get-started/install.md)
- boxd, exe.dev and Railway: remote workrooms set up from the app (site/docs/pages/remote/)
- Docker and Apple containers: container workrooms from `devcontainer.json` (site/docs/pages/remote/containers.md)
- SSH: workrooms on your own Linux server (site/docs/pages/remote/ssh.md)
- cswap: usage for several Claude accounts (site/docs/pages/app/coding-agents.md)
- Your editor (`$EDITOR`): file paths in terminals and ⌘-clicked files open in it (site/docs/pages/app/terminals-and-tabs.md)

## Limits

- The app needs a Mac with Apple silicon, on macOS 15 or later (landing.html)
- The app is Mac only; the standalone CLI runs on Mac and Linux. Windows builds of the CLI have ended (site/docs/pages/get-started/install.md, confirmed by the student)
- Files are read-only; there is no built-in code editor (site/docs/pages/app/inspector.md)
- Projects must be Git repositories (site/docs/pages/help/troubleshooting.md)
- Free and open source: no paid plans (landing.html)
