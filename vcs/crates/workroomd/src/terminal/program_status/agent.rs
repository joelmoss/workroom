//! What a session's coding agent tells its hooks (ADR 0084; #765, #766, #767): the conversation,
//! its title and last prompt, the tool running now, its subagents and its todo list. Claude Code
//! and Codex run `workroom hook claude|codex` on each hook event, which hands the event's input to
//! the daemon (`session.hook`); pi and oh-my-pi have no such hooks, so Workroom's extension for
//! them (`pi-extension/workroom.ts`) writes each of their events in the same shape and runs
//! `workroom hook pi|omp` with it; [`apply`] folds it into the session's [`Agent`], kept in its
//! program status store beside the records, carried by a hand-off, and sent whole as `agent` in
//! the `status` event (camelCased, as the struct serializes). Program status (OSC 7501) stays the
//! source of state: none of this makes a mark.
//!
//! Pure: no clock (each report brings its time) and no I/O. Every text is sanitised and cut as a
//! record's message is (`super::sanitize`), and every list is capped, so one event stays far under
//! an envelope whatever a hook sends.
//!
//! The events, as Claude Code 2.1.330 and Codex 0.171 send them (Codex with the same field names;
//! its shell tool is `Bash`, its edits `apply_patch`):
//!
//! - Every event: `session_id`, `transcript_path` (null from Codex), `cwd` (the latest kept),
//!   `hook_event_name`. A
//!   `session_id` other than the one kept, or another program ([`foreign`]), starts the data
//!   afresh, as does a `SessionStart` after `SessionEnd`. Whether a foreign report may replace
//!   the kept conversation at all is the store's call (`Store::hook_from`): a nested run (a
//!   `claude -p` or `codex exec` the agent runs through its shell) reports into the same pane,
//!   and is ignored while the outer conversation lasts.
//! - `SessionStart` (`source`, `session_title?`): the title; no tool or subagents yet.
//! - `UserPromptSubmit` (`prompt`, `session_title?`): the prompt, cut to `MAX_TEXT`.
//! - `PreToolUse` (`tool_name`, `tool_input`, `tool_use_id`): the tool running now, with its
//!   summary ([`summary`]); a subagent's (`agent_id`, `agent_type`) is that subagent's.
//! - `PostToolUse` (+ `tool_response`) and `PostToolUseFailure`: clear the tool they end, matched
//!   by `tool_use_id` (tools run in parallel), else by name. `PostToolUse` also keeps the todo
//!   list: `TaskCreate` adds `tool_response.task`, `TaskUpdate` sets `tool_input.taskId`'s status
//!   to `tool_response.statusChange.to` (a `deleted` one goes), and `TodoWrite`'s `todos` replace
//!   the list. Only here, not on `PreToolUse`: a task's id exists only once it is made.
//! - `Stop`: the turn is over, so no tool runs.
//! - `SubagentStart` / `SubagentStop` (`agent_id`, `agent_type`): adds or removes a subagent.
//! - `SessionEnd` (`reason`): ended, with no tool or subagents.
//! - `PermissionRequest`: kept as a report (its time, its session); the request itself is held
//!   beside it (`super::hold`). oh-my-pi's is an approval its extension reports.
//!
//! Any other event changes nothing.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::limits::MAX_TEXT;
use super::sanitize;

/// The most subagents kept; one past it is not added.
pub const MAX_SUBAGENTS: usize = 32;
/// The most todo items kept; a list past it keeps its first `MAX_TODOS`.
pub const MAX_TODOS: usize = 100;
/// The most bytes of an id (a conversation's, a subagent's, a task's) or a tool's name.
pub(super) const MAX_ID: usize = 128;
/// The most bytes of a todo item's status.
const MAX_STATUS: usize = 32;
/// The most bytes of a transcript's path: `PATH_MAX`.
const MAX_PATH: usize = 4096;

/// A coding agent Workroom works with: Claude Code, Codex, pi or oh-my-pi. Which program's hook
/// reported, and the program whose hooks `workroom agent-hooks` installs.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Program {
    #[default]
    Claude,
    Codex,
    /// pi (`pi`, pi.dev), which reports through Workroom's extension ([`Program::extends`]).
    Pi,
    /// oh-my-pi (`omp`, omp.sh), a fork of pi that loads the same extension.
    Omp,
}

impl Program {
    /// Every program, in the order they are listed.
    pub const ALL: [Program; 4] = [Program::Claude, Program::Codex, Program::Pi, Program::Omp];

    /// The names of [`Program::ALL`], as `named` reads them: for a schema's `enum`.
    pub const NAMES: [&'static str; 4] = ["claude", "codex", "pi", "omp"];

    /// The names, as an error says them: "claude, codex, pi or omp".
    pub const NAMES_SAID: &'static str = "claude, codex, pi or omp";

    /// The program a hook names (`workroom hook claude|codex|pi|omp`), else `None`.
    pub fn named(name: &str) -> Option<Program> {
        match name {
            "claude" => Some(Program::Claude),
            "codex" => Some(Program::Codex),
            "pi" => Some(Program::Pi),
            "omp" => Some(Program::Omp),
            _ => None,
        }
    }

    /// Its name on the wire and in the CLI (`claude`, `codex`, `pi`, `omp`), which is also its
    /// executable's.
    pub fn name(self) -> &'static str {
        match self {
            Program::Claude => "claude",
            Program::Codex => "codex",
            Program::Pi => "pi",
            Program::Omp => "omp",
        }
    }

    /// Its name as the user knows it.
    pub fn shown(self) -> &'static str {
        match self {
            Program::Claude => "Claude Code",
            Program::Codex => "Codex",
            Program::Pi => "Pi",
            Program::Omp => "Oh My Pi",
        }
    }

    /// The variable that names a profile (its config folder) other than the default. pi and
    /// oh-my-pi read the same one, each for its own agent folder.
    pub fn variable(self) -> &'static str {
        match self {
            Program::Claude => "CLAUDE_CONFIG_DIR",
            Program::Codex => "CODEX_HOME",
            Program::Pi | Program::Omp => "PI_CODING_AGENT_DIR",
        }
    }

    /// Its default profile under `home`: `~/.claude`, `~/.codex`, `~/.pi/agent`, `~/.omp/agent`.
    pub fn default_profile(self, home: &Path) -> PathBuf {
        home.join(match self {
            Program::Claude => ".claude",
            Program::Codex => ".codex",
            Program::Pi => ".pi/agent",
            Program::Omp => ".omp/agent",
        })
    }

    /// Whether it reports through Workroom's extension (a pi package both pi and oh-my-pi load)
    /// rather than a hooks plugin.
    pub fn extends(self) -> bool {
        matches!(self, Program::Pi | Program::Omp)
    }

    /// Whether Workroom holds its permission requests for the app to answer: Claude Code's and
    /// Codex's, which their `PermissionRequest` hook decides, and oh-my-pi's, whose extension
    /// answers the approval it reports. pi has no permission prompts of its own, so nothing of
    /// its is held.
    pub fn holds(self) -> bool {
        match self {
            Program::Claude | Program::Codex | Program::Omp => true,
            Program::Pi => false,
        }
    }
}

/// What a session's coding agent last told its hooks. Serialized camelCased, on the wire and
/// across a hand-off alike; every field defaults, so a hand-off from a daemon that kept fewer
/// still reads.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Agent {
    pub program: Program,
    /// The program's own id for the conversation.
    #[serde(rename = "sessionId")]
    pub session_id: String,
    /// Where the program writes the conversation's transcript; null from Codex.
    #[serde(rename = "transcriptPath")]
    pub transcript_path: Option<String>,
    /// The folder the program runs in, as its latest report said (every event's `cwd`): where
    /// the app resumes the conversation once its terminal has ended (#772).
    pub cwd: Option<String>,
    /// The conversation's title (Claude Code's `session_title`).
    pub title: Option<String>,
    /// The last prompt the user submitted, cut to `MAX_TEXT` bytes.
    pub prompt: Option<String>,
    /// The tool the agent itself is running now, between its `PreToolUse` and its end.
    pub tool: Option<Tool>,
    /// The subagents running, oldest first.
    pub subagents: Vec<Subagent>,
    /// The session's todo list, absent until a todo tool keeps one.
    pub todos: Option<Todos>,
    /// When the last report arrived, in wall-clock milliseconds. A report that changes only this
    /// publishes nothing, so the app sees it as of the last one that changed anything else.
    #[serde(rename = "reportedAt")]
    pub reported_at: u64,
    /// The conversation ended (`SessionEnd`).
    pub ended: bool,
}

/// A tool running now.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Tool {
    pub name: String,
    /// One line about what it does ([`summary`]).
    pub summary: String,
    /// When it started, in wall-clock milliseconds.
    pub at: u64,
    /// Its call's id, which its end is matched by. Never sent nor carried: after a hand-off its
    /// end is matched by name.
    #[serde(skip)]
    use_id: Option<String>,
}

/// A subagent running.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Subagent {
    pub id: String,
    /// Its kind, as the program names it (`agent_type`).
    #[serde(rename = "type")]
    pub kind: String,
    /// The tool it is running now.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<Tool>,
}

/// A session's todo list.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Todos {
    pub items: Vec<Todo>,
}

/// One todo item.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Todo {
    /// The task's id; none for a `TodoWrite` item.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub subject: String,
    /// As the program says: `pending`, `in_progress`, `completed`.
    pub status: String,
    /// Its "Working on …" form, from `TodoWrite`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_form: Option<String>,
}

/// The events [`apply`] follows.
const EVENTS: &[&str] = &[
    "SessionStart",
    "SessionEnd",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "Stop",
    "SubagentStart",
    "SubagentStop",
    "PermissionRequest",
];

/// Whether a hook report is from another conversation than the one `kept`, which hasn't ended:
/// another program, or another `session_id` (a report without one is the kept conversation's).
/// False with nothing kept, or a kept conversation that ended, which anything may follow.
pub fn foreign(kept: Option<&Agent>, program: Program, payload: &Value) -> bool {
    let Some(kept) = kept.filter(|kept| !kept.ended) else {
        return false;
    };
    let session_id = text(payload, "session_id", MAX_ID).unwrap_or_default();
    kept.program != program || (!session_id.is_empty() && kept.session_id != session_id)
}

/// `agent` as it is published, but for when the last report arrived: what a report that changed
/// nothing else leaves equal ([`Agent::reported_at`] alone never publishes).
pub fn same_apart_from_time(before: Option<&Agent>, after: Option<&Agent>) -> bool {
    match (before, after) {
        (Some(before), Some(after)) => {
            Agent {
                reported_at: after.reported_at,
                ..before.clone()
            } == *after
        }
        (before, after) => before == after,
    }
}

/// Folds one hook report into `agent`: `event` its `hook_event_name`, `payload` its input, `now`
/// when it arrived (wall-clock milliseconds). False, changing nothing, for an event it doesn't
/// follow.
pub fn apply(
    agent: &mut Option<Agent>,
    program: Program,
    event: &str,
    payload: &Value,
    now: u64,
) -> bool {
    if !EVENTS.contains(&event) {
        return false;
    }
    let session_id = text(payload, "session_id", MAX_ID).unwrap_or_default();
    let fresh = match agent.as_ref() {
        None => true,
        Some(kept) => {
            kept.program != program
                || (!session_id.is_empty() && kept.session_id != session_id)
                || (event == "SessionStart" && kept.ended)
        }
    };
    if fresh {
        *agent = Some(Agent {
            program,
            session_id: session_id.clone(),
            ..Agent::default()
        });
    }
    let agent = agent.as_mut().expect("an agent was just made");
    agent.reported_at = now;
    if agent.session_id.is_empty() {
        agent.session_id = session_id;
    }
    if let Some(path) = text(payload, "transcript_path", MAX_PATH) {
        agent.transcript_path = Some(path);
    } else if program.extends()
        && event == "SessionEnd"
        && payload.get("transcript_path") == Some(&Value::Null)
    {
        // Pi may assign a path at startup but exit before writing the first message.
        agent.transcript_path = None;
    }
    if let Some(cwd) = text(payload, "cwd", MAX_PATH).filter(|cwd| !cwd.is_empty()) {
        agent.cwd = Some(cwd);
    }
    if let Some(title) = text(payload, "session_title", MAX_TEXT).filter(|t| !t.is_empty()) {
        agent.title = Some(title);
    }
    match event {
        "SessionStart" => {
            agent.ended = false;
            agent.tool = None;
            agent.subagents.clear();
        }
        "SessionEnd" => {
            agent.ended = true;
            agent.tool = None;
            agent.subagents.clear();
        }
        "UserPromptSubmit" => {
            if let Some(prompt) = text(payload, "prompt", MAX_TEXT) {
                agent.prompt = Some(prompt);
            }
        }
        "PreToolUse" => {
            let name = text(payload, "tool_name", MAX_ID).unwrap_or_default();
            let tool = Tool {
                summary: summary(&name, payload.get("tool_input").unwrap_or(&Value::Null)),
                name,
                at: now,
                use_id: text(payload, "tool_use_id", MAX_ID),
            };
            if let Some(slot) = tool_slot(agent, payload) {
                *slot = Some(tool);
            }
        }
        "PostToolUse" | "PostToolUseFailure" => {
            let name = text(payload, "tool_name", MAX_ID).unwrap_or_default();
            let use_id = text(payload, "tool_use_id", MAX_ID);
            if let Some(slot) = tool_slot(agent, payload) {
                let ends = slot
                    .as_ref()
                    .is_some_and(|tool| match (&tool.use_id, &use_id) {
                        (Some(kept), Some(ended)) => kept == ended,
                        _ => tool.name == name,
                    });
                if ends {
                    *slot = None;
                }
            }
            if event == "PostToolUse" {
                todo_tool(agent, &name, payload);
            }
        }
        "Stop" => agent.tool = None,
        "SubagentStart" => {
            if let Some(id) = text(payload, "agent_id", MAX_ID).filter(|id| !id.is_empty()) {
                let kind = text(payload, "agent_type", MAX_ID).unwrap_or_default();
                subagent(agent, id, kind);
            }
        }
        "SubagentStop" => {
            if let Some(id) = text(payload, "agent_id", MAX_ID) {
                agent.subagents.retain(|subagent| subagent.id != id);
            }
        }
        // `PermissionRequest`: the report alone; the request is held beside it (`super::hold`).
        _ => {}
    }
    true
}

/// Where a tool event's tool goes: the agent's own, or, for an event with an `agent_id`, that
/// subagent's, which it adds when none started (its `SubagentStart` was missed). `None` for a
/// subagent past the cap.
fn tool_slot<'a>(agent: &'a mut Agent, payload: &Value) -> Option<&'a mut Option<Tool>> {
    match text(payload, "agent_id", MAX_ID).filter(|id| !id.is_empty()) {
        None => Some(&mut agent.tool),
        Some(id) => {
            let kind = text(payload, "agent_type", MAX_ID).unwrap_or_default();
            subagent(agent, id, kind).map(|subagent| &mut subagent.tool)
        }
    }
}

/// The subagent `id`, added with `kind` when it isn't there and there is room.
fn subagent(agent: &mut Agent, id: String, kind: String) -> Option<&mut Subagent> {
    match agent.subagents.iter().position(|s| s.id == id) {
        Some(at) => agent.subagents.get_mut(at),
        None if agent.subagents.len() < MAX_SUBAGENTS => {
            agent.subagents.push(Subagent {
                id,
                kind,
                tool: None,
            });
            agent.subagents.last_mut()
        }
        None => None,
    }
}

/// A `PostToolUse` of a todo tool keeps the list: `TaskCreate` and `TaskUpdate` (Claude Code's
/// task tools), and `TodoWrite`, which replaces it whole.
fn todo_tool(agent: &mut Agent, name: &str, payload: &Value) {
    let input = payload.get("tool_input").unwrap_or(&Value::Null);
    let response = payload.get("tool_response").unwrap_or(&Value::Null);
    match name {
        "TaskCreate" => {
            let task = response.get("task").unwrap_or(&Value::Null);
            let subject = text(task, "subject", MAX_TEXT)
                .or_else(|| text(input, "subject", MAX_TEXT))
                .unwrap_or_default();
            let id = id_of(task.get("id"));
            let items = &mut agent.todos.get_or_insert_with(Todos::default).items;
            match items.iter().position(|item| id.is_some() && item.id == id) {
                Some(at) => items[at].subject = subject,
                None if items.len() < MAX_TODOS => items.push(Todo {
                    id,
                    subject,
                    status: "pending".into(),
                    active_form: text(input, "activeForm", MAX_TEXT),
                }),
                None => {}
            }
        }
        "TaskUpdate" => {
            let Some(id) = id_of(input.get("taskId")) else {
                return;
            };
            let status = response
                .get("statusChange")
                .and_then(|change| text(change, "to", MAX_STATUS))
                .or_else(|| text(input, "status", MAX_STATUS));
            let items = &mut agent.todos.get_or_insert_with(Todos::default).items;
            if status.as_deref() == Some("deleted") {
                items.retain(|item| item.id.as_deref() != Some(id.as_str()));
                return;
            }
            let Some(item) = items
                .iter_mut()
                .find(|item| item.id.as_deref() == Some(id.as_str()))
            else {
                return;
            };
            if let Some(status) = status {
                item.status = status;
            }
            if let Some(subject) = text(input, "subject", MAX_TEXT) {
                item.subject = subject;
            }
            if let Some(active) = text(input, "activeForm", MAX_TEXT) {
                item.active_form = Some(active);
            }
        }
        "TodoWrite" => {
            let Some(todos) = input.get("todos").and_then(Value::as_array) else {
                return;
            };
            let items = todos
                .iter()
                .take(MAX_TODOS)
                .map(|todo| Todo {
                    id: id_of(todo.get("id")),
                    subject: text(todo, "content", MAX_TEXT)
                        .or_else(|| text(todo, "subject", MAX_TEXT))
                        .unwrap_or_default(),
                    status: text(todo, "status", MAX_STATUS).unwrap_or_default(),
                    active_form: text(todo, "activeForm", MAX_TEXT),
                })
                .collect();
            agent.todos = Some(Todos { items });
        }
        _ => {}
    }
}

/// A tool's one-line summary: the `Bash` command, a search's pattern, an edit's or read's path, a
/// fetch's URL or a web search's query, else the tool's name. Cut to `MAX_TEXT` bytes.
pub fn summary(name: &str, input: &Value) -> String {
    let field = |key: &str| text(input, key, MAX_TEXT).filter(|value| !value.is_empty());
    let command = || match input.get("command") {
        Some(Value::Array(words)) => {
            let words: Vec<&str> = words.iter().filter_map(Value::as_str).collect();
            Some(sanitize(&words.join(" "), MAX_TEXT).0).filter(|line| !line.is_empty())
        }
        _ => field("command"),
    };
    let found = match name {
        // `bash` is pi's and oh-my-pi's shell tool.
        "Bash" | "bash" | "shell" | "exec_command" | "local_shell" => command(),
        "apply_patch" => ["input", "patch", "command"]
            .iter()
            .find_map(|key| input.get(*key).and_then(Value::as_str))
            .and_then(patched_path),
        _ => None,
    };
    found
        .or_else(|| field("pattern"))
        .or_else(|| field("file_path"))
        .or_else(|| field("notebook_path"))
        .or_else(|| field("path"))
        .or_else(|| field("url"))
        .or_else(|| field("query"))
        .unwrap_or_else(|| sanitize(name, MAX_TEXT).0)
}

/// The first file an `apply_patch` patch names (`*** Update File: <path>`, or Add or Delete).
fn patched_path(patch: &str) -> Option<String> {
    patch.lines().find_map(|line| {
        ["*** Update File: ", "*** Add File: ", "*** Delete File: "]
            .iter()
            .find_map(|prefix| line.strip_prefix(prefix))
            .map(|path| sanitize(path.trim(), MAX_TEXT).0)
            .filter(|path| !path.is_empty())
    })
}

/// `object[key]` when it is a string, sanitised and cut to `max` bytes.
fn text(object: &Value, key: &str, max: usize) -> Option<String> {
    object
        .get(key)
        .and_then(Value::as_str)
        .map(|value| sanitize(value, max).0)
}

/// An id that is a string or a number, as text.
fn id_of(value: Option<&Value>) -> Option<String> {
    match value? {
        Value::String(id) => Some(sanitize(id, MAX_ID).0),
        Value::Number(id) => Some(id.to_string()),
        _ => None,
    }
    .filter(|id| !id.is_empty())
}

#[cfg(test)]
mod tests;
