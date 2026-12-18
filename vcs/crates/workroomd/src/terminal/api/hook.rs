//! `session.hook` (ADR 0084; #765, #766, #767): a coding agent's hook reporting one event to the
//! session it runs in. Claude Code and Codex run `workroom hook claude|codex` on each event, which
//! sends the event's input here whole; the daemon folds what it follows into the caller's program
//! status store (`program_status::agent`), which publishes it to the app in the `status` event, and
//! answers at once. An event it doesn't follow is answered the same and changes nothing, so a
//! program that adds events needs no new daemon.
//!
//! The caller is the session the hook's process runs in, found by its ancestry only, never by
//! the `WORKROOM_PANE` it inherited: under a tmux server started in pane A, a hook in pane B's
//! client carries A's name, and its reports would land in A. A hook whose ancestry finds none of
//! this daemon's sessions (a Claude Code run outside Workroom whose environment still names it,
//! or one under a daemonized tmux server) is `TargetNotFound`, which the hook takes as its cue
//! to do nothing.
//!
//! The report also names the program's own process (the hook's nearest ancestor called
//! `claude` or `codex`), which the store keeps for the conversation it follows, so a nested
//! run's reports into the same pane are told from the outer one's (`Store::hook_from`).

use serde_json::{Value, json};

use super::{Answer, ApiError, Call, kind};
use crate::terminal::process;
use crate::terminal::program_status::Pid;
use crate::terminal::program_status::agent::Program;

pub const NAME: &str = "session.hook";

pub const ERRORS: &[&str] = &[kind::TARGET_NOT_FOUND];

pub fn input() -> Value {
    json!({
        "type": "object",
        "required": ["program", "event", "payload"],
        "properties": {
            "program": {
                "type": "string",
                "enum": Program::NAMES,
                "description": "The program whose hook reports: Claude Code, Codex, Pi or \
                                Oh My Pi.",
            },
            "event": {
                "type": "string",
                "description": "The hook event, as the program names it (`hook_event_name`): \
                                `SessionStart`, `UserPromptSubmit`, `PreToolUse`, \
                                `PostToolUse`, `PostToolUseFailure`, `Stop`, `SubagentStart`, \
                                `SubagentStop`, `SessionEnd`, `PermissionRequest`. Any other is \
                                accepted and changes nothing.",
            },
            "payload": {
                "type": "object",
                "description": "The hook's input, the JSON the program wrote to its stdin.",
            },
        },
    })
}

pub fn output() -> Value {
    json!({
        "type": "object",
        "required": ["ok"],
        "properties": {
            "ok": {"type": "boolean", "const": true, "description": "Always true."},
        },
    })
}

pub fn params_example() -> Value {
    json!({
        "program": "claude",
        "event": "PreToolUse",
        "payload": {
            "session_id": "4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b",
            "transcript_path": "/home/dev/.claude/projects/-work-app/4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b.jsonl",
            "cwd": "/work/app",
            "hook_event_name": "PreToolUse",
            "tool_name": "Bash",
            "tool_input": {"command": "npm test"},
            "tool_use_id": "toolu_01Bash",
        },
    })
}

pub fn result_example() -> Value {
    json!({"ok": true})
}

/// `session.hook`: the parameters checked, then the report kept in the caller's program status.
pub fn hook(call: &Call) -> Result<Answer, ApiError> {
    let program = match call.params.get("program") {
        Some(Value::String(name)) => Program::named(name).ok_or_else(|| {
            ApiError::invalid(format!(
                "{NAME}'s `program` is {}, not {name:?}",
                Program::NAMES_SAID
            ))
        })?,
        _ => {
            return Err(ApiError::invalid(format!(
                "{NAME} needs a string `program`"
            )));
        }
    };
    let Some(Value::String(event)) = call.params.get("event") else {
        return Err(ApiError::invalid(format!("{NAME} needs a string `event`")));
    };
    let payload = match call.params.get("payload") {
        Some(payload @ Value::Object(_)) => payload,
        _ => {
            return Err(ApiError::invalid(format!(
                "{NAME}'s `payload` is an object"
            )));
        }
    };
    let not_found = || {
        ApiError::new(
            kind::TARGET_NOT_FOUND,
            "the hook runs in none of this daemon's sessions",
        )
    };
    let caller = call.caller_in_pane().ok_or_else(not_found)?;
    // Outside every lock: it reads the process table.
    let reporter = reporter(call.peer.pid, program);
    let now = crate::util::unix_millis();
    let known = call.sessions.update_program_status(caller, |status| {
        status.hook_from(program, event, payload, now, reporter, process_alive);
    });
    if !known {
        return Err(not_found());
    }
    Ok(Answer::One(result_example()))
}

/// The process of the program a hook reports for (pi's and oh-my-pi's extension runs the hook
/// from the program's own process, so it is the hook's parent): the hook's nearest ancestor known
/// by that program's name (`process::executable_name`, which a self-renaming CLI can't change, and which
/// sees through a script's interpreter), past any shell its entry runs it through. 0 for not
/// known: no peer, or no such ancestor.
pub(super) fn reporter(peer: Option<i32>, program: Program) -> Pid {
    let name = program.name();
    let Some(pid) = peer else {
        return 0;
    };
    wr_exec::ancestry(pid)
        .into_iter()
        .skip(1)
        .find(|ancestor| process::executable_name(*ancestor).as_deref() == Some(name))
        .unwrap_or(0)
}

/// Whether process `pid` is still there. A zombie counts until it is reaped; 0 or less never
/// does.
fn process_alive(pid: Pid) -> bool {
    if pid <= 0 {
        return false;
    }
    // SAFETY: `kill` takes no pointers, and signal 0 only checks that the process exists.
    let rc = unsafe { libc::kill(pid, 0) };
    rc == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}
