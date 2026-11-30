//! A Claude Code turn that ended with the program still reporting `working` (ADR 0084, amended
//! 2026-11-30). Claude Code 2.1.332 keeps its root record `working` while background work it
//! started runs (a shell run with `run_in_background`, a background subagent), because that work
//! will wake it with a turn of its own. Until then nothing runs and its prompt is up, so the
//! session's mark said working for nothing. Its `Stop` hook is the turn's end, and names the work
//! (`background_tasks`), so the store keeps a [`Stopped`] from a `Stop` that names some and
//! publishes the session as finished, whatever Claude Code reports, until a new turn starts. A
//! `Stop` that names none changes nothing: Claude Code reports that turn's end itself (`done`),
//! and a `Stop` hook of the user's own (a "tests must pass" gate, a loop) may continue the turn,
//! which must not show finished, nor alert, while it works.
//!
//! What Claude Code sends, recorded twice on 2026-11-30 (`testdata/coding-agent-hooks/claude`,
//! the traces in `docs/program-status.md`):
//!
//! - At the stop: `Stop` with `background_tasks` (`id`, `type` `shell` or `subagent`, `status`,
//!   `description`, `command` or `agent_type`). Then, once every `Stop` hook has let it stop, by
//!   the terminal, a fresh `state=working` on its root record (with `msg` "1 shell still running"
//!   for a shell), which confirms the stop ([`Stopped::confirmed`]). A `Stop` hook of the user's
//!   own that refuses the stop (exit 2) gets no such report: the turn goes on, text alone or with
//!   tools, until its next `Stop` (`stop_hook_active`), which does. So a `working` after the
//!   confirmed stop must not end it ([`reopens`] is a hook's call only).
//! - Each background task as a record of its own, `id` the task's id and `title` its
//!   description, `working` from its start and CLEARed the moment it ends. That makes the list
//!   live ([`Background::tracked`]).
//! - While the work runs: a background subagent's `PreToolUse` and `PostToolUse` (they carry its
//!   `agent_id`), and after every `Stop` a `SubagentStop` from an agent never started (Claude Code's
//!   own). None of them is a turn.
//! - When the work wakes it: `UserPromptSubmit` with a new `prompt_id`, its prompt the task's
//!   notification; a shell's also sends `state=working` first, a subagent's sends nothing. Then a
//!   turn as any other, ending in `Stop` and `state=done`.
//!
//! Pure, as the store is: each hook brings its time.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::agent::MAX_ID;
use super::limits::MAX_TEXT;
use super::sanitize;

/// The id of the record a program reports about itself: Claude Code's for the conversation.
pub(super) const ROOT: &str = "";
/// The most background tasks kept from one `Stop`; past it, the first are kept.
pub const MAX_BACKGROUND: usize = 32;

/// The session's coding agent has stopped: its turn is over, though its program may still report
/// `working` (see the module).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stopped {
    /// When the `Stop` arrived, in wall-clock milliseconds.
    pub at: u64,
    /// The revision that published it, which the app's `seen` is gated on, as a record's is; 0
    /// until confirmed.
    pub revision: u64,
    /// Claude Code's own report came after the `Stop`: the stop took. Until then nothing of it is
    /// published, since a `Stop` hook of the user's own may refuse it and the turn go on. Claude
    /// Code reports nothing while it does, and runs every `Stop` hook, Workroom's included,
    /// before it acts on the stop, so a report after Workroom's hook is the stop's own.
    #[serde(default)]
    pub confirmed: bool,
    /// The app has shown the finished turn: the root is published `idle`, which shows no mark as
    /// a seen `done` shows none, while the terminal API still lists the agent and its work.
    #[serde(default)]
    pub seen: bool,
    /// The background work the `Stop` named, in its order.
    #[serde(default)]
    pub background: Vec<Background>,
}

/// One piece of background work a `Stop` named.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Background {
    /// Claude Code's id for it, which its own record carries.
    pub id: String,
    /// `shell` or `subagent`, as Claude Code names it; empty when it named none.
    pub kind: String,
    /// What it is, for people: its description, else its command or subagent type.
    pub description: String,
    /// A record with its id has been seen, at the stop or since: it is running exactly while that
    /// record is there. A Claude Code that sends no such records leaves it untracked, and the
    /// stop's word is all there is to go on until the next turn.
    #[serde(default)]
    pub tracked: bool,
}

/// One piece of background work as the terminal API and the app's `status` event list it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct BackgroundWork {
    pub id: String,
    pub kind: String,
    pub description: String,
    /// When the turn that left it running stopped, in wall-clock milliseconds.
    pub since: u64,
    /// Whether the daemon follows it to its end ([`Background::tracked`]); when false, it was
    /// running at `since` and may have ended since.
    pub tracked: bool,
}

/// The work a `Stop` payload names as still going: its `background_tasks` whose `status` is
/// `running` (or missing), sanitised and capped.
pub fn background(payload: &Value) -> Vec<Background> {
    let Some(tasks) = payload.get("background_tasks").and_then(Value::as_array) else {
        return Vec::new();
    };
    tasks
        .iter()
        .filter(|task| {
            task.get("status")
                .and_then(Value::as_str)
                .is_none_or(|status| status == "running")
        })
        .filter_map(|task| {
            let id = text(task, "id", MAX_ID).filter(|id| !id.is_empty())?;
            let description = ["description", "command", "agent_type"]
                .iter()
                .find_map(|key| text(task, key, MAX_TEXT).filter(|text| !text.is_empty()))
                .unwrap_or_default();
            Some(Background {
                id,
                kind: text(task, "type", MAX_ID).unwrap_or_default(),
                description,
                tracked: false,
            })
        })
        .take(MAX_BACKGROUND)
        .collect()
}

/// Whether a hook `event` with `payload` starts a new turn of the main agent, which ends a
/// [`Stopped`]: a prompt (typed, or the notification of background work that woke it), or the
/// main agent itself using a tool or asking to. A subagent's tool (it carries `agent_id`) runs in
/// the background of a stopped turn, and `Stop`, `SubagentStop`, `Notification` and the rest say
/// nothing new has started.
pub fn reopens(event: &str, payload: &Value) -> bool {
    match event {
        "UserPromptSubmit" => true,
        "PreToolUse" | "PermissionRequest" => payload
            .get("agent_id")
            .and_then(Value::as_str)
            .is_none_or(str::is_empty),
        _ => false,
    }
}

fn text(value: &Value, key: &str, max: usize) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(|text| sanitize(text, max).0)
}

#[cfg(test)]
mod tests;
