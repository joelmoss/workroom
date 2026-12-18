//! `session.hold` (ADR 0084, #770): a coding agent's `PermissionRequest` hook asking the daemon
//! to hold the request until Workroom answers it. `workroom hook claude|codex|omp` calls it with
//! the hook's input (oh-my-pi's is an approval its extension writes as one); it is answered once,
//! when the hold ends, with the decision the hook prints, or with none, so the program's own
//! prompt asks.
//!
//! It holds only while a Workroom app can answer (`SessionStore::app_can_answer`): an app
//! subscribed to program status with `answers`, which an app with Labs ▸ Agents off never is, so
//! an `app` client merely attached to the session doesn't count (#845). With none it answers no
//! decision at once, and a hold whose last app goes ends with none, checked every [`RECHECK`].
//! A request a Codex Always allow already allows is allowed at once, unheld. The rest of the
//! rules (every way a hold ends, the decision an answer builds) are `program_status::hold`'s.
//!
//! The caller is the session the hook's process runs in, by its ancestry only, as for
//! `session.hook`. Any conversation in it may be held, not only the one the agent data follows:
//! a nested run (a `claude -p` the agent runs through its shell) asks for permission too, and
//! its request carries its own `sessionId` and `program`, so the app can tell whose it is.
//!
//! Answered from a thread of its own, as `terminal.wait` is, so the connection goes on reading
//! meanwhile; the connection closing (the program killed its hook) ends the hold with no
//! decision.

use std::sync::Arc;
use std::sync::atomic::AtomicUsize;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{ApiError, Call, kind};
use crate::daemon::rpc::SharedWriter;
use crate::terminal::program_status::agent::Program;
use crate::terminal::program_status::hold::{self, MAX_HOLD};
use crate::terminal::program_status::transcripts::running::noninteractive_codex;

pub const NAME: &str = "session.hold";

pub const ERRORS: &[&str] = &[kind::TARGET_NOT_FOUND];

/// How often a hold checks that an app can still answer it: its last one detaching, its link
/// dropping, or its subscription ending each end the hold within this.
pub const RECHECK: Duration = Duration::from_millis(200);

/// The most requests one daemon holds at once; one past it is answered no decision at once.
pub const MAX_HOLDS: usize = 64;

static HOLDS: AtomicUsize = AtomicUsize::new(0);

pub fn input() -> Value {
    json!({
        "type": "object",
        "required": ["program", "payload", "deadline_ms"],
        "properties": {
            "program": {
                "type": "string",
                "enum": ["claude", "codex", "omp"],
                "description": "The program that asks: Claude Code or Codex, through its \
                                `PermissionRequest` hook, or Oh My Pi, through Workroom's \
                                extension.",
            },
            "payload": {
                "type": "object",
                "description": "The hook's input, the JSON the program wrote to its stdin, \
                                whole. Workroom's extension reports Oh My Pi's approval in the \
                                same shape, with `approval`: `compact` and `text`, the short \
                                and full versions of the final approval dialog, \
                                and `session`, its label for approving the tool for the \
                                session, when it offers to.",
            },
            "deadline_ms": {
                "type": "integer",
                "minimum": 0,
                "description": "When the hook gives up, in milliseconds since the Unix epoch: \
                                its timeout less 5 s. The hold answers no decision then. At most \
                                600 s from now is held.",
            },
        },
    })
}

pub fn output() -> Value {
    json!({
        "type": "object",
        "required": ["decision"],
        "properties": {
            "decision": {
                "type": ["object", "null"],
                "description": "What the hook prints under `hookSpecificOutput.decision`, or null \
                                for no decision: nobody could answer, the request was answered \
                                in the terminal, released, replaced by a newer one, or ran out \
                                of time, and the program's own prompt asks.",
                "required": ["behavior"],
                "properties": {
                    "behavior": {"type": "string", "enum": ["allow", "deny"]},
                    "message": {
                        "type": "string",
                        "description": "With `deny`: what the program is told.",
                    },
                    "updatedInput": {
                        "type": "object",
                        "description": "A question's answer: the tool's input with `answers`.",
                    },
                    "updatedPermissions": {
                        "type": "array",
                        "description": "Claude Code's Always allow: its own suggestions, for \
                                        this session only.",
                    },
                    "answer": {
                        "type": "string",
                        "enum": ["session"],
                        "description": "Nightly only. Oh My Pi's Always allow: its own answer \
                                        for the rest of the session, which Workroom's extension \
                                        gives it.",
                    },
                },
            },
        },
    })
}

pub fn params_example() -> Value {
    json!({
        "program": "claude",
        "payload": {
            "session_id": "4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b",
            "transcript_path": "/home/dev/.claude/projects/-work-app/4f6b1d2e-8c3a-4e5f-9a7b-1c2d3e4f5a6b.jsonl",
            "cwd": "/work/app",
            "hook_event_name": "PermissionRequest",
            "tool_name": "Bash",
            "tool_input": {"command": "npm test"},
            "permission_suggestions": [{
                "type": "addRules",
                "rules": [{"toolName": "Bash", "ruleContent": "npm test"}],
                "behavior": "allow",
                "destination": "localSettings",
            }],
        },
        "deadline_ms": 1_795_781_395_000_u64,
    })
}

pub fn result_example() -> Value {
    json!({"decision": {"behavior": "allow"}})
}

/// One connection's holds, each ended with no decision when it closes: the program killed its
/// hook, so nobody waits for the answer.
#[derive(Default)]
pub struct Holds {
    held: Vec<Arc<hold::Slot>>,
}

impl Drop for Holds {
    fn drop(&mut self) {
        for slot in &self.held {
            slot.finish(None);
        }
    }
}

/// A hold, parsed and checked: answered now, or held.
enum Start {
    Now(Value),
    Held {
        session: crate::terminal::session::SessionId,
        id: String,
        slot: Arc<hold::Slot>,
        until: Instant,
        place: super::Slot,
    },
}

/// Starts the hold `call` asks for, answering on `stream` at once when it holds nothing, else
/// from its own thread when the hold ends.
pub fn start(holds: &mut Holds, call: &Call, writer: &SharedWriter, stream: u32) {
    let send = {
        let writer = Arc::clone(writer);
        move |result: Result<Value, ApiError>| {
            super::send(&writer, stream, super::reply(result, false));
        }
    };
    let (session, id, slot, until, place) = match begin(call) {
        Err(error) => return send(Err(error)),
        Ok(Start::Now(decision)) => return send(Ok(json!({"decision": decision}))),
        Ok(Start::Held {
            session,
            id,
            slot,
            until,
            place,
        }) => (session, id, slot, until, place),
    };
    holds.held.retain(|held| held.outcome().is_none());
    holds.held.push(Arc::clone(&slot));
    let sessions = call.sessions.clone();
    let answer = send.clone();
    let spawned = std::thread::Builder::new()
        .name("terminal hold".into())
        .spawn({
            let slot = Arc::clone(&slot);
            let sessions = sessions.clone();
            let id = id.clone();
            move || {
                let _place = place;
                send(Ok(
                    json!({"decision": held(&sessions, session, &id, &slot, until)}),
                ));
            }
        });
    if let Err(error) = spawned {
        crate::note!("terminal API: no thread for a hold: {error}");
        end(&sessions, session, &id, &slot);
        answer(Ok(json!({"decision": null})));
    }
}

/// Waits out the hold: its answer, any other end, the deadline, or no app left to answer. Then
/// ends it, if nothing else has, and gives its outcome.
fn held(
    sessions: &crate::terminal::session::SessionStore,
    session: crate::terminal::session::SessionId,
    id: &str,
    slot: &hold::Slot,
    until: Instant,
) -> Value {
    loop {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() || slot.wait(left.min(RECHECK)).is_some() {
            break;
        }
        if !sessions.app_can_answer(session) {
            break;
        }
    }
    end(sessions, session, id, slot)
}

/// Ends the hold with no decision unless it has ended already, and gives what it ended with.
fn end(
    sessions: &crate::terminal::session::SessionStore,
    session: crate::terminal::session::SessionId,
    id: &str,
    slot: &hold::Slot,
) -> Value {
    // Through the store, so the request goes from the session's status whatever ended it; a
    // session that has gone has nothing to take it from.
    sessions.update_program_status(session, |store| {
        store.end_hold(Some(id), None);
    });
    slot.finish(None);
    slot.outcome().flatten().unwrap_or(Value::Null)
}

/// The parameters checked, then the request allowed at once, answered no decision at once, or
/// held in the caller's program status.
fn begin(call: &Call) -> Result<Start, ApiError> {
    let program = match call.params.get("program") {
        // pi has no permission prompts to hold (`Program::holds`).
        Some(Value::String(name)) => Program::named(name)
            .filter(|program| program.holds())
            .ok_or_else(|| {
                ApiError::invalid(format!(
                    "{NAME}'s `program` is claude, codex or omp, not {name:?}"
                ))
            })?,
        _ => {
            return Err(ApiError::invalid(format!(
                "{NAME} needs a string `program`"
            )));
        }
    };
    let payload = match call.params.get("payload") {
        Some(payload @ Value::Object(_)) => payload,
        _ => {
            return Err(ApiError::invalid(format!(
                "{NAME}'s `payload` is an object"
            )));
        }
    };
    let deadline = call
        .params
        .get("deadline_ms")
        .and_then(Value::as_u64)
        .ok_or_else(|| {
            ApiError::invalid(format!(
                "{NAME} needs `deadline_ms`, milliseconds since the Unix epoch"
            ))
        })?;
    let not_found = || {
        ApiError::new(
            kind::TARGET_NOT_FOUND,
            "the hook runs in none of this daemon's sessions",
        )
    };
    // Found by the hook's process only, as `session.hook`'s caller is.
    let session = call.caller_in_pane().ok_or_else(not_found)?;
    if !call.sessions.contains(session) {
        return Err(not_found());
    }
    let now = crate::util::unix_millis();
    let deadline = deadline.min(now.saturating_add(MAX_HOLD.as_millis() as u64));
    // Before the shadow lock, so the store's and the subscribers' locks are never taken under it.
    let answerable = call.sessions.app_can_answer(session);
    let place = super::Slot::acquire_from(&HOLDS, MAX_HOLDS);
    let mut started = Start::Now(Value::Null);
    let mut held = (deadline > now && answerable && place.is_some())
        .then(|| hold::request(program, payload, hold::new_id(), now, deadline))
        .flatten();
    // Even a top-level `codex exec` has no interactive prompt. Read argv outside the lock.
    if let Some(request) = &mut held
        && program == Program::Codex
        && noninteractive_codex(super::hook::reporter(call.peer.pid, program))
    {
        request.release_on_focus = false;
    }
    call.sessions.update_program_status(session, |store| {
        if program == Program::Codex && store.allowed_by_rule(payload) {
            started = Start::Now(json!({"behavior": "allow"}));
            return;
        }
        let (Some(held), Some(place)) = (held, place) else {
            return;
        };
        started = Start::Held {
            session,
            id: held.id.clone(),
            slot: Arc::clone(&held.slot),
            until: Instant::now() + Duration::from_millis(deadline - now),
            place,
        };
        store.hold(held);
    });
    Ok(started)
}
